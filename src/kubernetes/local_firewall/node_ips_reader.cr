require "../../configuration/loader"
require "../util"
require "./setup"

# Lets every node read the ConfigMap with the node addresses, and nothing else. Applied on every
# `create` before the firewall files are deployed, so a node running the new firewall can read the
# list as soon as one is published.
class Kubernetes::LocalFirewall::NodeIpsReader
  include Kubernetes::Util

  private getter configuration : Configuration::Loader
  private getter settings : Configuration::Main

  def initialize(@configuration, @settings)
  end

  def apply : Nil
    return unless settings.networking.local_firewall_in_effect?

    apply_manifest_from_yaml(
      Kubernetes::LocalFirewall::Setup.node_ips_reader_manifest,
      "Failed to let the nodes read the #{Kubernetes::LocalFirewall::Setup::NODE_IPS_CONFIGMAP} ConfigMap"
    )
  end

  # The masters accept a new worker only once the publisher has listed it, so the workers wait for
  # the first list. Bounded: on a timeout the run goes on, the workers' k3s agents keep retrying, and
  # this says where to look.
  def wait_for_list(timeout : Time::Span = 3.minutes) : Nil
    return unless settings.networking.local_firewall_in_effect?

    deadline = Time.monotonic + timeout
    loop do
      result = run_shell_command(
        "kubectl -n kube-system get configmap #{Kubernetes::LocalFirewall::Setup::NODE_IPS_CONFIGMAP} -o jsonpath='{.data.ips}'",
        configuration.kubeconfig_path,
        settings.hetzner_token,
        abort_on_error: false,
        print_output: false
      )
      return if result.success? && !result.output.strip.empty?

      if Time.monotonic >= deadline
        log_line "The masters have not published the node addresses yet. New workers may take longer to join; check `journalctl -u #{Kubernetes::LocalFirewall::Setup::PUBLISHER_SERVICE_NAME}` on the masters", log_prefix: default_log_prefix
        return
      end

      sleep 5.seconds
    end
  end

  private def default_log_prefix : String
    "Local Firewall"
  end
end
