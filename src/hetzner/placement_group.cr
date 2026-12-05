require "json"

class Hetzner::PlacementGroup
  include JSON::Serializable

  property id : Int64
  property name : String
  property type : String
end
