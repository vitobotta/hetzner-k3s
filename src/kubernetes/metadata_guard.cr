require "crinja"
require "../configuration/main"
require "./node_kubectl"

# Keeps the Hetzner metadata service, which serves every server's cloud-init user data without
# authentication, away from pods and from non-root processes on the nodes
# (networking.restrict_metadata_service). Two parts:
#
#   - a small systemd service on every node (templates/metadata_guard), installed by the master and
#     worker install scripts, so it reaches masters, static workers, autoscaled nodes (through their
#     cloud-init) and external nodes alike. It rejects non-root host processes and, with Flannel,
#     drops pod traffic to the service except from the hcloud-csi pods;
#   - with Cilium, a CiliumClusterwideNetworkPolicy instead of the pod part
#     (Kubernetes::Software::MetadataServicePolicy).
class Kubernetes::MetadataGuard
  GUARD_SCRIPT  = {{ read_file("#{__DIR__}/../../templates/metadata_guard/metadata_guard.sh") }}
  GUARD_SERVICE = {{ read_file("#{__DIR__}/../../templates/metadata_guard/metadata_guard.service") }}

  SCRIPT_PATH  = "/usr/local/bin/hetzner-k3s-metadata-guard"
  SERVICE_NAME = "hetzner-k3s-metadata-guard.service"
  SERVICE_PATH = "/etc/systemd/system/#{SERVICE_NAME}"

  # The pods' traffic is filtered on the node only with Flannel: Cilium enforces its own policy
  # (and can route pod traffic past iptables), and with a CNI that hetzner-k3s does not install
  # nothing is known about the path.
  def self.filter_pod_traffic?(settings : Configuration::Main) : Bool
    cni = settings.networking.cni
    cni.enabled? && cni.flannel?
  end

  def self.render_script(settings : Configuration::Main) : String
    Crinja.render(GUARD_SCRIPT, {
      cluster_cidr:       settings.networking.cluster_cidr,
      filter_pod_traffic: filter_pod_traffic?(settings).to_s,
      node_kubectl:       ::Kubernetes::NodeKubectl::FUNCTIONS.chomp,
    })
  end

  # Shell for the install scripts. Written as plain text in quoted heredocs, not base64, so it
  # compresses well in the autoscaler's cloud-init, which Hetzner caps at 32 KiB. The service is
  # restarted only when a file changed, so a re-run of create does not touch a running guard.
  def self.install_snippet(settings : Configuration::Main) : String
    return removal_snippet unless settings.networking.restrict_metadata_service

    <<-SH
    # Keep the metadata service (and the user data it serves) away from pods and non-root processes.
    metadata_guard_changed=false
    metadata_guard_temp=$(mktemp)
    cat >"$metadata_guard_temp" <<'HETZNER_K3S_METADATA_GUARD'
    #{render_script(settings).chomp}
    HETZNER_K3S_METADATA_GUARD
    if ! cmp -s "$metadata_guard_temp" #{SCRIPT_PATH}; then
      install -m 0755 "$metadata_guard_temp" #{SCRIPT_PATH}
      metadata_guard_changed=true
    fi
    cat >"$metadata_guard_temp" <<'HETZNER_K3S_METADATA_GUARD_UNIT'
    #{GUARD_SERVICE.chomp}
    HETZNER_K3S_METADATA_GUARD_UNIT
    if ! cmp -s "$metadata_guard_temp" #{SERVICE_PATH}; then
      install -m 0644 "$metadata_guard_temp" #{SERVICE_PATH}
      metadata_guard_changed=true
    fi
    rm -f "$metadata_guard_temp"
    systemctl daemon-reload
    systemctl enable #{SERVICE_NAME} >/dev/null 2>&1 || true
    if [ "$metadata_guard_changed" = "true" ]; then
      systemctl restart #{SERVICE_NAME}
    else
      systemctl start #{SERVICE_NAME}
    fi
    SH
  end

  # networking.restrict_metadata_service: false takes the guard and its rules away again.
  def self.removal_snippet : String
    <<-SH
    # networking.restrict_metadata_service is off: remove the metadata service guard if present.
    if [ -f #{SERVICE_PATH} ]; then
      systemctl disable --now #{SERVICE_NAME} >/dev/null 2>&1 || true
      #{SCRIPT_PATH} remove || true
      rm -f #{SERVICE_PATH} #{SCRIPT_PATH}
      systemctl daemon-reload
    fi
    SH
  end
end
