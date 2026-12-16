defmodule Skud.ReconnectionTest do
  # These tests exercise the module names used by the device.
  use ExUnit.Case, async: false

  @moduletag capture_log: true

  alias Skud.Controller
  alias Skud.Current.Acquisition, as: CurrentAcquisition
  alias Skud.Output.Runner
  alias Skud.Temperature.Acquisition, as: TemperatureAcquisition
  alias Skud.TestSupport.Current.{ControlledAdapter, ScriptedAdapter}
  alias Skud.TestSupport.Output.RecordingAdapter
  alias Skud.TestSupport.Temperature.FixedAdapter

  setup do
    on_exit(fn ->
      :alarm_handler.clear_alarm({Skud.Alarms.ControlCycleFault, Controller})
      Alarmist.managed_alarm_ids(1000)
    end)

    :ok
  end

  test "each application process registers under its module by default" do
    controller = start_controller()
    temperature = start_temperature()

    current =
      start_supervised!(
        {CurrentAcquisition,
         adapter: ScriptedAdapter,
         adapter_options: %{readings: []},
         samples_per_window: 1,
         max_window_duration_ms: 100,
         retry_interval_ms: 60_000}
      )

    runner = start_runner()

    for {module, pid} <- [
          {Controller, controller},
          {TemperatureAcquisition, temperature},
          {CurrentAcquisition, current},
          {Runner, runner}
        ] do
      assert Process.whereis(module) == pid
    end
  end

  test "temperature sampling survives absence and publishes to the replacement" do
    temperature = start_temperature()
    assert :sys.get_state(temperature).consumer == Controller
    assert :sys.get_state(temperature).last_temperature == 25.0

    first = start_controller()
    send(temperature, :sample)
    await(fn -> Controller.status(first).last_temperature_c == 25.0 end)
    :ok = stop_supervised(Controller)

    send(temperature, :sample)
    assert :sys.get_state(temperature).last_temperature == 25.0
    assert Process.whereis(Controller) == nil

    replacement = start_controller()
    assert replacement != first
    send(temperature, :sample)
    await(fn -> Controller.status(replacement).last_temperature_c == 25.0 end)
    assert Process.whereis(TemperatureAcquisition) == temperature
  end

  test "current acquisition continues conversions and discovers a new consumer" do
    first = start_controller()

    current =
      start_supervised!(
        {CurrentAcquisition,
         adapter: ControlledAdapter,
         adapter_options: %{test_pid: self()},
         samples_per_window: 1,
         max_window_duration_ms: 5000,
         retry_interval_ms: 60_000}
      )

    assert_receive {:current_read_requested, ^current, request}, 1000
    send(current, {:current_read_result, request, {:ok, 2000}})
    assert_receive {:current_read_requested, ^current, during_gap}, 1000
    await(fn -> Controller.current_feedback_usable?(first) end)
    :ok = stop_supervised(Controller)

    send(current, {:current_read_result, during_gap, {:ok, 2001}})
    assert_receive {:current_read_requested, ^current, after_gap}, 1000
    assert Process.whereis(Controller) == nil

    replacement = start_controller()
    send(current, {:current_read_result, after_gap, {:ok, 2002}})
    assert_receive {:current_read_requested, ^current, final_request}, 1000
    await(fn -> Controller.current_feedback_usable?(replacement) end)

    measurement = Controller.status(replacement).current_feedback.last_measurement
    assert measurement.raw_codes == [2002]
    assert Process.whereis(CurrentAcquisition) == current

    send(current, {:current_read_result, final_request, {:error, :test_complete}})
    assert CurrentAcquisition.status(current).last_error == :test_complete
  end

  test "runner remains OFF during absence and reconnects without being restarted" do
    runner = start_runner()
    assert {:error, :controller_unavailable} = Runner.run_cycle(runner)
    assert_receive {:output_operation, ^runner, {:heater, :off}, :ok}
    refute_receive {:output_operation, ^runner, :heartbeat, _}, 20

    first = start_controller()
    make_healthy(first)
    assert {:ok, %{heater_command: :on, heartbeat_emitted: true}} = Runner.run_cycle(runner)
    assert_receive {:output_operation, ^runner, {:heater, :on}, :ok}
    assert_receive {:output_operation, ^runner, :heartbeat, :ok}

    :ok = stop_supervised(Controller)
    assert_receive {:output_operation, ^runner, {:heater, :off}, :ok}
    refute Runner.status(runner).controller_alive

    replacement = start_controller()
    # Reconnection does not restore the old controller's running state or readings.
    assert {:ok, %{heater_command: :off, heartbeat_emitted: false}} = Runner.run_cycle(runner)
    assert Runner.status(runner).controller_pid == replacement

    make_healthy(replacement)
    assert {:ok, %{heater_command: :on, heartbeat_emitted: true}} = Runner.run_cycle(runner)
    assert Process.whereis(Runner) == runner
  end

  test "a replacement during a write abandons the cycle even if both request ON" do
    first = start_controller()
    make_healthy(first)
    test_pid = self()

    hook = fn
      :on ->
        send(test_pid, {:write_waiting, self()})

        receive do
          :finish_write -> :ok
        after
          1000 -> raise "Test did not complete the controller replacement"
        end

      :off ->
        :ok
    end

    runner = start_runner(%{write_hook: hook})
    old_monitor = Runner.status(runner).controller_monitor
    task = Task.async(fn -> Runner.run_cycle(runner) end)
    assert_receive {:write_waiting, ^runner}, 1000

    :ok = stop_supervised(Controller)
    replacement = start_controller()
    make_healthy(replacement)
    assert replacement != first
    send(runner, :finish_write)

    assert {:error, :controller_changed} = Task.await(task)
    assert_receive {:output_operation, ^runner, {:heater, :on}, :ok}
    assert_receive {:output_operation, ^runner, {:heater, :off}, :ok}
    refute_receive {:output_operation, ^runner, :heartbeat, _}, 20
    state = Runner.status(runner)
    assert state.last_cycle.status == :abandoned
    assert state.failed_cycles == 0

    # Subsequent cycles use the replacement PID. Remove the test's write barrier.
    Agent.update(state.handle, &%{&1 | write_hook: nil})
    assert {:ok, %{heater_command: :on, heartbeat_emitted: true}} = Runner.run_cycle(runner)
    assert Runner.status(runner).controller_pid == replacement
    assert_receive {:output_operation, ^runner, {:heater, :on}, :ok}
    assert_receive {:output_operation, ^runner, :heartbeat, :ok}

    # A delayed notification from the old monitor cannot disconnect the new one.
    send(runner, {:DOWN, old_monitor, :process, first, :shutdown})
    assert Runner.status(runner).controller_pid == replacement
    refute_receive {:output_operation, ^runner, _, _}, 20
  end

  test "a controller replacement does not change the fault alarm identity" do
    :alarm_handler.set_alarm({{Skud.Alarms.ControlCycleFault, Controller}, :previous_fault})
    Alarmist.managed_alarm_ids(1000)
    first = start_controller()
    make_healthy(first)
    runner = start_runner()
    assert Runner.status(runner).fault_latched

    :ok = stop_supervised(Controller)
    assert_receive {:output_operation, ^runner, {:heater, :off}, :ok}
    replacement = start_controller()
    make_healthy(replacement)

    assert {:ok, %{heater_command: :off, heartbeat_emitted: true}} = Runner.run_cycle(runner)
    assert Runner.status(runner).controller_pid == replacement
    assert Runner.status(runner).fault_latched
    assert Alarmist.alarm_state({Skud.Alarms.ControlCycleFault, Controller}) == :set
  end

  defp start_controller do
    start_supervised!(
      {Controller,
       lower_c: 198.0,
       upper_c: 202.0,
       feedback_check_interval_ms: 60_000,
       current_feedback: %{
         calibration: %{zero_offset_code: 2000, amps_per_code: 0.01},
         samples_per_window: 1,
         max_window_duration_ms: 100,
         max_age_ms: 2000
       }}
    )
  end

  defp start_temperature do
    pid =
      start_supervised!(
        {TemperatureAcquisition, adapter: FixedAdapter, sample_interval_ms: 60_000}
      )

    await(fn -> :sys.get_state(pid).last_temperature == 25.0 end)
    pid
  end

  defp start_runner(adapter_options \\ %{}) do
    pid =
      start_supervised!(
        {Runner,
         adapter: RecordingAdapter,
         adapter_options: Map.put(adapter_options, :test_pid, self()),
         cycle_interval_ms: 60_000,
         max_cycle_duration_ms: 2000}
      )

    assert_receive {:output_operation, ^pid, {:heater, :off}, :ok}, 1000
    pid
  end

  defp make_healthy(controller) do
    now = System.monotonic_time(:millisecond)

    send(
      controller,
      {:temperature_read, self(), {:ok, 197.0},
       %{read_started_at_ms: now - 2, responded_at_ms: now, duration_ms: 2}}
    )

    send(
      controller,
      {:current_window, self(), {:ok, [2000]},
       %{window_started_at_ms: now - 2, responded_at_ms: now, duration_ms: 2, sample_count: 1}}
    )

    :ok = Controller.update_inhibiting_alarms(controller, [])
    :ok = Controller.start(controller)
  end

  defp await(predicate) do
    deadline = System.monotonic_time(:millisecond) + 1000
    await(predicate, deadline)
  end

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
