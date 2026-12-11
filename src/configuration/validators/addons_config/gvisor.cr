require "../../models/addons_config/gvisor"
require "../../models/addons_config/system_upgrade_controller"

class Configuration::Validators::AddonsConfig::GVisor
  getter errors : Array(String)
  getter gvisor : Configuration::Models::AddonsConfig::GVisor
  getter system_upgrade_controller : Configuration::Models::AddonsConfig::SystemUpgradeController

  def initialize(@errors, @gvisor, @system_upgrade_controller)
  end

  # The version is written into the node install scripts and names an apt channel, so anything other
  # than "latest" or a release date would fail on every node, or end up inside a shell command.
  #
  # Nodes that already have runsc are upgraded only by the gvisor plan of the System Upgrade
  # Controller, so gVisor cannot be enabled without it.
  def validate
    return unless gvisor.enabled?

    unless system_upgrade_controller.enabled?
      errors << "addons.gvisor needs addons.system_upgrade_controller.enabled: true, since the System Upgrade Controller is what upgrades runsc on the nodes"
    end

    return if gvisor.version.matches?(Configuration::Models::AddonsConfig::GVisor::VERSION_FORMAT)

    errors << "addons.gvisor.version must be \"latest\" or a gVisor release date such as \"20261207\" (a point suffix such as \"20261207.3\" is accepted), got #{gvisor.version.inspect}"
  end
end
