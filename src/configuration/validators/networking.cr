require "../../hetzner/client"
require "../models/networking"
require "../models/networking_config/cni"
require "../models/networking_config/allowed_networks"
require "../models/networking_config/private_network"
require "../models/networking_config/public_network"
require "../models/networking_config/ssh"
require "./networking_config/cni"
require "./networking_config/allowed_networks"
require "./networking_config/node_port_range"
require "./networking_config/private_network"
require "./networking_config/public_network"
require "./networking_config/ssh"
require "./external_routing"
require "./networking_config/tailscale"
require "./networking_config/metadata_service"

class Configuration::Validators::Networking
  getter errors : Array(String)
  getter networking : Configuration::Models::Networking
  getter settings : Configuration::Main
  getter hetzner_client : Hetzner::Client
  getter private_network : Configuration::Models::NetworkingConfig::PrivateNetwork
  getter skip_current_ip_validation : Bool = false

  def initialize(@errors, @networking, @settings, @hetzner_client, @private_network, @skip_current_ip_validation = false)
  end

  def validate
    Configuration::Validators::ExternalRouting.new(errors, settings).validate
    Configuration::Validators::NetworkingConfig::CNI.new(errors, networking.cni, private_network, dual_stack?).validate
    Configuration::Validators::NetworkingConfig::AllowedNetworks.new(
      errors,
      networking.allowed_networks,
      skip_current_ip_validation: skip_current_ip_validation || networking.tailscale.enabled
    ).validate
    Configuration::Validators::NetworkingConfig::NodePortRange.new(errors, networking.node_port_range).validate
    Configuration::Validators::NetworkingConfig::PrivateNetwork.new(errors, private_network, hetzner_client).validate
    Configuration::Validators::NetworkingConfig::PublicNetwork.new(errors, networking.public_network, settings).validate
    Configuration::Validators::NetworkingConfig::MetadataService.new(errors, networking).validate
    Configuration::Validators::NetworkingConfig::SSH.new(errors, networking.ssh, hetzner_client, settings.cluster_name).validate
    Configuration::Validators::NetworkingConfig::Tailscale.new(errors, networking.tailscale).validate
  end

  # A pod network with an IPv6 CIDR needs an MTU of at least 1280 inside pods,
  # because the kernel does not bring up IPv6 below that.
  def dual_stack? : Bool
    Configuration::Models::NetworkingConfig::CNIConfig::CiliumMTU.dual_stack?(networking.cluster_cidr, networking.service_cidr)
  end
end
