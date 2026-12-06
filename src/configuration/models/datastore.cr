require "yaml"

require "./datastore_config/etcd"
require "../unknown_keys"

class Configuration::Models::Datastore
  include YAML::Serializable
  include YAML::Serializable::Unmapped
  include Configuration::UnknownKeys

  getter mode : String = "etcd"
  getter external_datastore_endpoint : String = ""
  getter etcd : ::Configuration::Models::DatastoreConfig::Etcd = ::Configuration::Models::DatastoreConfig::Etcd.new

  def initialize(@mode : String = "etcd", @external_datastore_endpoint : String = "", @etcd : ::Configuration::Models::DatastoreConfig::Etcd = ::Configuration::Models::DatastoreConfig::Etcd.new)
  end
end
