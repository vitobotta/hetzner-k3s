require "../../configuration/loader"
require "../../configuration/main"
require "../../hetzner/instance"
require "../../util/ssh"
require "../deployment_helper"
require "../local_firewall/setup"
require "../script/worker_generator"

class Kubernetes::Worker::Setup
  include Kubernetes::SSHDeploymentHelper

  getter settings : Configuration::Main
  getter ssh : ::Util::SSH

  private getter local_firewall_setup : Kubernetes::LocalFirewall::Setup

  def initialize(
    @configuration : Configuration::Loader,
    @settings : Configuration::Main,
    @ssh : ::Util::SSH,
    @worker_generator : Kubernetes::Script::WorkerGenerator
  )
    @local_firewall_setup = Kubernetes::LocalFirewall::Setup.new(settings, ssh)
  end

  def set_up_workers(workers_installation_queue_channel, worker_count, masters, first_master)
    # Assert that first_master is not nil (it should always be present at this point)
    first_master_instance = first_master.not_nil!
    workers = [] of Hetzner::Instance
    # Each fiber reports its outcome and frees its slot whatever happens: a worker whose setup
    # raises would otherwise leave the receive below waiting forever.
    outcomes = Channel(String?).new(worker_count)
    semaphore = Channel(Nil).new(10)
    mutex = Mutex.new

    worker_count.times do
      semaphore.send(nil)
      spawn do
        worker = workers_installation_queue_channel.receive

        begin
          mutex.synchronize { workers << worker }
          deploy_to_worker(worker, pool_of(worker), masters, first_master_instance)
          outcomes.send(nil)
        rescue ex : Exception
          outcomes.send("#{worker.name}: #{ex.message}")
        ensure
          semaphore.receive
        end
      end
    end

    failures = Array(String).new
    worker_count.times do
      if failure = outcomes.receive
        failures << failure
      end
    end

    raise "could not set up #{failures.join("; ")}" unless failures.empty?

    wait_for_one_worker_to_be_ready(first_master_instance, workers.map(&.name))

    workers
  end

  # A worker is named <cluster>-[<instance type>-]pool-<pool>-worker<n>. The longest pool name
  # is tried first, since one pool name can end with another ("db" and "big-pool-db").
  private def pool_of(worker : Hetzner::Instance)
    name_without_index = worker.name.split("-")[0..-2].join("-")
    cluster = Regex.escape(@settings.cluster_name)

    @settings.worker_node_pools.sort_by { |pool| -pool.name.to_s.size }.find do |pool|
      name_without_index.matches?(/\A#{cluster}-([a-z\d]+-)?pool-#{Regex.escape(pool.name.to_s)}\z/)
    end
  end

  private def deploy_to_worker(instance : Hetzner::Instance, pool, masters, first_master)
    wait_for_cloud_init(instance)
    local_firewall_setup.deploy(instance, masters)
    script = @worker_generator.generate_script(masters, first_master, pool)
    deploy_to_instance(instance, script)
  end

  private def wait_for_one_worker_to_be_ready(first_master : Hetzner::Instance, worker_names : Array(String))
    return if worker_names.empty?

    log_line "Waiting for at least one worker node to be ready..."

    timeout = Time.monotonic + 5.minutes

    loop do
      output = @ssh.run(first_master, @settings.networking.ssh.port, "KUBECONFIG=/etc/rancher/k3s/k3s.yaml kubectl get nodes -o='custom-columns=NAME:.metadata.name,STATUS:.status.conditions[?(@.type==\"Ready\")].status' --no-headers 2>/dev/null", @settings.networking.ssh.use_agent, print_output: false)

      ready = output.lines.any? do |line|
        name = line.split.first?
        name && worker_names.includes?(name) && line.includes?("True")
      end

      break if ready

      if Time.monotonic > timeout
        log_line "No worker node became ready within 5 minutes, aborting. Check `journalctl -u k3s-agent` on a worker."
        exit 1
      end

      sleep 5.seconds
    end
  end

  private def default_log_prefix
    "Worker Setup"
  end

  private def log_line(message, log_prefix = default_log_prefix)
    puts "[#{log_prefix}] #{message}"
  end
end
