defmodule Skud.Output.Runner do
  @moduledoc """
  Owns output access and executes periodic control cycles.

  Register under this module by default. Override `name` or use `nil` in tests.
  The controller defaults to `Skud.Controller`. Resolve it at the start of each
  cycle and monitor its PID. Use that PID for both decision requests. Abandon
  the cycle if the registered identity changes. Attempt OFF, suppress the pulse,
  and discover the replacement on the next scheduled cycle. A PID reference
  can be used in tests, but cannot discover a replacement.

  Require `adapter`, `cycle_interval_ms`, and
  `max_cycle_duration_ms`. Optional settings are `adapter_options`,
  `controller_timeout_ms` (100 ms), and `max_failed_cycles` (3).

  Confirm OFF at startup. Query a decision, apply its effective command, and
  query again before emitting one eligible heartbeat. A changed decision forces
  OFF and suppresses the pulse. Failed cycles attempt OFF. Failures detected
  before the pulse suppress the heartbeat.

  Exhausting the failure budget latches a fault. Continue OFF cycles until a
  manual reset succeeds. A healthy OFF cycle can emit a heartbeat while latched.
  Only the timer handler schedules the next periodic cycle.

  Adapter calls cannot be interrupted by the cycle deadline. Implement bounded
  operations and an independent hardware timeout. Shutdown cleanup is best effort.
  """
  use GenServer
  require Logger

  alias Skud.Alarms.ControlCycleFault
  alias Skud.Controller
  alias Skud.ProcessReference

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def status(server), do: GenServer.call(server, :status)
  def run_cycle(server, timeout \\ 5000), do: GenServer.call(server, :run_cycle, timeout)
  def reset_fault(server), do: GenServer.call(server, :reset_fault)

  @impl true
  def init(opts) do
    state = %{
      controller: Keyword.get(opts, :controller, Controller),
      adapter: Keyword.get(opts, :adapter),
      adapter_options: Keyword.get(opts, :adapter_options, %{}),
      cycle_interval_ms: Keyword.get(opts, :cycle_interval_ms),
      max_cycle_duration_ms: Keyword.get(opts, :max_cycle_duration_ms),
      controller_timeout_ms: Keyword.get(opts, :controller_timeout_ms, 100),
      max_failed_cycles: Keyword.get(opts, :max_failed_cycles, 3),
      handle: nil,
      controller_pid: nil,
      controller_monitor: nil,
      controller_alive: false,
      last_command: nil,
      last_cycle: nil,
      last_error: nil,
      failed_cycles: 0,
      fault_latched: false,
      adapter_inhibit_reasons: [],
      off_required: true,
      cycle_token: nil
    }

    if valid_options?(state) do
      Process.flag(:trap_exit, true)
      alarm_id = {ControlCycleFault, state.controller}

      with {:ok, latched} <- existing_fault(alarm_id),
           {:ok, handle} <- state.adapter.open(state.adapter_options) do
        state =
          state
          |> Map.put(:handle, handle)
          |> Map.put(:fault_latched, latched)
          |> connect_controller()

        state = %{state | adapter_inhibit_reasons: adapter_inhibit_reasons(state)}

        {:ok, state, {:continue, :initialize}}
      else
        {:error, reason} -> {:stop, reason}
      end
    else
      {:stop, :invalid_options}
    end
  end

  @impl true
  def handle_continue(:initialize, state) do
    state =
      case write_heater(state, :off) do
        {:ok, updated} -> updated
        {:error, reason, updated} -> record_failure(updated, reason)
      end

    {:noreply, schedule_cycle(state)}
  end

  @impl true
  def handle_call(:status, _from, state), do: {:reply, state, state}

  def handle_call(:run_cycle, _from, state) do
    {reply, state} = execute_cycle(state)
    {:reply, reply, state}
  end

  def handle_call(:reset_fault, _from, state) do
    case write_heater(state, :off) do
      {:ok, updated} ->
        :alarm_handler.clear_alarm({ControlCycleFault, state.controller})
        {:reply, :ok, %{updated | fault_latched: false, failed_cycles: 0, last_error: nil}}

      {:error, reason, updated} ->
        {:reply, {:error, reason}, record_failure(updated, reason)}
    end
  end

  @impl true
  def handle_info({:cycle, token}, %{cycle_token: token} = state) do
    {_reply, state} = execute_cycle(state)
    {:noreply, schedule_cycle(state)}
  end

  def handle_info({:cycle, _token}, state), do: {:noreply, state}

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{controller_monitor: ref} = state) do
    state = disconnect_controller(state)
    {_, state} = abandon_cycle(state, {:controller_down, reason}, now_ms())
    {:noreply, state}
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:noreply, state}

  def handle_info({:EXIT, _source, reason}, state),
    do: {:stop, {:adapter_exit, reason}, state}

  @impl true
  def terminate(_reason, %{handle: nil}), do: :ok

  def terminate(_reason, state) do
    for {operation, args} <- [{:set_heater, [:off]}, {:close, []}] do
      case io_call(state, operation, args) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.error("Output cleanup failed", operation: operation, reason: inspect(reason))
      end
    end

    :ok
  end

  defp execute_cycle(state) do
    started = now_ms()
    state = connect_controller(state)

    forced_off =
      state.fault_latched or state.off_required or state.adapter_inhibit_reasons != []

    with {:ok, decision} <- request_decision(state, started),
         command = effective_command(decision, forced_off),
         {:ok, state} <- write_heater(state, command) do
      confirm_cycle(state, command, forced_off, started)
    else
      {:error, :controller_changed} -> abandon_cycle(state, :controller_changed, started)
      {:error, reason} -> fail_cycle(state, reason, started)
      {:error, reason, updated} -> fail_cycle(updated, reason, started)
    end
  end

  defp confirm_cycle(state, command, forced_off, started) do
    case request_decision(state, started) do
      {:ok, decision} ->
        cond do
          effective_command(decision, forced_off) != command ->
            case write_heater(state, :off) do
              {:ok, updated} ->
                report = cycle_report(:superseded, updated, started, false)
                {{:error, :decision_changed}, %{updated | last_cycle: report}}

              {:error, reason, updated} ->
                fail_cycle(updated, reason, started)
            end

          decision.heartbeat_eligible ->
            case io_call(state, :heartbeat, []) do
              :ok -> complete_cycle(state, started, true)
              {:error, reason} -> fail_cycle(state, {:heartbeat_failed, reason}, started)
            end

          true ->
            complete_cycle(state, started, false)
        end

      {:error, :controller_changed} ->
        abandon_cycle(state, :controller_changed, started)

      {:error, reason} ->
        fail_cycle(state, reason, started)
    end
  end

  defp abandon_cycle(state, reason, started) do
    state = disconnect_controller(state)

    case write_heater(state, :off) do
      {:ok, updated} ->
        report = cycle_report(:abandoned, updated, started, false)
        {{:error, reason}, %{updated | last_cycle: report, last_error: reason}}

      {:error, off_error, updated} ->
        fail_cycle(updated, off_error, started)
    end
  end

  defp complete_cycle(state, started, heartbeat_emitted) do
    if now_ms() - started > state.max_cycle_duration_ms do
      fail_cycle(state, :cycle_timeout, started, heartbeat_emitted)
    else
      report = cycle_report(:completed, state, started, heartbeat_emitted)
      {{:ok, report}, %{state | last_cycle: report, last_error: nil, failed_cycles: 0}}
    end
  end

  defp fail_cycle(state, reason, started, heartbeat_emitted \\ false) do
    state =
      case write_heater(state, :off) do
        {:ok, updated} -> updated
        {:error, _off_error, updated} -> %{updated | off_required: true}
      end

    state = record_failure(state, reason)
    report = cycle_report(:failed, state, started, heartbeat_emitted)
    {{:error, reason}, %{state | last_cycle: report}}
  end

  defp record_failure(state, reason) do
    count = min(state.failed_cycles + 1, state.max_failed_cycles)
    latched = state.fault_latched or count >= state.max_failed_cycles

    cond do
      not state.fault_latched and latched ->
        Logger.error("Control-cycle failure budget exhausted", reason: inspect(reason))
        :alarm_handler.set_alarm({{ControlCycleFault, state.controller}, reason})

      not state.fault_latched ->
        Logger.warning("Control cycle failed", reason: inspect(reason), failed_cycles: count)

      true ->
        :ok
    end

    %{state | failed_cycles: count, fault_latched: latched, last_error: reason}
  end

  defp write_heater(state, command) do
    case io_call(state, :set_heater, [command]) do
      :ok -> {:ok, %{state | last_command: command, off_required: false}}
      {:error, reason} -> {:error, {:heater_write_failed, command, reason}, state}
    end
  end

  defp request_decision(%{controller_alive: false}, _started),
    do: {:error, :controller_unavailable}

  defp request_decision(state, started) do
    remaining = state.max_cycle_duration_ms - (now_ms() - started)

    cond do
      not controller_matches?(state) ->
        {:error, :controller_changed}

      remaining <= 0 ->
        {:error, :cycle_timeout}

      true ->
        call_controller(state, started, remaining)
    end
  end

  defp call_controller(state, started, remaining) do
    try do
      response =
        Controller.decision(state.controller_pid, min(remaining, state.controller_timeout_ms))

      if controller_matches?(state) do
        case response do
          {:ok, %{heater_command: command, heartbeat_eligible: eligible} = decision}
          when command in [:on, :off] and is_boolean(eligible) ->
            if now_ms() - started < state.max_cycle_duration_ms,
              do: {:ok, decision},
              else: {:error, :cycle_timeout}

          {:error, reason} ->
            {:error, {:decision_failed, reason}}

          other ->
            {:error, {:invalid_decision, other}}
        end
      else
        {:error, :controller_changed}
      end
    catch
      :exit, reason ->
        if controller_matches?(state),
          do: {:error, {:controller_unavailable, reason}},
          else: {:error, :controller_changed}
    end
  end

  defp controller_matches?(state),
    do: ProcessReference.resolve(state.controller) == state.controller_pid

  defp connect_controller(state) do
    pid = ProcessReference.resolve(state.controller)

    if pid == state.controller_pid do
      state
    else
      state = disconnect_controller(state)

      if pid do
        %{
          state
          | controller_pid: pid,
            controller_monitor: Process.monitor(pid),
            controller_alive: true
        }
      else
        state
      end
    end
  end

  defp disconnect_controller(state) do
    if state.controller_monitor, do: Process.demonitor(state.controller_monitor, [:flush])
    %{state | controller_pid: nil, controller_monitor: nil, controller_alive: false}
  end

  defp effective_command(_decision, true), do: :off
  defp effective_command(decision, false), do: decision.heater_command

  defp adapter_inhibit_reasons(state) do
    if function_exported?(state.adapter, :inhibit_reasons, 1) do
      case state.adapter.inhibit_reasons(state.handle) do
        reasons when is_list(reasons) -> reasons
        _unexpected -> [:output_configuration_unknown]
      end
    else
      []
    end
  rescue
    _error -> [:output_configuration_unknown]
  catch
    _kind, _reason -> [:output_configuration_unknown]
  end

  defp io_call(state, operation, args) do
    try do
      case apply(state.adapter, operation, [state.handle | args]) do
        :ok -> :ok
        {:error, reason} -> {:error, reason}
        other -> {:error, {:invalid_adapter_response, operation, other}}
      end
    catch
      kind, reason -> {:error, {:adapter_failure, operation, kind, reason}}
    end
  end

  defp schedule_cycle(state) do
    token = make_ref()
    Process.send_after(self(), {:cycle, token}, state.cycle_interval_ms)
    %{state | cycle_token: token}
  end

  defp cycle_report(status, state, started, heartbeat_emitted) do
    completed = now_ms()

    %{
      status: status,
      heater_command: state.last_command,
      heartbeat_emitted: heartbeat_emitted,
      started_at_ms: started,
      completed_at_ms: completed,
      duration_ms: completed - started
    }
  end

  defp existing_fault(alarm_id) do
    try do
      Alarmist.managed_alarm_ids(100)
      {:ok, Alarmist.alarm_state(alarm_id) == :set}
    catch
      _kind, _reason -> {:error, :alarm_source_unavailable}
    end
  end

  defp valid_options?(state) do
    ProcessReference.valid?(state.controller) and is_atom(state.adapter) and
      not is_nil(state.adapter) and
      is_map(state.adapter_options) and
      Enum.all?(
        [
          state.cycle_interval_ms,
          state.max_cycle_duration_ms,
          state.controller_timeout_ms,
          state.max_failed_cycles
        ],
        &(is_integer(&1) and &1 > 0)
      )
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
end
