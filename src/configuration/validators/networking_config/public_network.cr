require "ipaddress"
require "../../models/networking_config/public_network"
require "../../main"

class Configuration::Validators::NetworkingConfig::PublicNetwork
  getter errors : Array(String)
  getter public_network : Configuration::Models::NetworkingConfig::PublicNetwork
  getter settings : Configuration::Main

  def initialize(@errors, @public_network, @settings)
  end

  def validate
    validate_address_families
    validate_additional_trusted_networks
  end

  # Each one opens every port of every node, so a typo must not slip through as a broader network.
  private def validate_additional_trusted_networks
    public_network.additional_trusted_networks.each do |cidr|
      begin
        address = IPAddress.new(cidr)
        unless address.ipv4?
          errors << "networking.public_network.additional_trusted_networks: #{cidr} is not an IPv4 address or network (the local firewall only filters IPv4)"
          next
        end
        errors << "networking.public_network.additional_trusted_networks: #{cidr} would trust the whole internet" if address.prefix.to_i == 0
      rescue ArgumentError
        errors << "networking.public_network.additional_trusted_networks: #{cidr} is not a valid IPv4 address or network in CIDR notation"
      end
    end
  end

  # Without a public address only the private one is left, so it has to be the one to connect to.
  private def validate_address_families
    return if public_network.ipv4 || public_network.ipv6

    unless settings.networking.private_network.enabled && settings.networking.ssh.use_private_ip
      errors << "networking.public_network.ipv4 and networking.public_network.ipv6 are both false: enable a private network and set networking.ssh.use_private_ip to true"
    end
  end
end
