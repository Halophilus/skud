# Skud

Nerves-based kiln controller.

## Run on the host

With Elixir 1.17 or later:

```sh
iex -S mix
```

Host mode has no external dependencies. It starts the same empty supervisor.

## Build for the Pi

Follow the [Nerves installation guide](https://hexdocs.pm/nerves/installation.html)
to install the build prerequisites. Match your host Erlang/OTP major version to
the selected [Pi 4 system](https://hex.pm/packages/nerves_system_rpi4) release.

```sh
mix archive.install hex nerves_bootstrap
MIX_TARGET=rpi4 mix deps.get
MIX_TARGET=rpi4 mix firmware
```

Target dependencies have not been resolved or firmware built in this workspace.
Commit `mix.lock` when target dependencies are resolved.

For SSH access, add your public key to `authorized_keys` in `config/target.exs`
and rebuild. Ethernet uses DHCP and advertises `skud.local`.