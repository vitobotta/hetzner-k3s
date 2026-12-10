require "base64"
require "crinja"
require "tasker"
require "../../configuration/main"
require "../../hetzner/instance"
require "../../hetzner/load_balancer"
require "../../util/ssh"
require "../node_kubectl"

# The local firewall of a cluster on the public network. Each node allows all traffic from the other
# nodes of the cluster, whose addresses it reads from a ConfigMap that a service on the masters
# keeps up to date from the Hetzner API (see templates/firewall/node_ips_publisher.sh). No Hetzner
# token is written to the nodes or sent anywhere: the publisher uses the hcloud Secret the cluster
# already has, and every node reads the list with its own kubelet credential.
class Kubernetes::LocalFirewall::Setup
  FIREWALL_SCRIPT   = {{ read_file("#{__DIR__}/../../../templates/firewall/firewall.sh") }}
  FIREWALL_SERVICE  = {{ read_file("#{__DIR__}/../../../templates/firewall/firewall.service") }}
  FIREWALL_STATUS   = {{ read_file("#{__DIR__}/../../../templates/firewall/firewall_status.sh") }}
  PUBLISHER_SCRIPT  = {{ read_file("#{__DIR__}/../../../templates/firewall/node_ips_publisher.sh") }}
  PUBLISHER_SERVICE = {{ read_file("#{__DIR__}/../../../templates/firewall/node_ips_publisher.service") }}

  CONFIG_DIRECTORY       = "/etc/hetzner-k3s"
  LEGACY_TOKEN_PATH      = "#{CONFIG_DIRECTORY}/hetzner-ips-token"
  STATIC_NODE_IPS_PATH   = "#{CONFIG_DIRECTORY}/static-node-ips"
  PUBLISHER_PATH         = "/usr/local/bin/hetzner-k3s-node-ips-publisher"
  PUBLISHER_SERVICE_NAME = "hetzner-k3s-node-ips-publisher.service"
  PUBLISHER_SERVICE_PATH = "/etc/systemd/system/#{PUBLISHER_SERVICE_NAME}"
  NODE_IPS_CONFIGMAP     = "hetzner-k3s-node-ips"
  NODE_IPS_READER        = "hetzner-k3s:node-ips-reader"

  # Units that earlier releases wrote through cloud-init: firewall-updater.service in April 2025,
  # then firewall_updater.service (with the token in an Environment line) and the two restore
  # units until the firewall became a single script.
  LEGACY_FIREWALL_SERVICES = %w[firewall-updater firewall_updater iptables_restore ipset_restore]

  AUTOSCALED_NODE_TIMEOUT = 30.seconds

  private getter settings : Configuration::Main
  private getter ssh : ::Util::SSH

  def initialize(@settings, @ssh)
  end

  # The addresses every node allows whatever the published list says: the masters, so they never
  # depend on it to reach each other, the API load balancer, which forwards to the masters from its
  # own address, and the extra trusted networks of the configuration.
  def self.static_node_ips(settings : Configuration::Main, masters : Array(Hetzner::Instance), load_balancer : Hetzner::LoadBalancer? = nil) : Array(String)
    ips = masters.compact_map(&.public_ip_address)
    load_balancer.try(&.public_ip_address).try { |ip| ips << ip }
    ips.concat(settings.networking.public_network.additional_trusted_networks)
    ips.uniq
  end

  # Every node may read the one ConfigMap with the node addresses, and nothing else is granted.
  # The kubelet's identity is used: the node authorizer has no opinion on this object, so RBAC
  # decides.
  def self.node_ips_reader_manifest : String
    <<-YAML
    apiVersion: rbac.authorization.k8s.io/v1
    kind: Role
    metadata:
      name: #{NODE_IPS_READER}
      namespace: kube-system
    rules:
    - apiGroups: [""]
      resources: ["configmaps"]
      resourceNames: ["#{NODE_IPS_CONFIGMAP}"]
      verbs: ["get"]
    ---
    apiVersion: rbac.authorization.k8s.io/v1
    kind: RoleBinding
    metadata:
      name: #{NODE_IPS_READER}
      namespace: kube-system
    roleRef:
      apiGroup: rbac.authorization.k8s.io
      kind: Role
      name: #{NODE_IPS_READER}
    subjects:
    - apiGroup: rbac.authorization.k8s.io
      kind: Group
      name: system:nodes
    YAML
  end

  def deploy(instance : Hetzner::Instance, masters : Array(Hetzner::Instance), load_balancer : Hetzner::LoadBalancer? = nil, master : Bool = false) : Nil
    return unless local_firewall_enabled?

    log_line "Deploying local firewall...", instance.name
    static_ips = self.class.static_node_ips(settings, masters, load_balancer)
    deploy_firewall_files_with_ssh(instance, ssh, settings.networking.ssh.port, settings.networking.ssh.use_agent, static_ips, master)
    ensure_firewall_running_with_ssh(instance, ssh, settings.networking.ssh.port, settings.networking.ssh.use_agent, master)
    log_line "...local firewall deployed", instance.name
  end

  def deploy_with_ssh(instance : Hetzner::Instance, ssh : ::Util::SSH, port : Int32, masters : Array(Hetzner::Instance), use_sudo : Bool = false) : Nil
    return unless local_firewall_enabled?

    log_line "Deploying local firewall...", instance.name
    static_ips = self.class.static_node_ips(settings, masters)
    deploy_firewall_files_with_ssh(instance, ssh, port, false, static_ips, false, use_sudo)
    ensure_firewall_running_with_ssh(instance, ssh, port, false, false, use_sudo)
    log_line "...local firewall deployed", instance.name
  end

  def deploy_to_all_nodes(first_master : Hetzner::Instance, masters : Array(Hetzner::Instance)) : Nil
    return unless local_firewall_enabled?

    all_node_ips = fetch_all_node_ips(first_master)
    return if all_node_ips.empty?
    known_ips = masters.flat_map { |i| [i.public_ip_address, i.private_ip_address].compact }
    external_ips = external_node_ips_list
    autoscaled_ips = (all_node_ips - known_ips) - external_ips

    return if autoscaled_ips.empty?

    static_ips = self.class.static_node_ips(settings, masters)

    log_line "Deploying firewall to #{autoscaled_ips.size} autoscaled node(s)..."

    completed_channel = Channel(Bool).new
    semaphore = Channel(Nil).new(10)

    autoscaled_ips.each do |ip|
      semaphore.send(nil)
      spawn do
        begin
          Tasker.timeout(AUTOSCALED_NODE_TIMEOUT) do
            instance = create_instance_from_ip(ip)
            deploy_firewall_files_with_ssh(instance, ssh, settings.networking.ssh.port, settings.networking.ssh.use_agent, static_ips, false)
            ensure_firewall_running_with_ssh(instance, ssh, settings.networking.ssh.port, settings.networking.ssh.use_agent, false)
          end
          deployed = true
        rescue Tasker::Timeout
          log_line "Timeout deploying firewall to #{ip}, skipping"
        rescue e : Exception
          log_line "Failed to deploy firewall to #{ip}: #{e.message}"
        ensure
          semaphore.receive
          completed_channel.send(deployed || false)
        end
      end
    end

    failed = autoscaled_ips.size.times.count { !completed_channel.receive }

    if failed.zero?
      log_line "...firewall deployed to all autoscaled nodes"
    else
      log_line "...firewall deployed to #{autoscaled_ips.size - failed} of #{autoscaled_ips.size} autoscaled nodes: #{failed} could not be reached and keep the rules they had. Run create again once they respond."
    end
  end

  def self.render_firewall_script(settings : Configuration::Main, ssh_port : Int32 = settings.networking.ssh.port) : String
    Crinja.render(FIREWALL_SCRIPT, {
      ssh_port:                   ssh_port,
      cluster_cidr:               settings.networking.cluster_cidr,
      service_cidr:               settings.networking.service_cidr,
      node_port_range_iptables:   settings.networking.node_port_range_iptables,
      node_port_firewall_enabled: settings.networking.node_port_firewall_enabled,
      external_node_ips:          external_node_ips_list(settings).join("\n"),
      node_kubectl:               ::Kubernetes::NodeKubectl::FUNCTIONS.chomp,
    })
  end

  def self.external_node_ips_list(settings : Configuration::Main) : Array(String)
    ips = [] of String
    settings.worker_node_pools.each do |pool|
      next unless pool.external?
      pool.external.try(&.nodes.each { |node| ips << node.host })
    end
    ips
  end

  private def local_firewall_enabled? : Bool
    settings.networking.local_firewall_in_effect?
  end

  private def deploy_firewall_files_with_ssh(instance : Hetzner::Instance, ssh : ::Util::SSH, port : Int32, use_ssh_agent : Bool, static_ips : Array(String), master : Bool, use_sudo : Bool = false) : Nil
    firewall_script_b64 = Base64.strict_encode(self.class.render_firewall_script(settings, port))
    firewall_service_b64 = Base64.strict_encode(FIREWALL_SERVICE)
    firewall_status_b64 = Base64.strict_encode(render_firewall_status(port))
    ssh_networks_b64 = Base64.strict_encode(allowed_ssh_networks)
    api_networks_b64 = Base64.strict_encode(allowed_api_networks)
    static_ips_b64 = Base64.strict_encode(static_ips.join("\n"))

    inner_script = <<-SCRIPT
      # Remove old firewall-status symlink if it exists (old version used a symlink)
      if [ -L /usr/local/bin/firewall-status ]; then
        rm -f /usr/local/bin/firewall-status
      fi

      # Versions before this one kept a Hetzner token here for the IP query server. Nothing reads
      # it any more.
      mkdir -p #{CONFIG_DIRECTORY}
      rm -f #{LEGACY_TOKEN_PATH} /tmp/last_node_ips.txt

      # Written before the script, so the new script always finds the masters.
      echo '#{static_ips_b64}' | base64 -d > #{STATIC_NODE_IPS_PATH}
      chmod 644 #{STATIC_NODE_IPS_PATH}

      echo '#{firewall_script_b64}' | base64 -d > /usr/local/bin/firewall.sh
      chmod 755 /usr/local/bin/firewall.sh

      echo '#{firewall_service_b64}' | base64 -d > /etc/systemd/system/firewall.service

      echo '#{firewall_status_b64}' | base64 -d > /usr/local/bin/firewall-status
      chmod 755 /usr/local/bin/firewall-status

      echo '#{ssh_networks_b64}' | base64 -d > /etc/allowed-networks-ssh.conf
      echo '#{api_networks_b64}' | base64 -d > /etc/allowed-networks-kubernetes-api.conf
    SCRIPT

    inner_script += publisher_files_script if master

    script = use_sudo ? "sudo bash -c '#{inner_script.gsub("'", "'\\''")}'" : inner_script
    ssh.run(instance, port, script, use_ssh_agent)
  end

  private def publisher_files_script : String
    publisher_b64 = Base64.strict_encode(render_publisher_script)
    service_b64 = Base64.strict_encode(PUBLISHER_SERVICE)

    "\n" + <<-SCRIPT
      echo '#{publisher_b64}' | base64 -d > #{PUBLISHER_PATH}
      chmod 755 #{PUBLISHER_PATH}
      echo '#{service_b64}' | base64 -d > #{PUBLISHER_SERVICE_PATH}
    SCRIPT
  end

  private def ensure_firewall_running_with_ssh(instance : Hetzner::Instance, ssh : ::Util::SSH, port : Int32, use_ssh_agent : Bool, master : Bool, use_sudo : Bool = false) : Nil
    inner_script = <<-SCRIPT
      # Stop, disable and delete the services of earlier firewall versions. The unit files
      # must go too: firewall_updater.service carries the Hetzner token in an Environment line.
      for svc in #{LEGACY_FIREWALL_SERVICES.join(" ")}; do
        if systemctl list-unit-files | grep -q "${svc}.service"; then
          systemctl stop ${svc}.service 2>/dev/null || true
          systemctl disable ${svc}.service 2>/dev/null || true
        fi
        rm -f /etc/systemd/system/${svc}.service
      done

      # Remove old firewall scripts if they exist
      rm -rf /usr/local/lib/firewall 2>/dev/null || true

      # Setup and start new firewall service
      /usr/local/bin/firewall.sh setup
      systemctl daemon-reload
      systemctl enable firewall.service
      systemctl restart firewall.service
    SCRIPT

    if master
      inner_script += "\n" + <<-SCRIPT
        systemctl enable #{PUBLISHER_SERVICE_NAME}
        systemctl restart #{PUBLISHER_SERVICE_NAME}
      SCRIPT
    end

    script = use_sudo ? "sudo bash -c '#{inner_script.gsub("'", "'\\''")}'" : inner_script
    ssh.run(instance, port, script, use_ssh_agent)
  end

  private def render_publisher_script : String
    Crinja.render(PUBLISHER_SCRIPT, {
      cluster_name: settings.cluster_name,
      node_groups:  settings.autoscaler_node_group_names.join(" "),
    })
  end

  private def render_firewall_status(ssh_port : Int32 = settings.networking.ssh.port) : String
    Crinja.render(FIREWALL_STATUS, {
      ssh_port: ssh_port,
    })
  end

  private def external_node_ips_list : Array(String)
    self.class.external_node_ips_list(settings)
  end

  private def allowed_ssh_networks : String
    settings.networking.allowed_networks.ssh.join("\n")
  end

  private def allowed_api_networks : String
    settings.networking.allowed_networks.api.join("\n")
  end

  private def run_ssh(instance : Hetzner::Instance, script : String) : String
    ssh.run(instance, settings.networking.ssh.port, script, settings.networking.ssh.use_agent)
  end

  private def fetch_all_node_ips(first_master : Hetzner::Instance) : Array(String)
    output = run_ssh(first_master, <<-SCRIPT)
      KUBECONFIG=/etc/rancher/k3s/k3s.yaml kubectl get nodes -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="ExternalIP")].address}{"\\n"}{end}' 2>/dev/null || true
    SCRIPT

    output.lines.map(&.strip).reject(&.empty?)
  end

  private def create_instance_from_ip(ip : String) : Hetzner::Instance
    Hetzner::Instance.new(
      id: 0,
      status: "running",
      instance_name: ip,
      internal_ip: ip,
      external_ip: ip
    )
  end

  private def log_line(message : String, instance_name : String? = nil) : Nil
    prefix = instance_name ? "Local Firewall - #{instance_name}" : "Local Firewall"
    puts "[#{prefix}] #{message}"
  end
end
