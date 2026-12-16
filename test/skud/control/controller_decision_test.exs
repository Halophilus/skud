defmodule Skud.Control.ControllerDecisionTest do
  use ExUnit.Case, async: true

  alias Skud.Controller

  @current_config %{
    calibration: %{zero_offset_code: 2000, amps_per_code: 0.01},
    samples_per_window: 4,
    max_window_duration_ms: 100,
    max_age_ms: 2000
  }

  setup do
    controller =
      start_supervised!(
        {Controller,
         name: nil,
         lower_c: 198.0,
         upper_c: 202.0,
         current_feedback: @current_config,
         feedback_check_interval_ms: 60_000}
      )

    %{controller: controller}
  end

  test "boot is idle with unknown alarms and no heating permission", %{controller: controller} do
    state = Controller.status(controller)
    assert state.operating_state == :idle
    assert state.inhibiting_alarms == :unknown

    {:ok, decision} = Controller.decision(controller)
    assert decision.heater_command == :off
    refute decision.heartbeat_eligible
    assert :not_running in decision.inhibit_reasons
    assert :alarm_state_unknown in decision.inhibit_reasons
  end

  test "start rejects missing feedback even with a clear alarm snapshot", %{
    controller: controller
  } do
    :ok = Controller.update_inhibiting_alarms(controller, [])
    assert {:error, {:heating_inhibited, reasons}} = Controller.start(controller)
    assert :temperature_feedback_unusable in reasons
    assert :current_feedback_unusable in reasons
    assert Controller.status(controller).operating_state == :idle
  end

  test "healthy feedback alone cannot start while alarm state is unknown", %{
    controller: controller
  } do
    publish_healthy_feedback(controller)

    assert {:error, {:heating_inhibited, [:alarm_state_unknown]}} = Controller.start(controller)
    assert Controller.status(controller).operating_state == :idle
  end

  test "an explicit start permits heat only after feedback and alarm prerequisites", %{
    controller: controller
  } do
    publish_healthy_feedback(controller)
    :ok = Controller.update_inhibiting_alarms(controller, [])

    {:ok, idle} = Controller.decision(controller)
    assert idle.heater_command == :off
    assert idle.heartbeat_eligible

    assert :ok = Controller.start(controller)
    {:ok, running} = Controller.decision(controller)
    assert running.heating_permitted
    assert running.heater_command == :on
    assert running.heartbeat_eligible
  end

  test "stop removes permission while retaining demand and healthy heartbeat eligibility", %{
    controller: controller
  } do
    start_healthy_controller(controller)
    assert :ok = Controller.stop(controller)

    {:ok, decision} = Controller.decision(controller)
    assert decision.heater_command == :off
    refute decision.heating_permitted
    assert decision.heartbeat_eligible
    assert Controller.status(controller).demand == :heating
    assert Controller.status(controller).operating_state == :idle
  end

  test "threshold updates change the next decision without changing running state", %{
    controller: controller
  } do
    start_healthy_controller(controller)

    assert :ok = Controller.set_thresholds(controller, 190, 197)
    {:ok, off} = Controller.decision(controller)
    assert off.heater_command == :off
    assert off.heating_permitted
    assert off.heartbeat_eligible

    assert :ok = Controller.set_thresholds(controller, 198, 202)
    {:ok, on} = Controller.decision(controller)
    assert on.heater_command == :on
    assert on.heating_permitted
    assert Controller.status(controller).operating_state == :running
  end

  test "an inhibiting alarm requests OFF without suppressing a healthy cycle heartbeat", %{
    controller: controller
  } do
    start_healthy_controller(controller)
    :ok = Controller.update_inhibiting_alarms(controller, [:operator_intervention_required])

    {:ok, inhibited} = Controller.decision(controller)
    assert inhibited.heater_command == :off
    assert inhibited.heartbeat_eligible
    assert {:alarm, :operator_intervention_required} in inhibited.inhibit_reasons
    assert Controller.status(controller).demand == :heating

    :ok = Controller.update_inhibiting_alarms(controller, [])
    {:ok, cleared} = Controller.decision(controller)
    assert cleared.heater_command == :on
  end

  test "unknown or invalid alarm snapshots cannot preserve heating permission", %{
    controller: controller
  } do
    start_healthy_controller(controller)

    assert {:error, :invalid_alarm_snapshot} =
             Controller.update_inhibiting_alarms(controller, nil)

    {:ok, decision} = Controller.decision(controller)
    assert decision.heater_command == :off
    assert :alarm_state_unknown in decision.inhibit_reasons
    assert Controller.status(controller).inhibiting_alarms == :unknown

    assert :ok = Controller.update_inhibiting_alarms(controller, :unknown)
    {:ok, still_inhibited} = Controller.decision(controller)
    refute still_inhibited.heating_permitted
  end

  test "feedback failure suppresses heating and heartbeat; a valid reading permits recovery", %{
    controller: controller
  } do
    start_healthy_controller(controller)
    send(controller, {:temperature_read, self(), {:error, :disconnected}, temperature_timing()})

    {:ok, failed} = Controller.decision(controller)
    assert failed.heater_command == :off
    refute failed.heartbeat_eligible
    assert Controller.status(controller).operating_state == :running
    assert Controller.status(controller).demand == :heating

    send(controller, {:temperature_read, self(), {:ok, 199.0}, temperature_timing()})
    {:ok, recovered} = Controller.decision(controller)
    assert recovered.heater_command == :on
    assert recovered.heartbeat_eligible
  end

  test "the decision query refreshes both sensors from one retained state", %{
    controller: controller
  } do
    start_healthy_controller(controller)
    expired_response = System.monotonic_time(:millisecond) - 3000

    :sys.replace_state(controller, fn state ->
      %{
        state
        | last_valid_timing: %{state.last_valid_timing | responded_at_ms: expired_response},
          current_feedback: %{
            state.current_feedback
            | last_valid_timing: %{
                state.current_feedback.last_valid_timing
                | responded_at_ms: expired_response
              }
          }
      }
    end)

    {:ok, decision} = Controller.decision(controller)
    assert decision.heater_command == :off
    refute decision.heartbeat_eligible
    assert :temperature_feedback_unusable in decision.inhibit_reasons
    assert :current_feedback_unusable in decision.inhibit_reasons

    state = Controller.status(controller)
    assert state.temperature_freshness == :stale
    assert state.current_feedback.freshness == :stale
    assert state.demand == :heating
  end

  defp start_healthy_controller(controller) do
    publish_healthy_feedback(controller)
    :ok = Controller.update_inhibiting_alarms(controller, [])
    :ok = Controller.start(controller)
  end

  defp publish_healthy_feedback(controller) do
    send(controller, {:temperature_read, self(), {:ok, 197.0}, temperature_timing()})
    responded = System.monotonic_time(:millisecond)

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

  defp temperature_timing do
    responded = System.monotonic_time(:millisecond)
    %{read_started_at_ms: responded - 2, responded_at_ms: responded, duration_ms: 2}
  end
end
