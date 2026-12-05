require "../../unknown_keys"

module Configuration
  module Models
    module AddonsConfig
      class CSIDriver
        include YAML::Serializable
        include YAML::Serializable::Unmapped
        include Configuration::UnknownKeys

        # Defaulted so a block that only sets another key works, instead of failing to parse.
        getter enabled : Bool = true
        getter manifest_url : String = "https://raw.githubusercontent.com/hetznercloud/csi-driver/v2.25.0/deploy/kubernetes/hcloud-csi.yml"

        def initialize(@enabled : Bool = true)
        end

        def enabled?
          enabled
        end
      end
    end
  end
end
