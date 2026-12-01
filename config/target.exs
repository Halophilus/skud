import Config

config :nerves, :otp_app, :skud
config :nerves, :erlinit, hostname_pattern: "skud-%s"
config :nerves, :firmware, rootfs_overlay: "rootfs_overlay"
config :nerves_runtime, target: Mix.target()
# Ethernet DHCP and SSH firmware updates via nerves_pack. Add your own public key.
config :nerves_ssh, authorized_keys: []
config :shoehorn, init: [:nerves_runtime, :nerves_pack], app: :skud

config :mdns_lite,
  host: [:hostname, "skud"],
  ttl: 120,
  services: [%{protocol: "ssh", transport: "tcp", port: 22}]

config :vintage_net, config: [{"eth0", %{type: VintageNetEthernet, ipv4: %{method: :dhcp}}}]
