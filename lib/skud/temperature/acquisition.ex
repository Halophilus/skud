defmodule Skud.Temperature.Acquisition do
  @moduledoc """
  GenServer that handles temperature acquisition from a sensor and stores the last read value in its state.

  Register under this module by default. Override `name` or use `nil` in tests.
  The consumer defaults to `Skud.Controller`. Resolve named consumers on each
  publication. Discard undeliverable updates and continue sampling.
  """
  use GenServer
  require Logger

  @default_max_attempts 3
  @default_retry_interval_ms 1000
  @default_sample_interval_ms 1000

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    initial_state = %{
      adapter: Keyword.fetch!(opts, :adapter),
      adapter_options: Keyword.get(opts, :adapter_options, %{}),
      status: :opening,
      handle: nil,
      attempts: 0,
      max_attempts: Keyword.get(opts, :max_attempts, @default_max_attempts),
      retry_interval_ms: Keyword.get(opts, :retry_interval_ms, @default_retry_interval_ms),
      last_error: nil,
      sample_interval_ms: Keyword.get(opts, :sample_interval_ms, @default_sample_interval_ms),
      last_temperature: nil,
      last_read_attempt_ms: nil,
      last_response_at_ms: nil,
      last_read_time_ms: nil,
      consumer: Keyword.get(opts, :consumer, Skud.Controller)
    }

    {:ok, initial_state, {:continue, :open}}
  end

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def handle_continue(:open, state) do
    attempt_open(state)
  end

  @impl true
  def handle_info(:retry_open, state) do
    attempt_open(state)
  end

  def handle_info(:sample, %{status: :ready} = state) do
    state = %{state | last_read_attempt_ms: System.monotonic_time(:millisecond)}

    adapter = state.adapter
    handle = state.handle

    result = adapter.read(handle)
    responded_at_ms = System.monotonic_time(:millisecond)

    state = %{
      state
      | last_response_at_ms: responded_at_ms,
        last_read_time_ms: responded_at_ms - state.last_read_attempt_ms
    }

    Process.send_after(self(), :sample, state.sample_interval_ms)

    timing = %{
      read_started_at_ms: state.last_read_attempt_ms,
      responded_at_ms: state.last_response_at_ms,
      duration_ms: state.last_read_time_ms
    }

    Skud.ProcessReference.deliver(state.consumer, {:temperature_read, self(), result, timing})

    case result do
      {:ok, temperature} ->
        {:noreply, %{state | last_error: nil, last_temperature: temperature}}

      {:error, reason} ->
        {:noreply, %{state | last_error: reason}}
    end
  end

  def handle_info(:sample, state) do
    {:noreply, state}
  end

  def handle_info({:EXIT, _source, reason}, state),
    do: {:stop, {:adapter_exit, reason}, state}

  @impl true
  def terminate(_reason, %{handle: nil}), do: :ok

  def terminate(_reason, state) do
    try do
      state.adapter.close(state.handle)
    catch
      kind, reason ->
        Logger.warning("Temperature source cleanup failed", reason: inspect({kind, reason}))
        :ok
    end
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

        Kernel.send(self(), :sample)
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
