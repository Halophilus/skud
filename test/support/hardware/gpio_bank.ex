defmodule Skud.TestSupport.Hardware.GPIOBank do
  @moduledoc "Records multi-process GPIO access and supplies per-pin failures. Use serial tests."

  def start_link(owner) do
    Agent.start_link(fn -> %{owner: owner, operations: [], failures: %{}} end, name: __MODULE__)
  end

  def child_spec(owner), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [owner]}}

  def fail_next(pin, operation, result) do
    Agent.update(__MODULE__, fn state ->
      key = {pin, operation}
      %{state | failures: Map.update(state.failures, key, [result], &(&1 ++ [result]))}
    end)
  end

  def operations, do: Agent.get(__MODULE__, & &1.operations)

  def open(pin, direction, options) do
    case operation(pin, :open, {:open, pin, direction, options}) do
      :ok -> {:ok, {Process.whereis(__MODULE__), pin}}
      error -> error
    end
  end

  def write({_bank, pin}, value), do: operation(pin, :write, {:write, pin, value})
  def close({_bank, pin}), do: operation(pin, :close, {:close, pin})

  defp operation(pin, kind, action) do
    result =
      Agent.get_and_update(__MODULE__, fn state ->
        key = {pin, kind}

        {result, remaining} =
          case Map.get(state.failures, key, []) do
            [result | rest] -> {result, rest}
            [] -> {:ok, []}
          end

        at = System.monotonic_time(:millisecond)
        send(state.owner, {:gpio_event, action, result, at})

        {result,
         %{
           state
           | operations: state.operations ++ [{action, result, at}],
             failures: Map.put(state.failures, key, remaining)
         }}
      end)

    case result do
      {:raise, error} -> raise error
      {:exit, reason} -> exit(reason)
      other -> other
    end
  end
end
