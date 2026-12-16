defmodule Skud.Control.Decision do
  @moduledoc """
  Evaluates heater commands and heartbeat eligibility from a control snapshot.

  Require demand, operating state, both sensor-usability flags, and the current
  heating-inhibiting alarm list. Use `:unknown` when alarm state is unavailable.
  Advisory alarms do not belong in the inhibiting list.

  Permit heating only while running, with usable feedback and no inhibiting
  alarms. Healthy feedback permits heartbeat eligibility even when heating is
  inhibited or demand is off.

  Eligibility does not emit a heartbeat. The output owner must first complete
  the corresponding output operation. Invalid input returns an error; the caller
  must request OFF and suppress heartbeat authorization in that case.
  """

  @type input() :: %{
          demand: :heating | :not_heating,
          operating_state: :idle | :running,
          temperature_feedback_usable: boolean(),
          current_feedback_usable: boolean(),
          inhibiting_alarms: [term()] | :unknown
        }

  @type decision() :: %{
          heater_command: :on | :off,
          heating_permitted: boolean(),
          heartbeat_eligible: boolean(),
          inhibit_reasons: [term()]
        }

  @spec evaluate(input()) :: {:ok, decision()} | {:error, :invalid_control_snapshot}
  def evaluate(%{
        demand: demand,
        operating_state: operating_state,
        temperature_feedback_usable: temperature_usable,
        current_feedback_usable: current_usable,
        inhibiting_alarms: alarms
      })
      when demand in [:heating, :not_heating] and operating_state in [:idle, :running] and
             is_boolean(temperature_usable) and is_boolean(current_usable) and
             (is_list(alarms) or alarms == :unknown) do
    feedback_usable = temperature_usable and current_usable

    reasons =
      for {inhibited, reason} <- [
            {operating_state != :running, :not_running},
            {not temperature_usable, :temperature_feedback_unusable},
            {not current_usable, :current_feedback_unusable}
          ],
          inhibited,
          do: reason

    alarm_reasons =
      case alarms do
        :unknown -> [:alarm_state_unknown]
        ids -> Enum.map(ids, &{:alarm, &1})
      end

    reasons = reasons ++ alarm_reasons
    permitted = reasons == []

    {:ok,
     %{
       heater_command: if(permitted and demand == :heating, do: :on, else: :off),
       heating_permitted: permitted,
       heartbeat_eligible: feedback_usable,
       inhibit_reasons: reasons
     }}
  end

  def evaluate(_snapshot), do: {:error, :invalid_control_snapshot}
end
