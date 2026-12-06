require "json"

class Hetzner::Firewall
  include JSON::Serializable

  property id : Int64
  property name : String
end
