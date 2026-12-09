require "../../secret_environment"
require "../../unknown_keys"

class Configuration::Models::NetworkingConfig::PublicNetwork
  include YAML::Serializable
  include YAML::Serializable::Unmapped
  include Configuration::UnknownKeys

  getter ipv4 : Bool = true
  getter ipv6 : Bool = true
  getter hetzner_ips_query_server_url : String?
  # Optional read-only Hetzner token for the local firewall's node IP lookup, so the read-write token
  # does not have to sit on every node. Resolved at call time: the config file, then
  # HETZNER_IPS_TOKEN, then `.env`. Falls back to the main token when all three are unset.
  @[YAML::Field(key: "hetzner_ips_token")]
  getter hetzner_ips_token_from_config : String?
  # Filtering inside the VMs, instead of Hetzner's own cloud firewall.
  getter use_local_firewall : Bool = false
  # Hetzner's cloud firewall, attached by label selector. Separate from use_local_firewall: with both
  # off the nodes have no filtering at all.
  getter use_hetzner_firewall : Bool = true

  def initialize
  end

  # nil when no source has a value, so the callers fall back to hetzner_token.
  def hetzner_ips_token : String?
    Configuration::SecretEnvironment.resolve(hetzner_ips_token_from_config.to_s, "HETZNER_IPS_TOKEN").presence
  end
end
