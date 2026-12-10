require "../configuration/loader"
require "../hetzner/ssh_key/delete"
require "../hetzner/firewall/delete"
require "../hetzner/network/delete"
require "../hetzner/instance/delete"
require "../hetzner/load_balancer/delete"
require "../hetzner/placement_group/delete"
require "./placement_group_manager"
require "../kubernetes/util"
require "../util/shell"
require "../util"
require "../util/ssh"
require "./node_detection"

class Cluster::Delete
  include Util
  include Util::Shell
  include Kubernetes::Util
  include NodeDetection

  private getter force : Bool = false
  private property instance_deletors : Array(Hetzner::Instance::Delete) = [] of Hetzner::Instance::Delete

  private getter placement_group_manager : PlacementGroupManager do
    PlacementGroupManager.new(settings, hetzner_client)
  end

  def initialize(@configuration, @force)
    super(@configuration)
  end

  # `--force` skips both the protection setting and the question, as it always has: it is for a
  # pipeline tearing a cluster down, where nobody can answer. The kubeconfig goes either way.
  def run
    confirm_deletion unless force

    delete_resources
    remove_kubeconfig
    report_instances_left_alone

    log_line "Cluster #{settings.cluster_name} deleted"
  end

  # Said again at the end, where it is read: a server that was left running is still billed.
  private def report_instances_left_alone
    names = instance_deletors.select(&.left_alone?).map(&.instance_name)
    return if names.empty?

    puts "\nWARNING: #{names.size} server(s) with the name of a node of this cluster were left running, because neither their labels nor Kubernetes mark them as part of it: #{names.join(", ")}. Delete them in the Hetzner console if they are yours.".colorize(:yellow)
  end

  # The protection is checked first: there is no point in typing the name of a cluster that
  # cannot be deleted anyway.
  private def confirm_deletion
    if settings.protect_against_deletion
      puts "\nWARNING: Cluster cannot be deleted. If you are sure about this, disable the protection by setting `protect_against_deletion` to `false` in the config file. Aborting deletion.".colorize(:red)
      exit 1
    end

    validate_cluster_name(get_cluster_name_input)
  end

  # The expanded path, so `~/.kube/config-x` is found, and after a forced delete as well: a
  # kubeconfig for an API that is gone makes the next `create` of the same cluster wait on it.
  private def remove_kubeconfig
    kubeconfig_path = configuration.kubeconfig_path
    File.delete(kubeconfig_path) if File.exists?(kubeconfig_path)
  end

  private def get_cluster_name_input
    loop do
      print "Please enter the cluster name to confirm that you want to delete it: "
      input = gets.try(&.strip)

      # End of input, as in a pipeline: asking again would print this prompt forever.
      if input.nil?
        puts "\nNo input to confirm the deletion with. Run delete with --force to skip this question.".colorize(:red)
        exit 1
      end

      return input unless input.empty?
      puts "\nError: Input cannot be empty. Please enter the cluster name.".colorize(:red)
    end
  end

  private def validate_cluster_name(input)
    return if input == settings.cluster_name
    puts "\nCluster name '#{input}' does not match expected '#{settings.cluster_name}'. Aborting deletion.".colorize(:red)
    exit 1
  end

  private def delete_resources
    first_master_name = "#{settings.cluster_name}-#{instance_type_suffix(settings.masters_pool)}master1"
    switch_to_context(first_master_name, abort_on_error: false, request_timeout: 10, print_output: false)

    cleanup_external_nodes
    delete_load_balancer if settings.create_load_balancer_for_the_kubernetes_api
    abort_on_failed_instances(delete_instances)
    delete_placement_groups
    delete_network if settings.networking.private_network.enabled
    delete_firewall unless settings.networking.local_firewall_in_effect?
    delete_ssh_key
    warn_about_tailscale_cleanup
  end

  # The steps after this one need the servers gone (a network or placement group in use cannot
  # be deleted), and the kubeconfig is the easiest way left to look at what is still running.
  private def abort_on_failed_instances(failed_instances : Array(String))
    return if failed_instances.empty?

    puts "\nAborting: #{failed_instances.size} instance(s) could not be deleted, see the errors above. #{self.class.kept_after_failed_instances(settings.create_load_balancer_for_the_kubernetes_api)} Run delete again to finish.".colorize(:red)
    exit 1
  end

  # What a `delete` that stops at the servers has and has not removed. The load balancer goes
  # before the servers, so the kubeconfig that is kept answers through a master only.
  def self.kept_after_failed_instances(load_balancer : Bool) : String
    kept = "The network, the firewall, the placement groups and the SSH key were not removed, and the kubeconfig was kept."
    return kept unless load_balancer

    "#{kept} The load balancer of the API is gone already, so use one of the master contexts of the kubeconfig."
  end

  # hetzner-k3s cannot remove nodes from the tailnet on its own. Stale Tailscale
  # machines cause new nodes with the same hostnames to get a numeric suffix,
  # which breaks Tailscale-based SSH access on a freshly created cluster.
  private def warn_about_tailscale_cleanup
    return unless settings.networking.tailscale.enabled

    log_line "Remember to remove this cluster's nodes from your tailnet at https://login.tailscale.com/admin/machines"
  end

  private def cleanup_external_nodes
    external_pools = settings.worker_node_pools.select(&.external?)
    return if external_pools.empty?

    cleanup_errors = [] of String

    external_pools.each do |pool|
      external = pool.external
      if external.nil?
        log_line "Warning: external pool '#{pool.name}' has no external section, skipping cleanup"
        next
      end
      external.nodes.each do |node|
        if error = cleanup_external_node(node)
          cleanup_errors << error
        end
      end
    end

    handle_external_cleanup_errors(cleanup_errors)
  end

  private def cleanup_external_node(node) : String?
    ssh = Util::SSH.new(node.ssh_private_key_path, "", false, node.ssh_user)
    instance = Hetzner::Instance.new(0, "running", node.host, node.host, node.host)
    use_sudo = node.ssh_user != "root"

    begin
      # 1. Uninstall k3s
      ssh.run(instance, node.ssh_port, "#{sudo_prefix(use_sudo)}bash -c '/usr/local/bin/k3s-agent-uninstall.sh 2>/dev/null || /usr/local/bin/k3s-uninstall.sh 2>/dev/null || true'", false, print_output: false)

      # 2. Remove firewall and reset packet filtering so the node is left open.
      ssh.run(instance, node.ssh_port, firewall_cleanup_command(use_sudo), false, print_output: false)

      log_line "Cleaned up external node #{node.host}"
    rescue ex
      "Failed to clean up external node #{node.host}: #{ex.message}"
    end
  end

  private def handle_external_cleanup_errors(cleanup_errors : Array(String)) : Nil
    return if cleanup_errors.empty?

    severity = force ? "Warning" : "Error"
    cleanup_errors.each do |error|
      log_line "#{severity}: #{error}"
    end

    return if force

    puts "\nAborting deletion because one or more external nodes could not be cleaned up. Re-run with --force to continue deleting Hetzner resources anyway.".colorize(:red)
    exit 1
  end

  private def sudo_prefix(use_sudo : Bool) : String
    use_sudo ? "sudo " : ""
  end

  private def firewall_cleanup_command(use_sudo : Bool) : String
    inner_script = <<-SCRIPT
      set +e

      systemctl stop firewall.service 2>/dev/null || true
      systemctl disable firewall.service 2>/dev/null || true

      reset_packet_filter() {
        local command="$1"

        if ! command -v "$command" >/dev/null 2>&1; then
          return 0
        fi

        "$command" -w -P INPUT ACCEPT 2>/dev/null || true
        "$command" -w -P FORWARD ACCEPT 2>/dev/null || true
        "$command" -w -P OUTPUT ACCEPT 2>/dev/null || true

        for table in filter nat mangle raw security; do
          "$command" -w -t "$table" -F 2>/dev/null || true
          "$command" -w -t "$table" -X 2>/dev/null || true
        done
      }

      reset_packet_filter iptables
      reset_packet_filter ip6tables

      if command -v ipset >/dev/null 2>&1; then
        for set_name in nodes nodes_temp allowed_networks_ssh allowed_networks_ssh_temp allowed_networks_k8s_api allowed_networks_k8s_api_temp external_nodes external_nodes_temp; do
          ipset destroy "$set_name" 2>/dev/null || true
        done
      fi

      rm -f /usr/local/bin/firewall.sh /etc/systemd/system/firewall.service /usr/local/bin/firewall-status
      rm -f /etc/allowed-networks-ssh.conf /etc/allowed-networks-kubernetes-api.conf
      rm -f /etc/hetzner-k3s/hetzner-ips-token /etc/hetzner-k3s/static-node-ips
      if [ -f /etc/systemd/system/hetzner-k3s-metadata-guard.service ]; then
        systemctl disable --now hetzner-k3s-metadata-guard.service 2>/dev/null || true
        /usr/local/bin/hetzner-k3s-metadata-guard remove 2>/dev/null || true
        rm -f /etc/systemd/system/hetzner-k3s-metadata-guard.service /usr/local/bin/hetzner-k3s-metadata-guard
      fi
      rm -f /etc/iptables/rules.v4 /etc/iptables/rules.v6 /etc/iptables/ipsets.v4 /etc/iptables/ipsets.v6 2>/dev/null || true
      rm -f /tmp/last_node_ips.txt 2>/dev/null || true
      systemctl daemon-reload 2>/dev/null || true
    SCRIPT

    "#{sudo_prefix(use_sudo)}bash -c '#{inner_script.gsub("'", "'\\''")}'"
  end

  private def delete_load_balancer
    Hetzner::LoadBalancer::Delete.new(
      hetzner_client: hetzner_client,
      cluster_name: settings.cluster_name,
      print_log: true
    ).run
  end

  # Returns a line per instance that could not be deleted.
  private def delete_instances : Array(String)
    initialize_masters
    initialize_worker_nodes
    detect_nodes

    channel = Channel(String | Exception).new

    instance_deletors.each do |instance_deletor|
      spawn do
        begin
          instance_deletor.run
          channel.send(instance_deletor.instance_name)
        rescue e : Exception
          channel.send(Exception.new("#{instance_deletor.instance_name}: #{e.message}"))
        end
      end
    end

    errors = [] of Exception
    instance_deletors.size.times do
      result = channel.receive
      errors << result if result.is_a?(Exception)
    end

    errors.each { |e| puts "Error deleting instance #{e.message}".colorize(:red) }
    errors.map(&.message.to_s)
  end

  # Groups are found by the cluster label, not by the flag: a cluster created before the option
  # existed, or one whose flag was turned off later, still has groups to remove, and a left over
  # group eats into the 50 per project budget that later creates depend on.
  private def delete_placement_groups
    placement_group_manager.delete
  end

  private def delete_network
    Hetzner::Network::Delete.new(
      hetzner_client: hetzner_client,
      network_name: settings.cluster_name
    ).run
  end

  private def delete_firewall
    Hetzner::Firewall::Delete.new(
      hetzner_client: hetzner_client,
      firewall_name: settings.cluster_name
    ).run
  end

  private def delete_ssh_key
    Hetzner::SSHKey::Delete.new(
      hetzner_client: hetzner_client,
      ssh_key_name: settings.networking.ssh.ssh_key_name(settings.cluster_name),
      public_ssh_key_path: settings.networking.ssh.public_key_path,
      using_existing_ssh_key: settings.networking.ssh.using_existing_ssh_key?
    ).run
  end

  private def create_instance_deleter(instance_name, node_server_id : Int64? = nil)
    Hetzner::Instance::Delete.new(
      settings: settings,
      hetzner_client: hetzner_client,
      instance_name: instance_name,
      node_server_id: node_server_id
    )
  end

  private def instance_type_suffix(pool)
    settings.include_instance_type_in_instance_name ? "#{pool.instance_type}-" : ""
  end

  private def initialize_masters
    settings.masters_pool.instance_count.times do |i|
      instance_deletors << create_instance_deleter(
        "#{settings.cluster_name}-#{instance_type_suffix(settings.masters_pool)}master#{i + 1}"
      )
    end
  end

  private def initialize_worker_nodes
    no_autoscaling_worker_node_pools = settings.worker_node_pools.reject(&.autoscaling_enabled).reject(&.external?)

    no_autoscaling_worker_node_pools.each do |node_pool|
      node_pool.instance_count.times do |i|
        instance_deletors << create_instance_deleter(
          "#{settings.cluster_name}-#{instance_type_suffix(node_pool)}pool-#{node_pool.name}-worker#{i + 1}"
        )
      end
    end
  end

  private def default_log_prefix
    "Cluster cleanup"
  end

  private def instance_deletor_exists?(instance_name)
    instance_deletors.any? { |deletor| deletor.instance_name == instance_name }
  end

  # The servers to delete are the union of three sources, because each one misses some: the
  # configuration (above) does not know autoscaled nodes or pools removed from it, Kubernetes
  # does not know a server whose node never joined or was deleted, and it knows nothing at all
  # when the API is down. The Hetzner listing is therefore always consulted, not only as a
  # fallback. Whatever the source, `Hetzner::Instance::Delete` only removes a server that is
  # part of this cluster: by its labels, or by being the server a node of the cluster runs on.
  private def detect_nodes
    external_node_names = detect_external_node_names

    kubernetes_server_ids.each do |node_name, server_id|
      next if external_node_names.includes?(node_name)
      add_instance_deletor(node_name, server_id) unless instance_deletor_exists?(node_name)
    end

    delete_external_node_objects(external_node_names)

    detect_instances_with_hetzner_api_node_names_only.each do |instance_name|
      add_instance_deletor(instance_name) unless instance_deletor_exists?(instance_name)
    end
  end

  # The nodes Kubernetes knows, each with the ID of the Hetzner server it runs on.
  private def kubernetes_server_ids : Hash(String, Int64?)
    result = run_shell_command(
      "kubectl get nodes --no-headers -o=custom-columns=NAME:.metadata.name,PROVIDER:.spec.providerID --request-timeout=10s 2>/dev/null",
      configuration.kubeconfig_path,
      settings.hetzner_token,
      abort_on_error: false,
      print_output: false
    )
    return {} of String => Int64? unless result.success?

    self.class.server_ids_by_node(result.output)
  end

  # From `NAME PROVIDER` lines. The provider ID of a Hetzner Cloud node is `hcloud://<server id>`;
  # a node without one, or with another scheme (`hrobot://`), has no server ID here.
  def self.server_ids_by_node(output : String) : Hash(String, Int64?)
    ids = {} of String => Int64?

    output.each_line do |line|
      fields = line.split
      next if fields.empty? || fields[0] == "NAME"

      ids[fields[0]] = fields[1]?.try(&.lchop?("hcloud://")).try(&.to_i64?)
    end

    ids
  end

  # Query Kubernetes for nodes labeled hetzner-k3s.io/external=true so they
  # can be excluded from Hetzner Cloud deletion. These nodes are not Hetzner
  # Cloud servers — adding them to instance_deletors could delete an unrelated
  # Hetzner server that happens to share the name.
  private def detect_external_node_names : Array(String)
    result = run_shell_command(
      "kubectl get nodes -l hetzner-k3s.io/external=true -o=custom-columns=NAME:.metadata.name --request-timeout=10s 2>/dev/null",
      configuration.kubeconfig_path,
      settings.hetzner_token,
      abort_on_error: false,
      print_output: false
    )
    return [] of String unless result.success?

    lines = result.output.split("\n")
    lines = lines[1..] if lines.size > 1 && lines[0].includes?("NAME")
    lines.reject(&.empty?)
  end

  # Delete the Kubernetes Node objects for external nodes as cluster cleanup.
  # The nodes themselves are uninstalled via SSH in cleanup_external_nodes,
  # but their Node objects may linger in the cluster.
  private def delete_external_node_objects(node_names : Array(String))
    return if node_names.empty?

    node_names.each do |node_name|
      run_shell_command(
        "kubectl delete node #{node_name} --request-timeout=10s 2>/dev/null || true",
        configuration.kubeconfig_path,
        settings.hetzner_token,
        abort_on_error: false,
        print_output: false
      )
    end

    log_line "Deleted #{node_names.size} external node object(s) from the cluster"
  end

  private def add_instance_deletor(instance_name, node_server_id : Int64? = nil)
    instance_deletors << create_instance_deleter(instance_name, node_server_id)
  end
end
