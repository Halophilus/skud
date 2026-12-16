defmodule Skud.Monitor do
  @moduledoc """
  Prints changed device snapshots to the attached IEx console.

  Each caller owns an independent monitor. Reattaching replaces that caller's
  monitor. Detach stops it. Loss of the caller, console, or output device also
  stops it. No monitor is added to the control supervision tree.

  Poll status with bounded calls. Print an initial snapshot, then print only
  when selected fields change. Exclude observation times, timers, handles,
  raw ADC codes, and cycle reports. Do not request control decisions or log
  snapshots through Logger. Changes between polls can be missed.

  Options: `controller` (Skud.Controller), `output` (Skud.Output.Runner),
  `interval_ms` (1000), `timeout_ms` (100), and `io` (current group leader).
  Process references must be local PIDs or registered names. Resolve names
  each poll so a replacement process can be discovered.
  """
  use GenServer

  alias Skud.ProcessReference

  @client_key {__MODULE__, :client}
  @option_keys [:controller, :output, :indicators, :interval_ms, :timeout_ms, :io]

  @doc "Starts a changed-state display for this console. Returns its process PID."
  @spec attach(keyword()) :: {:ok, pid()} | {:error, term()}
  def attach(opts \\ []) do
    with {:ok, config} <- configuration(opts) do
      detach()

      case GenServer.start(__MODULE__, config) do
        {:ok, pid} = result ->
          Process.put(@client_key, pid)
          result

        error ->
          error
      end
    end
  end

  @doc "Stops this caller's display. Repeated calls are safe."
  @spec detach() :: :ok
  def detach do
    case Process.delete(@client_key) do
      nil -> :ok
      pid -> stop_client(pid)
    end
  end

  @impl GenServer
  def init(config) do
    refs =
      [config.owner, config.console, config.io]
      |> Enum.uniq()
      |> Enum.map(&Process.monitor/1)

    send(self(), :poll)
    {:ok, Map.merge(config, %{monitors: refs, last_snapshot: nil})}
  end

  @impl GenServer
  def handle_info(:poll, state) do
    snapshot = %{
      controller: read_status(state.controller, state.timeout_ms, &controller_snapshot/1),
      output: read_status(state.output, state.timeout_ms, &output_snapshot/1),
      indicators:
        read_status(
          state.indicators,
          state.timeout_ms,
          &Map.take(&1, [:running, :fault, :fault_reasons, :errors])
        )
    }

    if snapshot != state.last_snapshot do
      timestamp = DateTime.utc_now() |> DateTime.to_iso8601()
      IO.puts(state.io, "#{timestamp} [Skud] #{inspect(snapshot, limit: :infinity)}")
    end

    Process.send_after(self(), :poll, state.interval_ms)
    {:noreply, %{state | last_snapshot: snapshot}}
  rescue
    _error in [ErlangError, ArgumentError] -> {:stop, :normal, state}
  catch
    :exit, _reason -> {:stop, :normal, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    if ref in state.monitors, do: {:stop, :normal, state}, else: {:noreply, state}
  end

  defp configuration(opts) do
    if is_list(opts) and Keyword.keyword?(opts) and
         Enum.all?(Keyword.keys(opts), &(&1 in @option_keys)) do
      config = %{
        owner: self(),
        console: Process.group_leader(),
        io: Keyword.get(opts, :io, Process.group_leader()),
        controller: Keyword.get(opts, :controller, Skud.Controller),
        output: Keyword.get(opts, :output, Skud.Output.Runner),
        indicators: Keyword.get(opts, :indicators, Skud.Indicators),
        interval_ms: Keyword.get(opts, :interval_ms, 1000),
        timeout_ms: Keyword.get(opts, :timeout_ms, 100)
      }

      if ProcessReference.valid?(config.controller) and ProcessReference.valid?(config.output) and
           ProcessReference.valid?(config.indicators) and
           is_integer(config.interval_ms) and config.interval_ms > 0 and
           is_integer(config.timeout_ms) and config.timeout_ms > 0 and
           is_pid(config.io) do
        {:ok, config}
      else
        {:error, :invalid_options}
      end
    else
      {:error, :invalid_options}
    end
  end

  defp stop_client(pid) do
    GenServer.stop(pid, :normal, 1000)
  catch
    :exit, _reason ->
      Process.exit(pid, :kill)
      :ok
  end

  defp read_status(reference, timeout_ms, project) do
    case ProcessReference.resolve(reference) do
      nil ->
        :unavailable

      pid ->
        case GenServer.call(pid, :status, timeout_ms) do
          state when is_map(state) -> project.(state)
          _unexpected -> :unavailable
        end
    end
  catch
    :exit, {:timeout, _call} -> :timeout
    :exit, _reason -> :unavailable
  end

  defp controller_snapshot(state) do
    current = Map.get(state, :current_feedback, %{})

    state
    |> Map.take([
      :operating_state,
      :current_feedback_required,
      :last_temperature_c,
      :lower_c,
      :upper_c,
      :temperature_condition,
      :demand,
      :temperature_freshness,
      :temperature_error,
      :inhibiting_alarms
    ])
    |> Map.put(:current_feedback, %{
      freshness: current[:freshness],
      error: current[:error],
      current_rms_a: get_in(current, [:last_measurement, :current_rms_a])
    })
  end

  defp output_snapshot(state),
    do:
      Map.take(state, [
        :last_command,
        :fault_latched,
        :failed_cycles,
        :last_error,
        :adapter_inhibit_reasons
      ])
end
