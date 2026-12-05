require "../kubernetes/util"
require "../util"
require "../util/shell"

module Cluster
  module NodeDetection
    include Util
    include Util::Shell
    include Kubernetes::Util

    protected getter configuration : Configuration::Loader
    protected getter hetzner_client : Hetzner::Client do
      configuration.hetzner_client
    end
    protected getter settings : Configuration::Main do
      configuration.settings
    end

    def initialize(@configuration)
    end

    protected def detect_instances_node_names_only
      instances = detect_instances_with_kubectl_node_names_only
      return instances unless instances.empty?

      detect_instances_with_hetzner_api_node_names_only
    end

    protected def detect_instances_with_ips
      instances = detect_instances_with_kubectl_with_ips
      return instances unless instances.empty?

      detect_instances_with_hetzner_api_with_ips
    end

    private def detect_instances_with_kubectl_node_names_only
      result = run_shell_command("kubectl get nodes -o=custom-columns=NAME:.metadata.name --request-timeout=10s 2>/dev/null", configuration.kubeconfig_path, settings.hetzner_token, abort_on_error: false, print_output: false)
      return [] of String unless result.success?

      lines = result.output.split("\n")
      lines = lines[1..] if lines.size > 1 && lines[0].includes?("NAME")
      lines.reject(&.empty?)
    end

    private def detect_instances_with_kubectl_with_ips
      instances = [] of Hetzner::Instance

      result = run_shell_command("kubectl get nodes --no-headers -o custom-columns=NAME:.metadata.name --request-timeout=10s 2>/dev/null", configuration.kubeconfig_path, settings.hetzner_token, abort_on_error: false, print_output: false)
      return instances unless result.success?

      node_names = result.output.split("\n").reject(&.empty?)

      node_names.each do |node_name|
        addresses_result = run_shell_command("kubectl get node #{node_name} -o json --request-timeout=10s 2>/dev/null", configuration.kubeconfig_path, settings.hetzner_token, abort_on_error: false, print_output: false)

        if addresses_result.success? && !addresses_result.output.blank?
          begin
            node_json = JSON.parse(addresses_result.output)
            addresses = node_json["status"]["addresses"].as_a

            internal_ip = ""
            external_ip = ""

            addresses.each do |address|
              addr_type = address["type"].as_s
              addr_value = address["address"].as_s

              case addr_type
              when "InternalIP"
                internal_ip = addr_value
              when "ExternalIP"
                external_ip = addr_value
              end
            end

            if !internal_ip.blank? || !external_ip.blank?
              instances << Hetzner::Instance.new(0, "running", node_name, internal_ip, external_ip)
            end
          rescue ex
            puts "Warning: Failed to parse node data for #{node_name}: #{ex.message}".colorize(:yellow)
          end
        end
      end

      instances
    end

    private def detect_instances_with_hetzner_api_node_names_only
      cluster_servers.map(&.["name"].as_s).uniq
    end

    private def detect_instances_with_hetzner_api_with_ips
      instances = cluster_servers.uniq(&.["name"].as_s).map { |server| instance_from(server) }

      merge_external_nodes(instances)

      instances
    end

    # Every server of the cluster the Hetzner API knows: the ones hetzner-k3s created, labelled
    # with the cluster, and the ones the autoscaler created, labelled with their node group only.
    # All pages of each listing, and a listing that fails raises: reading a partial or failed
    # answer as "no more servers" is how `delete` left servers running.
    private def cluster_servers : Array(JSON::Any)
      selectors = ["cluster=#{settings.cluster_name}"]
      selectors.concat(settings.autoscaler_node_group_names.map { |name| "hcloud/node-group=#{name}" })

      selectors.flat_map { |selector| hetzner_client.get_all("/servers", "servers", {:label_selector => selector}) }
    end

    private def instance_from(server : JSON::Any) : Hetzner::Instance
      external_ip = server.dig?("public_net", "ipv4", "ip").try(&.as_s?) || ""
      internal_ip = server["private_net"]?.try(&.as_a?).try(&.first?).try(&.["ip"]?).try(&.as_s?) || ""

      Hetzner::Instance.new(server["id"].as_i64, server["status"].as_s, server["name"].as_s, internal_ip, external_ip)
    end

    # When kubectl is unavailable, external nodes are not found via the Hetzner
    # Cloud API. Merge configured external nodes into the fallback result so
    # `hetzner-k3s run` can still target them.
    private def merge_external_nodes(instances : Array(Hetzner::Instance))
      existing_names = instances.map(&.name).to_set

      settings.worker_node_pools.each do |pool|
        next unless pool.external?
        pool.external.try(&.nodes.each do |node|
          name = external_node_name(pool, node)
          next if existing_names.includes?(name)

          instances << Hetzner::Instance.new(0, "running", name, node.host, node.host)
          existing_names << name
        end)
      end
    end

    private def external_node_name(pool, node) : String
      if node.manage_hostname
        settings.external_worker_hostname(pool, node.index)
      else
        node.host
      end
    end
  end
end
