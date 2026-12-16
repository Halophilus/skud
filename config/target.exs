import Config

config :nerves, :otp_app, :skud
config :nerves, :firmware, rootfs_overlay: "rootfs_overlay"
config :nerves, :erlinit, hostname_pattern: "skud-%-.4s", update_clock: true

config :nerves_runtime,
  target: Mix.target(),
  startup_guard_enabled: true

config :shoehorn, init: [:nerves_runtime, :nerves_pack], app: :skud

key_path =
  System.get_env("SKUD_SSH_PUBLIC_KEY") ||
    Path.join(System.user_home!(), ".ssh/id_ed25519_skud.pub")

unless File.regular?(key_path) do
  Mix.raise("SSH public key missing. Set SKUD_SSH_PUBLIC_KEY to an Ed25519 .pub file.")
end

public_key = key_path |> File.read!() |> String.trim()

unless String.starts_with?(public_key, "ssh-ed25519 ") do
  Mix.raise("Expected an OpenSSH Ed25519 public key in #{key_path}")
end

config :nerves_ssh, authorized_keys: [public_key]

config :logger, level: :info
config :logger, :default_handler, false

wifi_ssid =
  System.get_env("SKUD_WIFI_SSID") ||
    Mix.raise("Set SKUD_WIFI_SSID before running target Mix commands.")

wifi_password =
  System.get_env("SKUD_WIFI_PASSWORD") ||
    Mix.raise("Set SKUD_WIFI_PASSWORD before running target Mix commands.")

unless byte_size(wifi_ssid) in 1..32 do
  Mix.raise("SKUD_WIFI_SSID must contain 1 to 32 bytes.")
end

unless Regex.match?(~r/\A[\x20-\x7E]{8,63}\z/, wifi_password) or
         Regex.match?(~r/\A[0-9a-fA-F]{64}\z/, wifi_password) do
  Mix.raise(
    "SKUD_WIFI_PASSWORD must be 8 to 63 printable ASCII characters or a 64-digit hex PSK."
  )
end

config :vintage_net,
  regulatory_domain: "US",
  config: [
    {"eth0", %{type: VintageNetEthernet, ipv4: %{method: :dhcp}}},
    {"wlan0",
     %{
       type: VintageNetWiFi,
       vintage_net_wifi: %{
         networks: [%{key_mgmt: :wpa_psk, ssid: wifi_ssid, psk: wifi_password}]
       },
       ipv4: %{method: :dhcp}
     }}
  ]

config :mdns_lite,
  hosts: [:hostname, "skud"],
  ttl: 120,
  services: [
    %{id: :ssh, protocol: "ssh", transport: "tcp", port: 22},
    %{id: :sftp, protocol: "sftp-ssh", transport: "tcp", port: 22}
  ]
