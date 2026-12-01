defmodule Skud.MixProject do
  use Mix.Project

  @app :skud
  @version "0.1.0"
  @all_targets [:rpi4]

  def project do
    [
      app: @app,
      version: @version,
      elixir: "~> 1.17",
      archives: if(Mix.target() == :host, do: [], else: [nerves_bootstrap: "~> 1.12"]),
      start_permanent: Mix.env() == :prod,
      build_embedded: Mix.target() != :host,
      aliases: if(Mix.target() == :host, do: [], else: [loadconfig: [&bootstrap/1]]),
      deps: deps(),
      releases: if(Mix.target() == :host, do: [], else: [{@app, release()}])
    ]
  end

  def cli, do: [preferred_targets: [test: :host, run: :host]]

  def application do
    [mod: {Skud.Application, []}, extra_applications: [:logger]]
  end

  defp bootstrap(args) do
    {:ok, _} = Application.ensure_all_started(:nerves_bootstrap)
    Mix.Task.run("loadconfig", args)
  end

  defp deps do
    if Mix.target() == :host do
      []
    else
      [
        {:nerves, "~> 1.12", runtime: false, targets: @all_targets},
        {:nerves_runtime, "~> 0.13", targets: @all_targets},
        {:shoehorn, "~> 0.9", targets: @all_targets},
        {:nerves_pack, "~> 0.7", targets: @all_targets},
        {:nerves_system_rpi4, "~> 2.2", runtime: false, targets: :rpi4},
        {:circuits_spi, "~> 2.0", targets: @all_targets},
        {:circuits_gpio, "~> 2.0", targets: @all_targets}
      ]
    end
  end

  defp release do
    [
      overwrite: true,
      cookie: "skud_cookie",
      include_erts: &Nerves.Release.erts/0,
      steps: [&Nerves.Release.init/1, :assemble],
      strip_beams: Mix.env() == :prod
    ]
  end
end
