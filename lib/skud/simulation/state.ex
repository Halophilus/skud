defmodule Skud.Simulation.State do
  @moduledoc "Stores controlled inputs and bounded output diagnostics. No thermal model is used."
  use Agent

  @timeout_ms 100

  def start_link(opts) do
    Agent.start_link(
      fn ->
        %{
          temperature_result: {:ok, 25.0},
          current_codes: [2000],
          current_index: 0,
          current_error: nil,
          heater_command: :off,
          heater_result: :ok,
          heater_write_count: 0,
          last_heater_attempt: nil,
          heartbeat_result: :ok,
          heartbeat_count: 0,
          last_heartbeat_at_ms: nil
        }
      end,
      name: Keyword.get(opts, :name, __MODULE__)
    )
  end

  def open(options) do
    case Skud.ProcessReference.resolve(Map.get(options, :state, __MODULE__)) do
      nil -> {:error, :simulation_unavailable}
      pid -> {:ok, pid}
    end
  end

  def status(server \\ __MODULE__), do: read(server, & &1)

  def set_temperature(value) when is_number(value),
    do: update(&%{&1 | temperature_result: {:ok, value / 1}})

  def set_temperature({:error, _reason} = error),
    do: update(&%{&1 | temperature_result: error})

  def set_temperature(_value), do: {:error, :invalid_temperature}

  def set_current_codes(codes) when is_list(codes) and codes != [] do
    if Enum.all?(codes, &(is_integer(&1) and &1 >= -32_768 and &1 <= 32_767)) do
      update(&%{&1 | current_codes: codes, current_index: 0, current_error: nil})
    else
      {:error, :invalid_raw_codes}
    end
  end

  def set_current_codes(_codes), do: {:error, :invalid_raw_codes}
  def set_current_error(reason), do: update(&%{&1 | current_error: {:error, reason}})

  def set_output_result(operation, result)
      when operation in [:heater, :heartbeat] and
             (result == :ok or
                (is_tuple(result) and tuple_size(result) == 2 and
                   elem(result, 0) == :error)) do
    field = if operation == :heater, do: :heater_result, else: :heartbeat_result
    update(&Map.put(&1, field, result))
  end

  def set_output_result(_operation, _result), do: {:error, :invalid_output_result}

  def read_temperature(server), do: read(server, & &1.temperature_result)

  def read_current(server) do
    change(server, fn state ->
      if state.current_error do
        {state.current_error, state}
      else
        code = Enum.at(state.current_codes, state.current_index)
        next = rem(state.current_index + 1, length(state.current_codes))
        {{:ok, code}, %{state | current_index: next}}
      end
    end)
  end

  def open_output(server) do
    change(server, fn state -> {:ok, %{state | heater_command: :off}} end)
  end

  def set_heater(server, command) when command in [:on, :off] do
    change(server, fn state ->
      result = state.heater_result

      updated = %{
        state
        | heater_command: if(result == :ok, do: command, else: state.heater_command),
          heater_write_count: state.heater_write_count + 1,
          last_heater_attempt: %{command: command, result: result}
      }

      {result, updated}
    end)
  end

  def heartbeat(server) do
    change(server, fn state ->
      if state.heartbeat_result == :ok do
        {:ok,
         %{
           state
           | heartbeat_count: state.heartbeat_count + 1,
             last_heartbeat_at_ms: System.monotonic_time(:millisecond)
         }}
      else
        {state.heartbeat_result, state}
      end
    end)
  end

  defp update(fun) do
    change(__MODULE__, fn state -> {:ok, fun.(state)} end)
  end

  defp read(server, fun), do: access(fn -> Agent.get(server, fun, @timeout_ms) end)
  defp change(server, fun), do: access(fn -> Agent.get_and_update(server, fun, @timeout_ms) end)

  defp access(fun) do
    try do
      fun.()
    catch
      :exit, _reason -> {:error, :simulation_unavailable}
    end
  end
end
