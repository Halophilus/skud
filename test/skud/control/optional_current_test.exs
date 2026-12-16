defmodule Skud.Control.OptionalCurrentTest do
  use ExUnit.Case, async: true

  alias Skud.Controller

  setup do
    controller =
      start_supervised!(
        {Controller,
         name: nil,
         lower_c: 30,
         upper_c: 32,
         current_feedback_required: false,
         feedback_check_interval_ms: 60_000}
      )

    %{controller: controller}
  end

  test "temperature-only control starts idle and can run without inventing current feedback", %{
    controller: controller
  } do
    publish(controller)
    :ok = Controller.update_inhibiting_alarms(controller, [])
    state = Controller.status(controller)
    assert state.operating_state == :idle
    refute state.current_feedback_required
    assert state.current_feedback.configuration == nil
    assert state.current_feedback.last_measurement == nil
    refute Controller.current_feedback_usable?(controller)

    {:ok, idle} = Controller.decision(controller)
    assert idle.heater_command == :off
    assert idle.heartbeat_eligible
    assert idle.inhibit_reasons == [:not_running]

    assert :ok = Controller.start(controller)
    {:ok, running} = Controller.decision(controller)
    assert running.heater_command == :on
    assert running.inhibit_reasons == []

    send(controller, {:current_window, self(), {:error, :disconnected}, timing()})
    {:ok, still_running} = Controller.decision(controller)
    assert still_running.heater_command == :on
    assert Controller.status(controller).current_feedback.error == :disconnected
  end

  test "temperature errors and expiry still inhibit, and fresh recovery restores eligibility", %{
    controller: controller
  } do
    publish(controller)
    :ok = Controller.update_inhibiting_alarms(controller, [])
    :ok = Controller.start(controller)
    send(controller, {:temperature_read, self(), {:error, :open_circuit}, timing()})
    {:ok, failed} = Controller.decision(controller)
    assert failed.heater_command == :off
    refute failed.heartbeat_eligible
    assert failed.inhibit_reasons == [:temperature_feedback_unusable]

    publish(controller)
    {:ok, recovered} = Controller.decision(controller)
    assert recovered.heater_command == :on
    assert recovered.heartbeat_eligible

    :sys.replace_state(controller, &%{&1 | last_valid_timing: timing(3000)})
    {:ok, stale} = Controller.decision(controller)
    assert stale.heater_command == :off
    refute stale.heartbeat_eligible
    assert stale.inhibit_reasons == [:temperature_feedback_unusable]
  end

  test "unknown and active alarms remain enforced", %{controller: controller} do
    publish(controller)
    assert {:error, {:heating_inhibited, [:alarm_state_unknown]}} = Controller.start(controller)
    :ok = Controller.update_inhibiting_alarms(controller, [])
    :ok = Controller.start(controller)
    :ok = Controller.update_inhibiting_alarms(controller, [:test_fault])
    {:ok, inhibited} = Controller.decision(controller)
    assert inhibited.heater_command == :off
    assert inhibited.heartbeat_eligible
    assert inhibited.inhibit_reasons == [{:alarm, :test_fault}]
  end

  test "truthy or missing-value configuration cannot opt out implicitly" do
    for value <- [nil, :disabled, "false", 0] do
      assert {:error, {:invalid_current_feedback, _spec}} =
               start_supervised(
                 {Controller,
                  name: nil, lower_c: 30, upper_c: 32, current_feedback_required: value},
                 id: {:invalid_requirement, value}
               )
    end
  end

  defp publish(controller) do
    send(controller, {:temperature_read, self(), {:ok, 25.0}, timing()})
    Controller.status(controller)
  end

  defp timing(age \\ 0) do
    now = System.monotonic_time(:millisecond) - age
    %{read_started_at_ms: now - 2, responded_at_ms: now, duration_ms: 2}
  end
end
