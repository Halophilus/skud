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


## State machines

These diagrams apply when `Skud.Runtime` is enabled. The commissioning firmware
leaves this runtime disabled. The four state dimensions operate concurrently.

### Operating request

The controller starts idle. A start request requires usable sensor feedback and
a known, empty inhibiting-alarm list. A controller restart returns to idle.
Later feedback failures block heating without clearing the running request.

```mermaid
stateDiagram-v2
    [*] --> Idle
    Idle --> Running: Start accepted
    Idle --> Idle: Start inhibited
    Running --> Idle: Stop requested or controller restarted
```

### Hysteresis demand

Demand changes when the temperature condition changes. Within the deadband,
retain the previous demand. Inhibition does not erase demand. Valid temperature
updates can change demand while output is blocked.

```mermaid
stateDiagram-v2
    [*] --> DemandOff
    state "No heating demand" as DemandOff
    state "Heating demand" as DemandOn

    DemandOff --> DemandOn: Condition becomes at or below lower limit
    DemandOn --> DemandOff: Condition becomes at or above upper limit
    DemandOn --> DemandOn: Within deadband
    DemandOff --> DemandOff: Within deadband
```

### Controller heating permission

Permission is derived from the operating request, sensor feedback, and alarms.
Usable feedback is fresh, valid, and has no current sensor error. Permission can
recover automatically when all conditions are satisfied.

```mermaid
stateDiagram-v2
    [*] --> Inhibited
    Inhibited --> Permitted: Running, both sensors usable, alarms known and clear
    Permitted --> Inhibited: Idle, sensor unusable, inhibiting alarm, or alarms unknown
```

An ON command also requires heating demand, no latched output fault, and completed
startup or recovery OFF handling. Healthy OFF cycles may emit heartbeats.
Command success does not prove physical cutoff.

### Output failure handling

A counted failure attempts OFF. Below the failure threshold, the next cycle
reevaluates the command. A completed cycle clears the count. At the threshold,
raise an alarm and latch the fault. While latched, force OFF commands. Only a
manual reset with a successful OFF command clears the latch.

```mermaid
stateDiagram-v2
    [*] --> Clear
    state "No counted failures" as Clear
    state "Failures below threshold" as Retrying
    state "Fault latched" as Latched

    Clear --> Retrying: Counted failure below threshold
    Clear --> Latched: Counted failure reaches threshold
    Retrying --> Retrying: Another failure below threshold
    Retrying --> Latched: Failure reaches threshold
    Retrying --> Clear: Control cycle completed
    Retrying --> Clear: Manual reset and OFF command succeeds

    Latched --> Latched: Control cycle completed
    Latched --> Latched: Failure or unsuccessful reset
    Latched --> Clear: Manual reset and OFF command succeeds
```
