require "yaml"

require "./main"
require "../hetzner/client"

require "./validators/configuration_file_path"
require "./validators/cluster_name"
require "./validators/kubeconfig_path"
require "./validators/k3s_version"
require "./validators/new_k3s_version"
require "./models/networking"
require "./validators/node_pool"
require "./validators/node_pool_config/autoscaling"
require "./validators/node_pool_config/pool_name"
require "./validators/node_pool_config/instance_type"
require "./validators/node_pool_config/location"
require "./validators/node_pool_config/instance_count"
require "./validators/node_pool_config/labels"
require "./validators/node_pool_config/taints"
require "./validators/datastore"
require "./validators/networking_config/allowed_networks"
require "./validators/networking_config/cni_config/cilium"
require "./validators/networking_config/cni"
require "./validators/networking_config/private_network"
require "./validators/networking_config/public_network"
require "./validators/networking_config/ssh"
require "./validators/networking"
require "./validators/worker_node_pools"
require "./validators/masters_pool"
require "./validators/kubectl_presence"
require "./validators/helm_presence"
require "./validators/create_settings"
require "./validators/upgrade_settings"
require "./validators/run_settings"
require "./validators/command_specific_settings"
require "../util"

class Configuration::Loader
  include Util

  getter errors : Array(String) = [] of String
  getter settings : Configuration::Main

  getter hetzner_client : Hetzner::Client do
    if settings.hetzner_token.blank?
      errors << "Hetzner API token is missing, please set it in the configuration file, in the environment variable HCLOUD_TOKEN, or in a .env file next to the configuration file"
      print_errors
    end

    Hetzner::Client.new(settings.hetzner_token)
  end

  getter kubeconfig_path do
    Path[settings.kubeconfig_path].expand(home: true).to_s
  end

  getter masters_pool : Configuration::Models::MasterNodePool do
    settings.masters_pool
  end

  getter instance_types : Array(Hetzner::InstanceType) do
    hetzner_client.instance_types
  end

  getter all_locations : Array(Hetzner::Location) do
    hetzner_client.locations
  end

  getter new_k3s_version : String?
  getter configuration_file_path : String
  getter skip_current_ip_validation : Bool = false

  def initialize(@configuration_file_path, @new_k3s_version = nil, @skip_current_ip_validation = false, @output : IO = STDOUT)
    # Checked before the file is read, so a wrong path is reported as one rather than as a backtrace.
    Configuration::Validators::ConfigurationFilePath.new(errors, configuration_file_path).validate
    print_errors unless errors.empty?

    Configuration::SecretEnvironment.load(configuration_file_path, @output)
    @settings = parse_settings

    if notice = settings.token_precedence_notice
      @output.puts "[Configuration] #{notice}"
    end

    settings.legacy_firewall_notices.each do |notice|
      @output.puts "[Configuration] #{notice}"
    end

    if notice = settings.metadata_service_notice
      @output.puts "[Configuration] #{notice}"
    end

    settings.dot_env_notices.each do |notice|
      @output.puts "[Configuration] #{notice}"
    end

    # A warning, not an error: a configuration that carries a stale key works today.
    settings.unknown_keys.each do |key|
      @output.puts "[Configuration] Warning: #{key} is not a setting hetzner-k3s knows, so it is ignored. Check its spelling and the section it is in."
    end
  end

  private def parse_settings : Configuration::Main
    Configuration::Main.from_yaml(File.read(configuration_file_path))
  rescue ex : YAML::ParseException
    errors << "The configuration file is not valid: #{ex.message}"
    print_errors
  end

  def validate(command)
    log_line "Validating configuration..."
    check_config_format_version
    Configuration::Validators::ClusterName.new(errors, settings.cluster_name).validate
    validate_command_specific_settings(command)
    print_validation_result
  end

  private def validate_command_specific_settings(command)
    Configuration::Validators::CommandSpecificSettings.new(
      errors: errors,
      settings: settings,
      kubeconfig_path: kubeconfig_path,
      hetzner_client: hetzner_client,
      masters_pool: masters_pool,
      # Only `create` validates against these, and each is a round of API requests.
      instance_types: command == :create ? instance_types : [] of Hetzner::InstanceType,
      all_locations: command == :create ? all_locations : [] of Hetzner::Location,
      new_k3s_version: new_k3s_version,
      skip_current_ip_validation: skip_current_ip_validation
    ).validate(command)
  end

  private def print_validation_result
    if errors.empty?
      log_line "...configuration seems valid."
    else
      print_errors
    end
  end

  private def print_errors
    log_line "Some information in the configuration file requires your attention, aborting."

    errors.uniq.each do |error|
      STDERR.puts "[#{default_log_prefix}]  - #{error}"
    end

    exit 1
  end

  private def default_log_prefix
    "Configuration"
  end

  private def check_config_format_version
    file_version = settings.config_format_version

    if file_version != Hetzner::K3s::CLI::CONFIG_FORMAT_VERSION
      STDERR.puts "[Configuration] The configuration file does not have the expected config_format_version #{Hetzner::K3s::CLI::CONFIG_FORMAT_VERSION} (found: #{file_version.nil? ? "missing" : file_version})."
      STDERR.puts "[Configuration] Please ensure the configuration file format is correct for the version of hetzner-k3s you are using."
      STDERR.puts "[Configuration] If the format is already correct, set config_format_version to #{Hetzner::K3s::CLI::CONFIG_FORMAT_VERSION} in the configuration file and try again."
      exit 1
    end
  end
end
