require "../../unknown_keys"

class Configuration::Models::NetworkingConfig::PrivateNetwork
  include YAML::Serializable
  include YAML::Serializable::Unmapped
  include Configuration::UnknownKeys

  getter enabled : Bool = true
  getter subnet : String = "10.0.0.0/16"
  getter existing_network_name : String = ""
  getter external_routing : Bool = false

  def initialize
  end
end
