require "./routing_spec_helper"
require "../src/kubernetes/kubeconfig_manager"

# Where the cluster admin kubeconfig and the k3s token could end up besides where they belong:
# the terminal (and from there a bug report), and files other users of the machine can read.
module SecretExposureSpec
  class SSH < Util::SSH
    # Whether the output of a command goes only to the buffers the caller reads, and nowhere else.
    def captured_only?(print_output : Bool) : Bool
      stdout = IO::Memory.new
      stderr = IO::Memory.new
      streams = setup_output_streams("node", stdout, stderr, print_output, false)

      streams[:out].same?(stdout) && streams[:err].same?(stderr)
    end
  end

  # Runs the block with an `ssh` on the PATH that prints its own arguments, and DEBUG=true.
  def self.with_fake_ssh_and_debug(&)
    directory = File.tempname("secret-exposure-spec")
    Dir.mkdir(directory)
    File.write(File.join(directory, "ssh"), "#!/bin/sh\nprintf '%s\\n' \"$@\"\n", perm: 0o755)
    path = ENV["PATH"]
    debug = ENV["DEBUG"]?

    begin
      ENV["PATH"] = "#{directory}:#{path}"
      ENV["DEBUG"] = "true"
      yield
    ensure
      ENV["PATH"] = path
      ENV["DEBUG"] = debug
      FileUtils.rm_rf(directory)
    end
  end

  KUBECONFIG = <<-KUBECONFIG
    apiVersion: v1
    kind: Config
    current-context: default
    clusters:
    - name: default
      cluster:
        server: https://127.0.0.1:6443
    KUBECONFIG

  class KubeconfigSSH < Util::SSH
    def run(instance, port, command, use_ssh_agent, print_output = true, disable_log_prefix = false, capture_output = false)
      KUBECONFIG
    end
  end

  # Records the mode of every context file at the moment kubectl would read it.
  class Manager < Kubernetes::KubeconfigManager
    getter modes = {} of String => Int32
    property flatten_exit = 0

    def run_shell_command(command : String, kubeconfig_path : String, hetzner_token : String, error_message : String = "", abort_on_error : Bool = true, log_prefix : String = "", print_output : Bool = true) : Util::Shell::CommandResult
      if command.includes?("--flatten")
        command.split(" ").first.lchop("KUBECONFIG=").split(":").each do |path|
          @modes[File.basename(path)] = File.info(path).permissions.value.to_i
        end
        return Util::Shell::CommandResult.new("kubectl is broken", flatten_exit) unless flatten_exit == 0
      end

      Util::Shell::CommandResult.new("", 0)
    end

    private def log_line(line, log_prefix = "")
    end
  end

  def self.master
    Hetzner::Instance.new(1, "running", "routing-test-master1", "10.20.0.5", "192.0.2.5")
  end

  def self.load_balancer
    Hetzner::LoadBalancer.from_json(%({"id": 1, "name": "routing-test-api", "private_net": [], "public_net": {"enabled": true, "ipv4": {"ip": "198.51.100.7"}}, "targets": []}))
  end

  # Yields a manager and the directory its kubeconfig goes to.
  def self.with_manager(&)
    directory = File.tempname("secret-exposure-kubeconfig")
    Dir.mkdir(directory)
    yaml = RoutingSpec.config
      .sub("/nonexistent/kubeconfig", File.join(directory, "kubeconfig"))
      .+("create_load_balancer_for_the_kubernetes_api: true\n")

    begin
      RoutingSpec.with_loader(yaml) do |loader|
        yield Manager.new(loader, loader.settings, KubeconfigSSH.new("/nonexistent/test-key")), directory
      end
    ensure
      FileUtils.rm_rf(directory)
    end
  end
end

describe Util::SSH do
  it "keeps the output of a command to the caller when it is not to be printed" do
    ssh = SecretExposureSpec::SSH.new("/nonexistent/test-key")

    ssh.captured_only?(false).should be_true
    ssh.captured_only?(true).should be_false
  end

  it "keeps it to the caller with DEBUG=true as well, which is when it used to be printed" do
    SecretExposureSpec.with_fake_ssh_and_debug do
      SecretExposureSpec::SSH.new("/nonexistent/test-key").captured_only?(false).should be_true
    end
  end

  it "does not ask the ssh client for its debug log with DEBUG=true: that log has the command in it" do
    SecretExposureSpec.with_fake_ssh_and_debug do
      ssh = SecretExposureSpec::SSH.new("/nonexistent/test-key")

      arguments = ssh.run(RoutingSpec.master, 22, "cat /etc/rancher/k3s/k3s.yaml", false, print_output: false)

      arguments.should contain("LogLevel=ERROR")
      arguments.should_not contain("LogLevel=DEBUG")
    end
  end
end

describe Kubernetes::KubeconfigManager do
  it "writes every copy of the kubeconfig readable by its owner only, and keeps just the final one" do
    SecretExposureSpec.with_manager do |manager, directory|
      manager.save_kubeconfig([SecretExposureSpec.master], SecretExposureSpec.master, SecretExposureSpec.load_balancer)

      manager.modes.should eq({"kubeconfig-routing-test" => 0o600, "kubeconfig-routing-test-master1" => 0o600})
      Dir.children(directory).should eq(["kubeconfig"])
      File.info(File.join(directory, "kubeconfig")).permissions.value.should eq(0o600)
    end
  end

  it "removes the per context copies when kubectl cannot flatten them" do
    SecretExposureSpec.with_manager do |manager, directory|
      manager.flatten_exit = 1

      expect_raises(Exception, "Could not write the kubeconfig") do
        manager.save_kubeconfig([SecretExposureSpec.master], SecretExposureSpec.master, SecretExposureSpec.load_balancer)
      end

      Dir.children(directory).should eq(["kubeconfig"])
    end
  end

  it "tightens a kubeconfig left world readable by an earlier version" do
    SecretExposureSpec.with_manager do |manager, directory|
      File.write(File.join(directory, "kubeconfig"), "old", perm: 0o644)
      File.write(File.join(directory, "kubeconfig-routing-test"), "old", perm: 0o644)

      manager.save_kubeconfig([SecretExposureSpec.master], SecretExposureSpec.master, SecretExposureSpec.load_balancer)

      manager.modes["kubeconfig-routing-test"].should eq(0o600)
      File.info(File.join(directory, "kubeconfig")).permissions.value.should eq(0o600)
    end
  end
end

describe Util::Shell do
  it "runs a command from a file nobody else can read, and removes it" do
    RoutingSpec.with_loader do |loader|
      manager = Kubernetes::KubeconfigManager.new(loader, loader.settings, SecretExposureSpec::SSH.new("/nonexistent/test-key"))

      result = manager.run_shell_command(%(stat -c '%a' "$0"; echo "$0"), "", "", print_output: false)

      mode, path = result.output.lines
      mode.should eq("600")
      File.exists?(path).should be_false
    end
  end
end
