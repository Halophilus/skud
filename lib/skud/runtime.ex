defmodule Skud.Runtime do
  @moduledoc """
  Supervises the controller and configured acquisition/output processes.

  Require `controller` and `temperature` keyword lists. Add `current` and
  `output` when their adapters are configured. Configure calibration, window
  size, and duration in `controller[:current_feedback]` when enabling current
  acquisition. Share those window settings with controller validation.

  Fix child names to their modules. Connect dependents through `Skud.Controller`.
  Enable the controller's alarm bridge by default. Start an enabled runner last
  so it stops first during orderly shutdown. Restart each child independently.

  Startup does not request heating. No hardware settings or limits are supplied
  by this supervisor.
  """
  use Supervisor

  alias Skud.Controller
  alias Skud.Current.Acquisition, as: CurrentAcquisition
  alias Skud.Output.Runner
  alias Skud.Indicators
  alias Skud.Temperature.Acquisition, as: TemperatureAcquisition

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    controller = Keyword.fetch!(opts, :controller)
    temperature = Keyword.fetch!(opts, :temperature)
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

    children = [
      {Controller, controller},
      {TemperatureAcquisition, temperature}
    ]

    children =
      children ++
        current_children(opts, controller) ++ output_children(opts) ++ indicator_children(opts)

    Supervisor.init(children, strategy: :one_for_one)
  end

  defp current_children(opts, controller) do
    case Keyword.fetch(opts, :current) do
      :error ->
        []

      {:ok, current} ->
        feedback = Keyword.fetch!(controller, :current_feedback)

        current =
          current
          |> Keyword.put(:name, CurrentAcquisition)
          |> Keyword.put(:consumer, Controller)
          |> Keyword.put(:samples_per_window, Map.fetch!(feedback, :samples_per_window))
          |> Keyword.put(:max_window_duration_ms, Map.fetch!(feedback, :max_window_duration_ms))

        [{CurrentAcquisition, current}]
    end
  end

  defp output_children(opts) do
    case Keyword.fetch(opts, :output) do
      :error ->
        []

      {:ok, output} ->
        output =
          output
          |> Keyword.put(:name, Runner)
          |> Keyword.put(:controller, Controller)

        [{Runner, output}]
    end
  end

  defp indicator_children(opts) do
    case Keyword.fetch(opts, :indicators) do
      :error ->
        []

      {:ok, indicators} ->
        indicators =
          indicators
          |> Keyword.put(:name, Indicators)
          |> Keyword.put(:controller, Controller)
          |> Keyword.put(:output, Runner)

        [{Indicators, indicators}]
    end
  end
end
