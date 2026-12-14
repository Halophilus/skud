defmodule Skud.Temperature.Conditions do
  def classify(temperature_c, lower_c, _upper_c) when temperature_c <= lower_c do
    :at_or_below_lower
  end

  def classify(temperature_c, _lower_c, upper_c) when temperature_c >= upper_c do
    :at_or_above_upper
  end

  def classify(temperature_c, lower_c, upper_c)
      when temperature_c > lower_c and temperature_c < upper_c do
    :within_deadband
  end
end
