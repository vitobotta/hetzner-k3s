require "./routing_spec_helper"
require "../src/kubernetes/control_plane/setup"
require "../src/kubernetes/worker/setup"

# A node whose setup raises used to leave `create` waiting forever for a message that fibre never
# sent. Both setups have to end, and say which node failed.
module SetupFailureSpec
  class WorkerSetup < Kubernetes::Worker::Setup
    getter deployed = [] of String

    private def deploy_to_worker(instance : Hetzner::Instance, pool, masters, first_master)
      raise "install script exited 1" if instance.name.ends_with?("worker2")
      @deployed << instance.name
    end

    private def wait_for_one_worker_to_be_ready(first_master : Hetzner::Instance, worker_names : Array(String))
    end
  end

  class ControlPlaneSetup < Kubernetes::ControlPlane::Setup
    getter deployed = [] of String

    def additional_masters(masters, first_master)
      set_up_additional_masters(masters, first_master, nil)
    end

    private def deploy_to_master(instance : Hetzner::Instance, masters : Array(Hetzner::Instance), first_master : Hetzner::Instance, load_balancer)
      raise "install script exited 1" if instance.name.ends_with?("master3")
      @deployed << instance.name
    end
  end

  def self.instance(name, index)
    Hetzner::Instance.new(index, "running", name, "10.20.0.#{index}", "192.0.2.#{index}")
  end

  # The outcome of the block, or a failure when it does not end: a hang must fail the example
  # rather than the whole suite.
  def self.outcome(&block : -> Nil) : String
    done = Channel(String).new(1)

    spawn do
      begin
        block.call
        done.send("completed")
      rescue ex
        done.send(ex.message.to_s)
      end
    end

    select
    when message = done.receive
      message
    when timeout(5.seconds)
      "still waiting after 5 seconds"
    end
  end
end

describe Kubernetes::Worker::Setup do
  it "ends with the name of the worker whose setup failed, after setting up the others" do
    RoutingSpec.with_loader do |loader|
      ssh = RoutingSpec::RecordingSSH.new("/nonexistent/test-key")
      setup = SetupFailureSpec::WorkerSetup.new(loader, loader.settings, ssh, RoutingSpec::WorkerGenerator.new(loader, loader.settings))
      queue = Channel(Hetzner::Instance).new(3)
      3.times { |i| queue.send(SetupFailureSpec.instance("routing-test-pool-small-worker#{i + 1}", i + 10)) }

      outcome = SetupFailureSpec.outcome { setup.set_up_workers(queue, 3, [RoutingSpec.master], RoutingSpec.master); nil }

      outcome.should eq("could not set up routing-test-pool-small-worker2: install script exited 1")
      setup.deployed.sort.should eq(["routing-test-pool-small-worker1", "routing-test-pool-small-worker3"])
    end
  end

  it "completes when every worker is set up" do
    RoutingSpec.with_loader do |loader|
      ssh = RoutingSpec::RecordingSSH.new("/nonexistent/test-key")
      setup = SetupFailureSpec::WorkerSetup.new(loader, loader.settings, ssh, RoutingSpec::WorkerGenerator.new(loader, loader.settings))
      queue = Channel(Hetzner::Instance).new(1)
      queue.send(SetupFailureSpec.instance("routing-test-pool-small-worker1", 10))

      outcome = SetupFailureSpec.outcome { setup.set_up_workers(queue, 1, [RoutingSpec.master], RoutingSpec.master); nil }

      outcome.should eq("completed")
    end
  end
end

describe Kubernetes::ControlPlane::Setup do
  it "ends with the name of the additional master whose setup failed" do
    RoutingSpec.with_loader do |loader|
      ssh = RoutingSpec::RecordingSSH.new("/nonexistent/test-key")
      setup = SetupFailureSpec::ControlPlaneSetup.new(
        loader,
        loader.settings,
        ssh,
        RoutingSpec::MasterGenerator.new(loader, loader.settings),
        Kubernetes::KubeconfigManager.new(loader, loader.settings, ssh)
      )
      masters = [1, 2, 3].map { |i| SetupFailureSpec.instance("routing-test-master#{i}", i) }

      outcome = SetupFailureSpec.outcome { setup.additional_masters(masters, masters.first); nil }

      outcome.should eq("could not set up routing-test-master3: install script exited 1")
      setup.deployed.should eq(["routing-test-master2"])
    end
  end
end
