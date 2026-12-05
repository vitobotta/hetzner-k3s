require "../../models/node_pool"

class Configuration::Validators::NodePoolConfig::Autoscaling
  getter errors : Array(String)
  getter pool : Configuration::Models::NodePool

  def initialize(@errors, @pool)
  end

  def validate
    autoscaling_settings = pool.try(&.autoscaling)
    return unless autoscaling_settings && autoscaling_settings.enabled

    min = autoscaling_settings.min_instances
    max = autoscaling_settings.max_instances

    # A negative minimum is rendered into the autoscaler's --nodes argument as it is.
    errors << "Autoscaling settings for pool #{pool.name} are invalid: min_instances cannot be negative (given #{min})" if min < 0
    errors << "Autoscaling settings for pool #{pool.name} are invalid: max_instances must be greater than min_instances (given min_instances #{min}, max_instances #{max})" if max <= min
  end
end
