require "json"

# The System Upgrade Controller plan that moves runsc on every node to the gVisor release date create
# settled on, one node at a time: the controller cordons a node, runs templates/gvisor_upgrade.sh on
# it, which installs the build and starts one sandbox with it, and uncordons the node before the next
# one. A failed node stays cordoned and the nodes after it are left alone.
#
# The controller tells rollouts apart by the plan's version alone (with the service account), and it
# keeps finished jobs for 15 minutes under a name derived from that version. A plan moved back to a
# date it rolled out minutes earlier would therefore find the old finished jobs and report every node
# as done without running anything. So the version is the date followed by a rollout number that only
# ever grows (20261207-r3): a new date gets the next number, and an unchanged date keeps its version,
# so a create that changes nothing starts nothing. gVisor also replaces a date's build with point
# releases (20261207.3, then 20261207.4) on the same channel, so the plan records the build it was
# applied for, and a newer build of the same date takes the next number too.
class Kubernetes::GVisorPlan
  NAME             = "gvisor"
  NAMESPACE        = "system-upgrade"
  CRD              = "plans.upgrade.cattle.io"
  PLAN_PATH        = "/apis/upgrade.cattle.io/v1/namespaces/#{NAMESPACE}/plans/#{NAME}"
  JOBS_PATH        = "/apis/batch/v1/namespaces/#{NAMESPACE}/jobs?labelSelector=upgrade.cattle.io%2Fplan%3D#{NAME}"
  NODES_PATH       = "/api/v1/nodes"
  NODE_LABEL       = "plan.upgrade.cattle.io/#{NAME}"
  VERSION_LABEL    = "upgrade.cattle.io/version"
  JOB_NODE_LABEL   = "upgrade.cattle.io/node"
  MANAGED_BY_LABEL = "app.kubernetes.io/managed-by"
  MANAGED_BY       = "hetzner-k3s"
  BUILD_ANNOTATION = "hetzner-k3s.io/gvisor-build"
  VERSION_FORMAT   = /\A(\d{8})-r(\d+)\z/
  REQUEST_TIMEOUT  = "15s"
  POLL_INTERVAL    = 5.seconds
  # How long one node's job may run, retries included, before it turns Failed. Set on the plan, so it
  # does not depend on the controller's ConfigMap (v0.21.1 ships 900 s there, with 99 retries, and the
  # 600 s and 2 retries in its source are only the fallbacks for an unset variable). It leaves room for
  # the two 300 s apt lock waits in the script.
  JOB_DEADLINE = 15.minutes
  # How long the rollout may go without a node finishing before create stops waiting. It sits above
  # the job deadline, plus the gap between one node's job and the next and a poll, so a failing job
  # always turns Failed first and is reported with its log; this only fires when no job runs at all.
  STALL_TIMEOUT = JOB_DEADLINE + 2.minutes
  # How long the node the controller is upgrading may stay not Ready before create stops: the
  # controller picks nodes in a hashed order without looking at readiness, and the job of a node that
  # is down never starts, so every node after it waits.
  NOT_READY_GRACE = 2.minutes
  MAX_PODS_LISTED = 20
  UPGRADE_SCRIPT  = {{ read_file("#{__DIR__}/../../templates/gvisor_upgrade.sh") }}

  record Result, success : Bool, output : String

  # Runs kubectl with the given arguments and, when it is not nil, the given standard input.
  alias Kubectl = Proc(Array(String), String?, Result)

  # What apply did: the version it applied, when, and the nodes that existed at that moment. The
  # rollout is waited on for those nodes only: a node that joins later was set up by this run with the
  # same build, and its check runs in the background. `previous_date` is the date of the plan before
  # this rollout, not a build any node is known to run: the rollout to it may have failed. It is nil
  # for a new plan and for a retry, whose plan date is the date being retried. `failed_nodes` are the
  # nodes whose job failed in the rollout a retry repeats: the retry is what upgrades them.
  # `previous_build` is set for a rollout of a newer point release of an unchanged date, and names
  # the build the plan was applied for before.
  record Rollout, version : String, date : String, previous_date : String?, nodes : Array(String), applied_at : Time,
    retry : Bool = false, failed_nodes : Array(String) = [] of String, previous_build : String? = nil

  # A failure that stops create.
  class Error < Exception
  end

  @kubectl : Kubectl
  @sleeper : Proc(Time::Span, Nil)
  @clock : Proc(Time::Span)
  @now : Proc(Time)

  def initialize(
    kubeconfig_path : String,
    kubectl : Kubectl? = nil,
    sleeper : Proc(Time::Span, Nil)? = nil,
    clock : Proc(Time::Span)? = nil,
    @output : IO = STDOUT,
    now : Proc(Time)? = nil
  )
    @kubectl = kubectl || Kubectl.new { |args, input| self.class.run_kubectl(kubeconfig_path, args, input) }
    @sleeper = sleeper || Proc(Time::Span, Nil).new { |span| sleep span }
    @clock = clock || Proc(Time::Span).new { Time.monotonic }
    @now = now || Proc(Time).new { Time.utc }
  end

  # The version that names the next rollout of `date`, given the version the cluster's plan has now
  # and the versions on the jobs the controller still keeps. An unchanged date keeps its version,
  # unless that version failed on a node or a newer build of the date is out (`retry`, which starts a
  # new rollout of the same date). Otherwise the number goes above every one in use,
  # the jobs included. The controller keeps a finished job for 15 minutes and names it after the
  # version, so a version that already has a Failed job gets no new one for that node: a plan
  # re-created after a deletion, or a retry of the same date, would stop at once on the old failure.
  def self.next_version(date : String, current : String?, job_versions : Array(String) = [] of String, retry : Bool = false) : String
    match = VERSION_FORMAT.match(current || "")
    return current.not_nil! if match && match[1] == date && !retry

    used = (job_versions + [current || ""]).compact_map { |version| VERSION_FORMAT.match(version).try(&.[2].to_i) }
    "#{date}-r#{(used.max? || 0) + 1}"
  end

  # The release date in a plan version, nil for anything this tool did not write.
  def self.date_of(version : String?) : String?
    VERSION_FORMAT.match(version || "").try(&.[1])
  end

  def self.manifest(version : String, image : String, build : String? = nil) : String
    {
      apiVersion: "upgrade.cattle.io/v1",
      kind:       "Plan",
      metadata:   {
        name:        NAME,
        namespace:   NAMESPACE,
        labels:      {MANAGED_BY_LABEL => MANAGED_BY},
        annotations: build ? {BUILD_ANNOTATION => build} : {} of String => String,
      },
      spec: {
        concurrency:        1,
        version:            version,
        nodeSelector:       {matchExpressions: [{key: "kubernetes.io/os", operator: "In", values: ["linux"]}]},
        serviceAccountName: "system-upgrade",
        tolerations:        [{operator: "Exists"}],
        # Cordoned, not drained: pods keep running on the build they started with, and only new pods
        # wait for the node to come back, which takes seconds.
        cordon:  true,
        upgrade: {
          image:   image,
          command: ["nsenter", "-t", "1", "-m", "-u", "-i", "-n", "-p", "--", "/bin/sh", "-c"],
          args:    [UPGRADE_SCRIPT],
        },
        jobActiveDeadlineSecs: JOB_DEADLINE.total_seconds.to_i64,
      },
    }.to_json
  end

  # The version of the plan in the cluster, nil when there is none. Raises when it cannot be read,
  # since without it create cannot tell whether the date changed.
  def current_version : String?
    current_plan.try { |plan| plan["spec"]?.try(&.["version"]?).try(&.as_s?) }
  end

  # Whether the controller reports the plan's current version as applied to every node it selects.
  def complete? : Bool
    plan = current_plan
    return false unless plan

    plan["status"]?.try(&.["latestVersion"]?) == plan["spec"]?.try(&.["version"]?) && condition_true?(plan, "Complete")
  end

  # The plan as the API server returns it, nil when there is none.
  private def current_plan : JSON::Any?
    result = kubectl(["get", "--raw", PLAN_PATH, "--request-timeout=#{REQUEST_TIMEOUT}"])

    unless result.success
      return nil if result.output.includes?("(NotFound)")
      raise Error.new("Could not read the gVisor upgrade plan: #{last_line(result.output)}")
    end

    JSON.parse(result.output)
  rescue JSON::ParseException
    raise Error.new("Could not read the gVisor upgrade plan: unexpected kubectl output")
  end

  # `build` is the newest build of `date` that create read from gVisor's repository (20261207.4), nil
  # when it could not be read.
  def apply(date : String, image : String, build : String? = nil) : Rollout
    # The CRD is applied a moment earlier on a new cluster, and a Plan cannot be created before the
    # API server serves it.
    established = kubectl(["wait", "--for", "condition=established", "crd/#{CRD}", "--timeout=60s"])
    raise Error.new("The System Upgrade Controller's Plan resource is not available: #{last_line(established.output)}") unless established.success

    plan = current_plan
    current = plan.try(&.["spec"]?).try(&.["version"]?).try(&.as_s?)
    current_build = plan.try(&.["metadata"]?).try(&.["annotations"]?).try(&.[BUILD_ANNOTATION]?).try(&.as_s?)
    jobs = read_json(JOBS_PATH, "the gVisor upgrade jobs")["items"].as_a
    job_versions = jobs.compact_map { |job| label(job, VERSION_LABEL) }
    plan_date = self.class.date_of(current)
    # The same date again after its rollout failed on a node: the user fixed the cause and runs create
    # again. The nodes that finished run the job once more, which changes nothing on them.
    failed_nodes = jobs.select { |job| label(job, VERSION_LABEL) == current && condition_true?(job, "Failed") }
      .compact_map { |job| label(job, JOB_NODE_LABEL) }
    retry = !current.nil? && plan_date == date && !failed_nodes.empty?
    # A newer point release of the same date: the nodes run the build the plan was applied for. A plan
    # that records no build gets one now, with no rollout, and an unreadable repository keeps it.
    point_release = !retry && !current.nil? && plan_date == date && !build.nil? && !current_build.nil? && build != current_build
    version = self.class.next_version(date, current, job_versions, retry || point_release)
    nodes = node_names
    applied_at = @now.call

    applied = kubectl(["apply", "-f", "-"], self.class.manifest(version, image, build || current_build))
    raise Error.new("Could not apply the gVisor upgrade plan: #{last_line(applied.output)}") unless applied.success

    if current.nil?
      log_line "Created the gVisor upgrade plan for #{date}"
    elsif retry
      log_line "Retrying the gVisor upgrade to #{date}, which failed on a node before, one node at a time"
    elsif point_release
      log_line "Moving the gVisor upgrade plan from build #{current_build} to #{build} of #{date}; it upgrades the nodes one at a time"
    elsif plan_date != date
      log_line "Moving the gVisor upgrade plan from #{plan_date || current} to #{date}; it upgrades the nodes one at a time"
    end

    Rollout.new(version, date, retry ? nil : plan_date, nodes, applied_at, retry, retry ? failed_nodes : [] of String,
      point_release ? current_build : nil)
  end

  # Removes the plan of a cluster whose configuration no longer enables gVisor, so nodes that join
  # later get no job for it. A cluster that never had the plan, or has no Plan resource at all, only
  # costs the read. A plan of that name that hetzner-k3s did not create is someone else's and stays.
  def remove : Nil
    plan = begin
      current_plan
    rescue Error
      nil
    end
    return unless plan

    unless label(plan, MANAGED_BY_LABEL) == MANAGED_BY
      log_line "Left the gVisor plan #{NAMESPACE}/#{NAME} in place: hetzner-k3s did not create it"
      return
    end

    result = kubectl(["delete", CRD, NAME, "-n", NAMESPACE, "--ignore-not-found", "--request-timeout=#{REQUEST_TIMEOUT}"])

    if result.success
      log_line "Removed the gVisor upgrade plan, since addons.gvisor is disabled"
    else
      log_line "Could not remove the gVisor upgrade plan: #{last_line(result.output)}"
    end
  end

  # Waits until every node in the rollout runs the new build. Raises when a node fails, naming it,
  # when the node the controller is upgrading stays not Ready (the nodes after it cannot go on), or
  # when no node finishes for STALL_TIMEOUT. A node that is not Ready and was not reached yet is
  # listed and left to the controller.
  def wait(rollout : Rollout) : Nil
    total = rollout.nodes.size
    done = Set(String).new
    reported_applying = [] of String
    last_progress = @clock.call
    not_ready = [] of String
    first_pass = true
    not_ready_since = {} of String => Time::Span

    loop do
      status = read_json(PLAN_PATH, "the gVisor upgrade plan")["status"]?
      # Until the controller has read the new version, the hash in the status belongs to the old one.
      latest_hash = nil
      if status && status["latestVersion"]?.try(&.as_s?) == rollout.version
        latest_hash = status["latestHash"]?.try(&.as_s?)
      end

      jobs = read_json(JOBS_PATH, "the gVisor upgrade jobs")["items"].as_a
      by_name = read_json(NODES_PATH, "the nodes")["items"].as_a.to_h { |node| {node["metadata"]["name"].as_s, node} }
      applying = status.try(&.["applying"]?).try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String

      if latest_hash
        applying.each do |name|
          node = by_name[name]?
          if node.nil? || ready?(node)
            not_ready_since.delete(name)
            next
          end

          since = not_ready_since[name] ||= @clock.call
          raise_blocked(rollout, name, done.size) if @clock.call - since >= NOT_READY_GRACE
        end
      end

      raise_if_failed(rollout, jobs, by_name, done.size)
      # A node removed since apply (by the autoscaler, for example) is not waited for.
      present = rollout.nodes.select { |name| by_name.has_key?(name) }
      upgraded = present.select { |name| latest_hash && label(by_name[name], NODE_LABEL) == latest_hash }
      # The node the controller is on is waited for even when it is not Ready, up to NOT_READY_GRACE above.
      not_ready = (present - upgraded).reject { |name| ready?(by_name[name]) || (latest_hash && applying.includes?(name)) }
      pending = present - upgraded - not_ready

      upgraded.each do |name|
        next if done.includes?(name)

        done << name
        last_progress = @clock.call
        log_line "runsc #{rollout.date} is on #{name} (#{done.size} of #{total})" unless first_pass
      end
      first_pass = false

      break if pending.empty?

      if latest_hash && !applying.empty? && applying != reported_applying
        log_line "Upgrading runsc to #{rollout.date} on #{applying.join(", ")}..."
        reported_applying = applying
      end

      if @clock.call - last_progress > STALL_TIMEOUT
        raise Error.new("No node finished the gVisor upgrade to #{rollout.date} in #{STALL_TIMEOUT.total_minutes.to_i} minutes; " \
                        "still waiting for #{pending.join(", ")}. #{recovery_hint(rollout, applying.first?)}")
      end

      @sleeper.call(POLL_INTERVAL)
    end

    unless not_ready.empty?
      log_line "Not upgraded yet because they are not Ready: #{not_ready.join(", ")}. The plan upgrades them once they are back."
    end

    log_line "runsc #{rollout.date} is on all #{done.size} nodes" if done.size == total && total > 0 && new_build?(rollout)

    report_pods_on_previous_build(rollout, read_json(JOBS_PATH, "the gVisor upgrade jobs")["items"].as_a)
  end

  # Whether the rollout moves the nodes to another build: a new date, or a newer build of the same one.
  # A retry has no previous date and counts too.
  private def new_build?(rollout : Rollout) : Bool
    rollout.previous_date != rollout.date || !rollout.previous_build.nil?
  end

  private def raise_blocked(rollout : Rollout, node : String, done : Int32) : NoReturn
    raise Error.new("The gVisor upgrade to #{rollout.date} cannot get past #{node}: the System Upgrade Controller upgrades one node " \
                    "at a time and is on #{node}, which is not Ready, so its job cannot run and the nodes after it wait " \
                    "(#{done} of #{rollout.nodes.size} upgraded so far). Bring #{node} back, or if it is gone for good remove it with " \
                    "kubectl delete node #{node}, and the controller carries on by itself; run create again to wait for it. " \
                    "To stop the rollout instead: kubectl -n #{NAMESPACE} delete plan #{NAME}.")
  end

  private def label(object : JSON::Any, key : String) : String?
    object["metadata"]["labels"]?.try(&.[key]?).try(&.as_s?)
  end

  # The gVisor pods that started before runsc was upgraded on their node: they keep running the build
  # they started with until they are restarted. The controller deletes a job 15 minutes after it
  # finishes, so on a long rollout the first nodes may have none left; for those, the pods that
  # started before the plan was applied are the ones certain to run the previous build. A retry
  # reports the nodes whose job failed before, since the retry is what upgraded them; the other nodes
  # were upgraded by the failed run at a time no job records any more.
  private def report_pods_on_previous_build(rollout : Rollout, jobs : Array(JSON::Any)) : Nil
    if rollout.retry
      nodes = rollout.failed_nodes & rollout.nodes
    else
      return if rollout.previous_date.nil? || !new_build?(rollout)
      nodes = rollout.nodes
    end

    completed_at = {} of String => Time
    jobs_of(rollout, jobs).each do |job|
      node = label(job, JOB_NODE_LABEL)
      completed = parse_time(job["status"]?.try(&.["completionTime"]?).try(&.as_s?))
      completed_at[node] = completed if node && completed
    end

    pods = [] of String

    nodes.each do |node|
      completed = completed_at[node]? || rollout.applied_at

      read_json("/api/v1/pods?fieldSelector=spec.nodeName%3D#{node}", "the pods on #{node}")["items"].as_a.each do |pod|
        next unless pod["spec"]["runtimeClassName"]?.try(&.as_s?) == "gvisor"

        started = parse_time(pod["status"]?.try(&.["startTime"]?).try(&.as_s?))
        next unless started && started < completed

        pods << "#{pod["metadata"]["namespace"].as_s}/#{pod["metadata"]["name"].as_s}"
      end
    end

    return if pods.empty?

    listed = pods.first(MAX_PODS_LISTED).join(", ")
    more = pods.size > MAX_PODS_LISTED ? " and #{pods.size - MAX_PODS_LISTED} more" : ""
    log_line "#{pods.size} gVisor #{pods.size == 1 ? "pod" : "pods"} started before runsc was upgraded on #{pods.size == 1 ? "its node and keeps its" : "their node and keep their"} " \
             "earlier build until restarted: #{listed}#{more}. Restart their workloads (kubectl rollout restart) to move them to #{rollout.date}."
  end

  # A job is Failed once JOB_DEADLINE has passed (the controller retries a failing attempt with backoff
  # until then) or its retries are used up. On a node that is not Ready the job never ran, so the cause
  # is the node, not the upgrade, and there is no log to show.
  private def raise_if_failed(rollout : Rollout, jobs : Array(JSON::Any), by_name : Hash(String, JSON::Any), done : Int32) : Nil
    failed = jobs_of(rollout, jobs).find { |job| condition_true?(job, "Failed") }
    return unless failed

    node = label(failed, JOB_NODE_LABEL) || "a node"
    node_object = by_name[node]?
    raise_blocked(rollout, node, done) if node_object && !ready?(node_object)
    job_name = failed["metadata"]["name"].as_s
    log = kubectl(["logs", "-n", NAMESPACE, "job/#{job_name}", "-c", "upgrade", "--tail=15", "--request-timeout=#{REQUEST_TIMEOUT}"])
    # kubectl logs job/... notes on stderr which of the job's pods it read ("Found 7 pods, using pod/...").
    log_text = log.output.lines(chomp: false).reject(&.starts_with?(/Found \d+ pods, using pod\//)).join.rstrip
    log_tail = log.success && !log_text.strip.empty? ? " Last lines of its log:\n#{log_text}\n" : " "

    raise Error.new("The gVisor upgrade to #{rollout.date} failed on #{node}.#{log_tail}#{recovery_hint(rollout, node)}")
  end

  private def recovery_hint(rollout : Rollout, node : String?) : String
    node_text = node ? "#{node} stays cordoned and " : ""
    previous = rollout.previous_date
    back = previous && previous != rollout.date ? " Or put the plan back on #{previous}, the date it had before: set addons.gvisor.version to #{previous} and run create again." : ""

    "#{node_text}the nodes after it were not touched. " \
    "The job logs: kubectl -n #{NAMESPACE} logs -l upgrade.cattle.io/plan=#{NAME} -c upgrade. " \
    "Once the cause is fixed, run create again: it retries #{rollout.date} with a new job.#{back} " \
    "To stop the rollout instead: kubectl -n #{NAMESPACE} delete plan #{NAME}, then kubectl uncordon the node."
  end

  private def jobs_of(rollout : Rollout, jobs : Array(JSON::Any)) : Array(JSON::Any)
    jobs.select { |job| job["metadata"]["labels"]?.try(&.[VERSION_LABEL]?).try(&.as_s?) == rollout.version }
  end

  private def ready?(node : JSON::Any) : Bool
    condition_true?(node, "Ready")
  end

  private def condition_true?(object : JSON::Any, type : String) : Bool
    conditions = object["status"]?.try(&.["conditions"]?).try(&.as_a?) || [] of JSON::Any
    conditions.any? { |condition| condition["type"]?.try(&.as_s?) == type && condition["status"]?.try(&.as_s?) == "True" }
  end

  private def node_names : Array(String)
    read_json(NODES_PATH, "the nodes")["items"].as_a.map(&.["metadata"]["name"].as_s)
  end

  private def read_json(path : String, what : String) : JSON::Any
    result = kubectl(["get", "--raw", path, "--request-timeout=#{REQUEST_TIMEOUT}"])
    raise Error.new("Could not read #{what}: #{last_line(result.output)}") unless result.success

    JSON.parse(result.output)
  rescue JSON::ParseException
    raise Error.new("Could not read #{what}: unexpected kubectl output")
  end

  private def parse_time(value : String?) : Time?
    value.try { |text| Time::Format::RFC_3339.parse(text) }
  rescue Time::Format::Error
    nil
  end

  private def kubectl(args : Array(String), input : String? = nil) : Result
    @kubectl.call(args, input)
  end

  # kubectl prints klog retry lines before the error, so the last line is the reason.
  private def last_line(output : String) : String
    output.lines.map(&.strip).reject(&.empty?).last? || "no output"
  end

  def self.run_kubectl(kubeconfig_path : String, args : Array(String), input : String?) : Result
    output = IO::Memory.new
    status = Process.run("kubectl", args,
      env: {"KUBECONFIG" => kubeconfig_path},
      input: input ? IO::Memory.new(input) : Process::Redirect::Close,
      output: output, error: output)
    Result.new(status.success?, output.to_s)
  rescue ex : IO::Error | File::Error
    Result.new(false, "could not run kubectl: #{ex.message}")
  end

  def log_line(line : String) : Nil
    @output.puts "[#{default_log_prefix}] #{line}"
  end

  def default_log_prefix : String
    "gVisor"
  end
end
