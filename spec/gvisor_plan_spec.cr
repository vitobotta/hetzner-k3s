require "spec"
require "json"
require "../src/kubernetes/gvisor_plan"
require "../src/configuration/models/addons_config/gvisor"
require "../src/kubernetes/software/gvisor"

# A cluster behind a fake kubectl: the plan, the nodes, the jobs and the pods are JSON documents that
# an example changes between polls through `on_poll`, the hook the fake sleeper calls.
private class FakeCluster
  property plan : JSON::Any? = nil
  property nodes = [] of JSON::Any
  property jobs = [] of JSON::Any
  property pods = {} of String => Array(JSON::Any)
  property applied = [] of String
  property deleted = false
  property crd_established = true
  property unreachable = false
  # As kubectl prints it: its note on which pod it read comes first, on stderr.
  property job_log = "Found 7 pods, using pod/apply-gvisor-on-worker1-with-abcde-x1\n" \
                     "Reading package lists...\n" \
                     "ERROR: the gVisor apt channel 20200101 does not exist; check addons.gvisor.version\n"
  getter calls = [] of Array(String)
  getter polls = 0
  property on_poll : Proc(Int32, Nil) = Proc(Int32, Nil).new { |_| nil }
  property now = Time::Span.zero

  def plan_object : Kubernetes::GVisorPlan
    Kubernetes::GVisorPlan.new("/nonexistent/kubeconfig",
      kubectl: Kubernetes::GVisorPlan::Kubectl.new { |args, input| run(args, input) },
      sleeper: Proc(Time::Span, Nil).new { |span| @now += span; @polls += 1; on_poll.call(@polls) },
      clock: Proc(Time::Span).new { @now },
      output: output,
      now: Proc(Time).new { APPLIED_AT })
  end

  getter output = IO::Memory.new

  private def run(args : Array(String), input : String?) : Kubernetes::GVisorPlan::Result
    @calls << args
    return result(false, "Unable to connect to the server: dial tcp 192.0.2.1:6443: i/o timeout") if @unreachable

    case args.first
    when "wait"
      @crd_established ? result(true, "condition met") : result(false, "error: timed out waiting for the condition")
    when "apply"
      @applied << input.not_nil!
      manifest = JSON.parse(input.not_nil!)
      @plan = JSON.parse({metadata: manifest["metadata"], spec: manifest["spec"], status: @plan.try(&.["status"]?)}.to_json)
      result(true, "plan.upgrade.cattle.io/gvisor configured")
    when "delete"
      @deleted = true
      result(true, "plan.upgrade.cattle.io \"gvisor\" deleted")
    when "logs"
      result(true, @job_log)
    else
      get(args[2])
    end
  end

  private def get(path : String) : Kubernetes::GVisorPlan::Result
    case path
    when Kubernetes::GVisorPlan::PLAN_PATH
      plan = @plan
      plan ? result(true, plan.to_json) : result(false, "Error from server (NotFound): the server could not find the requested resource")
    when Kubernetes::GVisorPlan::NODES_PATH
      result(true, {items: @nodes}.to_json)
    when Kubernetes::GVisorPlan::JOBS_PATH
      result(true, {items: @jobs}.to_json)
    else
      node = path[/spec\.nodeName%3D(.+)\z/, 1]
      result(true, {items: @pods[node]? || [] of JSON::Any}.to_json)
    end
  end

  private def result(success : Bool, output : String) : Kubernetes::GVisorPlan::Result
    Kubernetes::GVisorPlan::Result.new(success, output)
  end

  # The controller has read `version`, with `hash` as its hash, and is applying it to `applying`.
  def controller_status(version : String, hash : String, applying = [] of String, complete = false) : Nil
    spec = @plan.not_nil!["spec"]
    status = {latestVersion: version, latestHash: hash, applying: applying,
              conditions: [{type: "Complete", status: complete ? "True" : "False"}]}
    @plan = JSON.parse({spec: spec, status: status}.to_json)
  end

  def upgrade(name : String, hash : String) : Nil
    @nodes = @nodes.map { |node| node["metadata"]["name"] == name ? node(name, hash, ready: ready?(node)) : node }
  end

  private def ready?(node : JSON::Any) : Bool
    node["status"]["conditions"][0]["status"] == "True"
  end

  def node(name : String, hash : String? = nil, ready = true) : JSON::Any
    labels = hash ? {Kubernetes::GVisorPlan::NODE_LABEL => hash} : {} of String => String
    JSON.parse({metadata: {name: name, labels: labels},
                status:   {conditions: [{type: "Ready", status: ready ? "True" : "False"}]}}.to_json)
  end

  def job(node : String, version : String, failed = false, completed : String? = nil) : JSON::Any
    conditions = failed ? [{type: "Failed", status: "True"}] : [] of NamedTuple(type: String, status: String)
    JSON.parse({metadata: {name: "apply-gvisor-on-#{node}-with-abcde", labels: {"upgrade.cattle.io/node" => node, "upgrade.cattle.io/version" => version}},
                status:   {conditions: conditions, completionTime: completed}}.to_json)
  end

  def pod(namespace : String, name : String, started : String, runtime_class : String? = "gvisor") : JSON::Any
    JSON.parse({metadata: {namespace: namespace, name: name}, spec: {runtimeClassName: runtime_class}, status: {startTime: started}}.to_json)
  end
