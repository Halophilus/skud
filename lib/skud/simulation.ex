defmodule Skud.Simulation do
  @moduledoc """
  Runs the control runtime with independently controlled simulated inputs.

  Start under `Skud.Supervisor` with `start/0`. Set temperature, raw ADC codes,
  read errors, and output results through this module. Settings persist until
  changed. Changes take effect when the corresponding adapter next reads them.

  Use synthetic limits of 198/202 degrees C and synthetic current calibration
  of 2000 offset codes and 0.01 A/code. These are simulation settings only.
  Start idle. Use the controller's start and stop APIs to request heating.

  Restart the runtime if simulator state is lost. Stop the runtime before the
  simulator state during orderly shutdown. No hardware adapters are selected.

  Suspend acquisition with `pause_sensor/1` to test missing updates without
  reporting a read error. Resume with `resume_sensor/1`. The sensor process stays
  alive. Cached feedback remains usable until its freshness limit expires.
  """
  use Supervisor

  alias Skud.Simulation.{CurrentAdapter, OutputAdapter, State, TemperatureAdapter}

  def start, do: Supervisor.start_child(Skud.Supervisor, {__MODULE__, []})

  def stop do
    with :ok <- Supervisor.terminate_child(Skud.Supervisor, __MODULE__) do
      Supervisor.delete_child(Skud.Supervisor, __MODULE__)
    end
  end

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  defdelegate set_temperature(value), to: State
  defdelegate set_current_codes(codes), to: State
  defdelegate set_current_error(reason), to: State
  defdelegate set_output_result(operation, result), to: State

  def pause_sensor(sensor), do: control_sensor(sensor, :suspend)
  def resume_sensor(sensor), do: control_sensor(sensor, :resume)

  def status do
    %{
      simulation: State.status(),
      decision: Skud.Controller.decision(Skud.Controller),
      output: Skud.Output.Runner.status(Skud.Output.Runner)
    }
  end

  @impl true
  def init(opts) do
    runtime = [
      controller: [
        lower_c: 198.0,
        upper_c: 202.0,
        current_feedback: %{
          calibration: %{zero_offset_code: 2000, amps_per_code: 0.01},
          samples_per_window: 4,
          max_window_duration_ms: 1000,
          max_age_ms: 2000
        }
      ],
      temperature: [adapter: TemperatureAdapter, sample_interval_ms: 100],
      current: [adapter: CurrentAdapter, retry_interval_ms: 100],
      output: [
        adapter: OutputAdapter,
        cycle_interval_ms: Keyword.get(opts, :cycle_interval_ms, 100),
        max_cycle_duration_ms: 500
      ]
    ]

    Supervisor.init([{State, []}, {Skud.Runtime, runtime}], strategy: :rest_for_one)
  end

  defp control_sensor(:temperature, operation),
    do: control_acquisition(Skud.Temperature.Acquisition, operation)

  defp control_sensor(:current, operation),
    do: control_acquisition(Skud.Current.Acquisition, operation)

  defp control_sensor(_sensor, _operation), do: {:error, :invalid_sensor}

  defp control_acquisition(module, operation) do
    # Resolve through the simulator's own tree. Do not suspend a hardware runtime
    # merely because its acquisition process has the same registered name.
    with simulation when is_pid(simulation) <- Process.whereis(__MODULE__),
         {Skud.Runtime, runtime, :supervisor, _modules} when is_pid(runtime) <-
           List.keyfind(Supervisor.which_children(simulation), Skud.Runtime, 0),
         {^module, acquisition, :worker, _modules} when is_pid(acquisition) <-
           List.keyfind(Supervisor.which_children(runtime), module, 0) do
      apply(:sys, operation, [acquisition, 1000])
    else
      _unavailable -> {:error, :simulation_sensor_unavailable}
    end
  catch
    :exit, reason -> {:error, {:sensor_control_failed, reason}}
  end
end
