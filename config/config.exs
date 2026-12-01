import Config

if Mix.target() != :host, do: import_config("target.exs")
