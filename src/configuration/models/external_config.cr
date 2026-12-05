require "yaml"
require "./external_node"
require "../secret_environment"
require "../unknown_keys"

class Configuration::Models::ExternalConfig
  include YAML::Serializable
  include YAML::Serializable::Unmapped
  include Configuration::UnknownKeys

  PROVIDER_GENERIC = "generic"
  PROVIDER_ROBOT   = "robot"

  property provider : String = PROVIDER_GENERIC
  # Resolved at call time: the config file, then ROBOT_USER / ROBOT_PASSWORD, then `.env`.
  @[YAML::Field(key: "robot_user")]
  property robot_user_from_config : String = ""
  @[YAML::Field(key: "robot_password")]
  property robot_password_from_config : String = ""
  property nodes : Array(Configuration::Models::ExternalNode) = [] of Configuration::Models::ExternalNode

  def initialize
  end

  def robot_user : String
    Configuration::SecretEnvironment.resolve(robot_user_from_config, "ROBOT_USER")
  end

  def robot_password : String
    Configuration::SecretEnvironment.resolve(robot_password_from_config, "ROBOT_PASSWORD")
  end

  def generic? : Bool
    provider == PROVIDER_GENERIC
  end

  def robot? : Bool
    provider == PROVIDER_ROBOT
  end
end
