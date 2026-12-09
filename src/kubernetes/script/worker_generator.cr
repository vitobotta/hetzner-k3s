require "crinja"

require "../../configuration/main"
require "../../configuration/loader"
require "../../configuration/models/external_node"
require "../../hetzner/load_balancer"
require "../deployment_helper"
require "../util"
require "../metadata_guard"
require "./labels_and_taints_generator"

class Kubernetes::Script::WorkerGenerator
  include Util
  include Kubernetes::DeploymentHelper

  WORKER_INSTALL_SCRIPT = {{ read_file("#{__DIR__}/../../../templates/worker_install_script.sh") }}

  def initialize(@configuration : Configuration::Loader, @settings : Configuration::Main, @load_balancer : ::Hetzner::LoadBalancer? = nil)
  end

  def generate_script(masters, first_master, worker_pool, external_node : Configuration::Models::ExternalNode? = nil)
    pool = worker_pool.not_nil!
    external_config = pool.external
    is_external = pool.external?
    labels_and_taints = ::Kubernetes::Script::LabelsAndTaintsGenerator.labels_and_taints(@settings, pool)
    post_k3s_commands = if is_external
                          "" # Post-k3s commands are run separately by ExternalSetup via SSH
                        else
                          format_post_k3s_commands(pool.additional_post_k3s_commands || @settings.additional_post_k3s_commands)
                        end

    # External nodes keep joining through the first master; others through the API load balancer, if any.
    join_load_balancer = is_external ? nil : @load_balancer

    Crinja.render(WORKER_INSTALL_SCRIPT, {
      cluster_name:                     @settings.cluster_name,
      k3s_token:                        generate_k3s_token(masters, first_master),
      k3s_version:                      @settings.k3s_version,
      api_server_ip_address:            join_address(first_master, join_load_balancer, is_external),
      private_network_enabled:          @settings.networking.private_network.enabled.to_s,
      private_network_subnet:           @settings.networking.private_network.enabled ? @settings.networking.private_network.subnet : "",
      private_network_external_routing: @settings.networking.private_network.external_routing.to_s,
      external_node_ip:                 external_node.try(&.cluster_ip) || "",
      external_node_host:               external_node.try(&.host) || "",
      cni:                              @settings.networking.cni.enabled.to_s,
      cni_mode:                         @settings.networking.cni.mode,
      cluster_cidr:                     @settings.networking.cluster_cidr,
      service_cidr:                     @settings.networking.service_cidr,
      extra_args:                       kubelet_args_list(external_config),
      kube_proxy_args:                  kube_proxy_args_list,
      labels_and_taints:                labels_and_taints,
      gvisor_enabled:                   @settings.addons.gvisor.enabled?.to_s,
      gvisor_version:                   @settings.addons.gvisor.version,
      private_registry_config:          @settings.addons.embedded_registry_mirror.private_registry_config,
      additional_post_k3s_commands:     post_k3s_commands,
      kubelet_provider_id:              kubelet_provider_id(pool, external_node),
      external_node_name:               external_node_name(pool, external_node),
      is_external:                      is_external.to_s,
      metadata_guard:                   ::Kubernetes::MetadataGuard.install_snippet(@settings),
    })
  end

  private def kubelet_args_list(external_config : Configuration::Models::ExternalConfig?)
    args = @settings.all_kubelet_args
    args = args.reject { |arg| arg.starts_with?("cloud-provider=") } if external_config.try(&.generic?)

    ::Kubernetes::Util.kubernetes_component_args_list("kubelet", args)
  end

  # kube-proxy runs on every node, so its arguments have to reach the agents as well. Like the
  # master generator, this skips them if kube-proxy does not run (Cilium, or
  # flannel.disable_kube_proxy), so a Cilium cluster that sets the key keeps its worker script.
  private def kube_proxy_args_list
    return "" unless @settings.networking.cni.kube_proxy?

    ::Kubernetes::Util.kubernetes_component_args_list("kube-proxy", @settings.kube_proxy_args)
  end

  private def kubelet_provider_id(pool, external_node : Configuration::Models::ExternalNode?) : String
    external_config = pool.external
    return "" unless pool.external? && external_config

    if external_config.robot?
      robot_server_number = external_node.try(&.robot_server_number)
      raise "Robot external node is missing robot_server_number" unless robot_server_number

      "hrobot://#{robot_server_number}"
    else
      if @settings.networking.private_network.enabled && @settings.networking.private_network.external_routing
        "external://$PRIVATE_IP"
      else
        "external://$PUBLIC_IP"
      end
    end
  end

  # For external nodes with manage_hostname: true, return the computed hostname
  # so the worker script can use it directly for --node-name instead of relying
  # on hostname -f which may not reflect the hostnamectl change immediately.
  private def external_node_name(pool, external_node : Configuration::Models::ExternalNode?) : String
    return "" unless pool.external? && external_node && external_node.manage_hostname
    @settings.external_worker_hostname(pool, external_node.index)
  end

  # The address a worker registers against. With join_via_api_server_hostname, the
  # api_server_hostname (already in the masters' TLS SANs), so that a DNS name resolving to every
  # master, or to the API load balancer, lets a worker (an autoscaled one included) join while the
  # first master is down. Otherwise the API load balancer when there is one, and the first master
  # last. External nodes always keep the first master.
  private def join_address(first_master, join_load_balancer, is_external : Bool) : String
    hostname = @settings.api_server_hostname
    return url_host(hostname) if hostname && @settings.join_via_api_server_hostname && !is_external

    url_host(join_ip_address(first_master, join_load_balancer, @settings.use_private_ip_for_the_kubernetes_api_load_balancer?))
  end

  private def generate_k3s_token(masters, first_master)
    K3s.k3s_token(@settings, masters)
  end

  private def default_log_prefix
    "Kubernetes Script Worker"
  end

  private def format_post_k3s_commands(commands : Array(String)) : String
    return "" if commands.empty?

    commands.join("\n")
  end
end
