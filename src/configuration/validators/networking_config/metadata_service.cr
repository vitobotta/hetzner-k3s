require "../../models/networking"

# The pods' access to the metadata service is cut with a CiliumClusterwideNetworkPolicy when Cilium
# is the CNI. That policy only denies one address because it sets enableDefaultDeny to false, which
# Cilium reads from 1.16 on: older agents would put every pod into default-deny for egress instead.
class Configuration::Validators::NetworkingConfig::MetadataService
  MINIMUM_CILIUM_MAJOR =  1
  MINIMUM_CILIUM_MINOR = 16

  getter errors : Array(String)
  getter networking : Configuration::Models::Networking

  def initialize(@errors, @networking)
  end

  def validate
    return unless networking.restrict_metadata_service
    return unless networking.cni.enabled && networking.cni.cilium?

    version = networking.cni.cilium.chart_version.strip.match(/^v?(\d+)\.(\d+)/)
    return unless version

    major, minor = version[1].to_i, version[2].to_i
    return if major > MINIMUM_CILIUM_MAJOR || (major == MINIMUM_CILIUM_MAJOR && minor >= MINIMUM_CILIUM_MINOR)

    errors << "networking.restrict_metadata_service needs Cilium 1.16 or newer (networking.cni.cilium.chart_version is #{networking.cni.cilium.chart_version}): upgrade Cilium, or set restrict_metadata_service to false"
  end
end
