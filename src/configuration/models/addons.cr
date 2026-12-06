require "./addons_config/cluster_autoscaler"
require "./addons_config/csi_driver"
require "./addons_config/cloud_controller_manager"
require "./addons_config/system_upgrade_controller"
require "./addons_config/embedded_registry_mirror"
require "./addons_config/coredns"
require "./addons_config/local_path_storage_class"
require "./addons_config/gvisor"
require "../unknown_keys"

module Configuration
  module Models
    class Addons
      include YAML::Serializable
      include YAML::Serializable::Unmapped
      include Configuration::UnknownKeys

      # Generic toggle struct - can be extended later with more settings per addon
      class Toggle
        include YAML::Serializable
        include YAML::Serializable::Unmapped
        include Configuration::UnknownKeys

        # Off unless asked for, as when the block is absent: these are the k3s addons the tool
        # disables by default.
        getter enabled : Bool = false

        def initialize(@enabled : Bool = true)
        end

        def enabled?
          enabled
        end
      end

      # Addons with simple configuration options
      getter traefik : Toggle = Toggle.new(false)
      getter servicelb : Toggle = Toggle.new(false)
      getter metrics_server : Toggle = Toggle.new(false)
      getter local_path_storage_class : Configuration::Models::AddonsConfig::LocalPathStorageClass = Configuration::Models::AddonsConfig::LocalPathStorageClass.new

      # Addons with more complex configuration options
      getter csi_driver : Configuration::Models::AddonsConfig::CSIDriver = Configuration::Models::AddonsConfig::CSIDriver.new
      getter cluster_autoscaler : Configuration::Models::AddonsConfig::ClusterAutoscaler = Configuration::Models::AddonsConfig::ClusterAutoscaler.new
      getter cloud_controller_manager : Configuration::Models::AddonsConfig::CloudControllerManager = Configuration::Models::AddonsConfig::CloudControllerManager.new
      getter system_upgrade_controller : Configuration::Models::AddonsConfig::SystemUpgradeController = Configuration::Models::AddonsConfig::SystemUpgradeController.new
      getter embedded_registry_mirror : Configuration::Models::AddonsConfig::EmbeddedRegistryMirror = Configuration::Models::AddonsConfig::EmbeddedRegistryMirror.new
      getter coredns : Configuration::Models::AddonsConfig::CoreDNS = Configuration::Models::AddonsConfig::CoreDNS.new
      getter gvisor : Configuration::Models::AddonsConfig::GVisor = Configuration::Models::AddonsConfig::GVisor.new

      def initialize
      end
    end
  end
end
