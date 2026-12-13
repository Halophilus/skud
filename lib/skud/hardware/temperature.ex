defmodule Skud.Hardware.Temperature do
  @moduledoc """
  Behaviour for reading temperature from a sensor.
  """

  @type handle() :: term()
  @type reason() :: term()
  @type temperature() :: float()
  @type options() :: map()

  @callback open(options()) :: {:ok, handle()} | {:error, reason()}
  @callback read(handle()) :: {:ok, temperature()} | {:error, reason()}
  @callback close(handle()) :: :ok
end
