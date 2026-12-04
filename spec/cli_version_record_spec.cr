require "./routing_spec_helper"
require "../src/kubernetes/cli_version_record"
require "../src/cluster/upgrade"

# Stands in for kubectl: answers the read with `get` and the write with `apply`, and keeps every
# command so an example can assert what was, or was not, sent to the cluster.
private class FakeKubectl
  getter commands = [] of String

  def initialize(@get : Util::Shell::CommandResult, @apply = Util::Shell::CommandResult.new("configmap/hetzner-k3s serverside-applied", 0))
  end

  def runner : Kubernetes::CliVersionRecord::Runner
    Kubernetes::CliVersionRecord::Runner.new do |command|
      @commands << command
      command.starts_with?("kubectl apply") ? @apply : @get
    end
  end

  def applied : Array(String)
    commands.select(&.starts_with?("kubectl apply"))
  end
end

private def configmap(version : String?) : Util::Shell::CommandResult
  data = version.nil? ? {} of String => String : {"version" => version}
  Util::Shell::CommandResult.new({"kind" => "ConfigMap", "data" => data}.to_json, 0)
end

private def missing_configmap
  Util::Shell::CommandResult.new("", 0)
end

private def unreachable
  Util::Shell::CommandResult.new("The connection to the server 10.0.0.1:6443 was refused\nmore detail", 1)
end

private def with_record(get : Util::Shell::CommandResult, *, kubeconfig = true, cluster_exists = true,
                        answer : String? = nil, interactive = false, current = "2.19.0", &)
  File.tempfile("cli-version-kubeconfig") do |kubeconfig_file|
    kubeconfig_path = kubeconfig ? kubeconfig_file.path : "#{kubeconfig_file.path}.absent"
    yaml = RoutingSpec.config.sub("/nonexistent/kubeconfig", kubeconfig_path)

    RoutingSpec.with_loader(yaml) do |loader|
      kubectl = FakeKubectl.new(get)
      existence_checks = [] of Bool
      record = Kubernetes::CliVersionRecord.new(
        loader,
        current_version: current,
        runner: kubectl.runner,
        cluster_exists: -> { existence_checks << cluster_exists; cluster_exists },
        input: IO::Memory.new(answer ? "#{answer}\n" : ""),
        interactive: interactive
      )
      yield record, kubectl, existence_checks
    end
  end
end

describe Kubernetes::CliVersionRecord do
  describe "#verify" do
    it "proceeds when the cluster records the same or an older version" do
      with_record(configmap("2.19.0")) { |record| record.verify(force: false).should be_true }
      with_record(configmap("2.18.4")) { |record| record.verify(force: false).should be_true }
      with_record(configmap("v2.18.4")) { |record| record.verify(force: false).should be_true }
    end

    it "stops when the cluster records a newer version, even with --force" do
      with_record(configmap("2.19.1")) do |record, kubectl|
        record.verify(force: false).should be_false
        record.verify(force: true).should be_false
        kubectl.applied.should be_empty
      end
    end

    it "compares versions numerically" do
      with_record(configmap("2.10.0"), current: "2.9.0") { |record| record.verify(force: false).should be_false }
      with_record(configmap("2.9.0"), current: "2.10.0") { |record| record.verify(force: false).should be_true }
    end

    it "proceeds without asking when the ConfigMap or its key does not exist yet" do
      with_record(missing_configmap) do |record, _, existence_checks|
        record.verify(force: false).should be_true
        existence_checks.should be_empty
      end
      with_record(configmap(nil)) { |record| record.verify(force: false).should be_true }
    end

    it "stops on a recorded value that is not a version" do
      with_record(configmap("latest")) { |record| record.verify(force: false).should be_false }
    end

    it "reads the ConfigMap from kube-system without failing on a missing one" do
      with_record(missing_configmap) do |record, kubectl|
        record.verify(force: false)
        kubectl.commands.first.should contain("kubectl get configmap hetzner-k3s -n kube-system --ignore-not-found")
      end
    end

    context "when the cluster cannot be reached" do
      it "proceeds silently when the cluster has no masters yet" do
        with_record(unreachable, cluster_exists: false) do |record|
          record.verify(force: false).should be_true
        end
      end

      it "proceeds with --force without asking" do
        with_record(unreachable, interactive: true) do |record|
          record.verify(force: true).should be_true
        end
      end

      it "proceeds when the user confirms" do
        with_record(unreachable, interactive: true, answer: "y") { |record| record.verify(force: false).should be_true }
        with_record(unreachable, interactive: true, answer: "YES") { |record| record.verify(force: false).should be_true }
      end

      it "stops when the user declines or just presses enter" do
        with_record(unreachable, interactive: true, answer: "n") { |record| record.verify(force: false).should be_false }
        with_record(unreachable, interactive: true, answer: "") { |record| record.verify(force: false).should be_false }
      end

      it "stops without a terminal to ask on" do
        with_record(unreachable, interactive: false, answer: "y") { |record| record.verify(force: false).should be_false }
      end

      it "treats a missing kubeconfig as unreachable without calling kubectl" do
        with_record(missing_configmap, kubeconfig: false) do |record, kubectl|
          record.verify(force: false).should be_false
          kubectl.commands.should be_empty
        end
      end
    end
  end

  describe "#record_version" do
    it "creates the ConfigMap the first time" do
      with_record(missing_configmap) do |record, kubectl|
        record.record_version
        kubectl.applied.size.should eq(1)
        kubectl.applied.first.should contain("kubectl apply --server-side")
        kubectl.applied.first.should contain(record.manifest)
      end
    end

    it "updates an older recorded version" do
      with_record(configmap("2.18.0")) do |record, kubectl|
        record.record_version
        kubectl.applied.size.should eq(1)
      end
    end

    it "leaves the same or a newer recorded version alone" do
      with_record(configmap("2.19.0")) do |record, kubectl|
        record.record_version
        kubectl.applied.should be_empty
      end
      with_record(configmap("2.20.0")) do |record, kubectl|
        record.record_version
        kubectl.applied.should be_empty
      end
    end

    it "does not write or fail when the cluster cannot be reached" do
      with_record(unreachable) do |record, kubectl|
        record.record_version
        kubectl.applied.should be_empty
      end
    end
  end

  describe "#manifest" do
    it "is a ConfigMap in kube-system owned by hetzner-k3s with the version" do
      with_record(missing_configmap) do |record|
        parsed = YAML.parse(record.manifest)
        parsed["kind"].should eq("ConfigMap")
        parsed["metadata"]["name"].should eq("hetzner-k3s")
        parsed["metadata"]["namespace"].should eq("kube-system")
        parsed["metadata"]["labels"]["app.kubernetes.io/managed-by"].should eq("hetzner-k3s")
        parsed["data"]["version"].should eq("2.19.0")
      end
    end
  end
end

describe "Cluster::Upgrade.with_k3s_version" do
  it "rewrites only the top-level k3s_version key" do
    config = "# bump k3s_version: later\nk3s_version: v1.34.13+k3s1\nmasters_pool:\n  new_k3s_version: keep\n"
    Cluster::Upgrade.with_k3s_version(config, "v1.35.0+k3s1")
      .should eq("# bump k3s_version: later\nk3s_version: v1.35.0+k3s1\nmasters_pool:\n  new_k3s_version: keep\n")
  end
end
