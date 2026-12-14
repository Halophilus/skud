defmodule Skud.Temperature.HysteresisTest do
  use ExUnit.Case, async: true

  alias Skud.Temperature.{Conditions, Hysteresis}

  test "the lower condition requests heating from either demand state" do
    for current_state <- [:heating, :not_heating] do
      assert Hysteresis.transition(%{
               current_state: current_state,
               temperature_condition: :at_or_below_lower
             }) == :heating
    end
  end

  test "the upper condition stops heating from either demand state" do
    for current_state <- [:heating, :not_heating] do
      assert Hysteresis.transition(%{
               current_state: current_state,
               temperature_condition: :at_or_above_upper
             }) == :not_heating
    end
  end

  test "the deadband preserves either demand state" do
    for current_state <- [:heating, :not_heating] do
      assert Hysteresis.transition(%{
               current_state: current_state,
               temperature_condition: :within_deadband
             }) == current_state
    end
  end

  test "a temperature sequence carries demand through the deadband and switches at equality" do
    temperatures = [197.0, 197.0, 199.0, 201.0, 202.0, 203.0, 200.0, 198.0]

    demands =
      Enum.scan(temperatures, :not_heating, fn temperature_c, current_state ->
        condition = Conditions.classify(temperature_c, 198.0, 202.0)

        Hysteresis.transition(%{
          current_state: current_state,
          temperature_condition: condition
        })
      end)

    assert demands == [
             :heating,
             :heating,
             :heating,
             :heating,
             :not_heating,
             :not_heating,
             :not_heating,
             :heating
           ]
  end
end
