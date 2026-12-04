require "crinja"
require "../configuration/loader"
require "../kubernetes/cli_version_record"
require "../kubernetes/util"
require "../util"
require "../util/shell"

class Cluster::Upgrade
  include Util
  include Util::Shell
  include Kubernetes::Util

  UPGRADE_PLAN_MANIFEST_FOR_MASTERS = {{ read_file("#{__DIR__}/../../templates/upgrade_plan_for_masters.yaml") }}
  UPGRADE_PLAN_MANIFEST_FOR_WORKERS = {{ read_file("#{__DIR__}/../../templates/upgrade_plan_for_workers.yaml") }}

  private getter configuration : Configuration::Loader
  private getter settings : Configuration::Main do
    configuration.settings
  end
  private getter new_k3s_version : String? do
    configuration.new_k3s_version
  end

  def initialize(@configuration, @skip_version_question : Bool = false)
  end

  # One instance for the check and the write, so a cluster found unreachable is not waited on twice.
  private getter version_record : Kubernetes::CliVersionRecord do
    Kubernetes::CliVersionRecord.new(configuration)
  end

  def run
    exit 1 unless version_record.verify(@skip_version_question)

    print "Please enter the cluster name to confirm that you want to upgrade it: "
    input = gets

    unless input.try(&.strip) == settings.cluster_name
      puts "Cluster name '#{input.try(&.strip)}' does not match '#{settings.cluster_name}'. Aborting upgrade."
      exit 1
    end

    log_line "k3s version upgrade started"
    ensure_kubectl_is_installed!

    version_record.record_version

    create_upgrade_plan_for_controlplane
    create_upgrade_plan_for_workers

    log_line "Upgrade will now start. Run `watch kubectl get nodes` to see the nodes being upgraded. This should take a few minutes for a small cluster."
    log_line "The API server may be briefly unavailable during the upgrade of the controlplane."

    update_k3s_version_in_configuration_file
  end

  private def default_log_prefix
    "K3s upgrade"
  end

  private def masters_upgrade_manifest
    Crinja.render(UPGRADE_PLAN_MANIFEST_FOR_MASTERS, {
      new_k3s_version: new_k3s_version,
    })
  end

  private def workers_count
    result = run_shell_command("kubectl get nodes | grep -v master | tail -n +2", configuration.kubeconfig_path, settings.hetzner_token, print_output: false)
    result.output.split("\n").size
  end

  private def create_upgrade_plan_for_controlplane
    command = "kubectl apply -f - <<-EOF\n#{masters_upgrade_manifest.strip}\nEOF"
    run_shell_command command, configuration.kubeconfig_path, settings.hetzner_token, error_message: "Failed to create upgrade plan for controlplane"
  end

  private def workers_upgrade_manifest
    Crinja.render(UPGRADE_PLAN_MANIFEST_FOR_WORKERS, {
      new_k3s_version:            new_k3s_version,
      worker_upgrade_concurrency: settings.k3s_upgrade_concurrency,
    })
  end

  private def create_upgrade_plan_for_workers
    return if workers_count.zero?

    command = "kubectl apply -f - <<-EOF\n#{workers_upgrade_manifest.strip}\nEOF"
    run_shell_command command, configuration.kubeconfig_path, settings.hetzner_token, error_message: "Failed to create upgrade plan for workers"
  end

  private def update_k3s_version_in_configuration_file
    path = configuration.configuration_file_path
    File.write(path, self.class.with_k3s_version(File.read(path), new_k3s_version.to_s))
  end

  # Anchored to a top-level key: unanchored, the pattern also rewrote any other line containing
  # `k3s_version: `, a comment or a longer key such as `new_k3s_version:` included.
  def self.with_k3s_version(content : String, version : String) : String
    content.gsub(/^k3s_version:[^\r\n]*/m, "k3s_version: #{version}")
  end
end
