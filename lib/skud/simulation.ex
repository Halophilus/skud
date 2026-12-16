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
end
