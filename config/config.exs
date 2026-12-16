import Config

if Mix.target() != :host do
  {:ok, _apps} = Application.ensure_all_started(:nerves_bootstrap)
  import_config "target.exs"
end
