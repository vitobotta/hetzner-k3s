require "../../configuration/loader"
require "../../configuration/main"
require "../../gvisor_channel"
require "../../util"
require "../gvisor_plan"
require "../util"

class Kubernetes::Software::GVisor
  include Util
  include Kubernetes::Util

  LOG_PREFIX = "[gVisor]"

  private getter configuration : Configuration::Loader
  private getter settings : Configuration::Main { configuration.settings }

  # Set by install when it applied the upgrade plan, for wait_for_rollout.
  @rollout : Kubernetes::GVisorPlan::Rollout?

  def initialize(@configuration : Configuration::Loader, @settings : Configuration::Main)
  end

  # Settles the release date this run installs, before any node is touched, and stores it on the
  # model, where the node scripts and the upgrade plan read it:
  #
  # - a configured date is checked against gVisor's repository, so a date gVisor never released
  #   stops create here instead of on the first node. A repository that cannot be read prints one
  #   line and lets the run go on, since the nodes check the date again.
  # - "latest" becomes the date of the newest release. When the repository cannot be read, the date
  #   the cluster's plan already has is kept; a cluster without one cannot go on.
  #
  # Raises Kubernetes::GVisorPlan::Error to stop create.
  def self.resolve_version(
    gvisor : Configuration::Models::AddonsConfig::GVisor,
    plan_version : Proc(String?),
    output : IO = STDOUT,
    fetcher : GVisorChannel::Fetcher = GVisorChannel::Fetcher.new { |url| GVisorChannel.fetch(url) }
  ) : Nil
    return unless gvisor.enabled?

    if date = gvisor.configured_date
      begin
        build = GVisorChannel.newest_build(date, fetcher)
        unless build
          raise Kubernetes::GVisorPlan::Error.new("addons.gvisor.version is #{gvisor.version}, but gVisor published no release on #{date}. " \
                                                  "`hetzner-k3s releases --gvisor` lists the releases.")
        end
        gvisor.resolved_build = build
      rescue ex : GVisorChannel::Unreadable
        output.puts "#{LOG_PREFIX} Could not check that #{date} is a gVisor release (#{ex.message}), continuing: the nodes check it again"
      end

      gvisor.resolved_date = date
      return
    end

    begin
      build = GVisorChannel.newest_build(GVisorChannel::LATEST_CHANNEL, fetcher)
      raise GVisorChannel::Unreadable.new("the #{GVisorChannel::LATEST_CHANNEL} channel does not exist") unless build

      gvisor.resolved_date = build.split(".").first
      gvisor.resolved_build = build
      output.puts "#{LOG_PREFIX} addons.gvisor.version is latest, and the newest gVisor release is #{build}"
    rescue ex : GVisorChannel::Unreadable
      kept = Kubernetes::GVisorPlan.date_of(plan_version.call)

      unless kept
        raise Kubernetes::GVisorPlan::Error.new("Could not look up the newest gVisor release (#{ex.message}), and the cluster has no gVisor " \
                                                "upgrade plan whose date could be kept. Run create again later, or set addons.gvisor.version " \
                                                "to a release date (`hetzner-k3s releases --gvisor` lists them).")
      end

      gvisor.resolved_date = kept
      output.puts "#{LOG_PREFIX} Could not look up the newest gVisor release (#{ex.message}), keeping #{kept}, the date of the cluster's upgrade plan"
    end
  end

  # The version of the cluster's gVisor plan, nil when there is none or the cluster cannot be read,
  # which is the case for a cluster that does not exist yet.
  def self.plan_version(kubeconfig_path : String) : String?
    return nil unless File.exists?(kubeconfig_path)

    Kubernetes::GVisorPlan.new(kubeconfig_path).current_version
  rescue Kubernetes::GVisorPlan::Error
    nil
  end

  def install : Nil
    log_line "Creating gVisor RuntimeClass...", log_prefix: default_log_prefix

    manifest = build_runtime_class_manifest
    apply_manifest_from_yaml(manifest, "Failed to create gVisor RuntimeClass")

    log_line "...gVisor RuntimeClass created", log_prefix: default_log_prefix

    apply_upgrade_plan
  end

  # A cluster that had gVisor and no longer has it keeps no plan for it.
  def remove_upgrade_plan : Nil
    plan.remove
  end

  # Waits for the rollout install started, at the end of create, once every node has joined.
  def wait_for_rollout : Nil
    rollout = @rollout
    return unless rollout

    plan.wait(rollout)
  rescue ex : Kubernetes::GVisorPlan::Error
    log_line ex.message.to_s, log_prefix: default_log_prefix
    exit 1
  end

  # Applies the plan for the date and build resolve_version settled on.
  def self.apply_plan(plan : Kubernetes::GVisorPlan, gvisor : Configuration::Models::AddonsConfig::GVisor) : Kubernetes::GVisorPlan::Rollout
    plan.apply(gvisor.channel, Configuration::Models::AddonsConfig::GVisor::UPGRADE_IMAGE, gvisor.resolved_build)
  end

  private def apply_upgrade_plan : Nil
    @rollout = self.class.apply_plan(plan, settings.addons.gvisor)
  rescue ex : Kubernetes::GVisorPlan::Error
    log_line ex.message.to_s, log_prefix: default_log_prefix
    exit 1
  end

  private def plan : Kubernetes::GVisorPlan
    Kubernetes::GVisorPlan.new(configuration.kubeconfig_path)
  end

  private def build_runtime_class_manifest : String
    <<-YAML
    apiVersion: node.k8s.io/v1
    kind: RuntimeClass
    metadata:
      name: gvisor
    handler: runsc
    YAML
  end

  private def default_log_prefix : String
    "gVisor"
  end
end
