defmodule Skud.Output.Adapter do
  @moduledoc """
  Defines heater-command and heartbeat output operations.

  Initialize configured outputs inactive in `open/1`. Return an explicit error
  for unavailable required operations. Keep electrical polarity and
  pulse width inside the implementation. Bound every operation.

  A successful write confirms command acceptance, not physical heater state.
  Each heartbeat call emits one finite pulse and returns with the output inactive.
  Do not generate recurring pulses independently of the control runner.
  """

  @type handle() :: term()
  @type reason() :: term()
  @type command() :: :on | :off

  @callback open(map()) :: {:ok, handle()} | {:error, reason()}
  @callback set_heater(handle(), command()) :: :ok | {:error, reason()}
  @callback heartbeat(handle()) :: :ok | {:error, reason()}
  @callback close(handle()) :: :ok | {:error, reason()}
  @callback inhibit_reasons(handle()) :: [term()]
  @optional_callbacks inhibit_reasons: 1
end
