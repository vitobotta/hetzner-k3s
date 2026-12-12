require "../../configuration/loader"
require "../../configuration/main"
require "../../configuration/models/worker_node_pool"
require "../../hetzner/instance"
require "../../hetzner/load_balancer"
require "../../util/ssh"
require "./cilium"
require "./metadata_service_policy"
require "./hetzner/secret"
require "./hetzner/cloud_controller_manager"
require "./hetzner/csi_driver"
require "./system_upgrade_controller"
require "./cluster_autoscaler"
require "./coredns"
require "./local_path_storage_class"
require "./gvisor"

class Kubernetes::Software::Installer
  def initialize(@configuration : Configuration::Loader, @settings : Configuration::Main, @load_balancer : ::Hetzner::LoadBalancer? = nil)
  end

  def install_all(first_master, masters, ssh, autoscaling_worker_node_pools)
    install_cni_if_needed
    install_metadata_service_policy
    create_hetzner_secret
    install_hetzner_cloud_controller_manager_if_enabled
    # After the Cloud Controller Manager: until it initialises a node, the node carries the
    # node.cloudprovider.kubernetes.io/uninitialized taint, which CoreDNS does not tolerate, so
    # on a new cluster a rollout waited on before it can only time out.
    configure_coredns
    configure_local_path_storage_class
    install_hetzner_csi_driver_if_enabled
    install_system_upgrade_controller_if_enabled
    install_gvisor_if_enabled
    install_cluster_autoscaler_if_enabled(first_master, masters, ssh, autoscaling_worker_node_pools)
  end

  # Runs after the worker nodes have joined, so the check can test the
  # worker-to-worker path and single-master clusters are not rejected early.
  def validate_cni_connectivity_if_needed
    Kubernetes::Software::Cilium.new(@configuration, @settings).validate_network_connectivity if cilium_enabled?
  end

  # Right after the CNI, before any other addon starts a pod.
  private def install_metadata_service_policy
    Kubernetes::Software::MetadataServicePolicy.new(@configuration, @settings).install
  end

  private def install_cni_if_needed
    Kubernetes::Software::Cilium.new(@configuration, @settings).install if cilium_enabled?
  end

  private def cilium_enabled?
    @settings.networking.cni.enabled? && @settings.networking.cni.cilium?
  end

  private def configure_coredns
    Kubernetes::Software::CoreDNS.new(@configuration, @settings).install
  end

  private def configure_local_path_storage_class
    Kubernetes::Software::LocalPathStorageClass.new(@configuration, @settings).configure
  end

  private def create_hetzner_secret
    Kubernetes::Software::Hetzner::Secret.new(@configuration, @settings).create
  end

  private def install_hetzner_cloud_controller_manager_if_enabled
    Kubernetes::Software::Hetzner::CloudControllerManager.new(@configuration, @settings).install if @settings.addons.cloud_controller_manager.enabled?
  end

  private def install_hetzner_csi_driver_if_enabled
    Kubernetes::Software::Hetzner::CSIDriver.new(@configuration, @settings).install if @settings.addons.csi_driver.enabled?
  end

  private def install_system_upgrade_controller_if_enabled
    Kubernetes::Software::SystemUpgradeController.new(@configuration, @settings).install if @settings.addons.system_upgrade_controller.enabled?
  end

  private def install_cluster_autoscaler_if_enabled(first_master, masters, ssh, autoscaling_worker_node_pools)
    if @settings.addons.cluster_autoscaler.enabled? && first_master
      Kubernetes::Software::ClusterAutoscaler.new(@configuration, @settings, masters, first_master, ssh, autoscaling_worker_node_pools, @load_balancer).install
    end
  end

  # After the System Upgrade Controller, whose Plan resource the gVisor upgrade plan is.
  private def install_gvisor_if_enabled
    if @settings.addons.gvisor.enabled?
      gvisor.install
    else
      gvisor.remove_upgrade_plan
    end
  end

  # At the end of create, so the nodes that join in this run are not held up by it.
  def wait_for_gvisor_rollout
    gvisor.wait_for_rollout if @settings.addons.gvisor.enabled?
  end

  private getter gvisor : Kubernetes::Software::GVisor do
    Kubernetes::Software::GVisor.new(@configuration, @settings)
  end
end
