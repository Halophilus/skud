defmodule Skud.ControllerTest do
  use ExUnit.Case, async: true

  alias Skud.Controller

  setup do
    controller = start_supervised!({Controller, name: nil, lower_c: 198.0, upper_c: 202.0})
    %{controller: controller}
  end

  test "starts without demand or temperature observations", %{controller: controller} do
    state = Controller.status(controller)

    assert state.demand == :not_heating
    assert is_nil(state.temperature_condition)
    assert is_nil(state.last_temperature_c)
    assert is_nil(state.last_valid_timing)
    assert is_nil(state.last_response_at_ms)
    assert is_nil(state.temperature_error)
    assert state.temperature_freshness == :unknown
  end

  test "rejects unordered or nonnumeric thresholds" do
    for {lower_c, upper_c} <- [{202.0, 198.0}, {200.0, 200.0}, {nil, 202.0}, {198.0, :hot}] do
      assert {:error, {:invalid_thresholds, _child_spec}} =
               start_supervised(
                 {Controller, name: nil, lower_c: lower_c, upper_c: upper_c},
                 id: {:invalid_thresholds, lower_c, upper_c}
               )
    end
  end

  test "a first reading inside the deadband retains the initial demand", %{
    controller: controller
  } do
    send(controller, {:temperature_read, self(), {:ok, 200.0}, timing(10)})

    state = Controller.status(controller)

    assert state.temperature_condition == :within_deadband
    assert state.demand == :not_heating
    assert state.last_temperature_c == 200.0
  end

  test "rejects timing limits that are not positive integers" do
    for option <- [
          :temperature_max_read_duration_ms,
          :temperature_max_age_ms,
          :feedback_check_interval_ms
        ],
        value <- [0, -1, 1.5, nil, :invalid] do
      opts = [{option, value}, lower_c: 198.0, upper_c: 202.0]

      assert {:error, {:invalid_thresholds, _child_spec}} =
               start_supervised({Controller, Keyword.put(opts, :name, nil)}, id: {option, value})
    end
  end

  test "accepts positive integer timing limits" do
    controller =
      start_supervised!(
        {Controller,
         name: nil,
         lower_c: 198.0,
         upper_c: 202.0,
         temperature_max_read_duration_ms: 1,
         temperature_max_age_ms: 1,
         feedback_check_interval_ms: 1},
        id: :positive_timing_limits
      )

    assert Process.alive?(controller)
  end

  test "condition changes drive hysteresis across a sequence of readings", %{
    controller: controller
  } do
    temperatures = [197.0, 197.0, 199.0, 201.0, 202.0, 203.0, 200.0, 198.0]

    demands =
      temperatures
      |> Enum.with_index()
      |> Enum.map(fn {temperature_c, index} ->
        send(controller, {:temperature_read, self(), {:ok, temperature_c}, timing(index * 10)})
        Controller.status(controller).demand
      end)

    assert demands == [
             :heating,
             :heating,
             :heating,
             :heating,
             :not_heating,
             :not_heating,
             :not_heating,
             :heating
           ]
  end

  test "readings in the same condition still refresh observations", %{controller: controller} do
    send(controller, {:temperature_read, self(), {:ok, 197.0}, timing(10)})
    send(controller, {:temperature_read, self(), {:ok, 196.0}, timing(20)})

    state = Controller.status(controller)

    assert state.temperature_condition == :at_or_below_lower
    assert state.demand == :heating
    assert state.last_temperature_c == 196.0
    assert state.last_valid_timing == timing(20)
    assert state.last_response_at_ms == timing(20).responded_at_ms
  end

  test "a read error preserves valid data and demand; recovery clears the error", %{
    controller: controller
  } do
    send(controller, {:temperature_read, self(), {:ok, 197.0}, timing(10)})
    send(controller, {:temperature_read, self(), {:error, :disconnected}, timing(20)})

    failed = Controller.status(controller)

    assert failed.temperature_error == :disconnected
    assert failed.last_response_at_ms == timing(20).responded_at_ms
    assert failed.last_temperature_c == 197.0
    assert failed.last_valid_timing == timing(10)
    assert failed.temperature_condition == :at_or_below_lower
    assert failed.demand == :heating

    send(controller, {:temperature_read, self(), {:ok, 199.0}, timing(30)})

    recovered = Controller.status(controller)

    assert is_nil(recovered.temperature_error)
    assert recovered.last_temperature_c == 199.0
    assert recovered.last_valid_timing == timing(30)
    assert recovered.temperature_condition == :within_deadband
    assert recovered.demand == :heating
  end

  test "an error before the first valid reading does not create a measurement", %{
    controller: controller
  } do
    send(controller, {:temperature_read, self(), {:error, :disconnected}, timing(10)})

    state = Controller.status(controller)

    assert state.temperature_error == :disconnected
    assert state.last_response_at_ms == timing(10).responded_at_ms
    assert is_nil(state.last_temperature_c)
    assert is_nil(state.last_valid_timing)
    assert is_nil(state.temperature_condition)
    assert state.demand == :not_heating
  end

  test "rejects a slow reading without replacing valid data or changing demand", %{
    controller: controller
  } do
    send(controller, {:temperature_read, self(), {:ok, 197.0}, timing(10)})
    slow_timing = %{read_started_at_ms: 20, responded_at_ms: 1021, duration_ms: 1001}
    send(controller, {:temperature_read, self(), {:ok, 203.0}, slow_timing})

    state = Controller.status(controller)

    assert state.temperature_error == :read_timed_out
    refute Controller.temperature_feedback_usable?(controller)
    assert state.last_response_at_ms == 1021
    assert state.last_temperature_c == 197.0
    assert state.last_valid_timing == timing(10)
    assert state.temperature_condition == :at_or_below_lower
    assert state.demand == :heating
  end

  test "accepts a reading exactly at the configured duration limit" do
    controller =
      start_supervised!(
        {Controller,
         name: nil, lower_c: 198.0, upper_c: 202.0, temperature_max_read_duration_ms: 10},
        id: :duration_boundary
      )

    boundary_timing = %{read_started_at_ms: 20, responded_at_ms: 30, duration_ms: 10}
    send(controller, {:temperature_read, self(), {:ok, 197.0}, boundary_timing})

    state = Controller.status(controller)

    assert is_nil(state.temperature_error)
    assert state.last_temperature_c == 197.0
    assert state.last_valid_timing == boundary_timing
    assert state.demand == :heating
  end

  test "feedback stays unknown until an accepted reading exists", %{controller: controller} do
    send(controller, :check_feedback)
    assert Controller.status(controller).temperature_freshness == :unknown

    send(controller, {:temperature_read, self(), {:error, :disconnected}, recent_timing()})
    state = Controller.status(controller)

    assert state.temperature_freshness == :unknown
    assert state.temperature_error == :disconnected
  end

  test "a recent accepted reading immediately establishes freshness", %{controller: controller} do
    reading_timing = recent_timing()
    send(controller, {:temperature_read, self(), {:ok, 197.0}, reading_timing})

    state = Controller.status(controller)

    assert state.temperature_freshness == :fresh
    assert state.last_valid_timing == reading_timing
  end

  test "a new error response cannot renew expired measurement freshness", %{
    controller: controller
  } do
    old_timing = recent_timing(3000)
    send(controller, {:temperature_read, self(), {:ok, 197.0}, old_timing})
    assert Controller.status(controller).temperature_freshness == :stale

    error_timing = recent_timing()
    send(controller, {:temperature_read, self(), {:error, :disconnected}, error_timing})
    send(controller, :check_feedback)

    state = Controller.status(controller)

    assert state.temperature_freshness == :stale
    assert state.temperature_error == :disconnected
    assert state.last_response_at_ms == error_timing.responded_at_ms
    assert state.last_valid_timing == old_timing
    assert state.last_temperature_c == 197.0
    assert state.demand == :heating
  end

  test "a rejected slow response cannot renew expired measurement freshness", %{
    controller: controller
  } do
    old_timing = recent_timing(3000)
    send(controller, {:temperature_read, self(), {:ok, 197.0}, old_timing})
    send(controller, {:temperature_read, self(), {:ok, 203.0}, recent_timing(0, 1001)})

    state = Controller.status(controller)

    assert state.temperature_freshness == :stale
    assert state.temperature_error == :read_timed_out
    assert state.last_valid_timing == old_timing
    assert state.last_temperature_c == 197.0
    assert state.demand == :heating
  end

  test "fresh cached data and a current acquisition error are separate conditions", %{
    controller: controller
  } do
    send(controller, {:temperature_read, self(), {:ok, 197.0}, recent_timing()})
    send(controller, {:temperature_read, self(), {:error, :disconnected}, recent_timing()})

    state = Controller.status(controller)

    assert state.temperature_freshness == :fresh
    assert state.temperature_error == :disconnected
    assert state.demand == :heating
  end

  test "a recent accepted reading restores freshness and clears the acquisition error", %{
    controller: controller
  } do
    send(controller, {:temperature_read, self(), {:ok, 197.0}, recent_timing(3000)})
    send(controller, {:temperature_read, self(), {:error, :disconnected}, recent_timing()})
    assert Controller.status(controller).temperature_freshness == :stale

    send(controller, {:temperature_read, self(), {:ok, 199.0}, recent_timing()})
    state = Controller.status(controller)

    assert state.temperature_freshness == :fresh
    assert is_nil(state.temperature_error)
    assert state.last_temperature_c == 199.0
    assert state.demand == :heating
  end

  test "scheduled checks expire feedback without further sensor messages" do
    controller =
      start_supervised!(
        {Controller,
         name: nil,
         lower_c: 198.0,
         upper_c: 202.0,
         temperature_max_age_ms: 100,
         feedback_check_interval_ms: 10},
        id: :automatic_expiry
      )

    reading_timing = recent_timing()
    send(controller, {:temperature_read, self(), {:ok, 197.0}, reading_timing})
    assert Controller.status(controller).temperature_freshness == :fresh

    deadline_ms = System.monotonic_time(:millisecond) + 1000
    state = await_temperature_freshness(controller, :stale, deadline_ms)

    assert state.last_valid_timing == reading_timing
    assert state.demand == :heating
    assert is_nil(state.temperature_error)
  end

  test "temperature feedback is unusable before an accepted reading", %{controller: controller} do
    refute Controller.temperature_feedback_usable?(controller)
    assert Controller.status(controller).temperature_freshness == :unknown
  end

  test "the usability query accounts for read errors and recovery", %{controller: controller} do
    send(controller, {:temperature_read, self(), {:ok, 197.0}, recent_timing()})
    assert Controller.temperature_feedback_usable?(controller)

    send(controller, {:temperature_read, self(), {:error, :disconnected}, recent_timing()})
    refute Controller.temperature_feedback_usable?(controller)
    assert Controller.status(controller).temperature_freshness == :fresh

    send(controller, {:temperature_read, self(), {:ok, 199.0}, recent_timing()})
    assert Controller.temperature_feedback_usable?(controller)
    assert is_nil(Controller.status(controller).temperature_error)
  end

  test "the usability query refreshes and retains expiry before the next timer check" do
    controller =
      start_supervised!(
        {Controller,
         name: nil, lower_c: 198.0, upper_c: 202.0, feedback_check_interval_ms: 60_000},
        id: :query_expiry
      )

    send(controller, {:temperature_read, self(), {:ok, 197.0}, recent_timing()})
    assert Controller.temperature_feedback_usable?(controller)

    # Model elapsed time between checks without sleeping or sending a check message.
    expired_timing = recent_timing(3000)

    :sys.replace_state(controller, fn state ->
      %{state | last_valid_timing: expired_timing}
    end)

    assert Controller.status(controller).temperature_freshness == :fresh
    refute Controller.temperature_feedback_usable?(controller)

    state = Controller.status(controller)
    assert state.temperature_freshness == :stale
    assert state.last_valid_timing == expired_timing
    assert state.demand == :heating
  end

  defp recent_timing(age_ms \\ 0, duration_ms \\ 2) do
    responded_at_ms = System.monotonic_time(:millisecond) - age_ms

    %{
      read_started_at_ms: responded_at_ms - duration_ms,
      responded_at_ms: responded_at_ms,
      duration_ms: duration_ms
    }
  end

  defp await_temperature_freshness(controller, expected, deadline_ms) do
    state = Controller.status(controller)

    cond do
      state.temperature_freshness == expected ->
        state

      System.monotonic_time(:millisecond) >= deadline_ms ->
        flunk(
          "Expected freshness #{inspect(expected)}, got #{inspect(state.temperature_freshness)}"
        )

      true ->
        Process.sleep(5)
        await_temperature_freshness(controller, expected, deadline_ms)
    end
  end

  defp timing(started_at_ms) do
    %{
      read_started_at_ms: started_at_ms,
      responded_at_ms: started_at_ms + 2,
      duration_ms: 2
    }
  end
end
