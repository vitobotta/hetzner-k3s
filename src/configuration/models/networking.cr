require "./networking_config/cni"
require "./networking_config/allowed_networks"
require "./networking_config/private_network"
require "./networking_config/public_network"
require "./networking_config/ssh"
require "./networking_config/tailscale"
require "../unknown_keys"

module Configuration
  module Models
    class Networking
      include YAML::Serializable
      include YAML::Serializable::Unmapped
      include Configuration::UnknownKeys

      getter cni : ::Configuration::Models::NetworkingConfig::CNI = ::Configuration::Models::NetworkingConfig::CNI.new
      getter private_network : ::Configuration::Models::NetworkingConfig::PrivateNetwork = ::Configuration::Models::NetworkingConfig::PrivateNetwork.new
      getter public_network : ::Configuration::Models::NetworkingConfig::PublicNetwork = ::Configuration::Models::NetworkingConfig::PublicNetwork.new
      getter allowed_networks : ::Configuration::Models::NetworkingConfig::AllowedNetworks = ::Configuration::Models::NetworkingConfig::AllowedNetworks.new
      getter ssh : ::Configuration::Models::NetworkingConfig::SSH = ::Configuration::Models::NetworkingConfig::SSH.new
      getter tailscale : ::Configuration::Models::NetworkingConfig::Tailscale = ::Configuration::Models::NetworkingConfig::Tailscale.new
      getter node_port_firewall_enabled : Bool = true
      getter node_port_range : String = "30000-32767"
      getter cluster_cidr : String = "10.244.0.0/16"
      getter service_cidr : String = "10.43.0.0/16"
      getter cluster_dns : String = "10.43.0.10"
      getter cluster_domain : String?
      # Keeps pods (and non-root processes on the nodes) away from the Hetzner metadata service, which
      # serves each server's cloud-init user data, secrets included, to anyone who asks. The Hetzner
      # CSI driver keeps its access.
      getter restrict_metadata_service : Bool = true

      # Whether the nodes filter their own traffic. The local firewall is only ever installed
      # without a private network, whatever `use_local_firewall` says, so this, and not the
      # setting, is what decides that the Hetzner firewall can be left out.
      def local_firewall_in_effect? : Bool
        !private_network.enabled && public_network.use_local_firewall
      end

      def node_port_range_iptables : String
        node_port_range.includes?("-") ? node_port_range.gsub("-", ":") : node_port_range
      end

      def initialize
      end
    end
  end
end
