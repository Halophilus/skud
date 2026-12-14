defmodule Skud.TestSupport.Temperature.FailingAdapter do
  @behaviour Skud.Temperature.Adapter

  @impl true
  def open(opts) do
    test_pid = Map.fetch!(opts, :test_pid)
    Kernel.send(test_pid, :open_attempted)
    {:error, :sensor_unavailable}
  end

  @impl true
  def read(_handle) do
    {:error, :not_open}
  end

  @impl true
  def close(_handle) do
    :ok
  end
end
