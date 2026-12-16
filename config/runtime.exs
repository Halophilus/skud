import Config

if config_target() != :host do
  {:ok, _apps} = Application.ensure_all_started(:logger_backends)

  case LoggerBackends.add(RingLogger) do
    {:ok, _pid} -> :ok
    {:error, :already_present} -> :ok
    other -> raise "RingLogger startup failed: #{inspect(other)}"
  end
end
