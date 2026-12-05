require "yaml"
require "../../unknown_keys"

class Configuration::Models::NodePoolConfig::Autoscaling
  include YAML::Serializable
  include YAML::Serializable::Unmapped
  include Configuration::UnknownKeys

  property enabled : Bool = false
  property min_instances : Int32 = 0
  property max_instances : Int32 = 0
end
