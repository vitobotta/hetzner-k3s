require "../../../unknown_keys"

class Configuration::Models::NetworkingConfig::CNIConfig::Flannel
  include YAML::Serializable
  include YAML::Serializable::Unmapped
  include Configuration::UnknownKeys

  getter disable_kube_proxy : Bool = false

  def initialize
  end

  def disable_kube_proxy? : Bool
    disable_kube_proxy
  end
end
