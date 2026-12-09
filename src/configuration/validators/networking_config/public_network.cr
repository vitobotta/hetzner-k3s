require "../../models/networking_config/public_network"
require "../../main"

class Configuration::Validators::NetworkingConfig::PublicNetwork
  getter errors : Array(String)
  getter public_network : Configuration::Models::NetworkingConfig::PublicNetwork
  getter settings : Configuration::Main

  def initialize(@errors, @public_network, @settings)
  end

  def validate
    validate_hetzner_ips_query_server_url
    validate_address_families
    validate_ips_token
  end

  # A blank key falls through to HETZNER_IPS_TOKEN and `.env`, so it is only an error when no source
  # supplies a value: the nodes would otherwise get the read-write token without a word.
  private def validate_ips_token
    raw = public_network.hetzner_ips_token_from_config
    return if raw.nil?
    return unless raw.strip.empty?
    return if public_network.hetzner_ips_token

    errors << "networking.public_network.hetzner_ips_token is set but empty and HETZNER_IPS_TOKEN has no value. Remove the key to fall back to hetzner_token."
  end

  private def validate_hetzner_ips_query_server_url
    return unless settings.networking.local_firewall_in_effect?

    # Blank is as good as missing: the firewall script would ask "/ips" of no host at all. No
    # scheme is asked for, because the script hands the value to curl, which takes a bare host.
    return unless public_network.hetzner_ips_query_server_url.to_s.strip.empty?

    errors << "networking.public_network.hetzner_ips_query_server_url must be set when the private network is disabled and the local firewall is used"
  end

  # Without a public address only the private one is left, so it has to be the one to connect to.
  private def validate_address_families
    return if public_network.ipv4 || public_network.ipv6

    unless settings.networking.private_network.enabled && settings.networking.ssh.use_private_ip
      errors << "networking.public_network.ipv4 and networking.public_network.ipv6 are both false: enable a private network and set networking.ssh.use_private_ip to true"
    end
  end
end
