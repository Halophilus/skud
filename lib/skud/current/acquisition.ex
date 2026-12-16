defmodule Skud.Current.Acquisition do
  @moduledoc """
  Collects raw ADC codes into bounded windows.

  Register under this module by default. Override `name` or use `nil` in tests.
  The consumer defaults to `Skud.Controller`. Resolve named consumers on each
  publication. Discard undeliverable updates and continue sampling.

  Require `adapter`, `samples_per_window`, and
  `max_window_duration_ms` startup options. Pass `adapter_options` to the source.
  Opening attempts default to three, with a 1000 ms retry interval.

  Send `{:current_window, source_pid, result, timing}` to the consumer.
  Successful results contain ordered codes. Errors contain no partial codes.
  Timing includes window start, response time, duration, and accepted sample count.

  Start successful windows consecutively. Wait for the retry interval after a
  failed window. Stop automatic opening attempts when their budget is exhausted.

  The window deadline is checked between reads and after each read. The adapter
  must bound each read; a window timer cannot interrupt a blocked adapter call.
  """
  use GenServer
  require Logger

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def status(server), do: GenServer.call(server, :status)

  @impl true
  def init(opts) do
    state = %{
      adapter: Keyword.get(opts, :adapter),
      adapter_options: Keyword.get(opts, :adapter_options, %{}),
      consumer: Keyword.get(opts, :consumer, Skud.Controller),
      samples_per_window: Keyword.get(opts, :samples_per_window),
      max_window_duration_ms: Keyword.get(opts, :max_window_duration_ms),
      max_attempts: Keyword.get(opts, :max_attempts, 3),
      retry_interval_ms: Keyword.get(opts, :retry_interval_ms, 1000),
      status: :opening,
      handle: nil,
      attempts: 0,
      samples_rev: [],
      sample_count: 0,
      window_started_at_ms: nil,
      window_token: nil,
      window_timer: nil,
      last_error: nil
    }

    if valid_options?(state) do
      Process.flag(:trap_exit, true)
      {:ok, state, {:continue, :open}}
    else
      {:stop, :invalid_options}
    end
  end

  @impl true
  def handle_call(:status, _from, state), do: {:reply, state, state}

  @impl true
  def handle_continue(:open, state), do: attempt_open(state)

  @impl true
  def handle_info(:retry_open, %{status: :waiting_to_retry} = state),
    do: attempt_open(state)

  def handle_info(:retry_open, state), do: {:noreply, state}

  def handle_info(:begin_window, %{status: :waiting_for_window} = state) do
    token = make_ref()

    state = %{
      state
      | status: :collecting,
        samples_rev: [],
        sample_count: 0,
        window_started_at_ms: now_ms(),
        window_token: token,
        window_timer:
          Process.send_after(self(), {:window_timeout, token}, state.max_window_duration_ms + 1)
    }

    send(self(), {:sample, token})
    {:noreply, state}
  end

  def handle_info(:begin_window, state), do: {:noreply, state}

  def handle_info({:sample, token}, %{status: :collecting, window_token: token} = state) do
    if expired?(state, now_ms()) do
      finish_window(state, {:error, :window_timeout}, now_ms())
    else
      result = state.adapter.read(state.handle)
      responded_at_ms = now_ms()

      if expired?(state, responded_at_ms) do
        finish_window(state, {:error, :window_timeout}, responded_at_ms)
      else
        accept_result(result, state, responded_at_ms)
      end
    end
  end

  def handle_info({:sample, _token}, state), do: {:noreply, state}

  def handle_info({:window_timeout, token}, %{status: :collecting, window_token: token} = state) do
    now = now_ms()

    if expired?(state, now) do
      finish_window(state, {:error, :window_timeout}, now)
    else
      remaining_ms = state.max_window_duration_ms - (now - state.window_started_at_ms) + 1
      timer = Process.send_after(self(), {:window_timeout, token}, remaining_ms)
      {:noreply, %{state | window_timer: timer}}
    end
  end

  def handle_info({:window_timeout, _token}, state), do: {:noreply, state}

  def handle_info({:EXIT, _source, reason}, state) do
    {:stop, {:adapter_exit, reason}, state}
  end

  @impl true
  def terminate(_reason, %{handle: nil}), do: :ok

  def terminate(_reason, state) do
    try do
      state.adapter.close(state.handle)
    catch
      kind, reason ->
        Logger.warning("Current source cleanup failed", reason: inspect({kind, reason}))
        :ok
    end
  end

  defp attempt_open(state) do
    state = %{state | attempts: state.attempts + 1}

    case state.adapter.open(state.adapter_options) do
      {:ok, handle} ->
        send(self(), :begin_window)

        {:noreply,
         %{state | handle: handle, status: :waiting_for_window, attempts: 0, last_error: nil}}

      {:error, reason} ->
        if state.attempts < state.max_attempts do
          Process.send_after(self(), :retry_open, state.retry_interval_ms)
          {:noreply, %{state | status: :waiting_to_retry, last_error: reason}}
        else
          {:noreply, %{state | status: :unavailable, last_error: reason}}
        end
    end
  end

  defp accept_result({:ok, code}, state, responded_at_ms)
       when is_integer(code) and code >= -32_768 and code <= 32_767 do
    state = %{
      state
      | samples_rev: [code | state.samples_rev],
        sample_count: state.sample_count + 1
    }

    if state.sample_count == state.samples_per_window do
      finish_window(state, {:ok, Enum.reverse(state.samples_rev)}, responded_at_ms)
    else
      send(self(), {:sample, state.window_token})
      {:noreply, state}
    end
  end

  defp accept_result({:error, reason}, state, responded_at_ms),
    do: finish_window(state, {:error, reason}, responded_at_ms)

  defp accept_result(result, state, responded_at_ms),
    do: finish_window(state, {:error, {:invalid_read_result, result}}, responded_at_ms)

  defp finish_window(state, result, responded_at_ms) do
    Process.cancel_timer(state.window_timer)

    timing = %{
      window_started_at_ms: state.window_started_at_ms,
      responded_at_ms: responded_at_ms,
      duration_ms: responded_at_ms - state.window_started_at_ms,
      sample_count: state.sample_count
    }

    Skud.ProcessReference.deliver(state.consumer, {:current_window, self(), result, timing})

    error =
      case result do
        {:ok, _codes} ->
          send(self(), :begin_window)
          nil

        {:error, reason} ->
          Process.send_after(self(), :begin_window, state.retry_interval_ms)
          reason
      end

    {:noreply,
     %{
       state
       | status: :waiting_for_window,
         samples_rev: [],
         sample_count: 0,
         window_started_at_ms: nil,
         window_token: nil,
         window_timer: nil,
         last_error: error
     }}
  end

  defp expired?(state, now),
    do: now - state.window_started_at_ms > state.max_window_duration_ms

  defp valid_options?(state) do
    is_atom(state.adapter) and not is_nil(state.adapter) and is_map(state.adapter_options) and
      Skud.ProcessReference.valid?(state.consumer) and
      Enum.all?(
        [
          state.samples_per_window,
          state.max_window_duration_ms,
          state.max_attempts,
          state.retry_interval_ms
        ],
        &(is_integer(&1) and &1 > 0)
      )
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
end
