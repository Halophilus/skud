defmodule Skud.Simulation.OutputAdapter do
  @moduledoc "Records accepted heater commands and successful logical heartbeat pulses."
  @behaviour Skud.Output.Adapter

  @impl true
  def open(options) do
    with {:ok, source} <- Skud.Simulation.State.open(options),
         :ok <- Skud.Simulation.State.open_output(source) do
      {:ok, source}
    end
  end

  @impl true
  def set_heater(handle, command), do: Skud.Simulation.State.set_heater(handle, command)

  @impl true
  def heartbeat(handle), do: Skud.Simulation.State.heartbeat(handle)

  @impl true
  def close(handle) do
    Skud.Simulation.State.set_heater(handle, :off)
    :ok
  end
end
