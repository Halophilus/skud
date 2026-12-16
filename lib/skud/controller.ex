defmodule Skud.Controller do
  @moduledoc """
  Tracks temperature, current feedback, freshness, and hysteresis demand.

  Register as `Skud.Controller` by default. Override `name` or set it to `nil`
  for an unnamed instance.

  Enable current measurement with the `current_feedback` options map. Require
  `calibration`, `samples_per_window`, `max_window_duration_ms`, and `max_age_ms`.
  Omit this option to run temperature-only development. Current feedback remains
  unusable without current configuration. It is required for control by default.
  Set `current_feedback_required: false` for explicit operation without current
  sensing. This does not create or mark current feedback as healthy.

  Start idle with unknown alarm state. Require explicit start, usable required feedback,
  and a known empty inhibiting-alarm list before permitting heat. A feedback
  failure inhibits output without erasing demand or the requested running state.

  Decision queries refresh both sensors in one callback. Decisions do not drive
  GPIO or emit heartbeats. Set `alarm_bridge` to an options map to subscribe to
  Alarmist. The bridge owns alarm snapshots in that mode. Without this option,
  the manual snapshot API remains available for development and tests.
  """
  use GenServer

  alias Skud.Temperature.{Conditions, Hysteresis}
  alias Skud.Current.Measurement
  alias Skud.Control.Decision
  alias Skud.Alarms.Bridge

  @default_temperature_max_read_duration_ms 1000
  @default_temperature_max_age_ms @default_temperature_max_read_duration_ms * 2
  @feedback_check_interval_ms 1000

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  def status(server) do
    GenServer.call(server, :status)
  end

  @doc "Requests running if required feedback and alarm restrictions permit it."
  def start(server), do: GenServer.call(server, :start)

  @doc "Returns to idle without erasing hysteresis demand."
  def stop(server), do: GenServer.call(server, :stop)

  @doc "Evaluates a control decision using current sensor freshness."
  def decision(server, timeout \\ 5000), do: GenServer.call(server, :decision, timeout)

  @doc "Returns operating state and a refreshed decision from one control snapshot."
  def control_status(server, timeout \\ 5000),
    do: GenServer.call(server, :control_status, timeout)

  @doc """
  Updates both hysteresis limits without restarting the controller.

  Apply them immediately to the latest usable temperature. Otherwise retain
  demand and condition until a valid reading arrives. Preserve observation
  timestamps and sensor errors. Limits are not persisted across restarts.
  """
  @spec set_thresholds(GenServer.server(), number(), number()) ::
          :ok | {:error, :invalid_thresholds}
  def set_thresholds(server, lower_c, upper_c),
    do: GenServer.call(server, {:set_thresholds, lower_c, upper_c})

  @doc "Replaces the inhibiting-alarm snapshot. Use `:unknown` when it is unavailable."
  def update_inhibiting_alarms(server, alarms),
    do: GenServer.call(server, {:inhibiting_alarms, alarms})

  def temperature_feedback_usable?(server) do
    GenServer.call(server, :temperature_feedback_usable)
  end

  def current_feedback_usable?(server) do
    GenServer.call(server, :current_feedback_usable)
  end

  @impl true
  def init(opts) do
    lower_c = Keyword.fetch!(opts, :lower_c)
    upper_c = Keyword.fetch!(opts, :upper_c)
    current_config = Keyword.get(opts, :current_feedback)
    current_required = Keyword.get(opts, :current_feedback_required, true)
    alarm_options = Keyword.get(opts, :alarm_bridge)

    temperature_max_read_duration_ms =
      Keyword.get(
        opts,
        :temperature_max_read_duration_ms,
        @default_temperature_max_read_duration_ms
      )

    temperature_max_age_ms =
      Keyword.get(
        opts,
        :temperature_max_age_ms,
        @default_temperature_max_age_ms
      )

    feedback_check_interval_ms =
      Keyword.get(
        opts,
        :feedback_check_interval_ms,
        @feedback_check_interval_ms
      )

    cond do
      not valid_startup_parameters?(
        lower_c,
        upper_c,
        temperature_max_read_duration_ms,
        temperature_max_age_ms,
        feedback_check_interval_ms
      ) ->
        {:stop, :invalid_thresholds}

      not is_boolean(current_required) or not valid_current_config?(current_config) ->
        {:stop, :invalid_current_feedback}

      not Bridge.valid_options?(alarm_options) ->
        {:stop, :invalid_alarm_bridge}

      true ->
        state = %{
          lower_c: lower_c,
          upper_c: upper_c,
          operating_state: :idle,
          current_feedback_required: current_required,
          inhibiting_alarms: :unknown,
          alarm_bridge: if(is_nil(alarm_options), do: nil, else: Bridge.new(alarm_options)),
          demand: :not_heating,
          temperature_condition: nil,
          last_temperature_c: nil,
          last_valid_timing: nil,
          last_response_at_ms: nil,
          temperature_error: nil,
          temperature_max_read_duration_ms: temperature_max_read_duration_ms,
          temperature_max_age_ms: temperature_max_age_ms,
          feedback_check_interval_ms: feedback_check_interval_ms,
          temperature_freshness: :unknown,
          current_feedback: %{
            configuration: current_config,
            last_measurement: nil,
            last_valid_timing: nil,
            last_response_at_ms: nil,
            error: nil,
            freshness: :unknown
          }
        }

        Process.send_after(self(), :check_feedback, feedback_check_interval_ms)

        if state.alarm_bridge do
          {:ok, state, {:continue, :connect_alarms}}
        else
          {:ok, state}
        end
    end
  end

  @impl true
  def handle_continue(:connect_alarms, state) do
    {:noreply, refresh_control_state(state)}
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply, state, state}
  end

  def handle_call(:start, _from, state) do
    state = refresh_control_state(state)
    running = %{state | operating_state: :running}

    case evaluate_decision(running) do
      {:ok, %{heating_permitted: true}} ->
        {:reply, :ok, running}

      {:ok, %{inhibit_reasons: reasons}} ->
        {:reply, {:error, {:heating_inhibited, reasons}}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:stop, _from, state) do
    {:reply, :ok, %{state | operating_state: :idle}}
  end

  def handle_call(:decision, _from, state) do
    new_state = refresh_control_state(state)
    {:reply, evaluate_decision(new_state), new_state}
  end

  def handle_call(:control_status, _from, state) do
    state = refresh_control_state(state)

    reply =
      case evaluate_decision(state) do
        {:ok, decision} -> {:ok, Map.put(decision, :operating_state, state.operating_state)}
        error -> error
      end

    {:reply, reply, state}
  end

  def handle_call({:set_thresholds, lower_c, upper_c}, _from, state) do
    if valid_thresholds?(lower_c, upper_c) do
      state = update_feedback_freshness(state, System.monotonic_time(:millisecond))
      new_state = %{state | lower_c: lower_c, upper_c: upper_c}

      new_state =
        if temperature_usable?(new_state) do
          update_temperature_demand(new_state, new_state.last_temperature_c)
        else
          new_state
        end

      {:reply, :ok, new_state}
    else
      {:reply, {:error, :invalid_thresholds}, state}
    end
  end

  def handle_call({:inhibiting_alarms, _alarms}, _from, %{alarm_bridge: bridge} = state)
      when not is_nil(bridge) do
    {:reply, {:error, :alarm_bridge_managed}, state}
  end

  def handle_call({:inhibiting_alarms, :unknown}, _from, state) do
    {:reply, :ok, %{state | inhibiting_alarms: :unknown}}
  end

  def handle_call({:inhibiting_alarms, alarms}, _from, state) when is_list(alarms) do
    {:reply, :ok, %{state | inhibiting_alarms: Enum.uniq(alarms)}}
  end

  def handle_call({:inhibiting_alarms, _invalid}, _from, state) do
    {:reply, {:error, :invalid_alarm_snapshot}, %{state | inhibiting_alarms: :unknown}}
  end

  def handle_call(:temperature_feedback_usable, _from, state) do
    new_state = update_feedback_freshness(state, System.monotonic_time(:millisecond))
    usable = temperature_usable?(new_state)

    {:reply, usable, new_state}
  end

  def handle_call(:current_feedback_usable, _from, state) do
    new_state = update_feedback_freshness(state, System.monotonic_time(:millisecond))
    usable = current_usable?(new_state)

    {:reply, usable, new_state}
  end

  @impl true
  def handle_info({:temperature_read, _source, {:ok, temperature_c}, timing}, state)
      when is_number(temperature_c) do
    if timing.duration_ms > state.temperature_max_read_duration_ms do
      error_info(state, timing, :read_timed_out)
    else
      new_state = %{
        state
        | last_temperature_c: temperature_c,
          last_valid_timing: timing,
          last_response_at_ms: timing.responded_at_ms,
          temperature_error: nil
      }

      {:noreply,
       new_state
       |> update_temperature_demand(temperature_c)
       |> update_feedback_freshness(System.monotonic_time(:millisecond))}
    end
  end

  def handle_info({:temperature_read, _source, {:error, reason}, timing}, state) do
    error_info(state, timing, reason)
  end

  def handle_info({:current_window, _source, {:ok, codes}, timing}, state) do
    now_ms = System.monotonic_time(:millisecond)
    config = state.current_feedback.configuration

    with :ok <- validate_current_window(codes, timing, config, now_ms),
         {:ok, measurement} <- Measurement.measure(codes, config.calibration) do
      current = %{
        state.current_feedback
        | last_measurement: measurement,
          last_valid_timing: timing,
          last_response_at_ms: timing.responded_at_ms,
          error: nil
      }

      {:noreply,
       update_feedback_freshness(
         %{state | current_feedback: current},
         System.monotonic_time(:millisecond)
       )}
    else
      {:error, reason} -> current_error_info(state, timing, reason)
    end
  end

  def handle_info({:current_window, _source, {:error, reason}, timing}, state) do
    current_error_info(state, timing, reason)
  end

  def handle_info(:check_feedback, state) do
    new_state = refresh_control_state(state)

    Process.send_after(self(), :check_feedback, state.feedback_check_interval_ms)

    {:noreply, new_state}
  end

  def handle_info(%Alarmist.Event{id: id}, state) do
    if state.alarm_bridge && Bridge.in_scope?(state.alarm_bridge, id) do
      {:noreply, refresh_control_state(state)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    if Bridge.source_down?(state.alarm_bridge, ref) do
      bridge = Bridge.disconnect(state.alarm_bridge, {:alarm_source_down, reason})
      {:noreply, %{state | alarm_bridge: bridge, inhibiting_alarms: :unknown}}
    else
      {:noreply, state}
    end
  end

  defp refresh_control_state(state) do
    state = refresh_alarm_state(state)
    update_feedback_freshness(state, System.monotonic_time(:millisecond))
  end

  defp refresh_alarm_state(%{alarm_bridge: nil} = state), do: state

  defp refresh_alarm_state(state) do
    case Bridge.sync(state.alarm_bridge) do
      {:ok, bridge, ids} -> %{state | alarm_bridge: bridge, inhibiting_alarms: ids}
      {:error, bridge} -> %{state | alarm_bridge: bridge, inhibiting_alarms: :unknown}
    end
  end

  defp valid_startup_parameters?(
         lower_c,
         upper_c,
         max_read_duration_ms,
         max_age_ms,
         feedback_check_interval_ms
       ) do
    valid_thresholds?(lower_c, upper_c) and
      is_integer(max_read_duration_ms) and max_read_duration_ms > 0 and
      is_integer(max_age_ms) and max_age_ms > 0 and
      is_integer(feedback_check_interval_ms) and feedback_check_interval_ms > 0
  end

  defp valid_thresholds?(lower_c, upper_c),
    do: is_number(lower_c) and is_number(upper_c) and lower_c < upper_c

  defp update_temperature_demand(state, temperature_c) do
    condition = Conditions.classify(temperature_c, state.lower_c, state.upper_c)

    demand =
      if condition != state.temperature_condition do
        Hysteresis.transition(%{
          current_state: state.demand,
          temperature_condition: condition
        })
      else
        state.demand
      end

    %{state | demand: demand, temperature_condition: condition}
  end

  defp evaluate_decision(state) do
    Decision.evaluate(%{
      demand: state.demand,
      operating_state: state.operating_state,
      temperature_feedback_usable: temperature_usable?(state),
      current_feedback_usable: current_usable?(state),
      current_feedback_required: state.current_feedback_required,
      inhibiting_alarms: state.inhibiting_alarms
    })
  end

  defp temperature_usable?(state),
    do: state.temperature_freshness == :fresh and is_nil(state.temperature_error)

  defp current_usable?(state),
    do: state.current_feedback.freshness == :fresh and is_nil(state.current_feedback.error)

  defp error_info(state, timing, reason) do
    new_state = %{
      state
      | last_response_at_ms: timing.responded_at_ms,
        temperature_error: reason
    }

    {:noreply, update_feedback_freshness(new_state, System.monotonic_time(:millisecond))}
  end

  defp current_error_info(state, timing, reason) do
    responded_at_ms =
      case timing do
        %{responded_at_ms: timestamp} when is_integer(timestamp) -> timestamp
        _ -> state.current_feedback.last_response_at_ms
      end

    current = %{
      state.current_feedback
      | last_response_at_ms: responded_at_ms,
        error: reason
    }

    {:noreply,
     update_feedback_freshness(
       %{state | current_feedback: current},
       System.monotonic_time(:millisecond)
     )}
  end

  defp update_feedback_freshness(state, now_ms) do
    current = state.current_feedback
    current_max_age_ms = if current.configuration, do: current.configuration.max_age_ms

    %{
      state
      | temperature_freshness:
          freshness(state.last_valid_timing, state.temperature_max_age_ms, now_ms),
        current_feedback: %{
          current
          | freshness: freshness(current.last_valid_timing, current_max_age_ms, now_ms)
        }
    }
  end

  defp freshness(nil, _max_age_ms, _now_ms), do: :unknown

  defp freshness(timing, max_age_ms, now_ms) do
    if now_ms - timing.responded_at_ms > max_age_ms, do: :stale, else: :fresh
  end

  defp valid_current_config?(nil), do: true

  defp valid_current_config?(%{
         calibration: calibration,
         samples_per_window: count,
         max_window_duration_ms: duration,
         max_age_ms: age
       }) do
    Measurement.valid_calibration?(calibration) and
      Enum.all?([count, duration, age], &(is_integer(&1) and &1 > 0))
  end

  defp valid_current_config?(_config), do: false

  defp validate_current_window(_codes, _timing, nil, _now_ms),
    do: {:error, :current_not_configured}

  defp validate_current_window(
         codes,
         %{
           window_started_at_ms: started,
           responded_at_ms: responded,
           duration_ms: duration,
           sample_count: count
         },
         config,
         now_ms
       ) do
    cond do
      not (is_integer(started) and is_integer(responded) and is_integer(duration)) ->
        {:error, :invalid_window_timing}

      responded < started or duration != responded - started or responded > now_ms ->
        {:error, :invalid_window_timing}

      not is_list(codes) ->
        {:error, :invalid_raw_codes}

      not is_integer(count) or count != config.samples_per_window or
          length(codes) != config.samples_per_window ->
        {:error, :incomplete_window}

      duration > config.max_window_duration_ms ->
        {:error, :window_timed_out}

      true ->
        :ok
    end
  end

  defp validate_current_window(_codes, _timing, _config, _now_ms),
    do: {:error, :invalid_window_timing}
end
