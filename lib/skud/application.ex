defmodule Skud.Application do
  use Application

  @impl true
  def start(_type, _args) do
    children =
      case Application.fetch_env(:skud, :runtime) do
        :error -> []
        {:ok, opts} -> [{Skud.Runtime, opts}]
      end

    Supervisor.start_link(children, strategy: :one_for_one, name: Skud.Supervisor)
  end
end
