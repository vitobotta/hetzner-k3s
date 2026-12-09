require "yaml"

require "./secret_environment"
require "./models/master_node_pool"
require "./models/worker_node_pool"
require "./models/datastore"
require "./models/addons"
require "./unknown_keys"

class Configuration::Main
  include YAML::Serializable
  include YAML::Serializable::Unmapped
  include Configuration::UnknownKeys

  # The value from the config file keeps its key, but HCLOUD_TOKEN wins whenever it is set and not
  # blank, which is what lets a config be committed with a placeholder. The `.env` file next to the
  # config comes last, as for every other secret.
  @[YAML::Field(key: "hetzner_token")]
  property hetzner_token_from_config : String = ""

  def hetzner_token : String
    environment_token = Configuration::SecretEnvironment.from_environment("HCLOUD_TOKEN")
    return environment_token if environment_token
    return hetzner_token_from_config unless hetzner_token_from_config.blank?

    Configuration::SecretEnvironment.from_dot_env("HCLOUD_TOKEN") || hetzner_token_from_config
  end

  # The variable silently outranks a token in the file, and someone who exported it for another
  # project would otherwise run against that project without noticing. Never prints either value.
  def token_precedence_notice : String?
    environment_token = ENV["HCLOUD_TOKEN"]?.try(&.strip)
    config_token = hetzner_token_from_config.strip
    return nil if environment_token.nil? || environment_token.empty? || config_token.empty?
    return nil if environment_token == config_token

    "HCLOUD_TOKEN is set and differs from hetzner_token in the configuration file, using the one from HCLOUD_TOKEN"
  end

  # The local firewall no longer asks an IP query server for the node addresses, so neither the
  # server's URL nor the token it was sent is used. Both are still accepted, so a configuration that
  # has them keeps working; these lines say they can go, and that a read-only token made for the
  # query server can be revoked. Never prints a value.
  def legacy_firewall_notices : Array(String)
    public_network = networking.public_network
    notices = [] of String

    unless public_network.hetzner_ips_query_server_url.to_s.blank?
      notices << "networking.public_network.hetzner_ips_query_server_url is no longer used: the masters publish the node addresses inside the cluster. Remove it, and retire the IP query server once no cluster uses it"
    end

    # The variable alone may be exported for another project, so it only counts where the old
    # firewall would have used it.
    if !public_network.hetzner_ips_token_from_config.nil? || (networking.local_firewall_in_effect? && public_network.hetzner_ips_token)
      notices << "networking.public_network.hetzner_ips_token (or HETZNER_IPS_TOKEN) is no longer used and no Hetzner token is written to the nodes any more. Remove it and revoke that token in the Hetzner Console"
    end

    notices
  end

  # With a CNI the user installs, hetzner-k3s has no way to keep pods away from the metadata service:
  # the guard filters pod traffic for Flannel and the policies are for Cilium. Only the host part is
  # in place, which the default of restrict_metadata_service: true does not make obvious.
  def metadata_service_notice : String?
    return nil unless networking.restrict_metadata_service
    return nil if networking.cni.enabled?

    "networking.cni.enabled is false, so pods can still reach the Hetzner metadata service (169.254.169.254), which serves each node's cloud-init user data. hetzner-k3s blocks it only for non-root processes on the nodes: block 169.254.169.254/32 for pods with your CNI's network policies"
  end

  # One line for each key read from `.env` that a higher source shadows, naming the source in use.
  # The loader prints "Read X from .env" first, and without this a token exported for another
  # project, or a placeholder in the file, would win while that line suggests `.env` is in use.
  # Never prints a value.
  def dot_env_notices : Array(String)
    path = Configuration::SecretEnvironment.dot_env_path
    return [] of String unless path

    Configuration::SecretEnvironment.dot_env_keys.compact_map do |key|
      source = dot_env_shadowing_source(key)
      "#{key} in #{path} is not used, #{source}" if source
    end
  end

  private def dot_env_shadowing_source(key : String) : String?
    variable = "the #{key} environment variable is set"
    environment_value = Configuration::SecretEnvironment.from_environment(key)

    # The token is the one secret whose variable wins over the file.
    if key == "HCLOUD_TOKEN"
      return variable if environment_value
      return "hetzner_token in the configuration file has a value" unless hetzner_token_from_config.blank?
      return nil
    end

    config_key, config_values = dot_env_config_values(key)
    # Robot credentials can sit on several pools; the file wins only if every robot pool sets them.
    if !config_values.empty? && config_values.none?(&.blank?)
      return "#{config_key} in the configuration file has a value"
    end

    variable if environment_value
  end

  private def dot_env_config_values(key : String) : Tuple(String, Array(String))
    case key
    when "HETZNER_IPS_TOKEN"
      {"networking.public_network.hetzner_ips_token", [networking.public_network.hetzner_ips_token_from_config.to_s]}
    when "ROBOT_USER"
      {"external.robot_user", robot_external_configs.map(&.robot_user_from_config)}
    when "ROBOT_PASSWORD"
      {"external.robot_password", robot_external_configs.map(&.robot_password_from_config)}
    when "TAILSCALE_AUTH_KEY"
      {"networking.tailscale.auth_key", [networking.tailscale.auth_key_from_config]}
    when "ETCD_S3_ENDPOINT"
      {"datastore.etcd.s3_endpoint", [datastore.etcd.s3_endpoint]}
    when "ETCD_S3_REGION"
      {"datastore.etcd.s3_region", [datastore.etcd.s3_region]}
    when "ETCD_S3_BUCKET"
      {"datastore.etcd.s3_bucket", [datastore.etcd.s3_bucket]}
    when "ETCD_S3_ACCESS_KEY"
      {"datastore.etcd.s3_access_key", [datastore.etcd.s3_access_key]}
    when "ETCD_S3_SECRET_KEY"
      {"datastore.etcd.s3_secret_key", [datastore.etcd.s3_secret_key]}
    else
      {"", [] of String}
    end
  end

  private def robot_external_configs : Array(Configuration::Models::ExternalConfig)
    external_robot_node_pools.compact_map(&.external)
  end

  getter cluster_name : String
  getter kubeconfig_path : String
  getter k3s_version : String
  getter config_format_version : String?
  @api_server_hostname : String?
  getter schedule_workloads_on_masters : Bool = false
  getter masters_pool : Configuration::Models::MasterNodePool
  getter worker_node_pools : Array(Configuration::Models::WorkerNodePool) = [] of Configuration::Models::WorkerNodePool
  getter additional_pre_k3s_commands : Array(String) = [] of String
  getter additional_post_k3s_commands : Array(String) = [] of String
  getter additional_packages : Array(String) = [] of String
  getter kube_api_server_args : Array(String) = [] of String
  getter kube_scheduler_args : Array(String) = [] of String
  getter kube_controller_manager_args : Array(String) = [] of String
  getter kube_cloud_controller_manager_args : Array(String) = [] of String
  getter cluster_autoscaler_args : Array(String) = [] of String
  getter kubelet_args : Array(String) = [] of String
  getter kube_proxy_args : Array(String) = [] of String
  getter image : String = "ubuntu-24.04"
  getter autoscaling_image : String?
  getter snapshot_os : String = "default"
  getter networking : Configuration::Models::Networking = Configuration::Models::Networking.new
  getter datastore : Configuration::Models::Datastore = Configuration::Models::Datastore.new
  getter addons : Configuration::Models::Addons = Configuration::Models::Addons.new
  getter include_instance_type_in_instance_name : Bool = false
  getter protect_against_deletion : Bool = true
  getter create_load_balancer_for_the_kubernetes_api : Bool = false
  getter disable_public_interface_for_the_kubernetes_api_load_balancer : Bool = false
  # Off by default: it makes `create` reach autoscaled nodes over SSH to bring config changes to
  # nodes the autoscaler owns. See docs/Creating_a_cluster.md.
  getter synchronise_autoscaled_nodes : Bool = false
  # Off by default: `create` then removes worker nodes that the configuration no longer renders.
  getter reconcile_node_pools : Bool = false
  getter join_via_api_server_hostname : Bool = false
  getter k3s_upgrade_concurrency : Int64 = 1
  getter grow_root_partition_automatically : Bool = true
  getter placement_groups_enabled : Bool = false

  # Trimmed, or nil when unset or blank: the masters' TLS SANs and the workers' join address
  # read the same value, so whitespace around the name in the config cannot split the
  # --tls-san argument or make the two disagree.
  def api_server_hostname : String?
    @api_server_hostname.try(&.strip).presence
  end

  def all_kubelet_args
    ["cloud-provider=external", "resolv-conf=/etc/k8s-resolv.conf"] + kubelet_args
  end

  def use_private_ip_for_the_kubernetes_api_load_balancer? : Bool
    return false unless networking.private_network.enabled

    networking.ssh.use_private_ip || disable_public_interface_for_the_kubernetes_api_load_balancer
  end

  def external_robot_node_pools : Array(Configuration::Models::WorkerNodePool)
    worker_node_pools.select do |pool|
      next false unless pool.external?

      external = pool.external
      external && external.robot?
    end
  end

  def external_robot_node_pools? : Bool
    external_robot_node_pools.any?
  end

  def robot_credentials : NamedTuple(user: String, password: String)?
    pool = external_robot_node_pools.first?
    return nil unless pool

    external = pool.external.not_nil!
    {user: external.robot_user, password: external.robot_password}
  end

  # The node group the cluster autoscaler manages for a pool. It is the value of the
  # `hcloud/node-group` label on the servers the autoscaler creates (the only label they carry)
  # and the prefix of their names.
  def autoscaler_node_group_name(pool : Configuration::Models::WorkerNodePool) : String
    pool.include_cluster_name_as_prefix ? "#{cluster_name}-#{pool.name}" : pool.name.to_s
  end

  def autoscaler_node_group_names : Array(String)
    worker_node_pools.select(&.autoscaling_enabled).map { |pool| autoscaler_node_group_name(pool) }
  end

  def external_worker_hostname(pool : Configuration::Models::NodePool, index : Int32) : String
    instance_type_part = include_instance_type_in_instance_name ? "#{pool.instance_type}-" : ""
    "#{cluster_name}-#{instance_type_part}pool-#{pool.name}-worker#{index}"
  end
end
