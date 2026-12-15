defmodule Skud.TestSupport.Current.ControlledAdapter do
  @moduledoc """
  Requests each conversion result from a test process.

  The test controls read completion. Each request contains a unique reference.
  Reads return a timeout error if the test does not respond within 1000 ms.
  """
  @behaviour Skud.Current.Adapter

  @impl true
  def open(options) do
    test_pid = Map.fetch!(options, :test_pid)
    send(test_pid, {:current_open_attempt, self()})

    case Map.fetch(options, :open_error) do
      {:ok, reason} -> {:error, reason}
      :error -> {:ok, test_pid}
    end
  end

  @impl true
  def read(test_pid) do
    request = make_ref()
    send(test_pid, {:current_read_requested, self(), request})

    receive do
      {:current_read_result, ^request, result} -> result
    after
      1000 -> {:error, :conversion_timeout}
    end
  end

  @impl true
  def close(test_pid) do
    send(test_pid, {:current_source_closed, self()})
    :ok
  end
end
