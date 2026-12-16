defmodule Skud.Hardware.DigitalOutput do
  @moduledoc """
  Owns one active-high or active-low digital output through Circuits.GPIO.

  Require explicit `pin` and `active_value`. Open inactive without taking over
  busy lines. `set/2` maps logical ON/OFF to electrical levels. Close attempts
  OFF and releases the line, preserving operation and cleanup failures.
  The caller serializes access and supplies retry policy. External circuitry
  must define the inactive state during boot, release, and power loss.
  """

  @type pin :: non_neg_integer() | String.t() | {String.t(), non_neg_integer() | String.t()}
  @type handle :: %{gpio: module(), line: term(), active_value: 0 | 1}

  @spec open(map()) :: {:ok, handle()} | {:error, term()}
  def open(options) when is_map(options) do
    pin = Map.get(options, :pin)
    active_value = Map.get(options, :active_value)
    gpio = Map.get(options, :gpio_module, Circuits.GPIO)

    cond do
      not valid_pin?(pin) or active_value not in [0, 1] or
        not is_atom(gpio) or gpio in [nil, true, false] ->
        {:error, :invalid_options}

      not gpio_available?(gpio) ->
        {:error, :gpio_unavailable}

      true ->
        case invoke(gpio, :open, [
               pin,
               :output,
               [initial_value: 1 - active_value, on_busy: :error]
             ]) do
          {:ok, line} -> {:ok, %{gpio: gpio, line: line, active_value: active_value}}
          {:error, reason} -> {:error, reason}
          other -> {:error, {:invalid_gpio_result, :open, other}}
        end
    end
  end

  def open(_options), do: {:error, :invalid_options}

  @spec set(handle(), :on | :off) :: :ok | {:error, term()}
  def set(%{gpio: gpio, line: line, active_value: active_value}, command)
      when command in [:on, :off] and active_value in [0, 1] do
    value = if command == :on, do: active_value, else: 1 - active_value
    operation(gpio, :write, [line, value])
  end

  def set(_handle, _command), do: {:error, :invalid_command}

  @spec close(handle()) :: :ok | {:error, term()}
  def close(%{gpio: gpio, line: line} = handle) do
    off_result = set(handle, :off)
    close_result = operation(gpio, :close, [line])

    case {off_result, close_result} do
      {:ok, :ok} ->
        :ok

      {{:error, reason}, :ok} ->
        {:error, {:off_failed, reason}}

      {:ok, {:error, reason}} ->
        {:error, {:close_failed, reason}}

      {{:error, off_reason}, {:error, close_reason}} ->
        {:error, {:off_and_close_failed, off_reason, close_reason}}
    end
  end

  defp operation(gpio, function, args) do
    case invoke(gpio, function, args) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
      other -> {:error, {:invalid_gpio_result, function, other}}
    end
  end

  defp invoke(gpio, function, args) do
    apply(gpio, function, args)
  rescue
    error -> {:error, {:gpio_exception, function, error}}
  catch
    kind, reason -> {:error, {:gpio_failure, function, kind, reason}}
  end

  defp gpio_available?(gpio) do
    Code.ensure_loaded?(gpio) and function_exported?(gpio, :open, 3) and
      function_exported?(gpio, :write, 2) and function_exported?(gpio, :close, 1)
  end

  defp valid_pin?(pin) when is_integer(pin), do: pin >= 0
  defp valid_pin?(pin) when is_binary(pin), do: byte_size(pin) > 0

  defp valid_pin?({controller, offset}) when is_binary(controller) and is_integer(offset),
    do: byte_size(controller) > 0 and offset >= 0

  defp valid_pin?({controller, label}) when is_binary(controller) and is_binary(label),
    do: byte_size(controller) > 0 and byte_size(label) > 0

  defp valid_pin?(_pin), do: false
end
