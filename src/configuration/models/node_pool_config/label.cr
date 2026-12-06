require "yaml"
require "../../unknown_keys"

class Configuration::Models::NodePoolConfig::Label
  include YAML::Serializable
  include YAML::Serializable::Unmapped
  include Configuration::UnknownKeys

  property key : String?
  property value : String?
end
