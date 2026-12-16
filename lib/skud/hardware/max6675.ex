defmodule Skud.Hardware.MAX6675 do
  @moduledoc """
  Reads a MAX6675 through Circuits.SPI.

  Require `bus`, such as a name returned by `Circuits.SPI.bus_names/0`.
  Use mode 0, 8-bit words, MSB first, and a default clock of 500 kHz.
  Optional `speed_hz` must not exceed 4.3 MHz. Tests can supply `spi_module`.

  Wait 250 ms before each transfer, including the first. Conversion requires
  up to 220 ms with chip select high. Require exclusive access to this device.
  Do not reuse a frame to establish freshness. Each read clocks 16 bits in one
  transfer. The acquisition process owns scheduling and the SPI handle.

  Return degrees C from 0.0 to 1023.75. Reject open thermocouples and malformed
  frames. A valid frame does not prove correct wiring or sensor accuracy.

  Reference: https://www.analog.com/media/en/technical-documentation/data-sheets/max6675.pdf
  """
  @behaviour Skud.Temperature.Adapter

  @conversion_wait_ms 250
  @maximum_speed_hz 4_300_000

  @impl true
  def open(options) when is_map(options) do
    bus_name = Map.get(options, :bus)
    speed_hz = Map.get(options, :speed_hz, 500_000)
    spi = Map.get(options, :spi_module, Circuits.SPI)

    cond do
      not (is_binary(bus_name) and byte_size(bus_name) > 0 and is_integer(speed_hz) and
             speed_hz > 0 and speed_hz <= @maximum_speed_hz and is_atom(spi) and
               not is_nil(spi)) ->
        {:error, :invalid_options}

      not spi_available?(spi) ->
        {:error, :spi_unavailable}

      true ->
        with {:ok, bus} <-
               spi.open(bus_name,
                 mode: 0,
                 bits_per_word: 8,
                 lsb_first: false,
                 speed_hz: speed_hz
               ) do
          {:ok, %{spi: spi, bus: bus}}
        end
    end
  end

  def open(_options), do: {:error, :invalid_options}

  @impl true
  def read(%{spi: spi, bus: bus}) do
    Process.sleep(@conversion_wait_ms)

    with {:ok, frame} <- spi.transfer(bus, <<0, 0>>) do
      decode(frame)
    end
  end

  @impl true
  def close(%{spi: spi, bus: bus}), do: spi.close(bus)

  @doc "Decodes a two-byte, MSB-first MAX6675 frame. D0 is high impedance and ignored."
  @spec decode(term()) :: {:ok, float()} | {:error, :open_circuit | :invalid_frame}
  def decode(<<0::1, temperature::12, 0::1, 0::1, _unused::1>>),
    do: {:ok, temperature * 0.25}

  def decode(<<0::1, _temperature::12, 1::1, 0::1, _unused::1>>),
    do: {:error, :open_circuit}

  def decode(_frame), do: {:error, :invalid_frame}

  defp spi_available?(spi) do
    Code.ensure_loaded?(spi) and function_exported?(spi, :open, 2) and
      function_exported?(spi, :transfer, 2) and function_exported?(spi, :close, 1)
  end
end
