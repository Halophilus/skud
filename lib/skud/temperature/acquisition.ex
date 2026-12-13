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
    attempt_open(state)
  end

  @impl true
  def handle_info(:retry_open, state) do
    attempt_open(state)
  end

  defp attempt_open(state) do
    state = %{state | attempts: state.attempts + 1}
    adapter = state.adapter

    case adapter.open(state.adapter_options) do
      {:ok, handle} ->
        new_state = %{
          state
          | handle: handle,
            status: :ready,
            attempts: 0,
            last_error: nil
        }

        {:noreply, new_state}

      {:error, reason} ->
        if state.attempts < state.max_attempts do
          Process.send_after(self(), :retry_open, state.retry_interval_ms)
          {:noreply, %{state | status: :waiting_to_retry, last_error: reason}}
        else
          {:noreply, %{state | status: :unavailable, last_error: reason}}
        end
    end
  end
end
