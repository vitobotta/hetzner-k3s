require "../../unknown_keys"

module Configuration
  module Models
    module AddonsConfig
      class CloudControllerManager
        include YAML::Serializable
        include YAML::Serializable::Unmapped
        include Configuration::UnknownKeys

        # Defaulted so a block that only sets another key works, instead of failing to parse.
        getter enabled : Bool = true
        getter manifest_url : String = "https://github.com/hetznercloud/hcloud-cloud-controller-manager/releases/download/v1.39.3/ccm-networks.yaml"

        def initialize(@enabled : Bool = true)
        end

        def enabled?
          enabled
        end
      end
    end
  end
end
