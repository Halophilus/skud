defmodule Skud.MixProject do
  use Mix.Project

  @app :skud
  @version "0.1.0"
  @all_targets [:rpi4]

  def project do
    [
      app: @app,
      version: @version,
      elixir: "~> 1.20",
      archives: if(Mix.target() == :host, do: [], else: [nerves_bootstrap: "1.17.4"]),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      releases: if(Mix.target() == :host, do: [], else: [{@app, release()}]),
      elixirc_paths: if(Mix.env() == :test, do: ["lib", "test/support"], else: ["lib"])
    ]
  end

  def cli, do: [preferred_targets: [test: :host, run: :host]]

  def application do
    [mod: {Skud.Application, []}, extra_applications: [:logger, :runtime_tools]]
  end

  defp deps do
    [{:alarmist, "~> 0.4.2"}] ++ target_deps()
  end

  defp target_deps do
    if Mix.target() == :host do
      []
    else
      [
        {:nerves, "1.15.2", runtime: false, targets: @all_targets},
        {:nerves_runtime, "0.13.14", targets: @all_targets},
        {:shoehorn, "0.9.3", targets: @all_targets},
        {:nerves_pack, "0.7.2", targets: @all_targets},
        {:nerves_ssh, "1.3.3", targets: @all_targets},
        {:logger_backends, "1.0.1", targets: @all_targets},
        {:ring_logger, "0.11.7", targets: @all_targets},
        {:toolshed, "0.5.1", targets: @all_targets},
        {:nerves_system_rpi4, "2.2.5", runtime: false, targets: :rpi4},
        {:circuits_spi, "2.2.0", targets: @all_targets},
        {:circuits_i2c, "2.1.1", targets: @all_targets},
        {:circuits_gpio, "2.3.1", targets: @all_targets}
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
