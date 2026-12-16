defmodule Skud.ControllerThresholdsTest do
  use ExUnit.Case, async: true

  alias Skud.Controller

  setup do
    controller =
      start_supervised!(
        {Controller, name: nil, lower_c: 198, upper_c: 202, feedback_check_interval_ms: 60_000}
      )

    %{controller: controller}
  end

  test "a new upper limit immediately stops demand using cached feedback", %{
    controller: controller
  } do
    before = publish_temperature(controller, 197.0)
    assert before.demand == :heating

    assert :ok = Controller.set_thresholds(controller, 190, 197)
    after_update = Controller.status(controller)

    assert after_update.lower_c == 190
    assert after_update.upper_c == 197
    assert after_update.temperature_condition == :at_or_above_upper
    assert after_update.demand == :not_heating

    changed_fields = [:lower_c, :upper_c, :temperature_condition, :demand]
    assert Map.drop(after_update, changed_fields) == Map.drop(before, changed_fields)
  end

  test "a new lower limit immediately requests heat using cached feedback", %{
    controller: controller
  } do
    assert publish_temperature(controller, 203.0).demand == :not_heating

    assert :ok = Controller.set_thresholds(controller, 203, 205)
    state = Controller.status(controller)

    assert state.temperature_condition == :at_or_below_lower
    assert state.demand == :heating
    assert state.operating_state == :idle
  end

  test "moving either demand into a new deadband preserves it", %{controller: controller} do
    for {temperature, demand} <- [{197.0, :heating}, {203.0, :not_heating}] do
      :ok = Controller.set_thresholds(controller, 198, 202)
      assert publish_temperature(controller, temperature).demand == demand

      assert :ok = Controller.set_thresholds(controller, 190, 210)
      state = Controller.status(controller)

      assert state.temperature_condition == :within_deadband
      assert state.demand == demand
    end
  end

  test "limits can change before any reading without creating feedback", %{
    controller: controller
  } do
    assert :ok = Controller.set_thresholds(controller, 30, 32)
    state = Controller.status(controller)

    assert state.lower_c == 30
    assert state.upper_c == 32
    assert state.temperature_condition == nil
    assert state.demand == :not_heating
    assert state.last_temperature_c == nil
    assert state.last_valid_timing == nil
    assert state.temperature_freshness == :unknown
    refute Controller.temperature_feedback_usable?(controller)

    assert publish_temperature(controller, 29.0).demand == :heating
  end

  test "a current error prevents reclassification of a fresh cached sample", %{
    controller: controller
  } do
    publish_temperature(controller, 197.0)
    send(controller, {:temperature_read, self(), {:error, :open_circuit}, timing()})
    before = Controller.status(controller)
    assert before.temperature_freshness == :fresh

    assert :ok = Controller.set_thresholds(controller, 190, 197)
    state = Controller.status(controller)

    assert state.lower_c == 190
    assert state.upper_c == 197
    assert state.demand == :heating
    assert state.temperature_condition == :at_or_below_lower
    assert state.temperature_error == :open_circuit
    assert state.last_valid_timing == before.last_valid_timing
    assert state.last_response_at_ms == before.last_response_at_ms
    refute Controller.temperature_feedback_usable?(controller)

    recovered = publish_temperature(controller, 197.0)
    assert recovered.temperature_error == nil
    assert recovered.temperature_condition == :at_or_above_upper
    assert recovered.demand == :not_heating
  end

  test "the update checks actual freshness and cannot renew an expired sample", %{
    controller: controller
  } do
    publish_temperature(controller, 197.0)
    expired_timing = timing(3000)

    # Model expiry before the next periodic check. The cached flag still says fresh.
    :sys.replace_state(controller, fn state ->
      %{state | last_valid_timing: expired_timing}
    end)

    before = Controller.status(controller)
    assert before.temperature_freshness == :fresh

    assert :ok = Controller.set_thresholds(controller, 190, 197)
    state = Controller.status(controller)

    assert state.lower_c == 190
    assert state.upper_c == 197
    assert state.temperature_freshness == :stale
    assert state.last_valid_timing == expired_timing
    assert state.last_response_at_ms == before.last_response_at_ms
    assert state.temperature_error == nil
    assert state.temperature_condition == :at_or_below_lower
    assert state.demand == :heating
    refute Controller.temperature_feedback_usable?(controller)

    assert publish_temperature(controller, 197.0).demand == :not_heating
  end

  test "invalid limits reject the whole update and leave the process alive", %{
    controller: controller
  } do
    before = publish_temperature(controller, 197.0)

    for {lower, upper} <- [{202, 198}, {200, 200}, {nil, 202}, {198, "hot"}] do
      assert {:error, :invalid_thresholds} = Controller.set_thresholds(controller, lower, upper)
      assert Controller.status(controller) == before
      assert Process.alive?(controller)
    end
  end

  defp publish_temperature(controller, temperature) do
    send(controller, {:temperature_read, self(), {:ok, temperature}, timing()})
    Controller.status(controller)
  end

  defp timing(age_ms \\ 0) do
    responded = System.monotonic_time(:millisecond) - age_ms
    %{read_started_at_ms: responded - 2, responded_at_ms: responded, duration_ms: 2}
  end
end
