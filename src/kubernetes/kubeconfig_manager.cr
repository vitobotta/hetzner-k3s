require "../configuration/loader"
require "../hetzner/load_balancer"
require "../util"
require "../util/shell"
require "../util/ssh"
require "./deployment_helper"

class Kubernetes::KubeconfigManager
  include Util
  include Util::Shell
  include Kubernetes::DeploymentHelper

  def initialize(@configuration : Configuration::Loader, @settings : Configuration::Main, @ssh : ::Util::SSH)
  end

  private def default_log_prefix
    "Kubeconfig Manager"
  end

  def save_kubeconfig(masters : Array(Hetzner::Instance), first_master : Hetzner::Instance, load_balancer : Hetzner::LoadBalancer?)
    kubeconfig_path = @configuration.kubeconfig_path

    log_line "Generating the kubeconfig file to #{kubeconfig_path}...", "Control plane"

    kubeconfig = @ssh.run(first_master, @settings.networking.ssh.port, "cat /etc/rancher/k3s/k3s.yaml", @settings.networking.ssh.use_agent, print_output: false)
      .gsub("default", @settings.cluster_name)

    write_private(kubeconfig_path, kubeconfig)

    # One file per context, flattened into the kubeconfig below. Each holds the cluster admin key,
    # so none of them outlives this method, whether or not the flatten works.
    context_paths = [] of String

    begin
      if load_balancer_ip = load_balancer_ip_address(load_balancer)
        load_balancer_kubeconfig = kubeconfig.gsub("server: https://127.0.0.1:6443", "server: https://#{url_host(load_balancer_ip)}:6443")
        context_paths << write_private("#{kubeconfig_path}-#{@settings.cluster_name}", load_balancer_kubeconfig)
      end

      has_load_balancer_context = !context_paths.empty?

      masters.each do |master|
        master_kubeconfig = kubeconfig
          .gsub("server: https://127.0.0.1:6443", "server: https://#{url_host(master_address(master).to_s)}:6443")
          .gsub("name: #{@settings.cluster_name}", "name: #{master.name}")
          .gsub("cluster: #{@settings.cluster_name}", "cluster: #{master.name}")
          .gsub("user: #{@settings.cluster_name}", "user: #{master.name}")
          .gsub("current-context: #{@settings.cluster_name}", "current-context: #{master.name}")

        context_paths << write_private("#{kubeconfig_path}-#{master.name}", master_kubeconfig)
      end

      flatten(context_paths, kubeconfig_path)

      # With a private-only API load balancer the first master's context may point at an unreachable public IP
      default_context = if has_load_balancer_context && @settings.disable_public_interface_for_the_kubernetes_api_load_balancer
                          @settings.cluster_name
                        else
                          first_master.name
                        end

      switch_to_context(default_context, kubeconfig_path)
    ensure
      context_paths.each { |path| File.delete(path) if File.exists?(path) }
    end

    File.chmod kubeconfig_path, 0o600

    log_line "...kubeconfig file generated as #{kubeconfig_path}.", "Control plane"
  end

  # Created with the mode rather than tightened afterwards, so the cluster admin key is never
  # readable by other users of this machine, not even while the file is being written. A file
  # that already existed keeps its mode when it is opened, so that one is tightened first.
  private def write_private(path : String, content : String) : String
    File.chmod(path, 0o600) if File.exists?(path)
    File.write(path, content, perm: 0o600)
    path
  end

  private def master_address(master : Hetzner::Instance)
    if @settings.networking.tailscale.enabled
      master.tailscale_host(@settings.networking.tailscale.hostname_suffix)
    elsif @settings.networking.ssh.use_private_ip
      master.private_ip_address
    else
      master.public_ip_address || master.public_ipv6_address || master.private_ip_address
    end
  end

  # Raises instead of exiting, so the context files above are removed on the way out.
  private def flatten(context_paths : Array(String), kubeconfig_path : String)
    command = "KUBECONFIG=#{Process.quote(context_paths.join(":"))} kubectl config view --flatten > #{Process.quote(kubeconfig_path)}"
    result = run_shell_command(command, "", @settings.hetzner_token, log_prefix: "Control plane", abort_on_error: false)

    raise "Could not write the kubeconfig to #{kubeconfig_path}: #{result.output.strip}" unless result.success?
  end

  def generate_tls_sans(masters : Array(Hetzner::Instance), first_master : Hetzner::Instance, load_balancer : Hetzner::LoadBalancer?)
    sans = ["--tls-san=#{api_server_ip_address(first_master)}", "--tls-san=127.0.0.1"]

    load_balancer_ip = load_balancer_ip_address(load_balancer)
    sans << "--tls-san=#{load_balancer_ip}" if @settings.create_load_balancer_for_the_kubernetes_api
    sans << "--tls-san=#{@settings.api_server_hostname}" if @settings.api_server_hostname

    # An IPv6 SAN only where there is no public IPv4 to reach the masters on. Adding it everywhere
    # changes the `k3s server` command line of every existing cluster, and the resulting unit rewrite
    # restarts the masters, which costs etcd quorum while the API is down.
    add_ipv6_sans = !@settings.networking.public_network.ipv4

    masters.each do |master|
      sans << "--tls-san=#{master.private_ip_address}"
      sans << "--tls-san=#{master.public_ip_address}"
      sans << "--tls-san=#{master.public_ipv6_address}" if add_ipv6_sans
      if @settings.networking.tailscale.enabled
        sans << "--tls-san=#{master.tailscale_host(@settings.networking.tailscale.hostname_suffix)}"
      end
    end

    sans.uniq.sort.join(" ")
  end

  private def load_balancer_ip_address(load_balancer : Hetzner::LoadBalancer?)
    load_balancer.try(&.ip_address(@settings.use_private_ip_for_the_kubernetes_api_load_balancer?))
  end

  private def switch_to_context(context_name : String, kubeconfig_path : String)
    result = run_shell_command("KUBECONFIG=#{Process.quote(kubeconfig_path)} kubectl config use-context #{context_name}", "", @settings.hetzner_token, log_prefix: "Control plane", abort_on_error: false)

    raise "Could not select the #{context_name} context in #{kubeconfig_path}: #{result.output.strip}" unless result.success?
  end
end
