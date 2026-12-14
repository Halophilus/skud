defmodule Skud.Temperature.ConditionsTest do
  use ExUnit.Case, async: true

  alias Skud.Temperature.Conditions

  test "threshold equality belongs to the switching conditions" do
    assert Conditions.classify(197.0, 198.0, 202.0) == :at_or_below_lower
    assert Conditions.classify(198.0, 198.0, 202.0) == :at_or_below_lower
    assert Conditions.classify(199.0, 198.0, 202.0) == :within_deadband
    assert Conditions.classify(201.0, 198.0, 202.0) == :within_deadband
    assert Conditions.classify(202.0, 198.0, 202.0) == :at_or_above_upper
    assert Conditions.classify(203.0, 198.0, 202.0) == :at_or_above_upper
  end
end
