defmodule Skud.TestSupport.Monitor.RecordingIO do
  @moduledoc false
  use GenServer

  def start_link(owner), do: GenServer.start_link(__MODULE__, owner)

  @impl GenServer
  def init(owner), do: {:ok, owner}

  @impl GenServer
  def handle_info({:io_request, from, reply_as, {:put_chars, _encoding, chars}}, owner) do
    send(owner, {:monitor_output, self(), IO.chardata_to_string(chars)})
    send(from, {:io_reply, reply_as, :ok})
    {:noreply, owner}
  end

  def handle_info(
        {:io_request, from, reply_as, {:put_chars, encoding, module, function, args}},
        owner
      ) do
    handle_info(
      {:io_request, from, reply_as, {:put_chars, encoding, apply(module, function, args)}},
      owner
    )
  end
end
