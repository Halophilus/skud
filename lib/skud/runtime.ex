defmodule Skud.Runtime do
  @moduledoc """
  Supervises one controller, two acquisition processes, and the output runner.

  Require `controller`, `temperature`, `current`, and `output` keyword lists.
  Configure adapters in the acquisition and output lists. Configure calibration,
  window size, and window duration in `controller[:current_feedback]`. Use those
  window settings for current acquisition as well as controller validation.

  Fix child names to their modules. Connect dependents through `Skud.Controller`.
  Enable the controller's alarm bridge by default. Start the runner last so it
  stops first during orderly shutdown. Restart each child independently.

  Startup does not request heating. No hardware settings or limits are supplied
  by this supervisor.
  """
  use Supervisor

  alias Skud.Controller
  alias Skud.Current.Acquisition, as: CurrentAcquisition
  alias Skud.Output.Runner
  alias Skud.Temperature.Acquisition, as: TemperatureAcquisition

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    controller = Keyword.fetch!(opts, :controller)
    temperature = Keyword.fetch!(opts, :temperature)
    current = Keyword.fetch!(opts, :current)
    output = Keyword.fetch!(opts, :output)
    feedback = Keyword.fetch!(controller, :current_feedback)
    alarm_bridge = Keyword.get(controller, :alarm_bridge, %{})

    unless is_map(alarm_bridge) do
      raise ArgumentError, "runtime controller requires an alarm_bridge options map"
    end

    controller =
      controller
      |> Keyword.put(:name, Controller)
      |> Keyword.put(:alarm_bridge, alarm_bridge)

    temperature =
      temperature
      |> Keyword.put(:name, TemperatureAcquisition)
      |> Keyword.put(:consumer, Controller)

    current =
      current
      |> Keyword.put(:name, CurrentAcquisition)
      |> Keyword.put(:consumer, Controller)
      |> Keyword.put(:samples_per_window, Map.fetch!(feedback, :samples_per_window))
      |> Keyword.put(:max_window_duration_ms, Map.fetch!(feedback, :max_window_duration_ms))

    output =
      output
      |> Keyword.put(:name, Runner)
      |> Keyword.put(:controller, Controller)

    children = [
      {Controller, controller},
      {TemperatureAcquisition, temperature},
      {CurrentAcquisition, current},
      {Runner, output}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
