defmodule Skud.Control.DecisionTest do
  use ExUnit.Case, async: true

  alias Skud.Control.Decision

  @healthy %{
    demand: :heating,
    operating_state: :running,
    temperature_feedback_usable: true,
    current_feedback_usable: true,
    inhibiting_alarms: []
  }

  test "running with healthy feedback and no inhibiting alarms permits demanded heat" do
    assert {:ok, decision} = Decision.evaluate(@healthy)
    assert decision.heater_command == :on
    assert decision.heating_permitted
    assert decision.heartbeat_eligible
    assert decision.inhibit_reasons == []
  end

  test "healthy control can request OFF while retaining permission and heartbeat eligibility" do
    assert {:ok, decision} = Decision.evaluate(%{@healthy | demand: :not_heating})
    assert decision.heater_command == :off
    assert decision.heating_permitted
    assert decision.heartbeat_eligible
  end

  test "idle operation prevents heating but permits a healthy OFF cycle heartbeat" do
    assert {:ok, decision} = Decision.evaluate(%{@healthy | operating_state: :idle})
    assert decision.heater_command == :off
    refute decision.heating_permitted
    assert decision.heartbeat_eligible
    assert :not_running in decision.inhibit_reasons
  end

  test "either unusable sensor prevents heat and heartbeat eligibility" do
    for field <- [:temperature_feedback_usable, :current_feedback_usable],
        demand <- [:heating, :not_heating] do
      snapshot = @healthy |> Map.put(field, false) |> Map.put(:demand, demand)
      assert {:ok, decision} = Decision.evaluate(snapshot)
      assert decision.heater_command == :off
      refute decision.heating_permitted
      refute decision.heartbeat_eligible
    end
  end

  test "explicit current opt-out removes only the current feedback restriction" do
    snapshot =
      @healthy
      |> Map.put(:current_feedback_usable, false)
      |> Map.put(:current_feedback_required, false)

    assert {:ok, allowed} = Decision.evaluate(snapshot)
    assert allowed.heater_command == :on
    assert allowed.heartbeat_eligible
    assert allowed.inhibit_reasons == []

    assert {:ok, bad_temperature} =
             Decision.evaluate(%{snapshot | temperature_feedback_usable: false})

    assert bad_temperature.heater_command == :off
    refute bad_temperature.heartbeat_eligible
    assert bad_temperature.inhibit_reasons == [:temperature_feedback_unusable]

    assert {:ok, idle} = Decision.evaluate(%{snapshot | operating_state: :idle})
    assert idle.heater_command == :off
    assert idle.heartbeat_eligible

    assert {:ok, alarmed} = Decision.evaluate(%{snapshot | inhibiting_alarms: [:test_fault]})
    assert alarmed.heater_command == :off
    assert {:alarm, :test_fault} in alarmed.inhibit_reasons
  end

  test "current requirement must be an explicit boolean" do
    for value <- [nil, :disabled, "false", 0] do
      assert {:error, :invalid_control_snapshot} =
               Decision.evaluate(Map.put(@healthy, :current_feedback_required, value))
    end
  end

  test "an inhibiting alarm stops heat while healthy feedback permits heartbeat eligibility" do
    alarm = :operator_intervention_required
    assert {:ok, decision} = Decision.evaluate(%{@healthy | inhibiting_alarms: [alarm]})
    assert decision.heater_command == :off
    refute decision.heating_permitted
    assert decision.heartbeat_eligible
    assert {:alarm, alarm} in decision.inhibit_reasons
  end

  test "unknown alarm state cannot authorize heating" do
    assert {:ok, decision} = Decision.evaluate(%{@healthy | inhibiting_alarms: :unknown})
    assert decision.heater_command == :off
    refute decision.heating_permitted
    assert decision.heartbeat_eligible
    assert :alarm_state_unknown in decision.inhibit_reasons
  end

  test "reports simultaneous restrictions without changing the demand input" do
    snapshot = %{
      @healthy
      | operating_state: :idle,
        temperature_feedback_usable: false,
        current_feedback_usable: false,
        inhibiting_alarms: [:relay_fault]
    }

    assert {:ok, decision} = Decision.evaluate(snapshot)

    assert MapSet.new(decision.inhibit_reasons) ==
             MapSet.new([
               :not_running,
               :temperature_feedback_unusable,
               :current_feedback_unusable,
               {:alarm, :relay_fault}
             ])

    assert snapshot.demand == :heating
    assert decision.heater_command == :off
    refute decision.heartbeat_eligible
  end

  test "rejects incomplete snapshots and truthy values in place of explicit booleans" do
    for snapshot <- [
          %{},
          Map.delete(@healthy, :inhibiting_alarms),
          %{@healthy | demand: :unavailable},
          %{@healthy | operating_state: :unknown},
          %{@healthy | temperature_feedback_usable: :yes},
          %{@healthy | current_feedback_usable: nil},
          %{@healthy | inhibiting_alarms: nil}
        ] do
      assert Decision.evaluate(snapshot) == {:error, :invalid_control_snapshot}
    end
  end
end
