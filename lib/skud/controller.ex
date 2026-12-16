defmodule Skud.Controller do
  @moduledoc """
  Tracks temperature, current feedback, freshness, and hysteresis demand.

  Enable current measurement with the `current_feedback` options map. Require
  `calibration`, `samples_per_window`, `max_window_duration_ms`, and `max_age_ms`.
  Omit this option to run temperature-only development. Current feedback remains
  unusable without current configuration.

  Demand does not authorize heater output. Heating-permission checks are not
  implemented in this module yet.
  """
  use GenServer

  alias Skud.Temperature.{Conditions, Hysteresis}
  alias Skud.Current.Measurement

  @default_temperature_max_read_duration_ms 1000
  @default_temperature_max_age_ms @default_temperature_max_read_duration_ms * 2
  @feedback_check_interval_ms 1000

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  def status(server) do
    GenServer.call(server, :status)
  end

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

      not valid_current_config?(current_config) ->
        {:stop, :invalid_current_feedback}

      true ->
        state = %{
          lower_c: lower_c,
          upper_c: upper_c,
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
        {:ok, state}
    end
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply, state, state}
  end

  def handle_call(:temperature_feedback_usable, _from, state) do
    new_state = update_feedback_freshness(state, System.monotonic_time(:millisecond))
    usable = new_state.temperature_freshness == :fresh and is_nil(new_state.temperature_error)

    {:reply, usable, new_state}
  end

  def handle_call(:current_feedback_usable, _from, state) do
    new_state = update_feedback_freshness(state, System.monotonic_time(:millisecond))
    current = new_state.current_feedback
    usable = current.freshness == :fresh and is_nil(current.error)

    {:reply, usable, new_state}
  end

  @impl true
  def handle_info({:temperature_read, _source, {:ok, temperature_c}, timing}, state)
      when is_number(temperature_c) do
    if timing.duration_ms > state.temperature_max_read_duration_ms do
      error_info(state, timing, :read_timed_out)
    else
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

      new_state = %{
        state
        | demand: demand,
          temperature_condition: condition,
          last_temperature_c: temperature_c,
          last_valid_timing: timing,
          last_response_at_ms: timing.responded_at_ms,
          temperature_error: nil
      }

      {:noreply, update_feedback_freshness(new_state, System.monotonic_time(:millisecond))}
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
    now_ms = System.monotonic_time(:millisecond)

    new_state = update_feedback_freshness(state, now_ms)

    Process.send_after(self(), :check_feedback, state.feedback_check_interval_ms)

    {:noreply, new_state}
  end

  defp valid_startup_parameters?(
         lower_c,
         upper_c,
         max_read_duration_ms,
         max_age_ms,
         feedback_check_interval_ms
       ) do
    is_number(lower_c) and is_number(upper_c) and lower_c < upper_c and
      is_integer(max_read_duration_ms) and max_read_duration_ms > 0 and
      is_integer(max_age_ms) and max_age_ms > 0 and
      is_integer(feedback_check_interval_ms) and feedback_check_interval_ms > 0
  end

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
