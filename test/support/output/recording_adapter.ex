defmodule Skud.TestSupport.Output.RecordingAdapter do
  @moduledoc "Records output operations and supplies scripted results."
  @behaviour Skud.Output.Adapter

  @impl true
  def open(options) do
    test_pid = Map.fetch!(options, :test_pid)

    case Map.fetch(options, :open_error) do
      {:ok, reason} ->
        {:error, reason}

      :error ->
        Agent.start_link(fn ->
          %{
            test_pid: test_pid,
            write_results: Map.get(options, :write_results, []),
            heartbeat_results: Map.get(options, :heartbeat_results, []),
            write_hook: Map.get(options, :write_hook)
          }
        end)
    end
  end

  @impl true
  def set_heater(source, command) do
    hook = Agent.get(source, & &1.write_hook)
    if hook, do: hook.(command)
    operation(source, :write_results, {:heater, command})
  end

  @impl true
  def heartbeat(source), do: operation(source, :heartbeat_results, :heartbeat)

  @impl true
  def close(source) do
    test_pid = Agent.get(source, & &1.test_pid)
    send(test_pid, {:output_closed, self()})
    Agent.stop(source)
  end

  defp operation(source, field, operation) do
    {test_pid, result} =
      Agent.get_and_update(source, fn state ->
        {result, rest} =
          case Map.fetch!(state, field) do
            [result | remaining] -> {result, remaining}
            [] -> {:ok, []}
          end

        {{state.test_pid, result}, Map.put(state, field, rest)}
      end)

    send(test_pid, {:output_operation, self(), operation, result})
    result
  end
end
