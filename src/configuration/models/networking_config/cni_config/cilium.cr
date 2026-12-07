require "./cilium_connectivity_check"
require "../../../unknown_keys"

class Configuration::Models::NetworkingConfig::CNIConfig::Cilium
  include YAML::Serializable
  include YAML::Serializable::Unmapped
  include Configuration::UnknownKeys

  DEFAULT_ROUTING_MODE    = "tunnel"
  DEFAULT_ENCRYPTION_TYPE = "wireguard"

  getter chart_version : String = "v1.17.2"
  getter helm_values_path : String?
  getter mtu : Int32?
  getter underlay_mtu : Int32?
  getter connectivity_check : Configuration::Models::NetworkingConfig::CNIConfig::CiliumConnectivityCheck = Configuration::Models::NetworkingConfig::CNIConfig::CiliumConnectivityCheck.new
  getter encryption_type : String? = nil
  getter routing_mode : String? = nil
  getter tunnel_protocol : String? = nil
  getter hubble_enabled : Bool? = nil
  getter hubble_metrics : String? = nil
  getter hubble_relay_enabled : Bool? = nil
  getter hubble_ui_enabled : Bool? = nil
  getter k8s_service_host : String? = nil
  getter k8s_service_port : Int32? = nil
  getter operator_replicas : Int32? = nil
  getter operator_memory_request : String? = nil
  getter agent_memory_request : String? = nil
  # Cilium's socketLB.hostNamespaceOnly. Unset follows addons.gvisor.enabled, because socket-level
  # load balancing does not reach pods whose network stack is gVisor's.
  getter socket_lb_host_namespace_only : Bool? = nil

  def initialize
  end
end
