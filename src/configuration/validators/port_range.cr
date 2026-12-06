# A port or a range of ports, as the node port range and the firewall rules take them.
module Configuration::Validators::PortRange
  PATTERN = /\A(\d{1,5})(?:-(\d{1,5}))?\z/

  # The first and last port, the same one twice for a single port. nil when the value is not a
  # port or a range, when a port is outside 1..65535, or when the range runs backwards.
  def self.parse(value : String) : Tuple(Int32, Int32)?
    match = PATTERN.match(value)
    return nil unless match

    first = match[1].to_i
    last = match[2]?.try(&.to_i) || first

    return nil unless valid_port?(first) && valid_port?(last) && first <= last

    {first, last}
  end

  def self.valid_port?(port : Int) : Bool
    port >= 1 && port <= 65_535
  end
end
