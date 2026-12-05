require "../../unknown_keys"

module Configuration
  module Models
    module AddonsConfig
      class SystemUpgradeController
        include YAML::Serializable
        include YAML::Serializable::Unmapped
        include Configuration::UnknownKeys

        # Defaulted so a block that only sets another key works, instead of failing to parse.
        getter enabled : Bool = true
        getter deployment_manifest_url : String = "https://github.com/rancher/system-upgrade-controller/releases/download/v0.21.1/system-upgrade-controller.yaml"
        getter crd_manifest_url : String = "https://github.com/rancher/system-upgrade-controller/releases/download/v0.21.1/crd.yaml"

        def initialize(@enabled : Bool = true)
        end

        def enabled?
          enabled
        end
      end
    end
  end
end
