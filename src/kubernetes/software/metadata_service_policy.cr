require "../../configuration/loader"
require "../../configuration/main"
require "../util"

# With Cilium, pods are kept away from the Hetzner metadata service by two
# CiliumClusterwideNetworkPolicies rather than by iptables on the node (Kubernetes::MetadataGuard),
# because Cilium can route pod traffic past iptables. They deny one address and nothing else:
# enableDefaultDeny is off in both directions, so a selected pod keeps every other connection.
#
# Only the Hetzner CSI driver keeps access, because its node plugin reads the server ID from the
# metadata service when it starts. The exemption is limited to kube-system, where only cluster
# admins create pods; anyone could put the label on a pod of their own namespace.
class Kubernetes::Software::MetadataServicePolicy
  include Kubernetes::Util

  POLICY_NAMES      = %w(hetzner-k3s-metadata-service hetzner-k3s-metadata-service-kube-system)
  METADATA_CIDR     = "169.254.169.254/32"
  NAMESPACE_LABEL   = "k8s:io.kubernetes.pod.namespace"
  CSI_LABEL_KEY     = "app.kubernetes.io/name"
  CSI_LABEL_VALUE   = "hcloud-csi"
  PRIVILEGED_SYSTEM = "kube-system"

  private getter configuration : Configuration::Loader
  private getter settings : Configuration::Main

  def initialize(@configuration, @settings)
  end

  def install : Nil
    return unless cilium?

    if settings.networking.restrict_metadata_service
      log_line "Restricting access to the Hetzner metadata service...", log_prefix: default_log_prefix
      apply_manifest_from_yaml(self.class.manifest, "Failed to restrict access to the Hetzner metadata service")
      log_line "...access restricted", log_prefix: default_log_prefix
    else
      remove
    end
  end

  def self.manifest : String
    <<-YAML
    apiVersion: cilium.io/v2
    kind: CiliumClusterwideNetworkPolicy
    metadata:
      name: #{POLICY_NAMES[0]}
    spec:
      description: "hetzner-k3s: no pod outside #{PRIVILEGED_SYSTEM} may reach the Hetzner metadata service, which serves the cloud-init user data of the server"
      endpointSelector:
        matchExpressions:
        - key: #{NAMESPACE_LABEL}
          operator: NotIn
          values: ["#{PRIVILEGED_SYSTEM}"]
      enableDefaultDeny:
        egress: false
        ingress: false
      egressDeny:
      - toCIDR: ["#{METADATA_CIDR}"]
    ---
    apiVersion: cilium.io/v2
    kind: CiliumClusterwideNetworkPolicy
    metadata:
      name: #{POLICY_NAMES[1]}
    spec:
      description: "hetzner-k3s: in #{PRIVILEGED_SYSTEM} only the Hetzner CSI driver may reach the Hetzner metadata service"
      endpointSelector:
        matchLabels:
          #{NAMESPACE_LABEL}: #{PRIVILEGED_SYSTEM}
        matchExpressions:
        - key: #{CSI_LABEL_KEY}
          operator: NotIn
          values: ["#{CSI_LABEL_VALUE}"]
      enableDefaultDeny:
        egress: false
        ingress: false
      egressDeny:
      - toCIDR: ["#{METADATA_CIDR}"]
    YAML
  end

  private def remove : Nil
    run_shell_command(
      "kubectl delete ciliumclusterwidenetworkpolicies.cilium.io #{POLICY_NAMES.join(" ")} --ignore-not-found",
      configuration.kubeconfig_path,
      settings.hetzner_token,
      abort_on_error: false,
      print_output: false
    )
  end

  private def cilium? : Bool
    settings.networking.cni.enabled? && settings.networking.cni.cilium?
  end

  private def default_log_prefix : String
    "Metadata service"
  end
end
