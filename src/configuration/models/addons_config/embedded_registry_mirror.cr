require "../../unknown_keys"

module Configuration
  module Models
    module AddonsConfig
      class EmbeddedRegistryMirror
        include YAML::Serializable
        include YAML::Serializable::Unmapped
        include Configuration::UnknownKeys

        # Defaulted so a block that only sets another key works, instead of failing to parse.
        getter enabled : Bool = true
        getter private_registry_config : String = <<-YAML
          mirrors:
            "*":
          YAML

        def initialize(@enabled : Bool = true)
        end

        def enabled?
          enabled
        end
      end
    end
  end
end
