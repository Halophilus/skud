defmodule Skud.SimulationTest do
  use ExUnit.Case, async: false

  @moduletag capture_log: true

  alias Skud.Controller
  alias Skud.Output.Runner
  alias Skud.Simulation
  alias Skud.Simulation.{CurrentAdapter, State}

  setup do
    simulation = start_supervised!({Simulation, cycle_interval_ms: 60_000})
    await_feedback()

    on_exit(fn ->
      :alarm_handler.clear_alarm({Skud.Alarms.ControlCycleFault, Controller})
      Alarmist.managed_alarm_ids(1000)
    end)

    %{simulation: simulation}
  end

  test "starts idle with usable synthetic readings and no autonomous heartbeat" do
    status = Simulation.status()
    assert status.simulation.temperature_result == {:ok, 25.0}
    assert status.simulation.current_codes == [2000]
    assert status.simulation.heater_command == :off
    assert status.simulation.heartbeat_count == 0
    assert Controller.status(Controller).operating_state == :idle

    assert {:ok, %{heater_command: :off, heartbeat_emitted: true}} = Runner.run_cycle(Runner)
    assert State.status().heartbeat_count == 1
  end

  test "controlled temperature drives the full hysteresis sequence" do
    :ok = Controller.start(Controller)

    commands =
      for value <- [197.0, 199.0, 201.0, 202.0, 200.0, 198.0] do
        :ok = Simulation.set_temperature(value)
        await(fn -> Controller.status(Controller).last_temperature_c == value end)
        assert {:ok, report} = Runner.run_cycle(Runner)
        assert report.heartbeat_emitted
        State.status().heater_command
      end

    assert commands == [:on, :on, :on, :off, :off, :on]
    assert State.status().heartbeat_count == 6
  end

  test "current waveform is independent of output and retains raw conversion codes" do
    codes = [2000, 3000, 2000, 1000]
    :ok = Simulation.set_current_codes(codes)

    await(fn ->
      current = Controller.status(Controller).current_feedback.last_measurement
      Enum.sort(current.raw_codes) == Enum.sort(codes)
    end)

    measurement = Controller.status(Controller).current_feedback.last_measurement
    assert_in_delta measurement.current_rms_a, 10 / :math.sqrt(2), 0.000001
    assert {:ok, %{heater_command: :off}} = Runner.run_cycle(Runner)
    assert State.status().current_codes == codes
    assert State.status().heater_command == :off
  end

  test "persistent sensor errors block heating and pulses until valid inputs return" do
    :ok = Controller.start(Controller)
    assert {:ok, %{heater_command: :on}} = Runner.run_cycle(Runner)
    pulses = State.status().heartbeat_count

    :ok = Simulation.set_temperature({:error, :open_circuit})
    await(fn -> Controller.status(Controller).temperature_error == :open_circuit end)
    assert {:ok, %{heater_command: :off, heartbeat_emitted: false}} = Runner.run_cycle(Runner)
    assert State.status().heartbeat_count == pulses

    :ok = Simulation.set_temperature(199.0)
    await_feedback()
    assert {:ok, %{heater_command: :on}} = Runner.run_cycle(Runner)
    pulses = State.status().heartbeat_count

    :ok = Simulation.set_current_error(:conversion_timeout)
    await(fn -> Controller.status(Controller).current_feedback.error == :conversion_timeout end)
    assert {:ok, %{heater_command: :off, heartbeat_emitted: false}} = Runner.run_cycle(Runner)
    assert State.status().heartbeat_count == pulses

    :ok = Simulation.set_current_codes([2000])
    await_feedback()
    assert {:ok, %{heater_command: :on, heartbeat_emitted: true}} = Runner.run_cycle(Runner)
  end

  test "heater-write failures retain the last accepted command and latch the real runner" do
    :ok = Controller.start(Controller)
    assert {:ok, %{heater_command: :on}} = Runner.run_cycle(Runner)
    pulses = State.status().heartbeat_count
    :ok = Simulation.set_output_result(:heater, {:error, :write_failed})

    for command <- [:on, :off, :off] do
      assert {:error, {:heater_write_failed, ^command, :write_failed}} = Runner.run_cycle(Runner)
    end

    assert Runner.status(Runner).fault_latched
    assert State.status().heater_command == :on
    assert State.status().last_heater_attempt == %{command: :off, result: {:error, :write_failed}}
    assert State.status().heartbeat_count == pulses

    :ok = Simulation.set_output_result(:heater, :ok)
    assert {:ok, %{heater_command: :off, heartbeat_emitted: true}} = Runner.run_cycle(Runner)
    assert Runner.status(Runner).fault_latched
    :ok = Runner.reset_fault(Runner)
    assert {:ok, %{heater_command: :on}} = Runner.run_cycle(Runner)
  end

  test "a rejected heartbeat is not counted and causes an OFF attempt" do
    :ok = Controller.start(Controller)
    :ok = Simulation.set_output_result(:heartbeat, {:error, :pulse_failed})

    assert {:error, {:heartbeat_failed, :pulse_failed}} = Runner.run_cycle(Runner)
    assert State.status().heartbeat_count == 0
    assert State.status().last_heartbeat_at_ms == nil
    assert State.status().heater_command == :off

    :ok = Simulation.set_output_result(:heartbeat, :ok)
    assert {:ok, %{heartbeat_emitted: true}} = Runner.run_cycle(Runner)
    assert State.status().heartbeat_count == 1
    assert is_integer(State.status().last_heartbeat_at_ms)
  end

  test "invalid controls cannot replace working inputs or output results" do
    assert {:error, :invalid_temperature} = Simulation.set_temperature(:hot)

    for codes <- [[], [32_768], [-32_769], [1.5], :invalid] do
      assert {:error, :invalid_raw_codes} = Simulation.set_current_codes(codes)
    end

    assert {:error, :invalid_output_result} = Simulation.set_output_result(:heater, :failed)
    assert {:error, :invalid_output_result} = Simulation.set_output_result(:unknown, :ok)
    assert State.status().temperature_result == {:ok, 25.0}
    assert State.status().current_codes == [2000]
    assert State.status().heater_result == :ok
  end

  test "synthetic conversions are paced and reject an unbounded polling rate" do
    for interval <- [0, -1, nil, 1.5] do
      assert {:error, :invalid_conversion_interval} =
               CurrentAdapter.open(%{conversion_interval_ms: interval})
    end

    {:ok, handle} = CurrentAdapter.open(%{conversion_interval_ms: 20})
    started = System.monotonic_time(:millisecond)
    assert {:ok, 2000} = CurrentAdapter.read(handle)
    assert {:ok, 2000} = CurrentAdapter.read(handle)
    assert System.monotonic_time(:millisecond) - started >= 40
  end

  test "loss of simulator state restarts the runtime idle instead of retaining ON" do
    :ok = Controller.start(Controller)
    assert {:ok, %{heater_command: :on}} = Runner.run_cycle(Runner)
    old_state = Process.whereis(State)
    old_runner = Process.whereis(Runner)
    old_controller = Process.whereis(Controller)
    Process.exit(old_state, :kill)

    await(fn ->
      for {name, old} <- [{State, old_state}, {Runner, old_runner}, {Controller, old_controller}] do
        pid = Process.whereis(name)
        is_pid(pid) and pid != old
      end
      |> Enum.all?()
    end)

    await_feedback()
    assert Controller.status(Controller).operating_state == :idle
    assert State.status().heater_command == :off
    assert State.status().heartbeat_count == 0
  end

  defp await_feedback do
    await(fn ->
      Controller.temperature_feedback_usable?(Controller) and
        Controller.current_feedback_usable?(Controller)
    end)
  end

  defp await(predicate), do: await(predicate, System.monotonic_time(:millisecond) + 2000)

  defp await(predicate, deadline) do
    cond do
      predicate.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("Simulation did not reach the expected state")

      true ->
        Process.sleep(5)
        await(predicate, deadline)
    end
  end
end
