defmodule Skud.TestSupport.Hardware.RecordingGPIO do
  @moduledoc "Records GPIO requests and supplies scripted operation results."

  def open(pin, direction, options) do
    state_key = {__MODULE__, :state}
    state = Process.get(state_key)

    Agent.update(state, fn data ->
      %{data | operations: data.operations ++ [{:open, pin, direction, options}]}
    end)

    case result(state, :open_results) do
      :ok -> {:ok, state}
      other -> other
    end
  end

  def write(state, value) do
    record(state, {:write, value})
    result(state, :write_results)
  end

  def close(state) do
    record(state, :close)
    result(state, :close_results)
  end

  defp record(state, operation),
    do: Agent.update(state, &%{&1 | operations: &1.operations ++ [operation]})

  defp result(state, key) do
    value =
      Agent.get_and_update(state, fn data ->
        case Map.fetch!(data, key) do
          [head | rest] -> {head, Map.put(data, key, rest)}
          [] -> {:ok, data}
        end
      end)

    case value do
      {:raise, error} -> raise error
      {:exit, reason} -> exit(reason)
      other -> other
    end
  end
end
