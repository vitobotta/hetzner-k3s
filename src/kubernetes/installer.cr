require "crinja"
require "../configuration/loader"
require "../hetzner/load_balancer"
require "../util"
require "../util/shell"
require "../util/ssh"
require "./cli_version_record"
require "./control_plane/setup"
require "./kubeconfig_manager"
require "./local_firewall/node_ips_reader"
require "./local_firewall/setup"
require "./script/master_generator"
require "./script/worker_generator"
require "./software/cilium"
require "./software/cluster_autoscaler"
require "./software/hetzner/cloud_controller_manager"
require "./software/hetzner/csi_driver"
require "./software/hetzner/secret"
require "./software/installer"
require "./software/system_upgrade_controller"
require "./worker/autoscaled_synchroniser"
require "./worker/external_setup"
require "./worker/setup"

class Kubernetes::Installer
  include Util
  include Util::Shell

  private getter configuration : Configuration::Loader
  private getter settings : Configuration::Main { configuration.settings }
  private getter autoscaling_worker_node_pools : Array(Configuration::Models::WorkerNodePool)
  private getter load_balancer : Hetzner::LoadBalancer?
  private getter ssh : ::Util::SSH
  private getter kubeconfig_manager : Kubernetes::KubeconfigManager
  private getter master_generator : Kubernetes::Script::MasterGenerator
  private getter worker_generator : Kubernetes::Script::WorkerGenerator

  private getter software_installer : Kubernetes::Software::Installer
  private getter control_plane_setup : Kubernetes::ControlPlane::Setup
  private getter worker_setup : Kubernetes::Worker::Setup
  private getter external_worker_setup : Kubernetes::Worker::ExternalSetup
  private getter autoscaled_synchroniser : Kubernetes::Worker::AutoscaledSynchroniser
  private getter local_firewall_setup : Kubernetes::LocalFirewall::Setup

  def initialize(
    @configuration,
    @load_balancer,
    @ssh,
    @autoscaling_worker_node_pools
  )
    @kubeconfig_manager = Kubernetes::KubeconfigManager.new(@configuration, settings, @ssh)
    @master_generator = Kubernetes::Script::MasterGenerator.new(@configuration, settings)
    @worker_generator = Kubernetes::Script::WorkerGenerator.new(@configuration, settings, @load_balancer)
    @software_installer = Kubernetes::Software::Installer.new(@configuration, settings, @load_balancer)
    @control_plane_setup = Kubernetes::ControlPlane::Setup.new(@configuration, settings, @ssh, @master_generator, @kubeconfig_manager)
    @worker_setup = Kubernetes::Worker::Setup.new(@configuration, settings, @ssh, @worker_generator)
    @external_worker_setup = Kubernetes::Worker::ExternalSetup.new(@configuration, settings, @ssh, @worker_generator)
    @autoscaled_synchroniser = Kubernetes::Worker::AutoscaledSynchroniser.new(@configuration, settings, @ssh, @worker_generator, configuration.hetzner_client)
    @local_firewall_setup = Kubernetes::LocalFirewall::Setup.new(settings, @ssh)
  end

  private getter masters : Array(Hetzner::Instance) = [] of Hetzner::Instance
  private getter first_master_instance : Hetzner::Instance?

  def run(masters_installation_queue_channel, workers_installation_queue_channel, master_count, worker_count)
    ensure_kubectl_is_installed!

    @masters, @first_master_instance = @control_plane_setup.set_up_control_plane(masters_installation_queue_channel, master_count, load_balancer)

    # The first point where the API server is known to answer, and before any addon is applied.
    Kubernetes::CliVersionRecord.new(@configuration).record_version

    set_up_firewall_and_software

    @external_worker_setup.set_up_external_workers(@masters, first_master) if has_external_workers?

    if worker_count > 0
      @worker_setup.set_up_workers(workers_installation_queue_channel, worker_count, @masters, @first_master_instance)
    end
    synchronise_autoscaled_nodes

    @external_worker_setup.wait_for_external_workers_to_be_ready(first_master) if has_external_workers?

    @software_installer.validate_cni_connectivity_if_needed

    switch_to_context(default_context)
  end

  # Called by create once every node has joined and the node pools are reconciled: the rollout waits
  # only for the nodes that existed when the plan was applied, since the new ones were set up by this
  # run with the same build, and a failed node must not keep the rest of create from running.
  def wait_for_gvisor_rollout
    @software_installer.wait_for_gvisor_rollout
  end

  # The nodes may read the address list before any of them runs the firewall that reads it, and
  # the workers wait for the first list after the addons (the publisher needs the hcloud Secret).
  private def set_up_firewall_and_software
    node_ips_reader.apply
    local_firewall_setup.deploy_to_all_nodes(first_master, @masters)

    software_installer.install_all(@first_master_instance, @masters, ssh, autoscaling_worker_node_pools)
    node_ips_reader.wait_for_list
  end

  private def node_ips_reader : Kubernetes::LocalFirewall::NodeIpsReader
    Kubernetes::LocalFirewall::NodeIpsReader.new(@configuration, settings)
  end

  private def synchronise_autoscaled_nodes
    return unless settings.synchronise_autoscaled_nodes
    return if settings.worker_node_pools.none?(&.autoscaling_enabled)

    counters = autoscaled_synchroniser.run(@masters, first_master)

    log_line "Autoscaled nodes: #{counters[:updated]} updated, #{counters[:skipped]} skipped, #{counters[:failed]} failed"
  end

  private def has_external_workers?
    settings.worker_node_pools.any?(&.external?)
  end

  private def default_context
    load_balancer.nil? ? first_master.name : settings.cluster_name
  end

  private def first_master : Hetzner::Instance
    @first_master_instance.not_nil!
  end

  private def default_log_prefix
    "Kubernetes Installer"
  end
end
