require "../../unknown_keys"

module Configuration
  module Models
    module AddonsConfig
      class GVisor
        include YAML::Serializable
        include YAML::Serializable::Unmapped
        include Configuration::UnknownKeys

        # The runsc build to install: a gVisor release date (20261207, or 20261207.3 as gVisor names
        # its builds) installs from that release's own apt channel, so every node gets the same build
        # and the pin keeps working after newer releases ship. apt cannot select a point release, so a
        # suffix after the date is ignored and the channel's newest point release is installed. The
        # default is pinned like the other addon versions and bumped with hetzner-k3s releases, since
        # gVisor fixes, security ones included, only ship in new releases. "latest" takes the newest
        # build from the release channel when a node first gets gVisor and never upgrades it.
        DEFAULT_VERSION = "20261207"

        VERSION_FORMAT = /\A(latest|\d{8}(\.\d+)?)\z/

        # Whether to enable gVisor (runsc) as an additional container runtime
        property enabled : Bool = false

        # The gVisor release date to install, or "latest" (see DEFAULT_VERSION)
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
