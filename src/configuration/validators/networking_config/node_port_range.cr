require "../port_range"

class Configuration::Validators::NetworkingConfig::NodePortRange
  getter errors : Array(String)
  getter node_port_range : String

  def initialize(@errors, @node_port_range)
  end

  def validate
    return if Configuration::Validators::PortRange.parse(node_port_range)

    errors << "networking.node_port_range must be a single port (\"30000\") or a range (\"30000-32767\") of ports between 1 and 65535, with the lower one first (given #{node_port_range})"
  end
end
