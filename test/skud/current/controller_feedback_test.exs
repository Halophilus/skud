defmodule Skud.Current.ControllerFeedbackTest do
  use ExUnit.Case, async: true

  alias Skud.Controller
  alias Skud.Current.Acquisition
  alias Skud.TestSupport.Current.ScriptedAdapter

  @codes [2000, 3000, 2000, 1000]
  @config %{
    calibration: %{zero_offset_code: 2000, amps_per_code: 0.01},
    samples_per_window: 4,
    max_window_duration_ms: 100,
    max_age_ms: 2000
  }

  setup do
    %{controller: start_controller()}
  end

  test "starts with unknown, unusable current feedback", %{controller: controller} do
    current = Controller.status(controller).current_feedback
    assert current.configuration == @config
    assert current.freshness == :unknown
    assert is_nil(current.last_measurement)
    assert is_nil(current.last_valid_timing)
    refute Controller.current_feedback_usable?(controller)
  end

  test "calibrates a complete window and retains its codes, calibration, and timing", %{
    controller: controller
  } do
    timing = window_timing()
    send(controller, {:current_window, self(), {:ok, @codes}, timing})
    assert Controller.current_feedback_usable?(controller)

    current = Controller.status(controller).current_feedback
    assert_in_delta current.last_measurement.current_rms_a, 10 / :math.sqrt(2), 0.000001
    assert current.last_measurement.raw_codes == @codes
    assert current.last_measurement.calibration == @config.calibration
    assert current.last_valid_timing == timing
    assert is_nil(current.error)
  end

  test "a measured zero current is valid feedback", %{controller: controller} do
    send(controller, {:current_window, self(), {:ok, [2000, 2000, 2000, 2000]}, window_timing()})

    assert Controller.current_feedback_usable?(controller)
    assert Controller.status(controller).current_feedback.last_measurement.current_rms_a == 0.0
  end

  test "current errors preserve measurements and temperature demand but inhibit current usability",
       %{
         controller: controller
       } do
    now = System.monotonic_time(:millisecond)
    temperature_timing = %{read_started_at_ms: now - 2, responded_at_ms: now, duration_ms: 2}
    valid_timing = window_timing()
    send(controller, {:temperature_read, self(), {:ok, 197.0}, temperature_timing})
    send(controller, {:current_window, self(), {:ok, @codes}, valid_timing})
    send(controller, {:current_window, self(), {:error, :conversion_timeout}, window_timing()})

    refute Controller.current_feedback_usable?(controller)
    assert Controller.temperature_feedback_usable?(controller)
    state = Controller.status(controller)
    assert state.current_feedback.error == :conversion_timeout
    assert state.current_feedback.freshness == :fresh
    assert state.current_feedback.last_measurement.raw_codes == @codes
    assert state.current_feedback.last_valid_timing == valid_timing
    assert state.demand == :heating
  end

  test "a valid window recovers from an acquisition error", %{controller: controller} do
    send(controller, {:current_window, self(), {:error, :conversion_timeout}, window_timing()})
    refute Controller.current_feedback_usable?(controller)
    assert Controller.status(controller).current_feedback.freshness == :unknown

    send(controller, {:current_window, self(), {:ok, @codes}, window_timing()})
    assert Controller.current_feedback_usable?(controller)
    assert is_nil(Controller.status(controller).current_feedback.error)
  end

  test "recent errors cannot renew old accepted current feedback", %{controller: controller} do
    old_timing = window_timing(3000)
    send(controller, {:current_window, self(), {:ok, @codes}, old_timing})
    send(controller, {:current_window, self(), {:error, :conversion_timeout}, window_timing()})

    refute Controller.current_feedback_usable?(controller)
    current = Controller.status(controller).current_feedback
    assert current.freshness == :stale
    assert current.last_valid_timing == old_timing
  end

  test "a slow window cannot replace valid current data or restore freshness", %{
    controller: controller
  } do
    old_timing = window_timing(3000)
    send(controller, {:current_window, self(), {:ok, @codes}, old_timing})
    send(controller, {:current_window, self(), {:ok, @codes}, window_timing(0, 101)})

    refute Controller.current_feedback_usable?(controller)
    current = Controller.status(controller).current_feedback
    assert current.error == :window_timed_out
    assert current.freshness == :stale
    assert current.last_valid_timing == old_timing
  end

  test "a window exactly at the duration limit is accepted", %{controller: controller} do
    send(controller, {:current_window, self(), {:ok, @codes}, window_timing(0, 100)})
    assert Controller.current_feedback_usable?(controller)
  end

  test "partial windows and mismatched sample counts are rejected", %{controller: controller} do
    valid_timing = window_timing()
    send(controller, {:current_window, self(), {:ok, @codes}, valid_timing})

    for {codes, count} <- [{[2000, 3000, 2000], 3}, {@codes, 3}, {@codes, 4.0}] do
      timing = %{window_timing() | sample_count: count}
      send(controller, {:current_window, self(), {:ok, codes}, timing})

      refute Controller.current_feedback_usable?(controller)
      current = Controller.status(controller).current_feedback
      assert current.error == :incomplete_window
      assert current.last_measurement.raw_codes == @codes
      assert current.last_valid_timing == valid_timing
    end
  end

  test "invalid raw codes do not become current measurements", %{controller: controller} do
    send(
      controller,
      {:current_window, self(), {:ok, [2000, 32_768, 2000, 1000]}, window_timing()}
    )

    refute Controller.current_feedback_usable?(controller)
    current = Controller.status(controller).current_feedback
    assert current.error == :invalid_raw_codes
    assert is_nil(current.last_measurement)
  end

  test "invalid timing metadata is rejected without terminating the controller", %{
    controller: controller
  } do
    for timing <- [nil, %{}, %{window_timing() | duration_ms: -1}] do
      send(controller, {:current_window, self(), {:ok, @codes}, timing})

      refute Controller.current_feedback_usable?(controller)
      assert Controller.status(controller).current_feedback.error == :invalid_window_timing
    end
  end

  test "current feedback remains unavailable when current configuration is omitted" do
    controller = start_controller(current_feedback: nil)
    send(controller, {:current_window, self(), {:ok, @codes}, window_timing()})

    refute Controller.current_feedback_usable?(controller)
    current = Controller.status(controller).current_feedback
    assert current.error == :current_not_configured
    assert is_nil(current.last_measurement)
  end

  test "invalid current configuration prevents startup" do
    for config <- [
          %{},
          :invalid,
          %{@config | calibration: %{zero_offset_code: 0, amps_per_code: 0}},
          %{@config | samples_per_window: 0},
          %{@config | max_window_duration_ms: 0},
          %{@config | max_age_ms: 0},
          %{@config | max_age_ms: 1.5}
        ] do
      assert {:error, {:invalid_current_feedback, _child_spec}} =
               start_supervised(
                 {Controller,
                  name: nil, lower_c: 198.0, upper_c: 202.0, current_feedback: config},
                 id: make_ref()
               )
    end
  end

  test "the usability query refreshes current expiry between timer checks", %{
    controller: controller
  } do
    send(controller, {:current_window, self(), {:ok, @codes}, window_timing()})
    assert Controller.current_feedback_usable?(controller)
    expired_timing = window_timing(3000)

    :sys.replace_state(controller, fn state ->
      %{state | current_feedback: %{state.current_feedback | last_valid_timing: expired_timing}}
    end)

    refute Controller.current_feedback_usable?(controller)
    assert Controller.status(controller).current_feedback.freshness == :stale
  end

  test "the existing feedback timer expires current without further window messages" do
    controller =
      start_controller(
        current_feedback: %{@config | max_age_ms: 100},
        feedback_check_interval_ms: 10
      )

    send(controller, {:current_window, self(), {:ok, @codes}, window_timing()})
    assert Controller.current_feedback_usable?(controller)

    current = await_current(controller, &(&1.freshness == :stale))
    assert current.last_measurement.raw_codes == @codes
    assert is_nil(current.error)
  end

  test "the acquisition process delivers calibrated windows directly to the controller", %{
    controller: controller
  } do
    start_supervised!(
      {Acquisition,
       name: nil,
       adapter: ScriptedAdapter,
       adapter_options: %{readings: @codes},
       consumer: controller,
       samples_per_window: 4,
       max_window_duration_ms: 100}
    )

    # Exhaustion follows the complete window. It must preserve that measurement.
    current = await_current(controller, &(&1.error == :script_exhausted))
    assert current.last_measurement.raw_codes == @codes
    assert_in_delta current.last_measurement.current_rms_a, 10 / :math.sqrt(2), 0.000001
    refute Controller.current_feedback_usable?(controller)
  end

  defp start_controller(opts \\ []) do
    options =
      Keyword.merge(
        [lower_c: 198.0, upper_c: 202.0, current_feedback: @config],
        opts
      )

    start_supervised!({Controller, Keyword.put(options, :name, nil)}, id: make_ref())
  end

  defp window_timing(age_ms \\ 0, duration_ms \\ 4) do
    responded_at_ms = System.monotonic_time(:millisecond) - age_ms

    %{
      window_started_at_ms: responded_at_ms - duration_ms,
      responded_at_ms: responded_at_ms,
      duration_ms: duration_ms,
      sample_count: 4
    }
  end

  defp await_current(controller, predicate) do
    await_current(controller, predicate, System.monotonic_time(:millisecond) + 1000)
  end

  defp await_current(controller, predicate, deadline_ms) do
    current = Controller.status(controller).current_feedback

    cond do
      predicate.(current) ->
        current

      System.monotonic_time(:millisecond) >= deadline_ms ->
        flunk("Current feedback did not reach the expected state: #{inspect(current)}")

      true ->
        Process.sleep(5)
        await_current(controller, predicate, deadline_ms)
    end
  end
end