end

private APPLIED_AT = Time.utc(2026, 12, 11, 20, 0, 0)

private def existing_plan(cluster : FakeCluster, version : String, managed_by : String? = "hetzner-k3s", build : String? = nil) : Nil
  labels = managed_by ? {"app.kubernetes.io/managed-by" => managed_by} : {} of String => String
  annotations = build ? {"hetzner-k3s.io/gvisor-build" => build} : {} of String => String
  cluster.plan = JSON.parse({metadata: {labels: labels, annotations: annotations}, spec: {version: version},
                             status: {latestVersion: version, latestHash: "old-hash", applying: [] of String,
                                      conditions: [{type: "Complete", status: "True"}]}}.to_json)
end

private def rollout(nodes = ["master1", "worker1"], previous : String? = "20261130") : Kubernetes::GVisorPlan::Rollout
  Kubernetes::GVisorPlan::Rollout.new("20261207-r2", "20261207", previous, nodes, APPLIED_AT)
end

describe Kubernetes::GVisorPlan do
  describe ".next_version" do
    it "starts at r1 on a cluster without a plan" do
      Kubernetes::GVisorPlan.next_version("20261207", nil).should eq("20261207-r1")
    end

    it "keeps the version while the date is unchanged, so a create that changes nothing starts no rollout" do
      Kubernetes::GVisorPlan.next_version("20261207", "20261207-r4").should eq("20261207-r4")
    end

    it "takes the next number for a new date, and for a date that was rolled out before" do
      Kubernetes::GVisorPlan.next_version("20261207", "20261130-r1").should eq("20261207-r2")
      Kubernetes::GVisorPlan.next_version("20261130", "20261207-r2").should eq("20261130-r3")
    end

    it "takes the next number for an unchanged date that is being retried" do
      Kubernetes::GVisorPlan.next_version("20261130", "20261130-r3", ["20261130-r3"], retry: true).should eq("20261130-r4")
    end

    it "starts again at r1 over a version it did not write" do
      Kubernetes::GVisorPlan.next_version("20261207", "20261207").should eq("20261207-r1")
    end

    it "goes above the versions on leftover jobs, so a deleted plan's failed job is never reused" do
      Kubernetes::GVisorPlan.next_version("20261207", nil, ["20261207-r1"]).should eq("20261207-r2")
      Kubernetes::GVisorPlan.next_version("20261207", "20261130-r1", ["20261130-r1", "20261207-r3", "other"]).should eq("20261207-r4")
      Kubernetes::GVisorPlan.next_version("20261207", "20261207-r1", ["20261207-r5"]).should eq("20261207-r1")
    end
  end

  describe ".date_of" do
    it "reads the date of a version this tool wrote, and nothing else" do
      Kubernetes::GVisorPlan.date_of("20261207-r3").should eq("20261207")
      Kubernetes::GVisorPlan.date_of("20261207").should be_nil
      Kubernetes::GVisorPlan.date_of(nil).should be_nil
    end
  end

  describe ".manifest" do
    plan = JSON.parse(Kubernetes::GVisorPlan.manifest("20261207-r2", "alpine:3.23@sha256:abc"))
    spec = plan["spec"]

    it "upgrades one node at a time, cordoned and not drained, on every Linux node whatever its taints" do
      plan["metadata"]["name"].should eq("gvisor")
      plan["metadata"]["namespace"].should eq("system-upgrade")
      spec["concurrency"].should eq(1)
      spec["cordon"].should eq(true)
      spec["drain"]?.should be_nil
      spec["version"].should eq("20261207-r2")
      spec["tolerations"].should eq(JSON.parse(%([{"operator": "Exists"}])))
      spec["nodeSelector"]["matchExpressions"][0]["key"].should eq("kubernetes.io/os")
      spec["serviceAccountName"].should eq("system-upgrade")
    end

    it "runs the upgrade script in the node's own namespaces with the pinned image" do
      spec["upgrade"]["image"].should eq("alpine:3.23@sha256:abc")
      spec["upgrade"]["command"].as_a.map(&.as_s).should eq(["nsenter", "-t", "1", "-m", "-u", "-i", "-n", "-p", "--", "/bin/sh", "-c"])
      spec["upgrade"]["args"][0].as_s.should contain(%(GVISOR_CHANNEL="${SYSTEM_UPGRADE_PLAN_LATEST_VERSION%%-*}"))
    end

    it "sets the job deadline on the plan, below the stall timeout by more than a poll" do
      spec["jobActiveDeadlineSecs"].should eq(900)
      (Kubernetes::GVisorPlan::STALL_TIMEOUT - Kubernetes::GVisorPlan::JOB_DEADLINE).should be > Kubernetes::GVisorPlan::POLL_INTERVAL * 2
    end

    it "pins the image of the model by digest" do
      Configuration::Models::AddonsConfig::GVisor::UPGRADE_IMAGE.should match(/\Aalpine:[\d.]+@sha256:[0-9a-f]{64}\z/)
    end
  end

  describe "#apply" do
    it "creates the plan at r1 and remembers the nodes that exist at that moment" do
      cluster = FakeCluster.new
      cluster.nodes = [cluster.node("master1"), cluster.node("worker1")]

      rollout = cluster.plan_object.apply("20261207", "alpine@sha256:abc")

      rollout.version.should eq("20261207-r1")
      rollout.previous_date.should be_nil
      rollout.nodes.should eq(["master1", "worker1"])
      JSON.parse(cluster.applied.first)["spec"]["version"].should eq("20261207-r1")
      cluster.output.to_s.should contain("Created the gVisor upgrade plan for 20261207")
    end

    it "re-applies an unchanged date under the same version and says nothing" do
      cluster = FakeCluster.new
      existing_plan(cluster, "20261207-r4")

      rollout = cluster.plan_object.apply("20261207", "alpine@sha256:abc")

      rollout.version.should eq("20261207-r4")
      rollout.previous_date.should eq("20261207")
      cluster.output.to_s.should be_empty
    end

    it "starts a new rollout when the date changes" do
      cluster = FakeCluster.new
      existing_plan(cluster, "20261130-r1")

      rollout = cluster.plan_object.apply("20261207", "alpine@sha256:abc")

      rollout.version.should eq("20261207-r2")
      rollout.previous_date.should eq("20261130")
      cluster.output.to_s.should contain("Moving the gVisor upgrade plan from 20261130 to 20261207; it upgrades the nodes one at a time")
    end

    it "retries an unchanged date under the next version after its rollout failed on a node" do
      cluster = FakeCluster.new
      existing_plan(cluster, "20261130-r3")
      cluster.nodes = [cluster.node("worker1", "old"), cluster.node("worker2", "old")]
      cluster.jobs = [cluster.job("worker1", "20261130-r3", completed: "2026-12-11T19:00:00Z"),
                      cluster.job("worker2", "20261130-r3", failed: true)]

      rollout = cluster.plan_object.apply("20261130", "alpine@sha256:abc")

      rollout.version.should eq("20261130-r4")
      rollout.retry.should be_true
      rollout.failed_nodes.should eq(["worker2"])
      rollout.previous_date.should be_nil
      cluster.output.to_s.should contain("Retrying the gVisor upgrade to 20261130, which failed on a node before, one node at a time")

      cluster.controller_status("20261130-r4", "h4", ["worker2"])
      cluster.pods = {
        "worker1" => [cluster.pod("apps", "upgraded-by-failed-run", "2026-12-11T18:00:00Z")],
        "worker2" => [cluster.pod("apps", "before-retry", "2026-12-11T19:30:00Z"),
                      cluster.pod("apps", "after-retry", "2026-12-11T20:10:00Z")],
      }
      cluster.on_poll = Proc(Int32, Nil).new do |_|
        cluster.upgrade("worker1", "h4")
        cluster.upgrade("worker2", "h4")
        cluster.jobs = cluster.jobs + [cluster.job("worker2", "20261130-r4", completed: "2026-12-11T20:05:00Z")]
      end
      cluster.plan_object.wait(rollout)

      output = cluster.output.to_s
      output.should contain("runsc 20261130 is on all 2 nodes")
      output.should contain("1 gVisor pod started before runsc was upgraded on its node and keeps its earlier build until restarted: apps/before-retry.")
    end

    it "starts a new rollout of an unchanged date when a newer build of it is out" do
      cluster = FakeCluster.new
      existing_plan(cluster, "20261207-r2", build: "20261207.3")
      cluster.nodes = [cluster.node("worker1", "old")]

      rollout = cluster.plan_object.apply("20261207", "alpine@sha256:abc", "20261207.4")

      rollout.version.should eq("20261207-r3")
      rollout.previous_date.should eq("20261207")
      rollout.previous_build.should eq("20261207.3")
      JSON.parse(cluster.applied.first)["metadata"]["annotations"]["hetzner-k3s.io/gvisor-build"].should eq("20261207.4")
      cluster.output.to_s.should contain("Moving the gVisor upgrade plan from build 20261207.3 to 20261207.4 of 20261207; it upgrades the nodes one at a time")

      cluster.controller_status("20261207-r3", "h3", ["worker1"])
      cluster.pods = {"worker1" => [cluster.pod("apps", "on-point-three", "2026-12-11T19:00:00Z")]}
      cluster.on_poll = Proc(Int32, Nil).new do |_|
        cluster.upgrade("worker1", "h3")
        cluster.jobs = [cluster.job("worker1", "20261207-r3", completed: "2026-12-11T20:05:00Z")]
      end
      cluster.plan_object.wait(rollout)

      output = cluster.output.to_s
      output.should contain("runsc 20261207 is on all 1 nodes")
      output.should contain("1 gVisor pod started before runsc was upgraded on its node and keeps its earlier build until restarted: apps/on-point-three.")
    end

    it "keeps the version while the build is unchanged, or could not be read" do
      [{"20261207.3", "20261207.3"}, {nil, "20261207.3"}].each do |build, recorded|
        cluster = FakeCluster.new
        existing_plan(cluster, "20261207-r2", build: "20261207.3")

        rollout = cluster.plan_object.apply("20261207", "alpine@sha256:abc", build)

        rollout.version.should eq("20261207-r2")
        rollout.previous_build.should be_nil
        JSON.parse(cluster.applied.first)["metadata"]["annotations"]["hetzner-k3s.io/gvisor-build"].should eq(recorded)
        cluster.output.to_s.should be_empty
      end
    end

    it "is given the date and build create resolved, with the pinned job image" do
      cluster = FakeCluster.new
      existing_plan(cluster, "20261207-r2", build: "20261207.3")
      gvisor = Configuration::Models::AddonsConfig::GVisor.new(enabled: true, version: "latest")
      gvisor.resolved_date = "20261207"
      gvisor.resolved_build = "20261207.4"

      rollout = Kubernetes::Software::GVisor.apply_plan(cluster.plan_object, gvisor)

      rollout.version.should eq("20261207-r3")
      applied = JSON.parse(cluster.applied.first)
      applied["metadata"]["annotations"]["hetzner-k3s.io/gvisor-build"].should eq("20261207.4")
      applied["spec"]["upgrade"]["image"].should eq(Configuration::Models::AddonsConfig::GVisor::UPGRADE_IMAGE)
    end

    it "records the build on a plan that has none, without starting a rollout" do
      cluster = FakeCluster.new
      existing_plan(cluster, "20261207-r2")

      rollout = cluster.plan_object.apply("20261207", "alpine@sha256:abc", "20261207.4")

      rollout.version.should eq("20261207-r2")
      JSON.parse(cluster.applied.first)["metadata"]["annotations"]["hetzner-k3s.io/gvisor-build"].should eq("20261207.4")
      cluster.output.to_s.should be_empty
    end

    it "keeps the version of an unchanged date when only an earlier rollout failed" do
      cluster = FakeCluster.new
      existing_plan(cluster, "20261130-r3")
      cluster.jobs = [cluster.job("worker2", "20261130-r1", failed: true),
                      cluster.job("worker1", "20261130-r3", completed: "2026-12-11T19:00:00Z")]

      rollout = cluster.plan_object.apply("20261130", "alpine@sha256:abc")

      rollout.version.should eq("20261130-r3")
      rollout.retry.should be_false
      cluster.output.to_s.should be_empty
    end

    it "waits for the Plan resource before applying, and stops when it never comes" do
      cluster = FakeCluster.new
      cluster.crd_established = false

      expect_raises(Kubernetes::GVisorPlan::Error, /Plan resource is not available: error: timed out waiting for the condition/) do
        cluster.plan_object.apply("20261207", "alpine@sha256:abc")
      end
      cluster.applied.should be_empty
      cluster.calls.first.should eq(["wait", "--for", "condition=established", "crd/plans.upgrade.cattle.io", "--timeout=60s"])
    end

    it "numbers a plan created after a deleted one above the failed job it left behind" do
      cluster = FakeCluster.new
      cluster.nodes = [cluster.node("worker1")]
      cluster.jobs = [cluster.job("worker1", "20261207-r1", failed: true)]

      rollout = cluster.plan_object.apply("20261207", "alpine@sha256:abc")

      rollout.version.should eq("20261207-r2")
      rollout.applied_at.should eq(APPLIED_AT)

      cluster.controller_status("20261207-r2", "h2", ["worker1"])
      cluster.on_poll = Proc(Int32, Nil).new { |_| cluster.upgrade("worker1", "h2") }
      cluster.plan_object.wait(rollout)
      cluster.output.to_s.should contain("runsc 20261207 is on worker1 (1 of 1)")
    end

    it "stops without applying when the current plan cannot be read" do
      cluster = FakeCluster.new
      cluster.unreachable = true

      expect_raises(Kubernetes::GVisorPlan::Error, /i\/o timeout/) do
        cluster.plan_object.apply("20261207", "alpine@sha256:abc")
      end
      cluster.applied.should be_empty
    end
  end

  describe "#wait" do
    it "returns at once, quietly, when every node already has the plan" do
      cluster = FakeCluster.new
      existing_plan(cluster, "20261207-r2")
      cluster.controller_status("20261207-r2", "h2", complete: true)
      cluster.nodes = [cluster.node("master1", "h2"), cluster.node("worker1", "h2")]

      cluster.plan_object.wait(rollout(previous: "20261207"))

      cluster.polls.should eq(0)
      cluster.output.to_s.should be_empty
    end

    it "reports each node as it finishes, then the total" do
      cluster = FakeCluster.new
      existing_plan(cluster, "20261207-r2")
      cluster.plan = JSON.parse({spec: {version: "20261207-r2"}, status: {latestVersion: "20261130-r1", latestHash: "old-hash"}}.to_json)
      cluster.nodes = [cluster.node("master1", "old-hash"), cluster.node("worker1", "old-hash")]
      cluster.on_poll = Proc(Int32, Nil).new do |poll|
        case poll
        when 1 then cluster.controller_status("20261207-r2", "h2", ["master1"])
        when 2
          cluster.upgrade("master1", "h2")
          cluster.controller_status("20261207-r2", "h2", ["worker1"])
        when 3
          cluster.upgrade("worker1", "h2")
          cluster.controller_status("20261207-r2", "h2", complete: true)
        end
      end

      cluster.plan_object.wait(rollout)

      output = cluster.output.to_s
      output.scan("is on master1").size.should eq(1)
      output.should contain("Upgrading runsc to 20261207 on master1...")
      output.should contain("runsc 20261207 is on master1 (1 of 2)")
      output.should contain("Upgrading runsc to 20261207 on worker1...")
      output.should contain("runsc 20261207 is on worker1 (2 of 2)")
      output.should contain("runsc 20261207 is on all 2 nodes")
    end

    it "does not count a node labelled for the previous version as upgraded" do
      cluster = FakeCluster.new
      existing_plan(cluster, "20261207-r2")
      cluster.plan = JSON.parse({spec: {version: "20261207-r2"}, status: {latestVersion: "20261130-r1", latestHash: "h1"}}.to_json)
      cluster.nodes = [cluster.node("master1", "h1")]
      cluster.on_poll = Proc(Int32, Nil).new do |poll|
        cluster.controller_status("20261207-r2", "h2") if poll == 2
        cluster.upgrade("master1", "h2") if poll == 3
      end

      cluster.plan_object.wait(rollout(["master1"]))

      cluster.polls.should eq(3)
    end

    it "stops on a failed job, naming the node, with its log and the way back" do
      cluster = FakeCluster.new
      existing_plan(cluster, "20261200-r2")
      cluster.controller_status("20261207-r2", "h2", ["worker1"])
      cluster.nodes = [cluster.node("master1", "h2"), cluster.node("worker1", "old")]
      cluster.jobs = [cluster.job("worker1", "20261207-r2", failed: true)]

      error = expect_raises(Kubernetes::GVisorPlan::Error) do
        cluster.plan_object.wait(rollout)
      end

      message = error.message.to_s
      message.should contain("The gVisor upgrade to 20261207 failed on worker1.")
      message.should contain("check addons.gvisor.version")
      message.should contain("worker1 stays cordoned and the nodes after it were not touched")
      message.should contain("Once the cause is fixed, run create again: it retries 20261207 with a new job.")
      message.should contain("Or put the plan back on 20261130, the date it had before: set addons.gvisor.version to 20261130 and run create again.")
      message.should_not contain("Found 7 pods")
      message.should contain("Last lines of its log:\nReading package lists...\nERROR: the gVisor apt channel 20200101 does not exist; " \
                             "check addons.gvisor.version\n")
      message.should contain("kubectl -n system-upgrade delete plan gvisor, then kubectl uncordon the node")
      cluster.calls.should contain(["logs", "-n", "system-upgrade", "job/apply-gvisor-on-worker1-with-abcde", "-c", "upgrade", "--tail=15", "--request-timeout=15s"])
    end

    it "offers no date to go back to when a newer build of the same date fails" do
      cluster = FakeCluster.new
      existing_plan(cluster, "20261207-r3")
      cluster.controller_status("20261207-r3", "h3", ["worker1"])
      cluster.nodes = [cluster.node("worker1", "old")]
      cluster.jobs = [cluster.job("worker1", "20261207-r3", failed: true)]
      point_release = Kubernetes::GVisorPlan::Rollout.new("20261207-r3", "20261207", "20261207", ["worker1"], APPLIED_AT,
        previous_build: "20261207.3")

      error = expect_raises(Kubernetes::GVisorPlan::Error) do
        cluster.plan_object.wait(point_release)
      end

      error.message.to_s.should contain("Once the cause is fixed, run create again: it retries 20261207 with a new job.")
      error.message.to_s.should_not contain("put the plan back on")
    end

    it "ignores a failed job of an earlier rollout" do
      cluster = FakeCluster.new
      existing_plan(cluster, "20261207-r2")
      cluster.controller_status("20261207-r2", "h2", complete: true)
      cluster.nodes = [cluster.node("worker1", "h2")]
      cluster.jobs = [cluster.job("worker1", "20200101-r1", failed: true)]

      cluster.plan_object.wait(rollout(["worker1"]))
    end

    it "stops, naming the node, when the node the controller is on stays not Ready" do
      cluster = FakeCluster.new
      existing_plan(cluster, "20261207-r2")
      cluster.controller_status("20261207-r2", "h2", ["worker2"])
      cluster.nodes = [cluster.node("master1", "h2"), cluster.node("worker2", "old", ready: false), cluster.node("worker1", "old")]

      error = expect_raises(Kubernetes::GVisorPlan::Error) do
        cluster.plan_object.wait(rollout(["master1", "worker2", "worker1"]))
      end

      message = error.message.to_s
      message.should contain("The gVisor upgrade to 20261207 cannot get past worker2")
      message.should contain("is on worker2, which is not Ready, so its job cannot run and the nodes after it wait (1 of 3 upgraded so far)")
      message.should contain("kubectl delete node worker2")
      message.should_not contain("stays cordoned")
      cluster.now.should be >= Kubernetes::GVisorPlan::NOT_READY_GRACE
      cluster.now.should be < Kubernetes::GVisorPlan::NOT_READY_GRACE + Kubernetes::GVisorPlan::POLL_INTERVAL * 2
    end

    it "keeps waiting while the node the controller is on comes back within the grace period" do
      cluster = FakeCluster.new
      existing_plan(cluster, "20261207-r2")
      cluster.controller_status("20261207-r2", "h2", ["worker2"])
      cluster.nodes = [cluster.node("worker2", "old", ready: false)]
      cluster.on_poll = Proc(Int32, Nil).new do |poll|
        cluster.nodes = [cluster.node("worker2", "old")] if poll == 10
        cluster.upgrade("worker2", "h2") if poll == 12
      end

      cluster.plan_object.wait(rollout(["worker2"]))

      cluster.output.to_s.should contain("runsc 20261207 is on worker2 (1 of 1)")
    end

    it "blames the node, not the upgrade, when the failed job is on a node that is not Ready" do
      cluster = FakeCluster.new
      existing_plan(cluster, "20261207-r2")
      cluster.controller_status("20261207-r2", "h2", ["worker2"])
      cluster.nodes = [cluster.node("worker2", "old", ready: false), cluster.node("worker1", "old")]
      cluster.jobs = [cluster.job("worker2", "20261207-r2", failed: true)]

      error = expect_raises(Kubernetes::GVisorPlan::Error) do
        cluster.plan_object.wait(rollout(["worker2", "worker1"]))
      end

      error.message.to_s.should contain("cannot get past worker2")
      error.message.to_s.should_not contain("failed on worker2")
      cluster.calls.none?(&.first.==("logs")).should be_true
    end

    it "stops when no node finishes for the stall timeout" do
      cluster = FakeCluster.new
      existing_plan(cluster, "20261207-r2")
      cluster.controller_status("20261207-r2", "h2", ["worker1"])
      cluster.nodes = [cluster.node("worker1", "old")]

      expect_raises(Kubernetes::GVisorPlan::Error, /No node finished the gVisor upgrade to 20261207 in 17 minutes; still waiting for worker1/) do
        cluster.plan_object.wait(rollout(["worker1"]))
      end
      cluster.polls.should be > 100
    end

    it "does not wait for nodes removed since apply, nor for nodes that are not Ready" do
      cluster = FakeCluster.new
      existing_plan(cluster, "20261207-r2")
      cluster.controller_status("20261207-r2", "h2")
      cluster.nodes = [cluster.node("master1", "h2"), cluster.node("worker2", "old", ready: false)]

      cluster.plan_object.wait(rollout(["master1", "worker1", "worker2"]))

      cluster.polls.should eq(0)
      cluster.output.to_s.should contain("Not upgraded yet because they are not Ready: worker2. The plan upgrades them once they are back.")
    end

    it "lists the gVisor pods that started before their node was upgraded" do
      cluster = FakeCluster.new
      existing_plan(cluster, "20261207-r2")
      cluster.controller_status("20261207-r2", "h2", complete: true)
      cluster.nodes = [cluster.node("worker1", "h2")]
      cluster.jobs = [cluster.job("worker1", "20261207-r2", completed: "2026-12-11T20:30:00Z"),
                      cluster.job("worker1", "20261130-r1", completed: "2026-12-01T10:00:00Z")]
      cluster.pods = {"worker1" => [
        cluster.pod("apps", "sandboxed-old", "2026-12-11T20:00:00Z"),
        cluster.pod("apps", "sandboxed-new", "2026-12-11T20:31:00Z"),
        cluster.pod("apps", "plain-old", "2026-12-11T20:00:00Z", runtime_class: nil),
      ]}

      cluster.plan_object.wait(rollout(["worker1"]))

      cluster.output.to_s.should contain("1 gVisor pod started before runsc was upgraded on its node and keeps its earlier build until restarted: " \
                                         "apps/sandboxed-old. Restart their workloads (kubectl rollout restart) to move them to 20261207.")
    end

    it "lists the gVisor pods that started before apply on a node whose job is gone" do
      cluster = FakeCluster.new
      existing_plan(cluster, "20261207-r2")
      cluster.controller_status("20261207-r2", "h2", complete: true)
      cluster.nodes = [cluster.node("worker1", "h2")]
      cluster.pods = {"worker1" => [
        cluster.pod("apps", "before-apply", "2026-12-11T19:59:00Z"),
        cluster.pod("apps", "after-apply", "2026-12-11T20:05:00Z"),
      ]}

      cluster.plan_object.wait(rollout(["worker1"]))

      cluster.output.to_s.should contain("1 gVisor pod started before runsc was upgraded on its node and keeps its earlier build until restarted: apps/before-apply.")
    end

    it "lists no pods when the date did not change" do
      cluster = FakeCluster.new
      existing_plan(cluster, "20261207-r2")
      cluster.controller_status("20261207-r2", "h2", complete: true)
      cluster.nodes = [cluster.node("worker1", "h2")]
      cluster.jobs = [cluster.job("worker1", "20261207-r2", completed: "2026-12-11T20:30:00Z")]
      cluster.pods = {"worker1" => [cluster.pod("apps", "sandboxed-old", "2026-12-11T20:00:00Z")]}

      cluster.plan_object.wait(rollout(["worker1"], previous: "20261207"))

      cluster.output.to_s.should_not contain("keeps the runsc build")
    end
  end

  describe "#remove" do
    it "deletes an existing plan" do
      cluster = FakeCluster.new
      existing_plan(cluster, "20261207-r2")

      cluster.plan_object.remove

      cluster.deleted.should be_true
      cluster.output.to_s.should contain("Removed the gVisor upgrade plan, since addons.gvisor is disabled")
    end

    it "leaves a plan of the same name that hetzner-k3s did not create" do
      cluster = FakeCluster.new
      existing_plan(cluster, "my-own-version", managed_by: nil)

      cluster.plan_object.remove

      cluster.deleted.should be_false
      cluster.output.to_s.should contain("Left the gVisor plan system-upgrade/gvisor in place: hetzner-k3s did not create it")
    end

    it "only reads when there is no plan, or the cluster cannot be read" do
      [false, true].each do |unreachable|
        cluster = FakeCluster.new
        cluster.unreachable = unreachable

        cluster.plan_object.remove

        cluster.deleted.should be_false
        cluster.output.to_s.should be_empty
      end
    end
  end

  describe "#complete?" do
    it "is true only when the controller has applied the plan's current version everywhere" do
      cluster = FakeCluster.new
      cluster.plan_object.complete?.should be_false

      existing_plan(cluster, "20261207-r2")
      cluster.plan_object.complete?.should be_true

      cluster.controller_status("20261130-r1", "h1", complete: true)
      cluster.plan_object.complete?.should be_false
    end
  end
end
