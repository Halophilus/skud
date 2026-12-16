defmodule Skud.Output.RunnerTest do
  use ExUnit.Case, async: true

  @moduletag capture_log: true

  alias Skud.Alarms.ControlCycleFault
  alias Skud.Controller
  alias Skud.Output.Runner
  alias Skud.TestSupport.Output.RecordingAdapter

  setup do
    controller =
      start_supervised!(
        {Controller,
         name: nil,
         lower_c: 198.0,
         upper_c: 202.0,
         temperature_max_age_ms: 10_000,
         feedback_check_interval_ms: 60_000,
         current_feedback: %{
           calibration: %{zero_offset_code: 2000, amps_per_code: 0.01},
           samples_per_window: 4,
           max_window_duration_ms: 100,
           max_age_ms: 10_000
         }}
      )

    now = System.monotonic_time(:millisecond)

    send(controller, {:temperature_read, self(), {:ok, 197.0}, temperature_timing(now)})

    send(
      controller,
      {:current_window, self(), {:ok, [2000, 2000, 2000, 2000]},
       %{window_started_at_ms: now - 4, responded_at_ms: now, duration_ms: 4, sample_count: 4}}
    )

    :ok = Controller.update_inhibiting_alarms(controller, [])
    :ok = Controller.start(controller)

    on_exit(fn ->
      :alarm_handler.clear_alarm({ControlCycleFault, controller})
      Alarmist.managed_alarm_ids(1000)
    end)

    %{controller: controller}
  end

  test "startup commands OFF without a heartbeat", context do
    runner = start_runner(context)
    assert Runner.status(runner).last_command == :off
    refute_receive {:output_operation, ^runner, :heartbeat, _}, 20
  end

  test "a healthy heating cycle writes ON before its heartbeat", context do
    runner = start_runner(context)

    assert {:ok, report} = Runner.run_cycle(runner)
    assert report.status == :completed
    assert report.heater_command == :on
    assert report.heartbeat_emitted
    assert_receive {:output_operation, ^runner, first_operation, :ok}
    assert first_operation == {:heater, :on}
    assert_receive {:output_operation, ^runner, second_operation, :ok}
    assert second_operation == :heartbeat
  end

  test "healthy idle and inhibited cycles command OFF and pulse", context do
    runner = start_runner(context)
    :ok = Controller.stop(context.controller)

    assert {:ok, %{heater_command: :off, heartbeat_emitted: true}} = Runner.run_cycle(runner)
    assert_receive {:output_operation, ^runner, {:heater, :off}, :ok}
    assert_receive {:output_operation, ^runner, :heartbeat, :ok}

    :ok = Controller.start(context.controller)
    :ok = Controller.update_inhibiting_alarms(context.controller, [:test_inhibit])

    assert {:ok, %{heater_command: :off, heartbeat_emitted: true}} = Runner.run_cycle(runner)
    assert_receive {:output_operation, ^runner, {:heater, :off}, :ok}
    assert_receive {:output_operation, ^runner, :heartbeat, :ok}
  end

  test "unhealthy feedback commands OFF and suppresses heartbeat", context do
    runner = start_runner(context)
    fail_temperature(context.controller)
    Controller.status(context.controller)

    assert {:ok, %{heater_command: :off, heartbeat_emitted: false}} = Runner.run_cycle(runner)
    assert_receive {:output_operation, ^runner, {:heater, :off}, :ok}
    refute_receive {:output_operation, ^runner, :heartbeat, _}, 20
  end

  test "a failed ON write attempts OFF; the next cycle uses the current decision", context do
    runner =
      start_runner(context, %{write_results: [:ok, {:error, :driver_fault}, :ok]})

    assert {:error, {:heater_write_failed, :on, :driver_fault}} = Runner.run_cycle(runner)
    assert_receive {:output_operation, ^runner, {:heater, :on}, {:error, :driver_fault}}
    assert_receive {:output_operation, ^runner, {:heater, :off}, :ok}
    assert Runner.status(runner).failed_cycles == 1
    refute_receive {:output_operation, ^runner, :heartbeat, _}, 20

    :ok = Controller.stop(context.controller)
    assert {:ok, %{heater_command: :off, heartbeat_emitted: true}} = Runner.run_cycle(runner)
    assert Runner.status(runner).failed_cycles == 0
    refute_receive {:output_operation, ^runner, {:heater, :on}, _}, 20
  end

  test "failed OFF attempts retain the requirement to command OFF", context do
    runner =
      start_runner(context, %{
        write_results: [:ok, {:error, :on_failed}, {:error, :off_failed}]
      })

    assert {:error, {:heater_write_failed, :on, :on_failed}} = Runner.run_cycle(runner)
    assert Runner.status(runner).off_required

    assert {:ok, %{heater_command: :off}} = Runner.run_cycle(runner)
    refute Runner.status(runner).off_required
    assert {:ok, %{heater_command: :on}} = Runner.run_cycle(runner)
  end

  test "heartbeat failure attempts OFF and records a failed cycle", context do
    runner = start_runner(context, %{heartbeat_results: [{:error, :pulse_failed}]})

    assert {:error, {:heartbeat_failed, :pulse_failed}} = Runner.run_cycle(runner)
    assert_receive {:output_operation, ^runner, {:heater, :on}, :ok}
    assert_receive {:output_operation, ^runner, :heartbeat, {:error, :pulse_failed}}
    assert_receive {:output_operation, ^runner, {:heater, :off}, :ok}
    assert Runner.status(runner).last_cycle.status == :failed
  end

  test "STOP received during a write prevents the heartbeat and applies OFF", context do
    hook = fn
      :on -> Controller.stop(context.controller)
      :off -> :ok
    end

    runner = start_runner(context, %{write_hook: hook})

    assert {:error, :decision_changed} = Runner.run_cycle(runner)
    assert_receive {:output_operation, ^runner, {:heater, :on}, :ok}
    assert_receive {:output_operation, ^runner, {:heater, :off}, :ok}
    assert Runner.status(runner).last_cycle.status == :superseded
    refute_receive {:output_operation, ^runner, :heartbeat, _}, 20
  end

  test "a sensor error during a write also suppresses the heartbeat", context do
    hook = fn
      :on -> fail_temperature(context.controller)
      :off -> :ok
    end

    runner = start_runner(context, %{write_hook: hook})

    assert {:error, :decision_changed} = Runner.run_cycle(runner)
    assert Runner.status(runner).last_command == :off
    refute_receive {:output_operation, ^runner, :heartbeat, _}, 20
  end

  test "a write that exceeds the cycle deadline cannot earn a heartbeat", context do
    hook = fn
      :on -> Process.sleep(30)
      :off -> :ok
    end

    runner = start_runner(context, %{write_hook: hook}, max_cycle_duration_ms: 20)

    assert {:error, :cycle_timeout} = Runner.run_cycle(runner)
    assert Runner.status(runner).last_command == :off
    refute_receive {:output_operation, ^runner, :heartbeat, _}, 20
  end

  test "an unresponsive controller causes OFF without crashing the runner", context do
    runner = start_runner(context, %{}, controller_timeout_ms: 20)
    :ok = :sys.suspend(context.controller)

    try do
      assert {:error, {:controller_unavailable, _}} = Runner.run_cycle(runner)
      assert_receive {:output_operation, ^runner, {:heater, :off}, :ok}
      assert Process.alive?(runner)
      refute_receive {:output_operation, ^runner, :heartbeat, _}, 20
    after
      :ok = :sys.resume(context.controller)
    end
  end

  test "controller termination commands OFF before the next scheduled cycle", context do
    runner = start_runner(context)
    :ok = stop_supervised(Controller)

    assert_receive {:output_operation, ^runner, {:heater, :off}, :ok}
    refute Runner.status(runner).controller_alive
    assert {:error, :controller_unavailable} = Runner.run_cycle(runner)
    refute_receive {:output_operation, ^runner, :heartbeat, _}, 20
  end

  test "exhaustion latches an alarm; successful OFF cycles do not restore ON", context do
    failures = List.duplicate([{:error, :driver_fault}, :ok], 3) |> List.flatten()
    runner = start_runner(context, %{write_results: [:ok | failures]})

    for _ <- 1..3 do
      assert {:error, {:heater_write_failed, :on, :driver_fault}} = Runner.run_cycle(runner)
    end

    Alarmist.managed_alarm_ids(1000)
    assert Alarmist.alarm_state({ControlCycleFault, context.controller}) == :set
    assert Runner.status(runner).fault_latched

    assert {:ok, %{heater_command: :off, heartbeat_emitted: true}} = Runner.run_cycle(runner)
    assert Runner.status(runner).fault_latched

    :ok = Runner.reset_fault(runner)
    Alarmist.managed_alarm_ids(1000)
    assert Alarmist.alarm_state({ControlCycleFault, context.controller}) == :clear
    refute Runner.status(runner).fault_latched
    assert {:ok, %{heater_command: :on}} = Runner.run_cycle(runner)
  end

  test "restart retains the existing alarm and failed reset retains the latch", context do
    :alarm_handler.set_alarm({{ControlCycleFault, context.controller}, :previous_failure})
    Alarmist.managed_alarm_ids(1000)
    runner = start_runner(context, %{write_results: [:ok, {:error, :off_failed}]})

    assert Runner.status(runner).fault_latched
    assert {:error, {:heater_write_failed, :off, :off_failed}} = Runner.reset_fault(runner)
    assert Runner.status(runner).fault_latched
    assert {:ok, %{heater_command: :off}} = Runner.run_cycle(runner)
  end

  test "the periodic timer runs cycles without an explicit call", context do
    runner = start_runner(context, %{}, cycle_interval_ms: 10)
    assert_receive {:output_operation, ^runner, {:heater, :on}, :ok}, 1000
    assert_receive {:output_operation, ^runner, :heartbeat, :ok}, 1000
  end

  test "an obsolete timer token cannot execute a cycle", context do
    runner = start_runner(context)
    token = Runner.status(runner).cycle_token
    send(runner, {:cycle, make_ref()})

    assert Runner.status(runner).cycle_token == token
    refute_receive {:output_operation, ^runner, _, _}, 20
  end

  test "shutdown attempts OFF and closes the adapter", context do
    runner = start_runner(context)
    handle = Runner.status(runner).handle
    :ok = stop_supervised(Runner)

    assert_receive {:output_operation, ^runner, {:heater, :off}, :ok}
    assert_receive {:output_closed, ^runner}
    refute Process.alive?(handle)
  end

  test "invalid cycle settings prevent startup", context do
    for overrides <- [
          [cycle_interval_ms: 0],
          [max_cycle_duration_ms: -1],
          [controller_timeout_ms: nil],
          [max_failed_cycles: 0]
        ] do
      opts = Keyword.merge(runner_options(context, %{}), overrides)

      assert {:error, {:invalid_options, _spec}} =
               start_supervised({Runner, Keyword.put(opts, :name, nil)}, id: make_ref())
    end
  end

  defp start_runner(context, adapter_options \\ %{}, overrides \\ []) do
    opts = Keyword.merge(runner_options(context, adapter_options), overrides)
    runner = start_supervised!({Runner, Keyword.put(opts, :name, nil)})
    assert_receive {:output_operation, ^runner, {:heater, :off}, :ok}
    runner
  end

  defp runner_options(context, adapter_options) do
    [
      controller: context.controller,
      adapter: RecordingAdapter,
      adapter_options: Map.put(adapter_options, :test_pid, self()),
      cycle_interval_ms: 60_000,
      max_cycle_duration_ms: 1000
    ]
  end

  defp fail_temperature(controller) do
    now = System.monotonic_time(:millisecond)

    send(
      controller,
      {:temperature_read, self(), {:error, :disconnected}, temperature_timing(now)}
    )
  end

  defp temperature_timing(now) do
    %{read_started_at_ms: now - 2, responded_at_ms: now, duration_ms: 2}
  end
end
