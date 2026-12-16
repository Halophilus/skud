defmodule Skud.ProcessReference do
  @moduledoc "Resolves local process names. Discards messages when the recipient is absent."

  def valid?(reference),
    do: is_pid(reference) or (is_atom(reference) and reference not in [nil, true, false])

  def resolve(reference) when is_pid(reference) do
    if Process.alive?(reference), do: reference
  end

  def resolve(reference) when is_atom(reference), do: Process.whereis(reference)

  def deliver(reference, message) do
    case resolve(reference) do
      nil ->
        :unavailable

      pid ->
        send(pid, message)
        :ok
    end
  end
end
