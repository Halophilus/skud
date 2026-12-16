defmodule Skud.Simulation.CurrentAdapter do
  @moduledoc """
  Generates paced conversions from the controlled repeating ADC waveform.

  Each read generates one synthetic conversion. Equal values can represent
  separate conversions. Delay the acquisition caller, not the shared state.
  Conversion interval defaults to 10 ms. No ADC or AC sampling model is used.
  """
  @behaviour Skud.Current.Adapter

  @impl true
  def open(options) do
    interval = Map.get(options, :conversion_interval_ms, 10)

    if is_integer(interval) and interval > 0 do
      with {:ok, source} <- Skud.Simulation.State.open(options) do
        {:ok, %{source: source, conversion_interval_ms: interval}}
      end
    else
      {:error, :invalid_conversion_interval}
    end
  end

  @impl true
  def read(handle) do
    Process.sleep(handle.conversion_interval_ms)
    Skud.Simulation.State.read_current(handle.source)
  end

  @impl true
  def close(_handle), do: :ok
end
