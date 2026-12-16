defmodule Skud.Alarms.BridgeTest do
  # Source-outage tests change the shared Alarmist service.
  use ExUnit.Case, async: false

  alias Skud.Controller

  setup do
    scope = make_ref()

    ids = %{
      fault: {:relay_fault, scope},
      advisory: {:within_deadband, scope},
      debug_fault: {:diagnostic_fault, scope}
    }

    on_exit(fn ->
      Enum.each(ids, fn {_name, id} -> :alarm_handler.clear_alarm(id) end)
      Alarmist.managed_alarm_ids(1000)
    end)

    Map.put(ids, :scope, scope)
  end

  test "reads an initial empty snapshot without waiting for a change event", context do
    controller = start_controller(context)
    assert Controller.status(controller).inhibiting_alarms == []
    assert Controller.status(controller).alarm_bridge.last_error == nil
  end

  test "an alarm already set before subscription appears in the initial snapshot", context do
    set_alarm(context.fault)
    controller = start_controller(context)
    assert Controller.status(controller).inhibiting_alarms == [context.fault]
  end

  test "set and clear notifications update controller state without a decision query", context do
    controller = start_controller(context)
    set_alarm(context.fault)
    assert await_snapshot(controller, [context.fault]).inhibiting_alarms == [context.fault]

    clear_alarm(context.fault)
    assert await_snapshot(controller, []).inhibiting_alarms == []
  end

  test "advisory alarms do not inhibit healthy running control", context do
    controller = start_controller(context)
    publish_healthy_feedback(controller)
    assert :ok = Controller.start(controller)

    set_alarm(context.advisory)
    {:ok, decision} = Controller.decision(controller)

    assert decision.heater_command == :on
    assert decision.heartbeat_eligible
    assert Controller.status(controller).inhibiting_alarms == []
    assert Alarmist.alarm_state(context.advisory) == :set
  end

  test "inhibiting alarms request OFF while healthy feedback keeps heartbeat eligibility",
       context do
    controller = start_controller(context)
    publish_healthy_feedback(controller)
    :ok = Controller.start(controller)
    set_alarm(context.fault)

    {:ok, inhibited} = Controller.decision(controller)
    assert inhibited.heater_command == :off
    assert inhibited.heartbeat_eligible
    assert {:alarm, context.fault} in inhibited.inhibit_reasons

    clear_alarm(context.fault)
    {:ok, cleared} = Controller.decision(controller)
    assert cleared.heater_command == :on
  end

  test "severity does not silently exclude an inhibiting alarm", context do
    :ok = Alarmist.set_alarm_level(context.debug_fault, :debug)
    set_alarm(context.debug_fault)

    controller = start_controller(context)
    assert Controller.status(controller).inhibiting_alarms == [context.debug_fault]
  end

  test "manual snapshots cannot bypass an active bridge", context do
    set_alarm(context.fault)
    controller = start_controller(context)

    assert {:error, :alarm_bridge_managed} = Controller.update_inhibiting_alarms(controller, [])
    assert Controller.status(controller).inhibiting_alarms == [context.fault]
  end

  test "queued older events cannot overwrite the current snapshot", context do
    controller = start_controller(context)
    :ok = :sys.suspend(controller)

    try do
      set_alarm(context.fault)
      clear_alarm(context.fault)
    after
      :ok = :sys.resume(controller)
    end

    {:ok, _decision} = Controller.decision(controller)
    assert Controller.status(controller).inhibiting_alarms == []
  end

  test "a controller restart reads existing alarms instead of assuming clear", context do
    controller = start_controller(context)
    set_alarm(context.fault)
    await_snapshot(controller, [context.fault])
    :ok = stop_supervised(controller_child_id(context))

    restarted = start_controller(context)
    state = Controller.status(restarted)
    assert state.operating_state == :idle
    assert state.inhibiting_alarms == [context.fault]
  end

  test "an unavailable updater inhibits heating and reconnects after recovery", context do
    controller = start_controller(context)
    publish_healthy_feedback(controller)
    :ok = Controller.start(controller)

    updater = Process.whereis(Alarmist.Updater)

    {child_id, ^updater, _type, _modules} =
      Enum.find(Supervisor.which_children(Alarmist), fn {_id, pid, _type, _modules} ->
        pid == updater
      end)

    try do
      :ok = Supervisor.terminate_child(Alarmist, child_id)
      assert await_snapshot(controller, :unknown).inhibiting_alarms == :unknown

      {:ok, unavailable} = Controller.decision(controller)
      assert unavailable.heater_command == :off
      assert :alarm_state_unknown in unavailable.inhibit_reasons
    after
      {:ok, _updater} = Supervisor.restart_child(Alarmist, child_id)
    end

    {:ok, recovered} = Controller.decision(controller)
    assert Controller.status(controller).inhibiting_alarms == []
    assert recovered.heater_command == :on
  end

  test "reconnecting an updater retains an active fault in the snapshot", context do
    set_alarm(context.fault)
    controller = start_controller(context)
    updater = Process.whereis(Alarmist.Updater)

    {child_id, ^updater, _type, _modules} =
      Enum.find(Supervisor.which_children(Alarmist), fn {_id, pid, _type, _modules} ->
        pid == updater
      end)

    try do
      :ok = Supervisor.terminate_child(Alarmist, child_id)
      await_snapshot(controller, :unknown)
    after
      {:ok, _updater} = Supervisor.restart_child(Alarmist, child_id)
    end

    {:ok, decision} = Controller.decision(controller)
    assert {:alarm, context.fault} in decision.inhibit_reasons
    assert Controller.status(controller).inhibiting_alarms == [context.fault]
  end

  test "invalid bridge options prevent startup" do
    for options <- [:invalid, %{advisory_alarm_types: :all}, %{timeout_ms: 0}] do
      assert {:error, {:invalid_alarm_bridge, _child_spec}} =
               start_supervised(
                 {Controller, name: nil, lower_c: 198.0, upper_c: 202.0, alarm_bridge: options},
                 id: make_ref()
               )
    end
  end

  defp start_controller(context) do
    start_supervised!(
      {Controller,
       name: nil,
       lower_c: 198.0,
       upper_c: 202.0,
       feedback_check_interval_ms: 60_000,
       alarm_bridge: %{scope: context.scope, advisory_alarm_types: [:within_deadband]},
       current_feedback: %{
         calibration: %{zero_offset_code: 2000, amps_per_code: 0.01},
         samples_per_window: 4,
         max_window_duration_ms: 100,
         max_age_ms: 2000
       }},
      id: controller_child_id(context)
    )
  end

  defp controller_child_id(context), do: {Controller, context.scope}

  defp publish_healthy_feedback(controller) do
    responded = System.monotonic_time(:millisecond)

    send(
      controller,
      {:temperature_read, self(), {:ok, 197.0},
       %{read_started_at_ms: responded - 2, responded_at_ms: responded, duration_ms: 2}}
    )

    send(
      controller,
      {:current_window, self(), {:ok, [2000, 2000, 2000, 2000]},
       %{
         window_started_at_ms: responded - 4,
         responded_at_ms: responded,
         duration_ms: 4,
         sample_count: 4
       }}
    )
  end

  defp set_alarm(id) do
    :alarm_handler.set_alarm({id, "Test alarm"})
    Alarmist.managed_alarm_ids(1000)
    :ok
  end

  defp clear_alarm(id) do
    :alarm_handler.clear_alarm(id)
    Alarmist.managed_alarm_ids(1000)
    :ok
  end

  defp await_snapshot(controller, expected) do
    await_snapshot(controller, expected, System.monotonic_time(:millisecond) + 1000)
  end

  defp await_snapshot(controller, expected, deadline_ms) do
    state = Controller.status(controller)

    cond do
      state.inhibiting_alarms == expected ->
        state

      System.monotonic_time(:millisecond) >= deadline_ms ->
        flunk("Expected alarms #{inspect(expected)}, got #{inspect(state.inhibiting_alarms)}")

      true ->
        Process.sleep(5)
        await_snapshot(controller, expected, deadline_ms)
    end
  end
end
