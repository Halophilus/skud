defmodule Skud.Simulation.TemperatureAdapter do
  @moduledoc "Reads the controlled temperature result."
  @behaviour Skud.Temperature.Adapter

  @impl true
  def open(options), do: Skud.Simulation.State.open(options)

  @impl true
  def read(handle), do: Skud.Simulation.State.read_temperature(handle)

  @impl true
  def close(_handle), do: :ok
end
