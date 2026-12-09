require "digest/sha256"

require "../../configuration/loader"
require "../../configuration/main"
require "../../hetzner/instance"
require "../../hetzner/instance/create"
require "../../hetzner/load_balancer"
require "../../util"
require "../../util/shell"
require "../../util/ssh"
require "../resources/deployment"
require "../resources/pod/spec/toleration"
require "../resources/pod/spec/container"
require "../util"
require "../script/worker_generator"
require "../local_firewall/setup"

class Kubernetes::Software::ClusterAutoscaler
  include Util
  include Kubernetes::Util

  CLUSTER_AUTOSCALER_NAME = "cluster-autoscaler"

  BUNDLED_MANIFEST        = {{ read_file("#{__DIR__}/../../../templates/cluster_autoscaler.yaml") }}
  SSL_CERTS_VOLUME_NAME   = "ssl-certs"
  DEFAULT_CA_CERTIFICATES = "/etc/ssl/certs/ca-certificates.crt"
  FALLBACK_CA_BUNDLE      = "/etc/ssl/certs/ca-bundle.crt"

  CLOUD_PROVIDER              = "hetzner"
  STORAGE_API_GROUP           = "storage.k8s.io"
  VOLUME_ATTACHMENTS_RESOURCE = "volumeattachments"

  # Dynamic resource allocation is on and locked in the autoscaler since 1.35, so it always lists and
  # watches these, using DRA or not. Neither the bundled manifest nor the upstream example carries
  # the permission yet (kubernetes/autoscaler#9487), so it is added here for both cases.
  DRA_API_GROUP                  = "resource.k8s.io"
  DRA_RESOURCES                  = %w(deviceclasses resourceslices resourceclaims)
  DRA_VERBS                      = %w(watch list get)
  HCLOUD_CLOUD_INIT_VAR          = "HCLOUD_CLOUD_INIT"
  HCLOUD_CLUSTER_CONFIG_VAR      = "HCLOUD_CLUSTER_CONFIG"
  HCLOUD_CLUSTER_CONFIG_FILE_VAR = "HCLOUD_CLUSTER_CONFIG_FILE"
  HCLOUD_FIREWALL_VAR            = "HCLOUD_FIREWALL"
  HCLOUD_SSH_KEY_VAR             = "HCLOUD_SSH_KEY"
  HCLOUD_NETWORK_VAR             = "HCLOUD_NETWORK"
  HCLOUD_PUBLIC_IPV4_VAR         = "HCLOUD_PUBLIC_IPV4"
  HCLOUD_PUBLIC_IPV6_VAR         = "HCLOUD_PUBLIC_IPV6"
  CERT_CHECK_COMMAND             = "[ -f /etc/ssl/certs/ca-certificates.crt ] && echo 1 || echo 2"
  # A Secret, not a ConfigMap: the node pools' cloud-init holds the k3s join token and any registry
  # credentials, and ConfigMaps are readable with the plain `view` role. Versions before this one
  # stored it in a ConfigMap with the same name, which `install` deletes once the new pod runs.
  CLUSTER_CONFIG_SECRET_NAME  = "cluster-autoscaler-config"
  LEGACY_CONFIGMAP_NAME       = "cluster-autoscaler-config"
  CLUSTER_CONFIG_VOLUME_NAME  = "cluster-config"
  CLUSTER_CONFIG_MOUNT_PATH   = "/etc/cluster-autoscaler"
  CLUSTER_CONFIG_FILE_NAME    = "config.json"
  CLUSTER_CONFIG_CHECKSUM_KEY = "hetzner-k3s/cluster-config-checksum"

  private getter configuration : Configuration::Loader
  private getter settings : Configuration::Main { configuration.settings }
  private getter autoscaling_worker_node_pools : Array(Configuration::Models::WorkerNodePool)
  private getter first_master : ::Hetzner::Instance
  private getter ssh : ::Util::SSH
  private getter masters : Array(::Hetzner::Instance)

  def initialize(
    @configuration : Configuration::Loader,
    @settings : Configuration::Main,
    @masters : Array(::Hetzner::Instance),
    @first_master : ::Hetzner::Instance,
    @ssh : ::Util::SSH,
    @autoscaling_worker_node_pools : Array(Configuration::Models::WorkerNodePool),
    @load_balancer : ::Hetzner::LoadBalancer? = nil,
  )
  end

  def install : Nil
    log_line "Installing Cluster Autoscaler...", log_prefix: default_log_prefix

    apply_manifest_server_side(secret_manifest, "Failed to create the Cluster Autoscaler config Secret")
    apply_manifest_server_side(manifest, "Failed to install Cluster Autoscaler")
    remove_legacy_configmap

    log_line "...Cluster Autoscaler installed", log_prefix: default_log_prefix
  end

  private def cloud_init(pool : Configuration::Models::WorkerNodePool) : String
    worker_install_script = ::Kubernetes::Script::WorkerGenerator.new(
      configuration,
      settings,
      @load_balancer
    ).generate_script(masters, first_master, pool)
    grow_root_partition_automatically = pool.effective_grow_root_partition_automatically(settings.grow_root_partition_automatically)

    ::Hetzner::Instance::Create.cloud_init(
      settings,
      settings.networking.ssh.port,
      settings.snapshot_os,
      settings.additional_packages,
      settings.additional_pre_k3s_commands,
      settings.additional_post_k3s_commands,
      [worker_install_script],
      grow_root_partition_automatically,
      ::Kubernetes::LocalFirewall::Setup.static_node_ips(settings, masters, @load_balancer)
    )
  end

  private def certificate_path : String
    @certificate_path ||= begin
      command = CERT_CHECK_COMMAND
      result = ssh.run(
        first_master,
        settings.networking.ssh.port,
        command,
        settings.networking.ssh.use_agent,
        false
      ).chomp

      result == "1" ? DEFAULT_CA_CERTIFICATES : FALLBACK_CA_BUNDLE
    end
  end

  private def node_pool_args : Array(String)
    autoscaling_worker_node_pools.map do |pool|
      autoscaling = pool.autoscaling.not_nil!
      node_pool_name = build_node_pool_name(pool)
      "--nodes=#{autoscaling.min_instances}:#{autoscaling.max_instances}:#{pool.instance_type.upcase}:#{pool.location.upcase}:#{node_pool_name}"
    end
  end

  private def build_node_pool_name(pool : Configuration::Models::WorkerNodePool) : String
    raise "Worker node pool name cannot be nil" unless pool.name

    # The one formula: `delete` and `create` recognise an autoscaled server by this name.
    settings.autoscaler_node_group_name(pool)
  end

  private def autoscaler_config_args : Array(String)
    config = settings.addons.cluster_autoscaler
    args = [
      "--scan-interval=#{config.scan_interval}",
      "--scale-down-delay-after-add=#{config.scale_down_delay_after_add}",
      "--scale-down-delay-after-delete=#{config.scale_down_delay_after_delete}",
      "--scale-down-delay-after-failure=#{config.scale_down_delay_after_failure}",
      "--max-node-provision-time=#{config.max_node_provision_time}",
    ]

    if delay = config.new_pod_scale_up_delay
      args << "--new-pod-scale-up-delay=#{delay}"
    end

    args
  end

  private def patch_resources(resources : Array(YAML::Any)) : Array(YAML::Any)
    resources.map do |resource|
      # An empty document, which a manifest ending in `---` has, is not a mapping.
      next resource unless resource.raw.is_a?(Hash)

      kind = resource["kind"]?.try(&.as_s?)

      case kind
      when "Deployment"
        patch_deployment(resource)
      when "ClusterRole"
        patch_cluster_role(resource)
      else
        resource
      end
    end
  end

  private def patch_deployment(resource : YAML::Any) : YAML::Any
    deployment = Kubernetes::Resources::Deployment.from_yaml(resource.to_yaml)
    patch_deployment_tolerations(deployment)
    patch_deployment_containers(deployment)
    patch_deployment_volumes(deployment)
    patched = YAML.parse(deployment.to_yaml)
    add_cluster_config_checksum(patched)
    patched
  end

  # The autoscaler reads its cluster config (the node pools' cloud-init) only at start, and a
  # changed Secret alone does not restart it: a checksum on the pod template rolls it whenever
  # the config changes, so new nodes get the current cloud-init.
  private def add_cluster_config_checksum(deployment : YAML::Any) : Nil
    template = deployment["spec"]["template"].as_h
    metadata = mapping_at(template, "metadata")
    annotations = mapping_at(metadata, "annotations")
    annotations[YAML::Any.new(CLUSTER_CONFIG_CHECKSUM_KEY)] = YAML::Any.new(Digest::SHA256.hexdigest(config_json))
  end

  private def patch_cluster_role(resource : YAML::Any) : YAML::Any
    cluster_role = YAML.parse(resource.to_yaml)
    add_volumeattachments_permission(cluster_role)
    add_dra_permissions(cluster_role)
    cluster_role
  end

  # Idempotent: an existing rule that already covers all three resources is left alone, so repeated
  # runs and a manifest that gains the rule upstream stay clean.
  private def add_dra_permissions(cluster_role : YAML::Any) : Nil
    rules = cluster_role["rules"]?.try(&.as_a)
    return unless rules

    covered = rules.any? do |rule|
      api_groups = rule["apiGroups"]?.try(&.as_a)
      next false unless api_groups
      next false unless api_groups.any? { |group| group.as_s == DRA_API_GROUP }

      resources = rule["resources"]?.try(&.as_a)
      next false unless resources

      DRA_RESOURCES.all? { |resource| resources.any? { |r| r.as_s == resource } }
    end

    return if covered

    rules << YAML.parse(%(apiGroups: ["#{DRA_API_GROUP}"]
resources: [#{DRA_RESOURCES.map { |resource| %("#{resource}") }.join(", ")}]
verbs: [#{DRA_VERBS.map { |verb| %("#{verb}") }.join(", ")}]
))
    log_line "Added dynamic resource allocation permissions to cluster autoscaler ClusterRole", log_prefix: default_log_prefix
  end

  private def add_volumeattachments_permission(cluster_role : YAML::Any) : Nil
    rules = cluster_role["rules"]?.try(&.as_a)
    return unless rules

    rules.each do |rule|
      api_groups = rule["apiGroups"]?.try(&.as_a)
      next unless api_groups
      next unless api_groups.any? { |group| group.as_s == STORAGE_API_GROUP }

      resources = rule["resources"]?.try(&.as_a)
      next unless resources

      has_volumeattachments = resources.any? { |r| r.as_s == VOLUME_ATTACHMENTS_RESOURCE }
      next if has_volumeattachments

      resources << YAML::Any.new(VOLUME_ATTACHMENTS_RESOURCE)
      log_line "Added volumeattachments permission to cluster autoscaler ClusterRole", log_prefix: default_log_prefix
    end
  end

  private def patch_deployment_tolerations(deployment : Kubernetes::Resources::Deployment) : Void
    deployment.spec.template.spec.add_critical_addons_only_toleration
  end

  private def container_command : Array(String)
    [
      "./cluster-autoscaler",
      "--cloud-provider=#{CLOUD_PROVIDER}",
      "--enforce-node-group-min-size",
    ] + settings.cluster_autoscaler_args + node_pool_args + autoscaler_config_args
  end

  private def build_config_json : String
    image = settings.autoscaling_image || settings.image
    node_configs = build_node_configs

    config = {
      "imagesForArch" => {
        "arm64" => image,
        "amd64" => image,
      },
      "nodeConfigs" => node_configs,
    }

    config.to_json
  end

  private def build_node_configs : Hash(String, JSON::Any)
    node_configs = {} of String => JSON::Any

    autoscaling_worker_node_pools.each do |pool|
      node_pool_name = build_node_pool_name(pool)
      node_config = build_node_config(pool)
      node_configs[node_pool_name] = JSON.parse(node_config.to_json)
    end

    node_configs
  end

  private def build_node_config(pool : Configuration::Models::WorkerNodePool) : Hash(String, JSON::Any)
    labels = extract_labels(pool)
    taints = extract_taints(pool)
    json_labels = JSON.parse(labels.to_json)
    json_taints = JSON.parse(taints.to_json)

    {
      "cloudInit" => JSON::Any.new(cloud_init(pool)),
      "labels"    => json_labels,
      "taints"    => json_taints,
    }
  end

  private def extract_labels(pool : Configuration::Models::WorkerNodePool) : Hash(String, String)
    labels = {} of String => String
    pool.labels.each do |label|
      key = label.key
      value = label.value
      labels[key] = value if key && value
    end
    labels
  end

  private def extract_taints(pool : Configuration::Models::WorkerNodePool) : Array(Hash(String, String))
    taints = [] of Hash(String, String)
    pool.taints.each do |taint|
      key = taint.key
      value = taint.value
      next unless key && value

      # The same reading as the node's own registration (LabelsAndTaintsGenerator): without an
      # effect the node gets NoSchedule, and the autoscaler has to know about that taint too, or
      # it adds nodes for pods that do not tolerate it.
      value_parts = value.split(":")

      taints << {
        "key"    => key,
        "value"  => value_parts[0],
        "effect" => value_parts[1]? || Kubernetes::Script::LabelsAndTaintsGenerator::DEFAULT_TAINT_EFFECT,
      }
    end
    taints
  end

  private def patch_autoscaler_container(container : Kubernetes::Resources::Pod::Spec::Container) : Void
    container.image = "registry.k8s.io/autoscaling/cluster-autoscaler:#{settings.addons.cluster_autoscaler.container_image_tag}"
    container.command = container_command

    configure_container_environment(container)
    configure_container_volume_mounts(container)
  end

  def configure_container_environment(container : Kubernetes::Resources::Pod::Spec::Container) : Void
    env_vars = container.env || [] of Kubernetes::Resources::Pod::Spec::Container::EnvVariable

    remove_env_variable(env_vars, HCLOUD_CLOUD_INIT_VAR)
    remove_env_variable(env_vars, HCLOUD_CLUSTER_CONFIG_VAR)

    set_env_variable(env_vars, HCLOUD_CLUSTER_CONFIG_FILE_VAR, "#{CLUSTER_CONFIG_MOUNT_PATH}/#{CLUSTER_CONFIG_FILE_NAME}")
    if settings.networking.public_network.use_hetzner_firewall
      set_env_variable(env_vars, HCLOUD_FIREWALL_VAR, settings.cluster_name)
    else
      # With the firewall disabled the autoscaler must not attach one to new nodes.
      remove_env_variable(env_vars, HCLOUD_FIREWALL_VAR)
    end
    set_env_variable(env_vars, HCLOUD_SSH_KEY_VAR, settings.networking.ssh.ssh_key_name(settings.cluster_name))
    set_env_variable(env_vars, HCLOUD_NETWORK_VAR, resolve_network_name)
    set_env_variable(env_vars, HCLOUD_PUBLIC_IPV4_VAR, settings.networking.public_network.ipv4.to_s)
    set_env_variable(env_vars, HCLOUD_PUBLIC_IPV6_VAR, settings.networking.public_network.ipv6.to_s)

    container.env = env_vars
  end

  private def configure_container_volume_mounts(container : Kubernetes::Resources::Pod::Spec::Container) : Void
    volume_mounts = container.volumeMounts || [] of Kubernetes::Resources::Pod::Spec::Container::VolumeMount

    ssl_mount = volume_mounts.find { |mount| mount.name == SSL_CERTS_VOLUME_NAME }
    ssl_mount.mountPath = certificate_path if ssl_mount

    config_mount = Kubernetes::Resources::Pod::Spec::Container::VolumeMount.new(
      name: CLUSTER_CONFIG_VOLUME_NAME,
      mountPath: CLUSTER_CONFIG_MOUNT_PATH,
      readOnly: true
    )
    volume_mounts << config_mount

    container.volumeMounts = volume_mounts
  end

  private def remove_env_variable(env_vars : Array(Kubernetes::Resources::Pod::Spec::Container::EnvVariable), name : String) : Void
    env_vars.reject! { |env| env.name == name }
  end

  private def set_env_variable(env_vars : Array(Kubernetes::Resources::Pod::Spec::Container::EnvVariable), name : String, value : String) : Void
    existing = env_vars.find { |env| env.name == name }
    if existing
      existing.value = value
    else
      env_vars << Kubernetes::Resources::Pod::Spec::Container::EnvVariable.new(name: name, value: value)
    end
  end

  private def patch_deployment_containers(deployment : Kubernetes::Resources::Deployment) : Void
    containers = deployment.spec.template.spec.containers
    return unless containers

    autoscaler_container = containers.find { |c| c.name == CLUSTER_AUTOSCALER_NAME }

    # Left unpatched, the deployment would run with the node groups of the upstream example.
    unless autoscaler_container
      log_line "The Cluster Autoscaler manifest has no container named #{CLUSTER_AUTOSCALER_NAME} to configure: check addons.cluster_autoscaler.manifest_url or local_manifest_path", log_prefix: default_log_prefix
      exit 1
    end

    patch_autoscaler_container(autoscaler_container)
  end

  private def patch_deployment_volumes(deployment : Kubernetes::Resources::Deployment) : Void
    volumes = deployment.spec.template.spec.volumes
    return unless volumes

    ssl_volume = volumes.find { |v| v.name == SSL_CERTS_VOLUME_NAME }
    if ssl_volume
      host_path = ssl_volume.hostPath
      host_path.path = certificate_path if host_path
    end

    config_volume = Kubernetes::Resources::Pod::Spec::Volume.new(
      name: CLUSTER_CONFIG_VOLUME_NAME,
      secret: Kubernetes::Resources::Pod::Spec::Volume::Secret.new(
        secretName: CLUSTER_CONFIG_SECRET_NAME
      )
    )
    volumes << config_volume
  end

  private def manifest : String
    autoscaler_config = settings.addons.cluster_autoscaler
    raw_manifest = if local_path = autoscaler_config.local_manifest_path
                     log_line "Reading Cluster Autoscaler manifest from local path: #{local_path}", log_prefix: default_log_prefix
                     File.read(local_path)
                   elsif manifest_url = autoscaler_config.manifest_url
                     fetch_manifest(manifest_url)
                   else
                     BUNDLED_MANIFEST
                   end

    resources = YAML.parse_all(raw_manifest)
    patched_resources = patch_resources(resources)

    patched_resources.map(&.to_yaml).join("---\n")
  end

  # The mapping under `key`, created (or replacing an empty value such as `annotations:`) if needed.
  private def mapping_at(parent : Hash(YAML::Any, YAML::Any), key : String) : Hash(YAML::Any, YAML::Any)
    yaml_key = YAML::Any.new(key)
    if mapping = parent[yaml_key]?.try(&.as_h?)
      return mapping
    end

    mapping = {} of YAML::Any => YAML::Any
    parent[yaml_key] = YAML::Any.new(mapping)
    mapping
  end

  private getter config_json : String { build_config_json }

  private def secret_manifest : String
    {
      "apiVersion" => "v1",
      "kind"       => "Secret",
      "type"       => "Opaque",
      "metadata"   => {
        "name"      => CLUSTER_CONFIG_SECRET_NAME,
        "namespace" => "kube-system",
      },
      "stringData" => {
        CLUSTER_CONFIG_FILE_NAME => config_json,
      },
    }.to_yaml
  end

  # Only after the pod that mounts the Secret is running: until then the old pod still mounts the
  # ConfigMap and would not start again without it. When the rollout does not finish in time the
  # ConfigMap stays, and the next `create` removes it.
  private def remove_legacy_configmap : Nil
    rollout = run_shell_command(
      "kubectl -n kube-system rollout status deployment/#{CLUSTER_AUTOSCALER_NAME} --timeout=180s",
      configuration.kubeconfig_path, settings.hetzner_token,
      abort_on_error: false, print_output: false
    )
    unless rollout.success?
      log_line "The Cluster Autoscaler has not rolled out yet, so the old #{LEGACY_CONFIGMAP_NAME} ConfigMap is kept for now", log_prefix: default_log_prefix
      return
    end

    run_shell_command(
      "kubectl -n kube-system delete configmap #{LEGACY_CONFIGMAP_NAME} --ignore-not-found",
      configuration.kubeconfig_path, settings.hetzner_token,
      abort_on_error: false, print_output: false
    )
  end

  private def default_log_prefix : String
    "Cluster Autoscaler"
  end
end
