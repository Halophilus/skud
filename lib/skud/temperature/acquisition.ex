defmodule Skud.Temperature.Acquisition do
  @moduledoc """
  GenServer that handles temperature acquisition from a sensor and stores the last read value in its state.
  """
  use GenServer

  @default_max_attempts 3
  @default_retry_interval_ms 1000

@impl true
def init(opts) do
  initial_state = %{
    adapter: Keyword.fetch!(opts, :adapter),
    adapter_options: Keyword.get(opts, :adapter_options, %{}),
    status: :opening,
    handle: nil,
    attempts: 0,
    max_attempts: Keyword.get(opts, :max_attempts, @default_max_attempts),
    retry_interval_ms: Keyword.get(opts, :retry_interval_ms, @default_retry_interval_ms),
    last_error: nil
  }

  {:ok, initial_state, {:continue, :open}}
end

def start_link(opts) do
  GenServer.start_link(__MODULE__, opts)
end

@impl true
def handle_continue(:open, state) do

end

end
