require "admiral"
require "colorize"

require "./configuration/loader"
require "./k3s"
require "./cluster/create"
require "./cluster/delete"
require "./cluster/upgrade"
require "./cluster/run"
require "./kubernetes/cli_version_record"
require "./update_check"
require "./gvisor_releases"

module Hetzner::K3s
  class CLI < Admiral::Command
    VERSION               = "2.26.1"
    CONFIG_FORMAT_VERSION = "1"

    def self.print_banner
      puts "╭─────────────────────────────────────────╮".colorize(:green)
      puts "│            hetzner-k3s                  │".colorize(:green)
      puts "│   Production-ready K8s on Hetzner       │".colorize(:green)
      puts "╰─────────────────────────────────────────╯".colorize(:green)
      puts
      puts "Version: #{Hetzner::K3s::CLI::VERSION}".colorize(:blue)
      puts
    end

    def self.print_sponsor_message
      puts
      puts "───────────────────────────────────────────────────────".colorize(:blue)
      puts "  ❤️  Enjoying hetzner-k3s? Support its development:".colorize(:blue)
      puts "  https://github.com/sponsors/vitobotta".colorize(:blue)
      puts "───────────────────────────────────────────────────────".colorize(:blue)
      puts
    end

    class Create < Admiral::Command
      define_help description: "Create a cluster"

      define_flag configuration_file_path : String,
        description: "The path of the YAML configuration file",
        long: "config",
        short: "c",
        required: true

      define_flag skip_update_check : Bool,
        description: "Do not check GitHub for a newer hetzner-k3s release",
        long: "skip-update-check",
        required: false,
        default: false

      define_flag quiet : Bool,
        description: "Suppress the sponsor message",
        long: "quiet",
        short: "q",
        required: false,
        default: false

      define_flag force : Bool,
        description: "Do not ask: apply node pool reconciliation, and continue when the cluster's hetzner-k3s version cannot be checked",
        long: "force",
        required: false,
        default: false

      define_flag skip_version_check_if_unreachable : Bool,
        description: "Continue without asking when the cluster's hetzner-k3s version cannot be read (a newer recorded version still stops the run)",
        long: "skip-version-check-if-unreachable",
        required: false,
        default: false

      define_flag dry_run : Bool,
        description: "Only list the nodes reconciliation would remove",
        long: "dry-run",
        required: false,
        default: false

      define_flag skip_current_ip_validation : Bool,
        description: "Skip validation that your current IP is included in allowed SSH/API networks",
        long: "skip-current-ip-validation",
        required: false,
        default: false

      def run
        configuration = ::Hetzner::K3s::CLI.load_configuration(
          flags.configuration_file_path,
          nil,
          :create,
          skip_current_ip_validation: flags.skip_current_ip_validation,
          skip_update_check: flags.skip_update_check
        )
        # Before Cluster::Create.new, which already creates the network, SSH key and placement groups.
        skip_question = flags.force || flags.skip_version_check_if_unreachable
        exit 1 unless Kubernetes::CliVersionRecord.new(configuration).verify(skip_question)
        gvisor = configuration.settings.addons.gvisor
        ::GVisorReleases.notify(gvisor.version, enabled: gvisor.enabled?, skip: flags.skip_update_check)
        # Before any node script is generated: they install the date settled on here.
        begin
          Kubernetes::Software::GVisor.resolve_version(gvisor, -> { Kubernetes::Software::GVisor.plan_version(configuration.kubeconfig_path) })
        rescue ex : Kubernetes::GVisorPlan::Error
          STDERR.puts "[gVisor] #{ex.message}"
          exit 1
        end
        Cluster::Create.new(configuration: configuration, force: flags.force, dry_run: flags.dry_run).run
        ::Hetzner::K3s::CLI.print_sponsor_message unless flags.quiet
      end
    end

    class Delete < Admiral::Command
      define_help description: "Delete a cluster"

      define_flag configuration_file_path : String,
        description: "The path of the YAML configuration file",
        long: "config",
        short: "c",
        required: true

      define_flag skip_update_check : Bool,
        description: "Do not check GitHub for a newer hetzner-k3s release",
        long: "skip-update-check",
        required: false,
        default: false

      define_flag force : Bool,
        description: "Force deletion of the cluster without any prompts",
        long: "force",
        required: false,
        default: false

      define_flag quiet : Bool,
        description: "Suppress the sponsor message",
        long: "quiet",
        short: "q",
        required: false,
        default: false

      def run
        configuration = ::Hetzner::K3s::CLI.load_configuration(flags.configuration_file_path, nil, :delete, skip_update_check: flags.skip_update_check)
        Cluster::Delete.new(configuration: configuration, force: flags.force).run
        ::Hetzner::K3s::CLI.print_sponsor_message unless flags.quiet
      end
    end

    class Upgrade < Admiral::Command
      define_help description: "Upgrade a cluster to a newer version of k3s"

      define_flag configuration_file_path : String,
        description: "The path of the YAML configuration file",
        long: "config",
        short: "c",
        required: true

      define_flag skip_update_check : Bool,
        description: "Do not check GitHub for a newer hetzner-k3s release",
        long: "skip-update-check",
        required: false,
        default: false

      define_flag new_k3s_version : String,
        description: "The new version of k3s to upgrade to",
        long: "--new-k3s-version",
        required: true

      define_flag force : Bool,
        description: "Continue without asking the version check questions (the cluster name is still asked for)",
        long: "force",
        required: false,
        default: false

      define_flag skip_version_check_if_unreachable : Bool,
        description: "Continue without asking when the cluster's hetzner-k3s version cannot be read (a newer recorded version still stops the run)",
        long: "skip-version-check-if-unreachable",
        required: false,
        default: false

      define_flag quiet : Bool,
        description: "Suppress the sponsor message",
        long: "quiet",
        short: "q",
        required: false,
        default: false

      def run
        configuration = ::Hetzner::K3s::CLI.load_configuration(flags.configuration_file_path, flags.new_k3s_version, :upgrade, skip_update_check: flags.skip_update_check)
        skip_question = flags.force || flags.skip_version_check_if_unreachable
        Cluster::Upgrade.new(configuration: configuration, skip_version_question: skip_question).run
        ::Hetzner::K3s::CLI.print_sponsor_message unless flags.quiet
      end
    end

    class Releases < Admiral::Command
      define_help description: "List the available k3s releases, or the gVisor ones with --gvisor"

      define_flag gvisor : Bool,
        description: "List the gVisor releases addons.gvisor.version can take instead",
        long: "gvisor",
        required: false,
        default: false

      define_flag configuration_file_path : String,
        description: "With --gvisor, mark the release the cluster of this configuration file is on",
        long: "config",
        short: "c",
        required: false

      def run
        ::Hetzner::K3s::CLI.print_banner

        if flags.gvisor
          releases = ::GVisorReleases.available
          cluster_date = flags.configuration_file_path.try { |path| cluster_gvisor_date(path) }
          puts "Available gVisor releases, newest first. Set addons.gvisor.version to the date; the newest build of that date is installed:"
          ::GVisorReleases.listing(releases, cluster: cluster_date).each { |line| puts line }
          puts "Release notes: #{::GVisorReleases::RELEASES_PAGE}"
          return
        end

        puts "Available k3s releases:"

        ::K3s.available_releases.each do |release|
          puts release
        end
      end

      # The release date of the cluster's gVisor upgrade plan, nil (with a line saying why) when
      # there is none or it cannot be read.
      private def cluster_gvisor_date(path : String) : String?
        kubeconfig_path = Configuration::Loader.new(path, nil, false).kubeconfig_path
        plan = Kubernetes::GVisorPlan.new(kubeconfig_path)
        date = Kubernetes::GVisorPlan.date_of(plan.current_version)

        if date.nil?
          puts "The cluster has no gVisor upgrade plan, so its release is not marked below."
        elsif !plan.complete?
          puts "The cluster's gVisor upgrade plan for #{date} has not reached every node yet."
        end

        date
      rescue ex : Kubernetes::GVisorPlan::Error
        puts "#{ex.message} The cluster's release is not marked below."
        nil
      end
    end

    class RunCmd < Admiral::Command
      define_help description: "Run a command or script on all nodes in the cluster, or a specific instance"

      define_flag configuration_file_path : String,
        description: "The path of the YAML configuration file",
        long: "config",
        short: "c",
        required: true

      define_flag skip_update_check : Bool,
        description: "Do not check GitHub for a newer hetzner-k3s release",
        long: "skip-update-check",
        required: false,
        default: false

      define_flag command : String,
        description: "The command to execute on all nodes",
        long: "command",
        required: false

      define_flag script : String,
        description: "The path to the script file to execute on all nodes",
        long: "script",
        required: false

      define_flag instance : String,
        description: "The instance name to run the command/script on (if not specified, runs on all instances)",
        long: "instance",
        required: false

      def run
        # Validate that exactly one of --command or --script is provided
        command_value = flags.command
        script_value = flags.script
        instance_value = flags.instance

        command_provided = command_value && !command_value.empty?
        script_provided = script_value && !script_value.empty?
        instance_provided = instance_value && !instance_value.empty?

        if command_provided && script_provided
          puts "Error: Please specify either --command or --script, but not both".colorize(:red)
          exit 1
        end

        unless command_provided || script_provided
          puts "Error: Please specify either --command or --script".colorize(:red)
          exit 1
        end

        configuration = ::Hetzner::K3s::CLI.load_configuration(flags.configuration_file_path, nil, :run, skip_update_check: flags.skip_update_check)
        cluster_run = Cluster::Run.new(configuration: configuration)

        if command_provided
          if instance_provided
            cluster_run.run_command_on_instance(command_value.not_nil!, instance_value.not_nil!)
          else
            cluster_run.run_command(command_value.not_nil!)
          end
        elsif script_provided
          if instance_provided
            cluster_run.run_script_on_instance(script_value.not_nil!, instance_value.not_nil!)
          else
            cluster_run.run_script(script_value.not_nil!)
          end
        end
      end
    end

    define_version VERSION

    define_help description: "hetzner-k3s - A tool to create k3s clusters on Hetzner Cloud"

    register_sub_command create : Create, description: "Create a cluster"
    register_sub_command delete : Delete, description: "Delete a cluster"
    register_sub_command upgrade : Upgrade, description: "Upgrade a cluster to a new version of k3s"
    register_sub_command releases : Releases, description: "List the available k3s releases, or the gVisor ones with --gvisor"
    register_sub_command run : RunCmd, description: "Run a command or script on all nodes in the cluster"

    def run
      puts help
    end

    def self.load_configuration(file_path, new_k3s_version = nil, action = nil, skip_current_ip_validation = false, skip_update_check = false)
      ::Hetzner::K3s::CLI.print_banner
      # Before the configuration is even read, so stopping here leaves nothing half done.
      exit 1 unless ::Hetzner::K3s::UpdateCheck.new.run(skip_update_check)
      configuration = Configuration::Loader.new(file_path, new_k3s_version, skip_current_ip_validation)
      configuration.validate(action) if action
      configuration
    end
  end
end

begin
  Hetzner::K3s::CLI.run
rescue ex : Exception
  # The last resort: an error nothing closer to its cause turned into a message. A stack trace
  # helps nobody who is not debugging the tool itself, so it is shown only on request.
  STDERR.puts "Error: #{ex.message.presence || ex.class.name}".colorize(:red)

  if ENV["DEBUG"]? == "true"
    ex.inspect_with_backtrace(STDERR)
  else
    STDERR.puts "Run the command again with DEBUG=true to see where the error came from."
  end

  exit 1
end
