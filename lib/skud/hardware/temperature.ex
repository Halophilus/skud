defmodule Skud.Hardware.Temperature do
  @moduledoc """
  Behaviour for reading temperature from a sensor.
  """

  @callback open() :: {:ok, handle} || {:error, reason}
  @callback read(handle) :: {:ok, temperature_c} || {:error, reason}
  @callback close(handle) :: :ok
end
