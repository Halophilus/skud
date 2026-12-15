defmodule Skud.TestSupport.Current.ScriptedAdapter do
  @moduledoc """
  Supplies scripted raw ADC results for tests.

  Set the `readings` option to a list of signed 16-bit integers and error tuples.
  Each read consumes one entry. Equal consecutive codes represent separate
  conversions. An exhausted source returns an error on every subsequent read.

  Each source owns an Agent linked to the process that opens it. Close the source
  to release that process. ADC conversion timing is not simulated.
  """
  @behaviour Skud.Current.Adapter

  @impl true
  def open(%{readings: readings}) when is_list(readings) do
    if Enum.all?(readings, &valid_reading?/1) do
      Agent.start_link(fn -> readings end)
    else
      {:error, :invalid_script}
    end
  end

  def open(_options), do: {:error, :invalid_script}

  @impl true
  def read(source) do
    Agent.get_and_update(source, fn
      [reading | remaining] -> {result(reading), remaining}
      [] -> {{:error, :script_exhausted}, []}
    end)
  end

  @impl true
  def close(source) do
    Agent.stop(source)
  end

  defp valid_reading?(code) when is_integer(code) and code >= -32_768 and code <= 32_767,
    do: true

  defp valid_reading?({:error, _reason}), do: true
  defp valid_reading?(_reading), do: false

  defp result({:error, _reason} = error), do: error
  defp result(code), do: {:ok, code}
end
