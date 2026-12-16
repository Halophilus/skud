defmodule Skud.RuntimeTest do
  use ExUnit.Case, async: false

  @moduletag capture_log: true

  alias Skud.Controller
  alias Skud.Current.Acquisition, as: CurrentAcquisition
  alias Skud.Output.Runner
  alias Skud.Runtime
  alias Skud.Temperature.Acquisition, as: TemperatureAcquisition
  alias Skud.TestSupport.Current.{ControlledAdapter, ScriptedAdapter}
  alias Skud.TestSupport.Output.RecordingAdapter
  alias Skud.TestSupport.Temperature.FixedAdapter

  @inhibit_alarm {:runtime_test_inhibit, Controller}

  setup do
    on_exit(fn ->
      :alarm_handler.clear_alarm(@inhibit_alarm)
      :alarm_handler.clear_alarm({Skud.Alarms.ControlCycleFault, Controller})
      Alarmist.managed_alarm_ids(1000)
    end)

    :ok
  end

  test "temperature-only startup supervises real control logic without current or output" do
    runtime =
      start_supervised!(
        {Runtime,
         controller: [lower_c: 30, upper_c: 32],
         temperature: [adapter: FixedAdapter, sample_interval_ms: 20]}
      )

    assert Map.keys(children(runtime)) |> Enum.sort() ==
             Enum.sort([Controller, TemperatureAcquisition])

    await(fn -> Controller.temperature_feedback_usable?(Controller) end)
    state = Controller.status(Controller)
    assert state.last_temperature_c == 25.0
    assert state.lower_c == 30
    assert state.upper_c == 32
    assert state.demand == :heating
    assert state.operating_state == :idle
    assert state.alarm_bridge != nil
    assert state.inhibiting_alarms == []
    assert Process.whereis(CurrentAcquisition) == nil
    assert Process.whereis(Runner) == nil

    {:ok, decision} = Controller.decision(Controller)
    assert decision.heater_command == :off
    refute decision.heartbeat_eligible
    refute decision.heating_permitted

    assert {:error, {:heating_inhibited, [:current_feedback_unusable]}} =
             Controller.start(Controller)
  end

  test "temperature-only supervision reconnects acquisition to a replacement controller" do
    runtime =
      start_supervised!(
        {Runtime,
         controller: [lower_c: 30, upper_c: 32],
         temperature: [adapter: FixedAdapter, sample_interval_ms: 20]}
      )

    await(fn -> Controller.temperature_feedback_usable?(Controller) end)
    before = children(runtime)
    old_controller = before[Controller]
    :ok = Controller.set_thresholds(Controller, 20, 24)

    Process.exit(old_controller, :kill)

    await(fn ->
      replacement = Process.whereis(Controller)

      is_pid(replacement) and replacement != old_controller and
        Controller.temperature_feedback_usable?(Controller)
    end)

    assert children(runtime)[TemperatureAcquisition] == before[TemperatureAcquisition]
    state = Controller.status(Controller)
    assert state.operating_state == :idle
    assert state.lower_c == 30
    assert state.upper_c == 32
    assert state.last_temperature_c == 25.0
    assert Process.whereis(Runner) == nil
  end

  test "starts all four children idle with shared current-window limits" do
    {runtime, current, request, runner} = start_runtime()
    children = children(runtime)
    assert map_size(children) == 4
    assert children[CurrentAcquisition] == current
    assert children[Runner] == runner
    assert children[Controller] == Process.whereis(Controller)
    assert children[TemperatureAcquisition] == Process.whereis(TemperatureAcquisition)

    controller = Controller.status(Controller)
    assert controller.operating_state == :idle
    assert controller.alarm_bridge != nil
    assert controller.inhibiting_alarms == []

    # The runtime replaces conflicting acquisition settings with the controller's limits.
    send(current, {:current_read_result, request, {:error, :test_complete}})
    acquisition = CurrentAcquisition.status(current)
    assert acquisition.samples_per_window == 4
    assert acquisition.max_window_duration_ms == 2000
    assert acquisition.consumer == Controller
    assert {:ok, %{heater_command: :off, heartbeat_emitted: false}} = Runner.run_cycle(runner)
  end

  test "acquisition, decisions, output, and alarms operate through the supervised runtime" do
    {_runtime, current, request, runner} = start_runtime()
    pending = feed_window(current, request)
    await_feedback()

    assert :ok = Controller.start(Controller)
    assert {:ok, %{heater_command: :on, heartbeat_emitted: true}} = Runner.run_cycle(runner)
    assert_receive {:output_operation, ^runner, first, :ok}
    assert first == {:heater, :on}
    assert_receive {:output_operation, ^runner, :heartbeat, :ok}

    :alarm_handler.set_alarm({@inhibit_alarm, :test_fault})
    Alarmist.managed_alarm_ids(1000)
    assert {:ok, %{heater_command: :off, heartbeat_emitted: true}} = Runner.run_cycle(runner)
    assert_receive {:output_operation, ^runner, {:heater, :off}, :ok}
    assert_receive {:output_operation, ^runner, :heartbeat, :ok}
    release_read(current, pending)
  end

  test "supervision replaces a killed controller while its dependents remain alive" do
    {runtime, current, request, runner} = start_runtime()
    pending = feed_window(current, request)
    await_feedback()
    :ok = Controller.start(Controller)
    assert {:ok, %{heater_command: :on}} = Runner.run_cycle(runner)
    assert_receive {:output_operation, ^runner, {:heater, :on}, :ok}
    assert_receive {:output_operation, ^runner, :heartbeat, :ok}
    before = children(runtime)
    old_controller = before[Controller]

    Process.exit(old_controller, :kill)
    assert_receive {:output_operation, ^runner, {:heater, :off}, :ok}, 1000

    await(fn ->
      replacement = Process.whereis(Controller)
      is_pid(replacement) and replacement != old_controller
    end)

    after_restart = children(runtime)
    assert Map.delete(after_restart, Controller) == Map.delete(before, Controller)
    assert Controller.status(Controller).operating_state == :idle

    pending = feed_window(current, pending)
    await_feedback()
    assert {:ok, %{heater_command: :off, heartbeat_emitted: true}} = Runner.run_cycle(runner)
    assert Runner.status(runner).controller_pid == after_restart[Controller]
    release_read(current, pending)
  end

  test "shutdown commands OFF before closing the current source" do
    {_runtime, current, request, runner} = start_runtime()
    release_read(current, request)
    :ok = stop_supervised(Runtime)

    # Receive the next operation without selectively skipping an early source close.
    assert_receive first
    assert first == {:output_operation, runner, {:heater, :off}, :ok}
    assert_receive {:output_closed, ^runner}
    assert_receive {:current_source_closed, ^current}
    refute Process.alive?(runner)
    refute Process.alive?(current)
  end

  test "an output-open failure rolls back previously started children" do
    config =
      configuration()
      |> Keyword.put(:current,
        adapter: ScriptedAdapter,
        adapter_options: %{readings: []},
        retry_interval_ms: 60_000
      )
      |> Keyword.update!(:output, fn opts ->
        Keyword.put(opts, :adapter_options, %{test_pid: self(), open_error: :output_unavailable})
      end)

    assert {:error, {{:shutdown, {:failed_to_start_child, Runner, :output_unavailable}}, _spec}} =
             start_supervised({Runtime, config})

    for name <- [Runtime, Controller, TemperatureAcquisition, CurrentAcquisition, Runner] do
      assert Process.whereis(name) == nil
    end
  end

  test "application startup uses explicit runtime configuration" do
    previous = Application.fetch_env(:skud, :runtime)
    :ok = Application.stop(:skud)

    try do
      Application.put_env(:skud, :runtime, configuration())
      assert {:ok, _apps} = Application.ensure_all_started(:skud)
      runtime = Process.whereis(Runtime)
      assert is_pid(runtime)

      assert [{Runtime, ^runtime, :supervisor, _modules}] =
               Supervisor.which_children(Skud.Supervisor)

      assert_receive {:current_read_requested, current, request}, 1000
      assert Controller.status(Controller).operating_state == :idle
      release_read(current, request)
    after
      Application.stop(:skud)

      case previous do
        :error -> Application.delete_env(:skud, :runtime)
        {:ok, opts} -> Application.put_env(:skud, :runtime, opts)
      end

      {:ok, _apps} = Application.ensure_all_started(:skud)
    end
  end

  defp configuration do
    [
      controller: [
        lower_c: 198.0,
        upper_c: 202.0,
        temperature_max_age_ms: 10_000,
        current_feedback: %{
          calibration: %{zero_offset_code: 2000, amps_per_code: 0.01},
          samples_per_window: 4,
          max_window_duration_ms: 2000,
          max_age_ms: 10_000
        }
      ],
      temperature: [adapter: FixedAdapter, sample_interval_ms: 20],
      current: [
        adapter: ControlledAdapter,
        adapter_options: %{test_pid: self()},
        # These conflicting values must not override the controller configuration.
        samples_per_window: 99,
        max_window_duration_ms: 1,
        retry_interval_ms: 60_000
      ],
      output: [
        adapter: RecordingAdapter,
        adapter_options: %{test_pid: self()},
        cycle_interval_ms: 60_000,
        max_cycle_duration_ms: 1000
      ]
    ]
  end

  defp start_runtime do
    runtime = start_supervised!({Runtime, configuration()})
    assert_receive {:current_open_attempt, current}, 1000
    assert_receive {:current_read_requested, ^current, request}, 1000
    runner = Process.whereis(Runner)
    assert_receive {:output_operation, ^runner, {:heater, :off}, :ok}, 1000
    {runtime, current, request, runner}
  end

  defp children(runtime) do
    Map.new(Supervisor.which_children(runtime), fn {id, pid, _type, _modules} -> {id, pid} end)
  end

  defp feed_window(current, request, remaining \\ 4)
  defp feed_window(_current, request, 0), do: request

  defp feed_window(current, request, remaining) do
    send(current, {:current_read_result, request, {:ok, 2000}})
    assert_receive {:current_read_requested, ^current, next}, 1000
    feed_window(current, next, remaining - 1)
  end

  defp release_read(current, request) do
    send(current, {:current_read_result, request, {:error, :test_complete}})
    assert CurrentAcquisition.status(current).last_error == :test_complete
  end

  defp await_feedback do
    await(fn ->
      Controller.temperature_feedback_usable?(Controller) and
        Controller.current_feedback_usable?(Controller)
    end)
  end

  defp await(predicate), do: await(predicate, System.monotonic_time(:millisecond) + 1000)

  defp await(predicate, deadline) do
    cond do
      predicate.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("Condition did not become true")

      true ->
        Process.sleep(5)
        await(predicate, deadline)
    end
  end
end
