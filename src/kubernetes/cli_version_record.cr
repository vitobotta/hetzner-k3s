require "json"
require "semantic_version"
require "../configuration/loader"
require "../hetzner/client"
require "../util"
require "../util/shell"

# Keeps the newest hetzner-k3s version that created or upgraded a cluster in a ConfigMap owned by
# the tool, so an older binary stops instead of undoing or breaking what a newer one set up.
#
# `verify` runs before create or upgrade touches anything; `record_version` runs once the API server
# is up.
# The ConfigMap is the place for any other cluster facts the tool needs to keep later on.
class Kubernetes::CliVersionRecord
  include Util
  include Util::Shell

  NAME          = "hetzner-k3s"
  NAMESPACE     = "kube-system"
  VERSION_KEY   = "version"
  TIMEOUT       = "15s"
  MAX_REASON    = 200
  MANAGED_LABEL = "app.kubernetes.io/managed-by"
  RAW_PATH      = "/api/v1/namespaces/#{NAMESPACE}/configmaps/#{NAME}"
  SKIP_FLAG     = "--skip-version-check-if-unreachable"

  # What the cluster says: the recorded version (nil when the ConfigMap or the key is missing), or
  # the reason it could not be read.
  record Read, reachable : Bool, version : String? = nil, reason : String = ""

  alias Runner = Proc(String, Util::Shell::CommandResult)

  def initialize(
    @configuration : Configuration::Loader,
    @current_version : String = Hetzner::K3s::CLI::VERSION,
    runner : Runner? = nil,
    cluster_exists : Proc(Bool)? = nil,
    @input : IO = STDIN,
    @interactive : Bool = STDIN.tty?
  )
    @runner = runner || Runner.new { |command| run_kubectl(command) }
    @cluster_exists = cluster_exists || Proc(Bool).new { cluster_has_masters? }
  end

  # Set when verify could not reach the cluster, so a record_version on the same instance does not
  # wait for the same timeout again.
  @unreachable_reason : String?

  # True when the command may go ahead. `skip_question` only skips the question asked when the
  # cluster cannot be reached; a newer recorded version always stops the run.
  def verify(skip_question : Bool) : Bool
    read = read_record

    unless read.reachable
      # Nothing to compare against on a cluster that does not exist yet.
      return true unless @cluster_exists.call

      @unreachable_reason = read.reason
      return continue_unverified?(read.reason, skip_question)
    end

    if error = self.class.compatibility_error(read.version, @current_version)
      log_line error
      return false
    end

    true
  end

  # Writes the running version unless the cluster already records it or a newer one. Never fails
  # the run: the work itself succeeded, and the next create or upgrade writes it again.
  def record_version : Nil
    if reason = @unreachable_reason
      log_line "Warning: could not record hetzner-k3s #{@current_version} in the #{NAMESPACE}/#{NAME} ConfigMap (#{reason})"
      return
    end

    read = read_record

    unless read.reachable
      log_line "Warning: could not record hetzner-k3s #{@current_version} in the #{NAMESPACE}/#{NAME} ConfigMap (#{read.reason})"
      return
    end

    return unless self.class.newer_than_recorded?(read.version, @current_version)

    result = @runner.call(apply_command)

    if result.success?
      log_line "Recorded hetzner-k3s #{@current_version} in the #{NAMESPACE}/#{NAME} ConfigMap"
    else
      log_line "Warning: could not record hetzner-k3s #{@current_version} in the #{NAMESPACE}/#{NAME} ConfigMap (#{short(result.output)})"
    end
  end

  def manifest : String
    {
      "apiVersion" => "v1",
      "kind"       => "ConfigMap",
      "metadata"   => {
        "name"      => NAME,
        "namespace" => NAMESPACE,
        "labels"    => {MANAGED_LABEL => "hetzner-k3s"},
      },
      "data" => {VERSION_KEY => @current_version},
    }.to_yaml
  end

  # The error for a recorded version newer than the running binary, nil when it may proceed.
  def self.compatibility_error(recorded : String?, current : String) : String?
    return nil if recorded.nil? || recorded.strip.empty?

    recorded_version = parse(recorded)

    unless recorded_version
      return "The #{NAMESPACE}/#{NAME} ConfigMap records an invalid hetzner-k3s version (#{recorded.strip}). " \
             "Set data.#{VERSION_KEY} to the version that last created or upgraded the cluster, then run the command again."
    end

    current_version = SemanticVersion.parse(current)
    return nil unless recorded_version > current_version

    "This cluster was last created or upgraded with hetzner-k3s #{recorded_version}, but this is hetzner-k3s " \
    "#{current_version}. An older version may undo or break changes made by the newer one, so it stops here. " \
    "Install hetzner-k3s #{recorded_version} or newer and run the command again."
  end

  # Whether the running version should replace the recorded one. An unreadable value is left alone,
  # since verify already refused to run against it.
  def self.newer_than_recorded?(recorded : String?, current : String) : Bool
    return true if recorded.nil? || recorded.strip.empty?

    recorded_version = parse(recorded)
    return false unless recorded_version

    SemanticVersion.parse(current) > recorded_version
  end

  private def self.parse(value : String) : SemanticVersion?
    SemanticVersion.parse(value.strip.lchop("v"))
  rescue ArgumentError
    nil
  end

  private def read_record : Read
    kubeconfig = @configuration.kubeconfig_path
    return Read.new(reachable: false, reason: "no kubeconfig at #{kubeconfig}") unless File.exists?(kubeconfig)

    # A raw GET is one request bounded by the timeout. `kubectl get configmap` runs API discovery
    # first and retries it, which takes about 75 seconds against an API server that does not answer.
    result = @runner.call("kubectl get --raw #{RAW_PATH} --request-timeout=#{TIMEOUT}")

    unless result.success?
      # A missing ConfigMap is a cluster no tracking version has touched yet.
      return Read.new(reachable: true) if result.output.includes?("(NotFound)")

      return Read.new(reachable: false, reason: short(result.output))
    end

    version = JSON.parse(result.output)["data"]?.try(&.[VERSION_KEY]?).try(&.as_s?)
    Read.new(reachable: true, version: version)
  rescue JSON::ParseException
    Read.new(reachable: false, reason: "unexpected kubectl output")
  end

  private def continue_unverified?(reason : String, skip_question : Bool) : Bool
    log_line "Could not read the hetzner-k3s version recorded in the cluster (#{reason})."
    log_line "hetzner-k3s records the version that last created or upgraded a cluster and refuses to run an " \
             "older version against it, because an older version may undo or break changes made by a newer one."

    if skip_question
      log_line "Continuing without the check, as requested on the command line."
      return true
    end

    unless @interactive
      log_line "No terminal to confirm, so stopping here. Re-run with #{SKIP_FLAG} to continue without the check."
      return false
    end

    print "Continue without checking the version? [y/N]: "
    answer = @input.gets.try(&.strip.downcase)
    confirmed = answer == "y" || answer == "yes"
    log_line "Stopped. Make the cluster reachable, or re-run with #{SKIP_FLAG} to skip the check." unless confirmed
    confirmed
  end

  private def apply_command : String
    "kubectl apply --server-side --force-conflicts --field-manager=hetzner-k3s --request-timeout=#{TIMEOUT} -f - <<'EOF'\n#{manifest}EOF"
  end

  private def run_kubectl(command : String) : Util::Shell::CommandResult
    run_shell_command(command, @configuration.kubeconfig_path, @configuration.settings.hetzner_token, abort_on_error: false, print_output: false)
  end

  # A failed listing counts as an existing cluster, so an API hiccup asks instead of skipping.
  private def cluster_has_masters? : Bool
    success, response = @configuration.hetzner_client.get("/servers", {:label_selector => "cluster=#{@configuration.settings.cluster_name},role=master"})
    return true unless success

    servers = JSON.parse(response)["servers"]?.try(&.as_a?)
    servers.nil? || !servers.empty?
  rescue JSON::ParseException
    true
  end

  # kubectl prints its retries first and the actual failure (`Unable to connect to the server: ...`)
  # last, so the last line is the one worth showing.
  def self.failure_reason(output : String) : String
    line = output.strip.lines.reject(&.blank?).last? || "no output"
    line.size > MAX_REASON ? "#{line[0, MAX_REASON]}..." : line
  end

  private def short(output : String) : String
    self.class.failure_reason(output)
  end

  def default_log_prefix
    "hetzner-k3s version"
  end
end
