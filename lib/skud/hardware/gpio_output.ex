defmodule Skud.Hardware.GPIOOutput do
  @moduledoc """
  Implements heater commands and optional hardware heartbeat pulses.

  Require a `heater` map accepted by DigitalOutput.open/1. An optional
  `heartbeat` map also requires `pulse_width_ms` from 1 through 1000.
  Without heartbeat configuration, OFF works, while ON and heartbeat calls
  return `:heartbeat_not_configured`. No heartbeat success is simulated.
  """
  @behaviour Skud.Output.Adapter
  alias Skud.Hardware.DigitalOutput

  @impl true
  def open(%{heater: heater} = opts) do
    heartbeat = Map.get(opts, :heartbeat)

    if valid_heartbeat?(heartbeat) and distinct_pins?(heater, heartbeat) do
      with {:ok, heater_line} <- DigitalOutput.open(heater) do
        case open_heartbeat(heartbeat) do
          {:ok, heartbeat_line} ->
            {:ok, %{heater: heater_line, heartbeat: heartbeat_line}}

          {:error, reason} ->
            case DigitalOutput.close(heater_line) do
              :ok -> {:error, reason}
              {:error, cleanup} -> {:error, {:heartbeat_open_failed, reason, cleanup}}
            end
        end
      end
    else
      {:error, :invalid_options}
    end
  end

  def open(_opts), do: {:error, :invalid_options}

  @impl true
  def set_heater(%{heartbeat: nil}, :on), do: {:error, :heartbeat_not_configured}
  def set_heater(%{heater: heater}, command), do: DigitalOutput.set(heater, command)

  @impl true
  def inhibit_reasons(%{heartbeat: nil}), do: [:heartbeat_not_configured]
  def inhibit_reasons(_handle), do: []

  @impl true
  def heartbeat(%{heartbeat: nil}), do: {:error, :heartbeat_not_configured}

  def heartbeat(%{heartbeat: %{line: line, pulse_width_ms: width}}) do
    on_result = DigitalOutput.set(line, :on)
    if on_result == :ok, do: Process.sleep(width)
    off_result = DigitalOutput.set(line, :off)
    combine(on_result, off_result)
  end

  @impl true
  def close(%{heater: heater, heartbeat: heartbeat}) do
    heater_result = DigitalOutput.close(heater)
    heartbeat_result = if heartbeat, do: DigitalOutput.close(heartbeat.line), else: :ok
    combine(heater_result, heartbeat_result)
  end

  defp open_heartbeat(nil), do: {:ok, nil}

  defp open_heartbeat(opts) do
    with {:ok, line} <- DigitalOutput.open(opts),
         do: {:ok, %{line: line, pulse_width_ms: opts.pulse_width_ms}}
  end

  defp valid_heartbeat?(nil), do: true

  defp valid_heartbeat?(%{pulse_width_ms: width}),
    do: is_integer(width) and width in 1..1000

  defp valid_heartbeat?(_opts), do: false

  defp distinct_pins?(%{pin: heater}, %{pin: heartbeat}), do: heater != heartbeat
  defp distinct_pins?(%{pin: _heater}, nil), do: true
  defp distinct_pins?(_heater, _heartbeat), do: false

  defp combine(:ok, :ok), do: :ok
  defp combine({:error, reason}, :ok), do: {:error, reason}
  defp combine(:ok, {:error, reason}), do: {:error, reason}

  defp combine({:error, first}, {:error, second}),
    do: {:error, {:multiple_gpio_failures, first, second}}
end
