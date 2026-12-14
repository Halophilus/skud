defmodule Skud.TestSupport.Temperature.FixedAdapter do
  @behaviour Skud.Temperature.Adapter

  @impl true
  def open(_options) do
    {:ok, :fixed_handle}
  end

  @impl true
  def read(_handle) do
    {:ok, 25.0}
  end

  @impl true
  def close(_handle) do
    :ok
  end
end
