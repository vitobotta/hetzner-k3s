require "./routing_spec_helper"
require "../src/cluster/upgrade"
require "../src/kubernetes/worker/setup"
require "../src/kubernetes/software/cluster_autoscaler"

module KubernetesSetupSpec
  class WorkerSetup < Kubernetes::Worker::Setup
    def pool_name_of(worker_name : String) : String?
      pool_of(Hetzner::Instance.new(1, "running", worker_name, "10.0.0.2", "192.0.2.2")).try(&.name)
    end
  end

  class Autoscaler < Kubernetes::Software::ClusterAutoscaler
    def taints_of(pool)
      extract_taints(pool)
    end

    def patched(manifest : String) : String
      patch_resources(YAML.parse_all(manifest)).map(&.to_yaml).join
    end

    private def certificate_path : String
      "/etc/ssl/certs/ca-certificates.crt"
    end
  end

  POOLS = <<-YAML
  worker_node_pools:
  - name: db
    instance_type: cpx22
    location: fsn1
  - name: big-pool-db
    instance_type: cpx22
    location: fsn1
  - name: web.v2
    instance_type: cpx22
    location: fsn1
  YAML

  def self.with_pools(&)
    yaml = RoutingSpec.config.sub(/^worker_node_pools:.*?(?=^\S)/m, POOLS + "\n")
    RoutingSpec.with_loader(yaml) { |loader| yield loader }
  end

  def self.with_autoscaler(&)
    RoutingSpec.with_loader do |loader|
      yield Autoscaler.new(loader, loader.settings, [RoutingSpec.master], RoutingSpec.master, Util::SSH.new("~/.ssh/id_rsa"), [] of Configuration::Models::WorkerNodePool)
    end
  end
end

describe Hetzner::Instance::CloudInitGenerator do
  it "leaves a command alone when YAML hands it back as it is" do
    [
      "apt-get update",
      "sed -i 's/#SystemMaxUse=/SystemMaxUse=3G/g' /etc/systemd/journald.conf",
      "echo \"hello world\" > /tmp/x && touch /tmp/y",
      "tailscale up --authkey=\"$(cat /run/tailscale-authkey)\" --hostname=\"$(hostname)\"",
      "bash /etc/init-0.sh",
      "growpart /dev/sda 1 || true",
    ].each do |command|
      Hetzner::Instance::CloudInitGenerator.runcmd_item(command).should eq(command)
    end
  end

  it "quotes a command that YAML would read as something else, so it reaches the shell whole" do
    [
      "curl -H \"Authorization: Bearer abc\" https://example.com/setup.sh | sh",
      "[ -f /etc/old.conf ] && rm /etc/old.conf",
      "{ echo a; echo b; } > /tmp/out",
      "echo \"a #b\" > /tmp/hash",
      "*/5 * * * * root true",
      "! test -f /tmp/x",
      "true",
      "echo done:",
      "'single' quoted start",
      "\"/opt/my tool/run\" --flag",
    ].each do |command|
      item = Hetzner::Instance::CloudInitGenerator.runcmd_item(command)

      YAML.parse("- #{item}")[0].as_s.should eq(command)
    end
  end

  it "keeps a command that carries its own YAML quoting, and a list" do
    quoted = %q("curl -H \"Accept: text/plain\" https://example.com")
    Hetzner::Instance::CloudInitGenerator.runcmd_item(quoted).should eq(quoted)
    Hetzner::Instance::CloudInitGenerator.runcmd_item("'echo it''s fine'").should eq("'echo it''s fine'")
    Hetzner::Instance::CloudInitGenerator.runcmd_item("[ls, -l, /]").should eq("[ls, -l, /]")
  end
end

