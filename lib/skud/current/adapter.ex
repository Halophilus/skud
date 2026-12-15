defmodule Skud.Current.Adapter do
  @moduledoc """
  Defines access to raw ADC samples for current measurement.

  Return signed conversion codes. Do not convert codes to volts or amperes.
  Retain the ADC configuration needed to interpret the codes.

  Each successful read must represent a newly completed conversion. Repeated
  reads of the same conversion register value do not establish freshness.
  Distinct conversions can produce equal codes.
  """

  @type options() :: map()
  @type handle() :: term()
  @type reason() :: term()
  @type raw_code() :: -32_768..32_767

  @doc "Opens and configures the ADC source."
  @callback open(options()) :: {:ok, handle()} | {:error, reason()}

  @doc """
  Reads one new conversion as a signed 16-bit integer.

  Return an error if no new conversion is available within the configured timeout.
  """
  @callback read(handle()) :: {:ok, raw_code()} | {:error, reason()}

  @doc "Releases the ADC source."
  @callback close(handle()) :: :ok
end
