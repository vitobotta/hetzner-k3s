require "yaml"
require "../../secret_environment"
require "../../unknown_keys"

class Configuration::Models::NetworkingConfig::Tailscale
  include YAML::Serializable
  include YAML::Serializable::Unmapped
  include Configuration::UnknownKeys

  getter enabled : Bool = false
  getter hostname_suffix : String = ""
  # Resolved at call time: the config file, then TAILSCALE_AUTH_KEY, then `.env`.
  @[YAML::Field(key: "auth_key")]
  getter auth_key_from_config : String = ""

  # Optional exact package version to install from Tailscale's repository.
  # When empty, the repository's current stable package is used.
  getter version : String = ""

  def initialize
  end

  def auth_key : String
    Configuration::SecretEnvironment.resolve(auth_key_from_config, "TAILSCALE_AUTH_KEY")
  end

  # Suffix used to route SSH connections through the tailnet.
  # Returns an empty string when Tailscale is disabled, so SSH falls back to IPs.
  def ssh_hostname_suffix : String
    enabled ? hostname_suffix : ""
  end
end