describe Cluster::Upgrade do
  it "renders plans a strict YAML reader accepts, selecting on the control plane role" do
    masters = Cluster::Upgrade.masters_plan("v1.35.0+k3s1")
    workers = Cluster::Upgrade.workers_plan("v1.35.0+k3s1", 2)

    masters.scan("matchExpressions:").size.should eq(1)
    workers.scan("matchExpressions:").size.should eq(1)

    master_plan = YAML.parse(masters)
    worker_plan = YAML.parse(workers)

    master_plan["spec"]["nodeSelector"]["matchExpressions"].as_a.map { |e| {e["key"].as_s, e["operator"].as_s} }.should eq([{"node-role.kubernetes.io/control-plane", "In"}])
    worker_plan["spec"]["nodeSelector"]["matchExpressions"].as_a.map { |e| {e["key"].as_s, e["operator"].as_s} }.should eq([{"node-role.kubernetes.io/control-plane", "NotIn"}])
    master_plan["spec"]["version"].as_s.should eq("v1.35.0+k3s1")
    worker_plan["spec"]["concurrency"].as_i.should eq(2)
    worker_plan["spec"]["prepare"]["args"].as_a.map(&.as_s).should eq(["prepare", "k3s-server"])
  end

  it "tolerates every taint, so a tainted pool is upgraded too" do
    [Cluster::Upgrade.masters_plan("v1"), Cluster::Upgrade.workers_plan("v1", 1)].each do |plan|
      YAML.parse(plan)["spec"]["tolerations"].as_a.map(&.as_h.transform_keys(&.as_s).transform_values(&.as_s)).should eq([{"operator" => "Exists"}])
    end
  end

  it "counts workers by role, not by name" do
    nodes = <<-TEXT
    c-master1                 map[kubernetes.io/hostname:c-master1 node-role.kubernetes.io/control-plane:true node-role.kubernetes.io/master:true]
    c-pool-master-db-worker1  map[kubernetes.io/hostname:c-pool-master-db-worker1]
    c-pool-web-worker1        map[kubernetes.io/hostname:c-pool-web-worker1]

    TEXT

    Cluster::Upgrade.worker_count(nodes).should eq(2)
    Cluster::Upgrade.worker_count("c-master1  map[node-role.kubernetes.io/control-plane:true]\n").should eq(0)
    Cluster::Upgrade.worker_count("").should eq(0)
  end
end

describe Kubernetes::Worker::Setup do
  it "finds the pool of a worker when one pool name ends with another" do
    KubernetesSetupSpec.with_pools do |loader|
      ssh = RoutingSpec::RecordingSSH.new("/nonexistent/test-key")
      setup = KubernetesSetupSpec::WorkerSetup.new(loader, loader.settings, ssh, RoutingSpec::WorkerGenerator.new(loader, loader.settings))

      setup.pool_name_of("routing-test-pool-db-worker1").should eq("db")
      setup.pool_name_of("routing-test-pool-big-pool-db-worker12").should eq("big-pool-db")
      setup.pool_name_of("routing-test-cpx22-pool-db-worker3").should eq("db")
      setup.pool_name_of("routing-test-cpx22-pool-big-pool-db-worker3").should eq("big-pool-db")
      setup.pool_name_of("routing-test-pool-web.v2-worker1").should eq("web.v2")
      setup.pool_name_of("routing-test-pool-webxv2-worker1").should be_nil
      setup.pool_name_of("another-pool-db-worker1").should be_nil
    end
  end
end

describe Kubernetes::Software::ClusterAutoscaler do
  it "tells the autoscaler about a taint written without an effect, as the node registers with it" do
    pool = Configuration::Models::WorkerNodePool.from_yaml(<<-YAML)
    name: gpu
    instance_type: cpx22
    taints:
    - key: dedicated
      value: gpu
    - key: spot
      value: "true:NoExecute"
    YAML

    KubernetesSetupSpec.with_autoscaler do |autoscaler|
      autoscaler.taints_of(pool).should eq([
        {"key" => "dedicated", "value" => "gpu", "effect" => "NoSchedule"},
        {"key" => "spot", "value" => "true", "effect" => "NoExecute"},
      ])
    end

    Kubernetes::Script::LabelsAndTaintsGenerator.build_taints(pool.taints).to_s.should eq(%( --node-taint "dedicated=gpu:NoSchedule" --node-taint "spot=true:NoExecute" ))
  end

  it "passes over an empty document in a manifest" do
    manifest = "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: one\n---\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: two\n"

    KubernetesSetupSpec.with_autoscaler do |autoscaler|
      patched = autoscaler.patched(manifest)
      patched.should contain("name: one")
      patched.should contain("name: two")
    end
  end
end
