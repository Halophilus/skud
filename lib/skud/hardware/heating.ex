defmodule Skud.Hardware.Heating do

    @spec next_heating?(float(), float(), float(), boolean()) :: boolean()
    def next_heating?(temperature, lower, _upper, _previous)
        when temperature <= lower do
          true
        end
end
