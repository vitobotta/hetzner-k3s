require "../../unknown_keys"

module Configuration
  module Models
    module AddonsConfig
      class GVisor
        include YAML::Serializable
        include YAML::Serializable::Unmapped
        include Configuration::UnknownKeys

        # The runsc build to install. "latest" takes the newest build from the gVisor apt repository's
        # release channel when a node first gets gVisor and never upgrades it afterwards. A release
        # date (20261207, or 20261207.3 as gVisor names its builds) installs from that release's own
        # channel instead, so every node gets the same build and a pin keeps working after newer
        # releases ship. apt cannot select a point release, so a suffix after the date is ignored and
        # the channel's newest point release is installed.
        DEFAULT_VERSION = "latest"

        VERSION_FORMAT = /\A(latest|\d{8}(\.\d+)?)\z/

        # Whether to enable gVisor (runsc) as an additional container runtime
        property enabled : Bool = false

        # "latest", or the gVisor release date to pin (see DEFAULT_VERSION)
        property version : String = DEFAULT_VERSION

        def initialize(@enabled : Bool = false, @version : String = DEFAULT_VERSION)
        end

        def enabled?
          enabled
        end
      end
    end
  end
end
