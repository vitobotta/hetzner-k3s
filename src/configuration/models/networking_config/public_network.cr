require "../../secret_environment"
require "../../unknown_keys"

class Configuration::Models::NetworkingConfig::PublicNetwork
  include YAML::Serializable
  include YAML::Serializable::Unmapped
  include Configuration::UnknownKeys

  getter ipv4 : Bool = true
  getter ipv6 : Bool = true
  # No longer used: the local firewall used to ask this server for the node addresses, sending it a
  # Hetzner token. Accepted so existing configurations still load; the loader says it can go.
  getter hetzner_ips_query_server_url : String?
  # No longer used either, for the same reason. Resolved as before (the config file, then
  # HETZNER_IPS_TOKEN, then `.env`) only to tell the user that the token can be revoked.
  @[YAML::Field(key: "hetzner_ips_token")]
  getter hetzner_ips_token_from_config : String?
  # Networks the local firewall of every node trusts as if they were nodes of the cluster (all ports
  # open to them), for servers outside the cluster that have to reach its nodes. Only the cluster's
  # own servers and load balancers are trusted otherwise.
  getter additional_trusted_networks : Array(String) = [] of String
  # Filtering inside the VMs, instead of Hetzner's own cloud firewall.
  getter use_local_firewall : Bool = false
  # Hetzner's cloud firewall, attached by label selector. Separate from use_local_firewall: with both
  # off the nodes have no filtering at all.
  getter use_hetzner_firewall : Bool = true

  def initialize
  end

  # nil when no source has a value.
  def hetzner_ips_token : String?
    Configuration::SecretEnvironment.resolve(hetzner_ips_token_from_config.to_s, "HETZNER_IPS_TOKEN").presence
  end
end
