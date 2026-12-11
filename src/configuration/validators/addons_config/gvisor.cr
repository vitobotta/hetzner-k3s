require "../../models/addons_config/gvisor"

class Configuration::Validators::AddonsConfig::GVisor
  getter errors : Array(String)
  getter gvisor : Configuration::Models::AddonsConfig::GVisor

  def initialize(@errors, @gvisor)
  end

  # The version is written into the node install scripts and names an apt channel, so anything other
  # than "latest" or a release date would fail on every node, or end up inside a shell command.
  def validate
    return unless gvisor.enabled?
    return if gvisor.version.matches?(Configuration::Models::AddonsConfig::GVisor::VERSION_FORMAT)

    errors << "addons.gvisor.version must be \"latest\" or a gVisor release date such as \"20261207\" (a point suffix such as \"20261207.3\" is accepted), got #{gvisor.version.inspect}"
  end
end
