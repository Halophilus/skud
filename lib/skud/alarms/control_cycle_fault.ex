defmodule Skud.Alarms.ControlCycleFault do
  @moduledoc """
  Identifies a latched control-cycle failure.

  The alarm ID is `{Skud.Alarms.ControlCycleFault, controller}`. The output runner
  sets it when the failed-cycle budget is exhausted. Manual reset requires a
  successful OFF write. Alarm state is held in memory by Alarmist.
  """
end
