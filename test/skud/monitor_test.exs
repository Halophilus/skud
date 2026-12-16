defmodule Skud.MonitorTest do
  use ExUnit.Case, async: true

  alias Skud.{Controller, Monitor}
  alias Skud.TestSupport.Monitor.RecordingIO

  setup do
    controller =
      start_supervised!(
        {Controller, name: nil, lower_c: 30, upper_c: 32, feedback_check_interval_ms: 60_000}
      )

    io = start_supervised!({RecordingIO, self()})
    %{controller: controller, io: io}
  end

  test "prints once, ignores timing changes, and prints changed observations", context do
    controller = context.controller
    publish_temperature(controller, 25.0)
    monitor = attach(context)

    assert_receive {:monitor_output, _, initial}, 1000
    assert initial =~ "last_temperature_c: 25.0"
    assert initial =~ "output: :unavailable"
    refute initial =~ "responded_at_ms"
    refute initial =~ "handle:"

    for _ <- 1..3 do
      publish_temperature(controller, 25.0)
    end

    refute_receive {:monitor_output, _, _}, 60

    publish_temperature(controller, 26.0)
    assert_receive {:monitor_output, _, changed}, 1000
    assert changed =~ "last_temperature_c: 26.0"
    assert Process.alive?(monitor)
    assert :ok = Monitor.detach()
    refute Process.alive?(monitor)
    refute_receive {:monitor_output, _, _}, 40
    assert :ok = Monitor.detach()
  end

  test "prints threshold updates, sensor faults, and recovery", context do
    publish_temperature(context.controller, 25.0)
    attach(context)
    assert_receive {:monitor_output, _, _}, 1000

    :ok = Controller.set_thresholds(context.controller, 20, 24)
    assert_receive {:monitor_output, _, limits}, 1000
    assert limits =~ "upper_c: 24"
    assert limits =~ "demand: :not_heating"

    send(context.controller, {:temperature_read, self(), {:error, :open_circuit}, timing()})
    assert_receive {:monitor_output, _, failed}, 1000
    assert failed =~ "temperature_error: :open_circuit"

    publish_temperature(context.controller, 25.0)
    assert_receive {:monitor_output, _, recovered}, 1000
    assert recovered =~ "temperature_error: nil"
  end

  test "a slow controller displays timeout and later recovers", context do
    :ok = :sys.suspend(context.controller)
    monitor = attach(context, timeout_ms: 10)
    assert_receive {:monitor_output, _, timed_out}, 1000
    assert timed_out =~ "controller: :timeout"
    assert Process.alive?(monitor)

    :ok = :sys.resume(context.controller)
    assert_receive {:monitor_output, _, recovered}, 1000
    assert recovered =~ "operating_state: :idle"
  end

  test "named controller absence and replacement are displayed", context do
    name = :skud_monitor_test_controller
    options = [name: name, lower_c: 30, upper_c: 32]
    first = start_supervised!({Controller, options}, id: :named_controller)
    attach(context, controller: name)
    assert_receive {:monitor_output, _, connected}, 1000
    assert connected =~ "operating_state: :idle"

    :ok = stop_supervised(:named_controller)
    assert_receive {:monitor_output, _, unavailable}, 1000
    assert unavailable =~ "controller: :unavailable"

    replacement = start_supervised!({Controller, options}, id: :named_controller)
    assert first != replacement
    assert_receive {:monitor_output, _, reconnected}, 1000
    assert reconnected =~ "operating_state: :idle"
  end

  test "raw ADC changes and output cycle reports do not trigger printing", context do
    controller =
      start_supervised!(
        {Controller,
         name: nil,
         lower_c: 30,
         upper_c: 32,
         current_feedback: %{
           calibration: %{zero_offset_code: 0, amps_per_code: 1},
           samples_per_window: 2,
           max_window_duration_ms: 100,
           max_age_ms: 2000
         }},
        id: :current_controller
      )

    publish_temperature(controller, 25.0)
    publish_current(controller, [1, -1])

    runner =
      start_supervised!(
        {Skud.Output.Runner,
         name: nil,
         controller: controller,
         adapter: Skud.TestSupport.Output.RecordingAdapter,
         adapter_options: %{test_pid: self()},
         cycle_interval_ms: 60_000,
         max_cycle_duration_ms: 500}
      )

    attach(context, controller: controller, output: runner)
    assert_receive {:monitor_output, _, initial}, 1000
    assert initial =~ "current_rms_a: 1.0"
    assert initial =~ "last_command: :off"
    refute initial =~ "raw_codes"
    refute initial =~ "last_cycle"

    for codes <- [[-1, 1], [1, -1], [-1, 1]] do
      publish_current(controller, codes)
      assert {:ok, _report} = Skud.Output.Runner.run_cycle(runner)
    end

    refute_receive {:monitor_output, _, _}, 60

    publish_current(controller, [2, -2])
    assert_receive {:monitor_output, _, changed}, 1000
    assert changed =~ "current_rms_a: 2.0"
  end

  test "reattaching replaces the existing monitor without duplicating it", context do
    first = attach(context)
    assert_receive {:monitor_output, _, _}, 1000
    second = attach(context)
    assert first != second
    refute Process.alive?(first)
    assert_receive {:monitor_output, _, _}, 1000
    refute_receive {:monitor_output, _, _}, 60
  end

  test "invalid options leave an attached monitor running", context do
    monitor = attach(context)
    assert_receive {:monitor_output, _, _}, 1000

    for opts <- [
          [interval_ms: 0],
          [timeout_ms: -1],
          [controller: nil],
          [io: :bad],
          [typo: 1],
          nil
        ] do
      assert {:error, :invalid_options} = Monitor.attach(opts)
    end

    assert Process.alive?(monitor)
  end

  test "one caller can detach without stopping another caller's display", context do
    first = attach(context)
    first_io = context.io
    assert_receive {:monitor_output, ^first_io, _}, 1000
    second_io = start_supervised!({RecordingIO, self()}, id: :second_io)
    parent = self()

    task =
      Task.async(fn ->
        {:ok, second} =
          Monitor.attach(controller: context.controller, io: second_io, interval_ms: 10)

        send(parent, {:second_attached, second})

        receive do
          :detach -> Monitor.detach()
        end
      end)

    assert_receive {:second_attached, second}, 1000
    assert_receive {:monitor_output, ^second_io, _}, 1000
    send(task.pid, :detach)
    assert :ok = Task.await(task)
    refute Process.alive?(second)
    assert Process.alive?(first)

    publish_temperature(context.controller, 25.0)
    assert_receive {:monitor_output, ^first_io, _}, 1000
    refute_receive {:monitor_output, ^second_io, _}, 40
  end

  test "monitor exits when its caller exits", context do
    parent = self()

    owner =
      spawn(fn ->
        {:ok, monitor} = Monitor.attach(controller: context.controller, io: context.io)
        send(parent, {:attached, monitor})

        receive do
          :finish -> :ok
        end
      end)

    assert_receive {:attached, monitor}, 1000
    ref = Process.monitor(monitor)
    send(owner, :finish)
    assert_receive {:DOWN, ^ref, :process, ^monitor, :normal}, 1000
    assert Process.alive?(context.controller)
  end

  test "loss of the console stops only the monitor", context do
    console = start_supervised!({RecordingIO, self()}, id: :console)
    parent = self()

    owner =
      spawn(fn ->
        Process.group_leader(self(), console)
        {:ok, monitor} = Monitor.attach(controller: context.controller, io: context.io)
        send(parent, {:attached, monitor})

        receive do
          :finish -> :ok
        end
      end)

    on_exit(fn -> Process.exit(owner, :kill) end)
    assert_receive {:attached, monitor}, 1000
    assert_receive {:monitor_output, _, _}, 1000
    ref = Process.monitor(monitor)
    :ok = stop_supervised(:console)
    assert_receive {:DOWN, ^ref, :process, ^monitor, :normal}, 1000
    assert Process.alive?(owner)
    assert Process.alive?(context.controller)
  end

  defp attach(context, opts \\ []) do
    options = [
      controller: context.controller,
      output: :skud_monitor_test_missing_output,
      io: context.io,
      interval_ms: 10
    ]

    {:ok, pid} = Monitor.attach(Keyword.merge(options, opts))
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  defp publish_temperature(controller, temperature) do
    send(controller, {:temperature_read, self(), {:ok, temperature}, timing()})
    Controller.status(controller)
  end

  defp publish_current(controller, codes) do
    responded = System.monotonic_time(:millisecond)

    send(controller, {
      :current_window,
      self(),
      {:ok, codes},
      %{
        window_started_at_ms: responded - 2,
        responded_at_ms: responded,
        duration_ms: 2,
        sample_count: 2
      }
    })

    Controller.status(controller)
  end

  defp timing do
    responded = System.monotonic_time(:millisecond)
    %{read_started_at_ms: responded - 2, responded_at_ms: responded, duration_ms: 2}
  end
end
