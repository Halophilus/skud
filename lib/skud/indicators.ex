defmodule Skud.Indicators do
  @moduledoc """
  Owns the running and fault LEDs without controlling the heater.

  Running follows the controller's operating request, including deadband pauses
  and inhibited running states. Fault covers heating inhibitors other than idle,
  output failures, missing processes, and output configuration faults.

  Poll refreshed control status and output status with bounded calls. Start a
  fault indication ON, then toggle every `flash_interval_ms` (default 1000).
  Clear it immediately on recovery. Cancel and invalidate the flash timer on
  recovery so stale messages cannot change the LED. GPIO write failures are
  reported separately and retried on subsequent updates.
  """
  use GenServer
  require Logger

  alias Skud.Controller
  alias Skud.Hardware.DigitalOutput
  alias Skud.ProcessReference

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    state = %{
      controller: Keyword.get(opts, :controller, Controller),
      output: Keyword.get(opts, :output, Skud.Output.Runner),
      poll_interval_ms: Keyword.get(opts, :poll_interval_ms, 250),
      timeout_ms: Keyword.get(opts, :timeout_ms, 100),
      flash_interval_ms: Keyword.get(opts, :flash_interval_ms, 1000),
      running: false,
      fault: false,
      fault_reasons: [],
      phase: false,
      flash_token: nil,
      flash_timer: nil,
      applied: %{running: :off, fault: :off},
      errors: %{}
    }

    running_opts = Keyword.get(opts, :running)
    fault_opts = Keyword.get(opts, :fault)

    if valid_options?(state, running_opts, fault_opts) do
      with {:ok, running_line} <- DigitalOutput.open(running_opts) do
        case DigitalOutput.open(fault_opts) do
          {:ok, fault_line} ->
            {:ok, Map.merge(state, %{running_line: running_line, fault_line: fault_line}),
             {:continue, :refresh}}

          {:error, reason} ->
            cleanup = DigitalOutput.close(running_line)
            {:stop, {:fault_led_open_failed, reason, cleanup}}
        end
      else
        {:error, reason} -> {:stop, {:running_led_open_failed, reason}}
      end
    else
      {:stop, :invalid_options}
    end
  end

  @impl true
  def handle_continue(:refresh, state) do
    state = refresh(state)
    Process.send_after(self(), :refresh, state.poll_interval_ms)
    {:noreply, state}
  end

  @impl true
  def handle_call(:status, _from, state), do: {:reply, state, state}

  @impl true
  def handle_info(:refresh, state) do
    state = refresh(state)
    Process.send_after(self(), :refresh, state.poll_interval_ms)
    {:noreply, state}
  end

  def handle_info({:flash, token}, %{flash_token: token, fault: true} = state) do
    state = %{state | phase: not state.phase} |> apply_outputs() |> schedule_flash()
    {:noreply, state}
  end

  def handle_info({:flash, _stale_token}, state), do: {:noreply, state}
  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, {:gpio_exit, reason}, state}

  @impl true
  def terminate(_reason, state) do
    for {role, line} <- [running: state.running_line, fault: state.fault_line] do
      case DigitalOutput.close(line) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning("Indicator GPIO cleanup failed",
            indicator: role,
            reason: inspect(reason)
          )
      end
    end

    :ok
  end

  defp refresh(state) do
    {running, controller_faults} = controller_status(state)
    faults = Enum.uniq(controller_faults ++ output_faults(state))

    state
    |> Map.put(:running, running)
    |> Map.put(:fault_reasons, faults)
    |> set_fault(faults != [])
    |> apply_outputs()
  end

  defp controller_status(state) do
    case Controller.control_status(state.controller, state.timeout_ms) do
      {:ok, %{operating_state: mode, inhibit_reasons: reasons}} ->
        {mode != :idle, Enum.reject(reasons, &(&1 == :not_running))}

      _invalid ->
        {false, [:controller_unavailable]}
    end
  catch
    :exit, _reason -> {false, [:controller_unavailable]}
  end

  defp output_faults(state) do
    case ProcessReference.resolve(state.output) do
      nil ->
        [:output_unavailable]

      pid ->
        output = GenServer.call(pid, :status, state.timeout_ms)

        Enum.concat([
          Map.get(output, :adapter_inhibit_reasons, []),
          if(output.fault_latched, do: [:output_fault_latched], else: []),
          if(output.last_error, do: [{:output_error, output.last_error}], else: []),
          if(output.off_required, do: [:output_off_unconfirmed], else: [])
        ])
    end
  rescue
    _error -> [:output_unavailable]
  catch
    :exit, _reason -> [:output_unavailable]
  end

  defp set_fault(%{fault: false} = state, true) do
    %{state | fault: true, phase: true, flash_token: make_ref()} |> schedule_flash()
  end

  defp set_fault(%{fault: true} = state, false) do
    if state.flash_timer, do: Process.cancel_timer(state.flash_timer)
    %{state | fault: false, phase: false, flash_token: nil, flash_timer: nil}
  end

  defp set_fault(state, _fault), do: state

  defp schedule_flash(state) do
    timer = Process.send_after(self(), {:flash, state.flash_token}, state.flash_interval_ms)
    %{state | flash_timer: timer}
  end

  defp apply_outputs(state) do
    state
    |> apply_line(:running, state.running_line, if(state.running, do: :on, else: :off))
    |> apply_line(:fault, state.fault_line, if(state.phase, do: :on, else: :off))
  end

  defp apply_line(state, role, line, command) do
    if state.applied[role] == command do
      state
    else
      case DigitalOutput.set(line, command) do
        :ok ->
          %{
            state
            | applied: Map.put(state.applied, role, command),
              errors: Map.delete(state.errors, role)
          }

        {:error, reason} ->
          if state.errors[role] != reason do
            Logger.warning("Indicator GPIO write failed",
              indicator: role,
              reason: inspect(reason)
            )
          end

          %{
            state
            | applied: Map.put(state.applied, role, nil),
              errors: Map.put(state.errors, role, reason)
          }
      end
    end
  end

  defp valid_options?(state, running, fault) do
    ProcessReference.valid?(state.controller) and ProcessReference.valid?(state.output) and
      Enum.all?(
        [state.poll_interval_ms, state.timeout_ms, state.flash_interval_ms],
        &(is_integer(&1) and &1 > 0)
      ) and
      is_map(running) and is_map(fault) and Map.has_key?(running, :pin) and
      Map.has_key?(fault, :pin) and running.pin != fault.pin
  end
end
