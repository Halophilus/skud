defmodule Skud.IndicatorsTest do
  use ExUnit.Case, async: false

  @moduletag capture_log: true

  alias Skud.{Controller, Indicators}
  alias Skud.Output.Runner
  alias Skud.TestSupport.Hardware.GPIOBank
  alias Skud.TestSupport.Output.RecordingAdapter

  setup do
    start_supervised!({GPIOBank, self()})

    controller =
      start_supervised!(
        {Controller,
         name: nil,
         lower_c: 30,
         upper_c: 32,
         temperature_max_age_ms: 10_000,
         current_feedback: %{
           calibration: %{zero_offset_code: 0, amps_per_code: 1},
           samples_per_window: 2,
           max_window_duration_ms: 100,
           max_age_ms: 10_000
         }}
      )

    publish(controller, 25.0)
    now = System.monotonic_time(:millisecond)

    send(
      controller,
      {:current_window, self(), {:ok, [0, 0]},
       %{
         window_started_at_ms: now - 2,
         responded_at_ms: now,
         duration_ms: 2,
         sample_count: 2
       }}
    )

    :ok = Controller.update_inhibiting_alarms(controller, [])

    runner =
      start_supervised!(
        {Runner,
         name: nil,
         controller: controller,
         adapter: RecordingAdapter,
         adapter_options: %{test_pid: self()},
         cycle_interval_ms: 60_000,
         max_cycle_duration_ms: 500}
      )

    on_exit(fn ->
      :alarm_handler.clear_alarm({Skud.Alarms.ControlCycleFault, controller})
      Alarmist.managed_alarm_ids(1000)
    end)

    %{controller: controller, runner: runner}
  end

  test "healthy idle opens both LEDs LOW; running remains HIGH during demand pauses", context do
    leds = start_leds(context)
    assert_receive {:gpio_event, {:open, "GPIO6", :output, opts}, :ok, _}
    assert opts[:initial_value] == 0
    assert_receive {:gpio_event, {:open, "GPIO16", :output, opts}, :ok, _}
    assert opts[:initial_value] == 0
    refute Indicators.status(leds).fault

    assert :ok = Controller.start(context.controller)
    assert_receive {:gpio_event, {:write, "GPIO6", 1}, :ok, _}, 1000
    publish(context.controller, 33.0)
    assert {:ok, %{heater_command: :off}} = Runner.run_cycle(context.runner)
    refute_receive {:gpio_event, {:write, "GPIO6", 0}, _, _}, 40
    assert Indicators.status(leds).running

    :ok = Controller.stop(context.controller)
    assert_receive {:gpio_event, {:write, "GPIO6", 0}, :ok, _}, 1000
    refute Indicators.status(leds).fault
  end

  test "sensor error flashes the fault LED without clearing the running LED", context do
    :ok = Controller.start(context.controller)
    leds = start_leds(context, flash_interval_ms: 25)
    assert_receive {:gpio_event, {:write, "GPIO6", 1}, :ok, _}, 1000
    send(context.controller, {:temperature_read, self(), {:error, :open_circuit}, timing()})

    assert_receive {:gpio_event, {:write, "GPIO16", 1}, :ok, on_at}, 1000
    assert_receive {:gpio_event, {:write, "GPIO16", 0}, :ok, off_at}, 1000
    assert_receive {:gpio_event, {:write, "GPIO16", 1}, :ok, next_on_at}, 1000
    assert off_at - on_at >= 25
    assert next_on_at - off_at >= 25
    assert :temperature_feedback_unusable in Indicators.status(leds).fault_reasons
    refute_receive {:gpio_event, {:write, "GPIO6", 0}, _, _}, 40
  end

  test "recovery clears the fault LED and ignores an already queued old flash", context do
    leds = start_leds(context, flash_interval_ms: 60_000)
    send(context.controller, {:temperature_read, self(), {:error, :open_circuit}, timing()})
    assert_receive {:gpio_event, {:write, "GPIO16", 1}, :ok, _}, 1000
    old_token = Indicators.status(leds).flash_token

    publish(context.controller, 25.0)
    assert_receive {:gpio_event, {:write, "GPIO16", 0}, :ok, _}, 1000
    refute Indicators.status(leds).fault
    assert Indicators.status(leds).flash_token == nil
    send(leds, {:flash, old_token})
    refute Indicators.status(leds).phase
    refute_receive {:gpio_event, {:write, "GPIO16", 1}, _, _}, 40
  end

  test "stale feedback and unknown or inhibiting alarms are faults, while idle alone is not",
       context do
    leds = start_leds(context, flash_interval_ms: 60_000)
    refute Indicators.status(leds).fault

    :sys.replace_state(context.controller, fn state ->
      %{state | last_valid_timing: timing(20_000)}
    end)

    assert_receive {:gpio_event, {:write, "GPIO16", 1}, :ok, _}, 1000
    assert :temperature_feedback_unusable in Indicators.status(leds).fault_reasons
    publish(context.controller, 25.0)
    assert_receive {:gpio_event, {:write, "GPIO16", 0}, :ok, _}, 1000

    :ok = Controller.update_inhibiting_alarms(context.controller, :unknown)
    assert_receive {:gpio_event, {:write, "GPIO16", 1}, :ok, _}, 1000
    assert :alarm_state_unknown in Indicators.status(leds).fault_reasons
    :ok = Controller.update_inhibiting_alarms(context.controller, [])
    assert_receive {:gpio_event, {:write, "GPIO16", 0}, :ok, _}, 1000

    :ok = Controller.update_inhibiting_alarms(context.controller, [:test_inhibit])
    assert_receive {:gpio_event, {:write, "GPIO16", 1}, :ok, _}, 1000
    assert {:alarm, :test_inhibit} in Indicators.status(leds).fault_reasons
  end

  test "an output fault keeps flashing after a successful cycle until manual reset", context do
    leds = start_leds(context, flash_interval_ms: 60_000)
    source = Runner.status(context.runner).handle

    Agent.update(source, fn state ->
      %{
        state
        | write_results: [
            {:error, :eio},
            :ok,
            {:error, :eio},
            :ok,
            {:error, :eio},
            :ok
          ]
      }
    end)

    for _ <- 1..3, do: assert({:error, _} = Runner.run_cycle(context.runner))
    assert_receive {:gpio_event, {:write, "GPIO16", 1}, :ok, _}, 1000
    assert {:ok, _} = Runner.run_cycle(context.runner)
    await(fn -> :output_fault_latched in Indicators.status(leds).fault_reasons end)
    assert Indicators.status(leds).fault

    :ok = Runner.reset_fault(context.runner)
    assert_receive {:gpio_event, {:write, "GPIO16", 0}, :ok, _}, 1000
    refute Indicators.status(leds).fault
  end

  test "a stalled controller is a fault and the indicator loop recovers", context do
    leds = start_leds(context, timeout_ms: 10, flash_interval_ms: 60_000)
    :ok = :sys.suspend(context.controller)
    assert_receive {:gpio_event, {:write, "GPIO16", 1}, :ok, _}, 1000
    assert :controller_unavailable in Indicators.status(leds).fault_reasons
    :ok = :sys.resume(context.controller)
    assert_receive {:gpio_event, {:write, "GPIO16", 0}, :ok, _}, 1000
    assert Process.alive?(leds)
  end

  test "LED write errors are retained and retried without killing control", context do
    leds = start_leds(context)
    GPIOBank.fail_next("GPIO6", :write, {:error, :eio})
    :ok = Controller.start(context.controller)

    assert_receive {:gpio_event, {:write, "GPIO6", 1}, {:error, :eio}, _}, 1000
    assert_receive {:gpio_event, {:write, "GPIO6", 1}, :ok, _}, 1000
    assert Indicators.status(leds).errors == %{}
    assert Process.alive?(context.controller)
    assert Process.alive?(context.runner)
  end

  test "shutdown commands both LEDs OFF and releases their resources", context do
    :ok = Controller.start(context.controller)
    start_leds(context)
    assert_receive {:gpio_event, {:write, "GPIO6", 1}, :ok, _}, 1000
    :ok = stop_supervised(Indicators)
    assert_receive {:gpio_event, {:write, "GPIO6", 0}, :ok, _}, 1000
    assert_receive {:gpio_event, {:close, "GPIO6"}, :ok, _}, 1000
    assert_receive {:gpio_event, {:write, "GPIO16", 0}, :ok, _}, 1000
    assert_receive {:gpio_event, {:close, "GPIO16"}, :ok, _}, 1000
  end

  test "partial LED opening is cleaned up", context do
    GPIOBank.fail_next("GPIO16", :open, {:error, :already_open})
    assert {:error, _} = start_supervised({Indicators, options(context, [])})
    assert_receive {:gpio_event, {:write, "GPIO6", 0}, :ok, _}, 1000
    assert_receive {:gpio_event, {:close, "GPIO6"}, :ok, _}, 1000
  end

  test "runtime starts relay OFF and shows missing current and heartbeat as faults" do
    runtime =
      start_supervised!(
        {Skud.Runtime,
         controller: [lower_c: 30, upper_c: 32],
         temperature: [adapter: Skud.TestSupport.Temperature.FixedAdapter, sample_interval_ms: 20],
         output: [
           adapter: Skud.Hardware.GPIOOutput,
           adapter_options: %{heater: %{pin: "GPIO5", active_value: 1, gpio_module: GPIOBank}},
           cycle_interval_ms: 20,
           max_cycle_duration_ms: 500
         ],
         indicators: [
           running: %{pin: "GPIO6", active_value: 1, gpio_module: GPIOBank},
           fault: %{pin: "GPIO16", active_value: 1, gpio_module: GPIOBank},
           poll_interval_ms: 10,
           flash_interval_ms: 1000
         ]}
      )

    assert length(Supervisor.which_children(runtime)) == 4
    assert_receive {:gpio_event, {:open, "GPIO5", :output, opts}, :ok, _}, 1000
    assert opts[:initial_value] == 0
    assert_receive {:gpio_event, {:write, "GPIO16", 1}, :ok, _}, 1000
    state = Indicators.status(Indicators)
    assert :current_feedback_unusable in state.fault_reasons
    assert :heartbeat_not_configured in state.fault_reasons
    assert state.flash_interval_ms == 1000
    refute state.running
    refute_receive {:gpio_event, {:write, "GPIO5", 1}, _, _}, 60
  end

  test "even healthy running control cannot energize GPIO5 without heartbeat configuration",
       context do
    :ok = Controller.start(context.controller)

    runner =
      start_supervised!(
        {Runner,
         name: nil,
         controller: context.controller,
         adapter: Skud.Hardware.GPIOOutput,
         adapter_options: %{heater: %{pin: "GPIO5", active_value: 1, gpio_module: GPIOBank}},
         cycle_interval_ms: 60_000,
         max_cycle_duration_ms: 500},
        id: :gpio_runner
      )

    leds = start_leds(context, output: runner, flash_interval_ms: 60_000)
    assert_receive {:gpio_event, {:write, "GPIO16", 1}, :ok, _}, 1000
    assert :heartbeat_not_configured in Indicators.status(leds).fault_reasons
    assert {:error, {:heartbeat_failed, :heartbeat_not_configured}} = Runner.run_cycle(runner)
    assert Runner.status(runner).last_command == :off
    refute_receive {:gpio_event, {:write, "GPIO5", 1}, _, _}, 40
  end

  test "MVP opt-out removes the current fault but leaves heartbeat inhibition and GPIO5 OFF" do
    start_supervised!(
      {Skud.Runtime,
       controller: [lower_c: 30, upper_c: 32, current_feedback_required: false],
       temperature: [adapter: Skud.TestSupport.Temperature.FixedAdapter, sample_interval_ms: 20],
       output: [
         adapter: Skud.Hardware.GPIOOutput,
         adapter_options: %{heater: %{pin: "GPIO5", active_value: 1, gpio_module: GPIOBank}},
         cycle_interval_ms: 60_000,
         max_cycle_duration_ms: 500
       ],
       indicators: [
         running: %{pin: "GPIO6", active_value: 1, gpio_module: GPIOBank},
         fault: %{pin: "GPIO16", active_value: 1, gpio_module: GPIOBank},
         poll_interval_ms: 10,
         flash_interval_ms: 60_000
       ]}
    )

    await(fn -> Controller.temperature_feedback_usable?(Controller) end)
    assert :ok = Controller.start(Controller)
    assert_receive {:gpio_event, {:write, "GPIO6", 1}, :ok, _}, 1000
    state = Indicators.status(Indicators)
    assert state.fault
    assert :heartbeat_not_configured in state.fault_reasons
    refute :current_feedback_unusable in state.fault_reasons
    assert {:error, {:heartbeat_failed, :heartbeat_not_configured}} = Runner.run_cycle(Runner)
    assert Runner.status(Runner).last_command == :off
    refute_receive {:gpio_event, {:write, "GPIO5", 1}, _, _}, 40
  end

  defp start_leds(context, overrides \\ []),
    do: start_supervised!({Indicators, options(context, overrides)})

  defp options(context, overrides) do
    Keyword.merge(
      [
        name: nil,
        controller: context.controller,
        output: context.runner,
        running: %{pin: "GPIO6", active_value: 1, gpio_module: GPIOBank},
        fault: %{pin: "GPIO16", active_value: 1, gpio_module: GPIOBank},
        poll_interval_ms: 10,
        flash_interval_ms: 25
      ],
      overrides
    )
  end

  defp publish(controller, temperature) do
    send(controller, {:temperature_read, self(), {:ok, temperature}, timing()})
    Controller.status(controller)
  end

  defp timing(age \\ 0) do
    now = System.monotonic_time(:millisecond) - age
    %{read_started_at_ms: now - 2, responded_at_ms: now, duration_ms: 2}
  end

  defp await(fun), do: await(fun, System.monotonic_time(:millisecond) + 1000)

  defp await(fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("Indicator state did not converge")

      true ->
        Process.sleep(5)
        await(fun, deadline)
    end
  end
end
