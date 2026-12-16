defmodule Skud.TestSupport.Hardware.RecordingSPI do
  @moduledoc "Records SPI options and transfers. Supplies scripted raw frames."

  def open("missing-spi", _options), do: {:error, :enoent}

  def open(bus_name, options) do
    Agent.start_link(fn ->
      %{
        bus_name: bus_name,
        options: options,
        results: [{:ok, <<0x03, 0x20>>}],
        transfers: []
      }
    end)
  end

  def transfer(bus, bytes) do
    Agent.get_and_update(bus, fn state ->
      {result, remaining} =
        case state.results do
          [next | remaining] -> {next, remaining}
          [] -> {{:error, :script_exhausted}, []}
        end

      transfer = %{bytes: bytes, at_ms: System.monotonic_time(:millisecond)}
      {result, %{state | results: remaining, transfers: state.transfers ++ [transfer]}}
    end)
  end

  def close(bus), do: Agent.stop(bus)
end
