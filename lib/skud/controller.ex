defmodule Skud.Controller do
  @moduledoc """
  Tracks temperature observations and hysteresis demand.

  Demand does not authorize heater output. Freshness and heating-permission
  checks are not implemented in this module yet.
  """
  use GenServer

  alias Skud.Temperature.{Conditions, Hysteresis}

  @default_temperature_max_read_duration_ms 1000
  @default_temperature_max_age_ms @default_temperature_max_read_duration_ms * 2

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  def status(server) do
    GenServer.call(server, :status)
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

    if is_integer(temperature_max_read_duration_ms) and temperature_max_read_duration_ms > 0 and
         is_number(lower_c) and is_number(upper_c) and lower_c < upper_c do
      {:ok,
       %{
         lower_c: lower_c,
         upper_c: upper_c,
         demand: :not_heating,
         temperature_condition: nil,
         last_temperature_c: nil,
         last_valid_timing: nil,
         last_response_at_ms: nil,
         temperature_error: nil,
         temperature_max_read_duration_ms: temperature_max_read_duration_ms
       }}
    else
      {:stop, :invalid_thresholds}
    end
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply, state, state}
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

      {:noreply,
       %{
         state
         | demand: demand,
           temperature_condition: condition,
           last_temperature_c: temperature_c,
           last_valid_timing: timing,
           last_response_at_ms: timing.responded_at_ms,
           temperature_error: nil
       }}
    end
  end

  def handle_info({:temperature_read, _source, {:error, reason}, timing}, state) do
    error_info(state, timing, reason)
  end

  defp error_info(state, timing, reason) do
    {:noreply,
     %{
       state
       | last_response_at_ms: timing.responded_at_ms,
         temperature_error: reason
     }}
  end
end
