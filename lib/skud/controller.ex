defmodule Skud.Controller do
  @moduledoc """
  Tracks temperature observations, freshness, and hysteresis demand.

  Demand does not authorize heater output. Heating-permission checks are not
  implemented in this module yet.
  """
  use GenServer

  alias Skud.Temperature.{Conditions, Hysteresis}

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

  @impl true
  def init(opts) do
    lower_c = Keyword.fetch!(opts, :lower_c)
    upper_c = Keyword.fetch!(opts, :upper_c)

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

    if valid_startup_parameters?(
         lower_c,
         upper_c,
         temperature_max_read_duration_ms,
         temperature_max_age_ms,
         feedback_check_interval_ms
       ) do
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
        temperature_freshness: :unknown
      }

      Process.send_after(self(), :check_feedback, feedback_check_interval_ms)
      {:ok, state}
    else
      {:stop, :invalid_thresholds}
    end
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply, state, state}
  end

  def handle_call(:temperature_feedback_usable, _from, state) do
    new_state = update_temperature_freshness(state, System.monotonic_time(:millisecond))
    usable = new_state.temperature_freshness == :fresh and is_nil(new_state.temperature_error)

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

      {:noreply, update_temperature_freshness(new_state, System.monotonic_time(:millisecond))}
    end
  end

  def handle_info({:temperature_read, _source, {:error, reason}, timing}, state) do
    error_info(state, timing, reason)
  end

  def handle_info(:check_feedback, state) do
    now_ms = System.monotonic_time(:millisecond)

    new_state = update_temperature_freshness(state, now_ms)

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

    {:noreply, update_temperature_freshness(new_state, System.monotonic_time(:millisecond))}
  end

  defp update_temperature_freshness(state, now_ms) do
    freshness =
      cond do
        is_nil(state.last_valid_timing) ->
          :unknown

        now_ms - state.last_valid_timing.responded_at_ms > state.temperature_max_age_ms ->
          :stale

        true ->
          :fresh
      end

    %{state | temperature_freshness: freshness}
  end
end
