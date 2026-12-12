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
        # suffix after the date is ignored and the channel's newest point release is installed, on new
        # nodes at setup and on existing ones by the upgrade plan once a newer one ships. The
        # default is pinned like the other addon versions and bumped with hetzner-k3s releases, since
        # gVisor fixes, security ones included, only ship in new releases. "latest" follows the newest
        # release: create looks up its date on every run and rolls the nodes to it.
        DEFAULT_VERSION = "20261207"

        VERSION_FORMAT = /\A(latest|\d{8}(\.\d+)?)\z/

        # The image of the System Upgrade Controller job that upgrades runsc on a node. The job runs
        # the node's own shell through nsenter, so the image only needs nsenter (BusyBox has it). It is
        # pinned by digest because the job runs privileged on every node.
        UPGRADE_IMAGE = "alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2"

        # Whether to enable gVisor (runsc) as an additional container runtime
        property enabled : Bool = false

        # The gVisor release date to install, or "latest" (see DEFAULT_VERSION)
        property version : String = DEFAULT_VERSION

        # The release date create settled on for this run: the configured date, or for "latest" the
        # date of the newest release. Never read from or written to the configuration file.
        @[YAML::Field(ignore: true)]
        property resolved_date : String? = nil

        # The newest build of that date (20261207.4) when create could read it, which the upgrade plan
        # records so that a newer point release of the same date is rolled out too. Never read from or
        # written to the configuration file.
        @[YAML::Field(ignore: true)]
        property resolved_build : String? = nil

        def initialize(@enabled : Bool = false, @version : String = DEFAULT_VERSION)
        end

        def enabled?
          enabled
        end

        def latest? : Bool
          version == "latest"
        end

        # The date part of a configured release date, nil for "latest".
        def configured_date : String?
          latest? ? nil : version.split(".").first
        end

        # The apt channel the node scripts install from: the date create resolved, otherwise the
        # configured date, and gVisor's release channel for an unresolved "latest".
        def channel : String
          resolved_date || configured_date || "release"
        end
      end
    end
  end
end
