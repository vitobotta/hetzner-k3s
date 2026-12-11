require "./kubeconfig_path"
require "./k3s_version"
require "./datastore"
require "./networking"
require "../main"
require "../models/networking"
require "../models/datastore"
require "../models/master_node_pool"
require "../models/worker_node_pool"
require "../../hetzner/client"
require "./masters_pool"
require "./worker_node_pools"
require "./kubectl_presence"
require "./helm_presence"
require "./autoscaler_ssh_key"
require "./api_load_balancer"
require "./join_via_api_server_hostname"
require "./addons_config/cluster_autoscaler"
require "./addons_config/coredns"
require "./addons_config/local_path_storage_class"
require "./addons_config/gvisor"

class Configuration::Validators::CreateSettings
  getter errors : Array(String) = [] of String
  getter settings : Configuration::Main
  getter kubeconfig_path : String
  getter hetzner_client : Hetzner::Client
  getter masters_pool : Configuration::Models::MasterNodePool
  getter instance_types : Array(Hetzner::InstanceType)
  getter all_locations : Array(Hetzner::Location)
  getter skip_current_ip_validation : Bool = false

  def initialize(
    @errors,
    @settings,
    @kubeconfig_path,
    @hetzner_client,
    @masters_pool,
    @instance_types,
    @all_locations,
    @skip_current_ip_validation = false
  )
  end

  def validate
    Configuration::Validators::KubeconfigPath.new(errors, kubeconfig_path, file_must_exist: false).validate

    Configuration::Validators::K3sVersion.new(errors, settings.k3s_version).validate

    Configuration::Validators::Datastore.new(errors, settings.datastore).validate

    Configuration::Validators::Networking.new(
      errors,
      settings.networking,
      settings,
      hetzner_client,
      settings.networking.private_network,
      skip_current_ip_validation: skip_current_ip_validation
    ).validate

    Configuration::Validators::MastersPool.new(
      errors: errors,
      masters_pool: masters_pool,
      instance_types: instance_types,
      all_locations: all_locations,
      datastore: settings.datastore,
      private_network_enabled: settings.networking.private_network.enabled
    ).validate

    worker_node_pools = settings.worker_node_pools || [] of Configuration::Models::WorkerNodePool
    Configuration::Validators::WorkerNodePools.new(
      errors: errors,
      worker_node_pools: worker_node_pools,
      schedule_workloads_on_masters: settings.schedule_workloads_on_masters,
      masters_pool: masters_pool,
      instance_types: instance_types,
      all_locations: all_locations,
      datastore: settings.datastore,
      private_network_enabled: settings.networking.private_network.enabled,
      settings: settings
    ).validate

    Configuration::Validators::ApiLoadBalancer.new(errors, settings).validate

    Configuration::Validators::AddonsConfig::CoreDNS.new(errors, settings.addons.coredns).validate

    Configuration::Validators::AddonsConfig::LocalPathStorageClass.new(errors, settings.addons.local_path_storage_class).validate

    Configuration::Validators::AddonsConfig::ClusterAutoscaler.new(errors, settings.addons.cluster_autoscaler).validate

    Configuration::Validators::AddonsConfig::GVisor.new(errors, settings.addons.gvisor, settings.addons.system_upgrade_controller).validate

    Configuration::Validators::JoinViaApiServerHostname.new(errors, settings).validate

    Configuration::Validators::KubectlPresence.new(errors).validate

    Configuration::Validators::HelmPresence.new(errors).validate

    Configuration::Validators::AutoscalerSSHKey.new(errors, settings, hetzner_client).validate
  end
end
