defmodule Skud.Temperature.Fixed do
  @moduledoc """
  Host-side substitute for the MAX6675 adapter to develop acquisition and control without connecting hardware
  """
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
