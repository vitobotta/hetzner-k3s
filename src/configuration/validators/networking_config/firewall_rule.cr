require "ipaddress"
require "../port_range"

class Configuration::Validators::NetworkingConfig::FirewallRule
  PROTOCOLS  = %w(tcp udp icmp esp gre)
  DIRECTIONS = %w(in out)

  getter errors : Array(String)
  getter rule : Configuration::Models::NetworkingConfig::FirewallRule
  getter index : Int32

  def initialize(@errors, @rule, @index = 0)
  end

  def validate
    validate_protocol
    validate_port

    # Which list of networks applies depends on the direction, so with a wrong direction there
    # is nothing to check them against, and a second error would point at the wrong key.
    return unless validate_direction

    if rule.direction == "in"
      validate_ips(rule.source_ips, "source_ips")
    else
      validate_ips(rule.destination_ips, "destination_ips")
    end
  end

  # Every message starts with where the rule is, since there can be dozens of them.
  private def prefix : String
    "networking.allowed_networks.custom_firewall_rules[#{index}]"
  end

  private def validate_protocol
    return if PROTOCOLS.includes?(rule.protocol)

    errors << "#{prefix}.protocol must be one of #{PROTOCOLS.join(", ")} (given #{rule.protocol})"
  end

  private def validate_direction : Bool
    return true if DIRECTIONS.includes?(rule.direction)

    errors << "#{prefix}.direction must be 'in' or 'out' (given #{rule.direction})"
    false
  end

  private def validate_port
    # Port is only relevant for TCP and UDP; all other protocols ignore the port field.
    return if rule.protocol != "tcp" && rule.protocol != "udp"
    return if rule.port == "any" || Configuration::Validators::PortRange.parse(rule.port)

    errors << "#{prefix}.port must be a port (\"443\"), a range with the lower port first (\"8000-8100\"), both between 1 and 65535, or \"any\" (given #{rule.port})"
  end

  private def validate_ips(ips : Array(String), key : String)
    if ips.empty?
      errors << "#{prefix}.#{key} must contain at least one CIDR"
      return
    end

    if ips.size > 100
      errors << "#{prefix}.#{key} supports a maximum of 100 CIDR blocks (got #{ips.size})"
    end

    ips.each { |cidr| validate_cidr_network(cidr, key) }
  end

  private def validate_cidr_network(cidr : String, key : String)
    IPAddress.new(cidr).network?
  rescue ArgumentError
    errors << "#{prefix}.#{key}: #{cidr} is not a valid CIDR"
  end
end
