require "../../models/node_pool_config/taint"

class Configuration::Validators::NodePoolConfig::Taints
  EFFECTS = {"NoSchedule", "PreferNoSchedule", "NoExecute"}

  getter errors : Array(String)
  getter pool_type : Symbol
  getter taints : Array(Configuration::Models::NodePoolConfig::Taint)?
  getter pool_name : String?

  def initialize(@errors, @pool_type, @taints, @pool_name = nil)
  end

  def validate
    taints.try &.each do |taint|
      key = taint.key
      value = taint.value

      if key.nil? || value.nil?
        errors << "#{description} has a taint without a key or a value"
        next
      end

      # The value is `value` or `value:Effect`, and the effect goes to the kubelet as written:
      # with one it does not know, the node never registers.
      parts = value.split(":")
      next if parts.size == 1
      next if parts.size == 2 && EFFECTS.includes?(parts[1])

      errors << "#{description} has the taint #{key}=#{value}, whose effect must be one of #{EFFECTS.join(", ")} (written as value:Effect)"
    end
  end

  private def description : String
    pool_type == :masters ? "The masters pool" : "Worker node pool '#{pool_name}'"
  end
end
