defmodule Skud.Temperature.Hysteresis do
  def transition(%{current_state: current_state, temperature_condition: temperature_condition} = _opts) do
    case {current_state, temperature_condition} do
      {current_state, :within_deadband} ->
        current_state

      {:heating, :at_or_above_upper} ->
        :not_heating

      {:heating, :at_or_below_lower} ->
        :heating

      {:not_heating, :at_or_above_upper} ->
        :not_heating

      {:not_heating, :at_or_below_lower} ->
        :heating

      {_unavailable, _} ->
        :unavailable
      end
  end
end
