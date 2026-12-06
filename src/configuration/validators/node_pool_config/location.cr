require "../../models/node_pool"
require "../../../hetzner/location"

class Configuration::Validators::NodePoolConfig::Location
  getter errors : Array(String)
  getter pool : Configuration::Models::MasterNodePool | Configuration::Models::WorkerNodePool
  getter pool_type : Symbol
  getter masters_pool : Configuration::Models::MasterNodePool
  getter all_locations : Array(Hetzner::Location)
  getter private_network_enabled : Bool
  getter datastore_mode : String

  def initialize(@errors, @pool, @pool_type, @masters_pool, @all_locations, @private_network_enabled, @datastore_mode)
  end

  def self.network_zone_by_location(location)
    case location
    when "ash"
      "us-east"
    when "hil"
      "us-west"
    when "sin"
      "ap-southeast"
    else
      "eu-central"
    end
  end

  # That a location exists, and that there is one for every master, is checked always: a typo
  # used to pass whenever the zone rule did not apply (no private network), and failed at the
  # Hetzner API after the masters had been created. Only the zone rule depends on the network.
  def validate
    if pool_type == :masters
      validate_masters_pool_locations
    else
      validate_worker_pool_location
    end
  end

  private def zones_must_match?
    if pool_type == :masters
      private_network_enabled || datastore_mode == "etcd"
    else
      private_network_enabled
    end
  end

  private def validate_masters_pool_locations
    locations = masters_pool.locations
    count = masters_pool.instance_count

    # More locations than masters were ignored when the zone rule did not apply, and still are.
    if zones_must_match? ? locations.size != count : locations.size < count
      errors << "masters_pool.locations must list one location per master (#{locations.size} given for #{count} masters)"
      return
    end

    unknown = locations.reject { |location| location_exists?(location) }.uniq
    unless unknown.empty?
      errors << "masters_pool.locations: #{unknown.join(", ")} #{unknown.size == 1 ? "is not a Hetzner location" : "are not Hetzner locations"} (available: #{location_names})"
      return
    end

    return unless zones_must_match?

    zones = locations.map { |location| self.class.network_zone_by_location(location) }.uniq
    return if zones.size <= 1

    errors << "All masters must be in the same network zone when using a private network or the etcd datastore (masters_pool.locations spans #{zones.join(", ")})"
  end

  private def validate_worker_pool_location
    pool_location = pool.as(Configuration::Models::WorkerNodePool).location

    unless location_exists?(pool_location)
      errors << "Worker node pool '#{pool.name}': #{pool_location} is not a Hetzner location (available: #{location_names})"
      return
    end

    return unless zones_must_match?

    # No master location to compare with is reported for the masters pool already.
    masters_location = masters_pool.locations.first?
    return unless masters_location

    zone = self.class.network_zone_by_location(pool_location)
    masters_zone = self.class.network_zone_by_location(masters_location)
    return if zone == masters_zone

    errors << "Worker node pool '#{pool.name}' is in #{pool_location} (network zone #{zone}), but with a private network all nodes must be in the network zone of the masters (#{masters_zone})"
  end

  private def location_exists?(location_name)
    all_locations.any? { |loc| loc.name == location_name }
  end

  private def location_names : String
    all_locations.map(&.name).sort.join(", ")
  end
end
