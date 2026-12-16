defmodule Skud.Alarms.Bridge do
  @moduledoc """
  Connects the calling process to Alarmist without starting another process.

  Subscribe before reading the initial snapshot. Refresh snapshots on events;
  do not replay event state over a newer snapshot. Treat source failures as
  unknown alarm state.

  All active alarms inhibit heating unless their type appears in
  `advisory_alarm_types`. Include debug-level alarms. An optional `scope` selects
  tagged alarms whose second tuple element matches that scope. Omit scope to
  monitor all alarms. Source operations default to a 100 ms timeout.

  The source process names follow Alarmist 0.4 and PropertyTable 0.3. They are
  monitored to detect lost subscriptions and unavailable property updates.
  Alarm persistence is not provided by this bridge.
  """

  def valid_options?(nil), do: true

  def valid_options?(options) when is_map(options) do
    types = Map.get(options, :advisory_alarm_types, [])
    timeout = Map.get(options, :timeout_ms, 100)
    is_list(types) and Enum.all?(types, &is_atom/1) and is_integer(timeout) and timeout > 0
  end

  def valid_options?(_options), do: false

  def new(options) do
    %{
      scope: Map.get(options, :scope),
      advisory_alarm_types: Map.get(options, :advisory_alarm_types, []),
      timeout_ms: Map.get(options, :timeout_ms, 100),
      source: nil,
      monitors: [],
      last_error: nil
    }
  end

  @doc "Returns an updated bridge and the current inhibiting alarm IDs."
  def sync(bridge) do
    case connect(bridge) do
      {:ok, connected} -> read_snapshot(connected)
      {:error, reason} -> {:error, disconnect(bridge, reason)}
    end
  end

  def source_down?(nil, _ref), do: false
  def source_down?(bridge, ref), do: ref in bridge.monitors

  @doc "Invalidates the connection and removes its monitors and subscription."
  def disconnect(bridge, reason) do
    Enum.each(bridge.monitors, &Process.demonitor(&1, [:flush]))
    safe_unsubscribe()
    %{bridge | source: nil, monitors: [], last_error: reason}
  end

  def in_scope?(%{scope: nil}, _id), do: true

  def in_scope?(%{scope: scope}, id) when is_tuple(id) and tuple_size(id) >= 2,
    do: elem(id, 1) == scope

  def in_scope?(_bridge, _id), do: false

  defp connect(bridge) do
    with {:ok, source} <- source_identity(),
         :ok <- probe(bridge.timeout_ms) do
      if source == bridge.source do
        {:ok, bridge}
      else
        clean = disconnect(bridge, nil)

        try do
          :ok = Alarmist.subscribe_all()
          refs = Enum.map(source, &Process.monitor/1)
          {:ok, %{clean | source: source, monitors: refs}}
        catch
          kind, reason -> {:error, {kind, reason}}
        end
      end
    end
  end

  defp read_snapshot(bridge) do
    try do
      ids =
        Alarmist.get_alarm_ids(level: :debug)
        |> Enum.filter(&in_scope?(bridge, &1))
        |> Enum.reject(&(Alarmist.alarm_type(&1) in bridge.advisory_alarm_types))
        |> Enum.sort()

      case source_identity() do
        {:ok, source} when source == bridge.source ->
          {:ok, %{bridge | last_error: nil}, ids}

        _changed ->
          {:error, disconnect(bridge, :alarm_source_changed)}
      end
    catch
      kind, reason -> {:error, disconnect(bridge, {kind, reason})}
    end
  end

  defp source_identity do
    pids =
      Enum.map(
        [:alarm_handler, Alarmist, Alarmist.Subscriptions, Alarmist.Updater],
        &Process.whereis/1
      )

    if Enum.all?(pids, &(is_pid(&1) and Process.alive?(&1))) do
      {:ok, pids}
    else
      {:error, :alarm_source_unavailable}
    end
  end

  defp probe(timeout_ms) do
    try do
      # The bounded call verifies that Alarmist's handler is installed and
      # responsive before reading its property-table snapshot.
      case Alarmist.managed_alarm_ids(timeout_ms) do
        ids when is_list(ids) -> :ok
        other -> {:error, {:unexpected_alarm_response, other}}
      end
    catch
      kind, reason -> {:error, {kind, reason}}
    end
  end

  defp safe_unsubscribe do
    try do
      Alarmist.unsubscribe_all()
    catch
      _kind, _reason -> :ok
    end
  end
end
