require "../configuration/loader"
require "../hetzner/ssh_key/create"
require "../kubernetes/installer"
require "../util/ssh"
require "./external_node_validator"
require "./firewall_manager"
require "./instance_builder"
require "./load_balancer_manager"
require "./network_manager"
require "./node_pool_reconciler"
require "./placement_group_manager"

class Cluster::Create
  private getter configuration : Configuration::Loader
  private getter hetzner_client : Hetzner::Client { configuration.hetzner_client }
  private getter settings : Configuration::Main { configuration.settings }
  private getter autoscaling_worker_node_pools : Array(Configuration::Models::WorkerNodePool) { settings.worker_node_pools.select(&.autoscaling_enabled) }
  private getter ssh_client : Util::SSH do
    Util::SSH.new(
      settings.networking.ssh.private_key_path,
      settings.networking.ssh.public_key_path,
      settings.networking.ssh.use_private_ip,
      tailscale_hostname_suffix: settings.networking.tailscale.ssh_hostname_suffix
    )
  end
  private getter network : Hetzner::Network?
  private getter ssh_key : Hetzner::SSHKey
  private getter load_balancer : Hetzner::LoadBalancer?
  private getter instances : Array(Hetzner::Instance) = [] of Hetzner::Instance
  private getter master_instances : Array(Hetzner::Instance::Create)
  private getter worker_instances : Array(Hetzner::Instance::Create)

  private property kubernetes_masters_installation_queue_channel do
    Channel(Hetzner::Instance).new(5)
  end
  private property kubernetes_workers_installation_queue_channel do
    Channel(Hetzner::Instance).new(10)
  end
  private property completed_channel : Channel(Exception?) = Channel(Exception?).new
  private property mutex : Mutex = Mutex.new

  private getter instance_builder : InstanceBuilder
  private getter network_manager : NetworkManager
  private getter load_balancer_manager : LoadBalancerManager
  private getter firewall_manager : FirewallManager
  private getter placement_group_manager : PlacementGroupManager
  private getter placement_groups : PlacementGroupManager::PlacementGroups

  def initialize(@configuration, @force : Bool = false, @dry_run : Bool = false)
    validate_external_nodes

    @network_manager = NetworkManager.new(settings, hetzner_client)
    @load_balancer_manager = LoadBalancerManager.new(settings, hetzner_client)
    @firewall_manager = FirewallManager.new(settings, hetzner_client)
    @placement_group_manager = PlacementGroupManager.new(settings, hetzner_client)

    @network = network_manager.find_or_create if settings.networking.private_network.enabled
    @ssh_key = create_ssh_key

    static_worker_node_pools = settings.worker_node_pools.reject(&.autoscaling_enabled).reject(&.external?)
    @placement_groups = if settings.placement_groups_enabled
                          placement_group_manager.create(settings.masters_pool.instance_count, static_worker_node_pools)
                        else
                          PlacementGroupManager::PlacementGroups.new
                        end
    @instance_builder = InstanceBuilder.new(settings, hetzner_client, mutex, ssh_key, network, placement_groups)

    @master_instances = instance_builder.initialize_master_instances(masters_locations)
    @worker_instances = create_worker_instances(static_worker_node_pools)
  end

  def run
    create_instances_concurrently(master_instances, kubernetes_masters_installation_queue_channel, wait: true)

    @load_balancer = load_balancer_manager.handle(master_instances.size, network)

    firewall_manager.handle(master_created_instances)

    initiate_k3s_setup

    create_instances_concurrently(worker_instances, kubernetes_workers_installation_queue_channel)

    if failure = completed_channel.receive
      puts "Error: #{failure.message}".colorize(:red)
      puts "Fix the problem above and run create again: it picks up where it stopped.".colorize(:yellow)
      exit 1
    end

    reconcile_node_pools

    @kubernetes_installer.try(&.wait_for_gvisor_rollout)

    warn_if_not_protected

    print_access_instructions
  end

  # Only ever removes workers: the expected set contains every rendered name, masters included, so a
  # master is spared, and autoscaled nodes are excluded by the reconciler itself.
  private def reconcile_node_pools
    return unless settings.reconcile_node_pools

    documented_names = (master_instances + worker_instances).map(&.instance_name)

    reconciler = Cluster::NodePoolReconciler.new(configuration, @force, @dry_run)
    return if reconciler.run(documented_names)

    puts
    reconciler.errors.each { |error| puts "Failed to remove #{error}".colorize(:red) }
    puts "Re-run create once the nodes above can be drained.".colorize(:yellow)
    exit 1
  end

  private def validate_external_nodes
    Cluster::ExternalNodeValidator.new(settings).validate
  end

  private def create_ssh_key
    Hetzner::SSHKey::Create.new(hetzner_client, settings).run
  end

  private def warn_if_not_protected
    return if settings.protect_against_deletion

    puts
    puts "WARNING!!! The cluster is not protected against deletion. If you want to protect the cluster against deletion, set `protect_against_deletion: true` in the configuration file.".colorize(:yellow)
    puts
  end

  private def print_access_instructions
    puts
    puts "Your cluster is ready! To access it, run:".colorize(:green)
    puts
    puts "  export KUBECONFIG=\"#{configuration.kubeconfig_path}\""
    puts "  kubectl get nodes"
    puts
  end

  @kubernetes_installer : Kubernetes::Installer?

  private def initiate_k3s_setup
    kubernetes_installer = Kubernetes::Installer.new(
      configuration,
      load_balancer,
      ssh_client,
      autoscaling_worker_node_pools
    )
    @kubernetes_installer = kubernetes_installer

    spawn do
      begin
        kubernetes_installer.run(
          masters_installation_queue_channel: kubernetes_masters_installation_queue_channel,
          workers_installation_queue_channel: kubernetes_workers_installation_queue_channel,
          master_count: master_instances.size,
          worker_count: worker_instances.size
        )
        completed_channel.send(nil)
      rescue ex : Exception
        completed_channel.send(Exception.new("k3s setup failed: #{ex.message}"))
      end
    end
  end

  # ## Instances

  private def masters_locations : Array(String)
    settings.masters_pool.locations
  end

  private def create_worker_instances(node_pools) : Array(Hetzner::Instance::Create)
    factories = Array(Hetzner::Instance::Create).new

    node_pools.each do |node_pool|
      node_pool.instance_count.times do |i|
        factories << instance_builder.create_worker_instance(i, node_pool)
      end
    end

    factories
  end

  # Every fiber reports an outcome, so an instance that cannot be created ends the run with a
  # message instead of leaving a receiver waiting for an instance that never arrives.
  #
  # With `wait` (masters) the outcomes are collected here. Without it (workers) the k3s setup is
  # already consuming the queue, so a failure goes to `completed_channel`, the one `run` waits on.
  private def create_instances_concurrently(instance_factories, kubernetes_installation_queue_channel, wait = false)
    outcomes = Channel(Exception?).new(instance_factories.size)
    semaphore = Channel(Nil).new(10)

    instance_factories.each do |instance_factory|
      semaphore.send(nil)
      spawn do
        outcome = create_instance(instance_factory)
        semaphore.receive

        case outcome
        in Exception
          wait ? outcomes.send(outcome) : completed_channel.send(outcome)
        in Hetzner::Instance
          outcomes.send(nil) if wait
          instances << outcome
          kubernetes_installation_queue_channel.send(outcome)
        end
      end
    end

    return unless wait

    failures = Array(Exception).new
    instance_factories.size.times do
      if failure = outcomes.receive
        failures << failure
      end
    end

    abort_on_failed_instances(failures)
  end

  private def create_instance(instance_factory) : Hetzner::Instance | Exception
    instance_factory.run || Exception.new("Instance #{instance_factory.instance_name} could not be created")
  rescue e : Exception
    Exception.new("Instance #{instance_factory.instance_name} could not be created: #{e.message}")
  end

  private def abort_on_failed_instances(failures : Array(Exception))
    return if failures.empty?

    failures.each { |failure| puts "Error: #{failure.message}".colorize(:red) }
    puts "Fix the problem above and run create again: it picks up where it stopped.".colorize(:yellow)
    exit 1
  end

  private def master_created_instances : Array(Hetzner::Instance)
    instances.select { |instance| master_instances.any? { |factory| factory.instance_name == instance.name } }
  end
end
