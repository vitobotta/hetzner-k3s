require "crinja"
require "compress/gzip"
require "base64"
require "json"
require "yaml"

class Hetzner::Instance::CloudInitGenerator
  CLOUD_INIT_YAML = {{ read_file("#{__DIR__}/../../../templates/cloud_init.yaml") }}

  FIREWALL_SCRIPT  = {{ read_file("#{__DIR__}/../../../templates/firewall/firewall.sh") }}
  FIREWALL_SERVICE = {{ read_file("#{__DIR__}/../../../templates/firewall/firewall.service") }}
  FIREWALL_STATUS  = {{ read_file("#{__DIR__}/../../../templates/firewall/firewall_status.sh") }}

  SSH_LISTEN_CONF          = {{ read_file("#{__DIR__}/../../../templates/ssh/listen.conf") }}
  SSH_CONFIGURATION_SCRIPT = {{ read_file("#{__DIR__}/../../../templates/ssh/configure_ssh.sh") }}

  TAILSCALE_INSTALL_SCRIPT = {{ read_file("#{__DIR__}/../../../templates/tailscale/install_tailscale.sh") }}

  def initialize(
    @settings : Configuration::Main,
    @ssh_port : Int32,
    @snapshot_os : String,
    @additional_packages : Array(String),
    @additional_pre_k3s_commands : Array(String),
    @additional_post_k3s_commands : Array(String),
    @init_commands : Array(String),
    @grow_root_partition_automatically : Bool,
    @static_node_ips : Array(String) = [] of String
  )
  end

  def generate
    Crinja.render(CLOUD_INIT_YAML, {
      packages_str:                           generate_packages_str,
      post_create_commands_str:               generate_post_create_commands_str,
      eth1_str:                               eth1,
      firewall_files:                         firewall_files,
      ssh_files:                              ssh_files,
      tailscale_files:                        tailscale_files,
      init_files:                             init_file_content,
      allowed_kubernetes_api_networks_config: allowed_kubernetes_api_networks_config,
      allowed_ssh_networks_config:            allowed_ssh_networks_config,
      growpart_str:                           growpart,
      growroot_disabled_file:                 growroot_disabled_file,
      ssh_port:                               @ssh_port,
    })
  end

  private def encode(content)
    io = IO::Memory.new
    Compress::Gzip::Writer.open(io) do |gzip|
      # A fixed timestamp keeps the output stable across runs, so an unchanged cloud-init (e.g. in
      # the cluster autoscaler's config) does not look changed.
      gzip.header.modification_time = Time.unix(0)
      gzip.write(content.to_slice)
    end
    Base64.strict_encode(io.to_s)
  end

  private def format_file_content(content)
    "|\n    #{encode(content).gsub("\n", "\n    ")}"
  end

  private def allowed_kubernetes_api_networks_config
    format_file_content(@settings.networking.allowed_networks.api.join("\n"))
  end

  # The masters (and any extra trusted networks), which the local firewall allows before the
  # published node list can be read. Known for the autoscaler's nodes; the servers `create` makes
  # get the file over SSH before k3s is installed on them.
  private def static_node_ips_content
    format_file_content(@static_node_ips.join("\n"))
  end

  private def allowed_ssh_networks_config
    format_file_content(@settings.networking.allowed_networks.ssh.join("\n"))
  end

  private def firewall_script
    script = Crinja.render(FIREWALL_SCRIPT, {
      ssh_port:                   @settings.networking.ssh.port,
      cluster_cidr:               @settings.networking.cluster_cidr,
      service_cidr:               @settings.networking.service_cidr,
      node_port_range_iptables:   @settings.networking.node_port_range_iptables,
      node_port_firewall_enabled: @settings.networking.node_port_firewall_enabled,
      external_node_ips:          external_node_ips,
    })
    format_file_content(script)
  end

  private def external_node_ips
    ips = [] of String
    @settings.worker_node_pools.each do |pool|
      next unless pool.external?
      pool.external.try(&.nodes.each { |node| ips << node.host })
    end
    ips.join("\n")
  end

  private def firewall_service
    format_file_content(FIREWALL_SERVICE)
  end

  private def firewall_status_script
    script = Crinja.render(FIREWALL_STATUS, {
      ssh_port: @settings.networking.ssh.port,
    })
    format_file_content(script)
  end

  private def firewall_files
    return "" unless @settings.networking.local_firewall_in_effect?

    <<-YAML
    - content: #{static_node_ips_content}
      path: /etc/hetzner-k3s/static-node-ips
      permissions: '0644'
      encoding: gzip+base64
    - content: #{allowed_kubernetes_api_networks_config}
      path: /etc/allowed-networks-kubernetes-api.conf
      encoding: gzip+base64
    - content: #{allowed_ssh_networks_config}
      path: /etc/allowed-networks-ssh.conf
      encoding: gzip+base64
    - path: /usr/local/bin/firewall.sh
      permissions: '0755'
      content: #{firewall_script}
      encoding: gzip+base64
    - path: /etc/systemd/system/firewall.service
      content: #{firewall_service}
      encoding: gzip+base64
    - path: /usr/local/bin/firewall-status
      permissions: '0755'
      content: #{firewall_status_script}
      encoding: gzip+base64
    YAML
  end

  private def ssh_listen_conf
    conf = Crinja.render(SSH_LISTEN_CONF, {
      ssh_port: @settings.networking.ssh.port,
    })
    format_file_content(conf)
  end

  private def ssh_configuration_script
    script = Crinja.render(SSH_CONFIGURATION_SCRIPT, {
      ssh_port: @settings.networking.ssh.port,
    })
    format_file_content(script)
  end

  private def ssh_files
    <<-YAML
    - content: #{ssh_listen_conf}
      path: /etc/systemd/system/ssh.socket.d/listen.conf
      encoding: gzip+base64
    - content: #{ssh_configuration_script}
      permissions: '0755'
      path: /etc/configure_ssh.sh
      encoding: gzip+base64
    YAML
  end

  private def tailscale_install_script
    script = Crinja.render(TAILSCALE_INSTALL_SCRIPT, {
      tailscale_version: @settings.networking.tailscale.version,
    })
    format_file_content(script)
  end

  private def tailscale_files
    return "" unless @settings.networking.tailscale.enabled

    # The auth key is written to /run (a tmpfs mount) with mode 0600 and
    # deleted right after `tailscale up`, so it is not left on the node's
    # persistent filesystem by this step. Note that cloud-init itself keeps
    # the complete user-data, auth key included, at
    # /var/lib/cloud/instance/user-data.txt for the life of the instance.
    <<-YAML
    - content: |
        #{@settings.networking.tailscale.auth_key}
      path: /run/tailscale-authkey
      permissions: '0600'
    - content: #{tailscale_install_script}
      permissions: '0755'
      path: /usr/local/bin/install-tailscale.sh
      encoding: gzip+base64
    YAML
  end

  private def growpart
    @snapshot_os == "microos" ? <<-YAML
    growpart:
      devices: ["/var"]
    YAML
 : ""
  end

  private def growroot_disabled_file
    return "" if @grow_root_partition_automatically

    <<-YAML
    - content: |
        true
      path: /etc/growroot-disabled
    YAML
  end

  private def eth1
    @snapshot_os == "microos" ? <<-YAML
    - content: |
        BOOTPROTO='dhcp'
        STARTMODE='auto'
      path: /etc/sysconfig/network/ifcfg-eth1
    YAML
 : ""
  end

  private def init_file_content
    return "" if @init_commands.empty?

    scripts = [] of String
    files = script_files
    files.each do |filename, content|
      script = <<-YAML
      - content: #{format_file_content(content)}
        path: #{filename}
        encoding: gzip+base64
        permissions: '0755'
      YAML

      scripts << script
    end

    scripts.join("\n")
  end

  private def script_files
    script_files = {} of String => String
    @init_commands.each_with_index do |cmd, index|
      filename = "/etc/init-#{index}.sh"
      script_files[filename] = cmd
    end
    script_files
  end

  private def mandatory_post_create_commands
    commands = [
      "hostnamectl set-hostname $(curl http://169.254.169.254/hetzner/v1/metadata/hostname)",
      "update-crypto-policies --set DEFAULT:SHA1 || true",
    ]

    commands.concat(tailscale_commands) if @settings.networking.tailscale.enabled

    commands << "/etc/configure_ssh.sh"
    commands << "echo \"nameserver 8.8.8.8\" > /etc/k8s-resolv.conf"

    if @settings.networking.local_firewall_in_effect?
      commands << "/usr/local/bin/firewall.sh setup"
      commands << "systemctl daemon-reload && systemctl enable --now firewall.service"
    end

    commands
  end

  # Installs Tailscale and joins the node to the tailnet as
  # `<instance-name>.<hostname_suffix>`, right after the hostname is set.
  # `--accept-dns=false` is passed to `tailscale up` rather than applied
  # afterwards, so tailscaled never rewrites /etc/resolv.conf in between.
  # Subnet routes are deliberately not accepted: nodes only need to be
  # reachable over the tailnet, and accepting routes lets any subnet router
  # in the tailnet override the private network, pod and service CIDRs.
  private def tailscale_commands
    [
      "/usr/local/bin/install-tailscale.sh",
      "tailscale up --authkey=\"$(cat /run/tailscale-authkey)\" --hostname=\"$(hostname)\" --accept-dns=false && rm -f /run/tailscale-authkey",
    ]
  end

  private def generate_post_create_commands_str
    mandatory_commands = mandatory_post_create_commands.dup

    add_microos_commands(mandatory_commands) if @snapshot_os == "microos"

    formatted_pre_commands = format_additional_commands(@additional_pre_k3s_commands)
    formatted_post_commands = format_additional_commands(@additional_post_k3s_commands)

    script_commands = Array(String).new
    @init_commands.each_with_index do |cmd, index|
      script_commands << "bash /etc/init-#{index}.sh"
    end

    combined_commands = [formatted_pre_commands, mandatory_commands, script_commands, formatted_post_commands].flatten

    "- #{combined_commands.join("\n- ")}"
  end

  private def microos_commands
    [
      "btrfs filesystem resize max /var",
      "sed -i 's/NETCONFIG_DNS_STATIC_SERVERS=\"\"/NETCONFIG_DNS_STATIC_SERVERS=\"1.1.1.1 1.0.0.1\"/g' /etc/sysconfig/network/config",
      "sed -i 's/#SystemMaxUse=/SystemMaxUse=3G/g' /etc/systemd/journald.conf",
      "sed -i 's/#MaxRetentionSec=/MaxRetentionSec=1week/g' /etc/systemd/journald.conf",
      "sed -i 's/NUMBER_LIMIT=\"2-10\"/NUMBER_LIMIT=\"4\"/g' /etc/snapper/configs/root",
      "sed -i 's/NUMBER_LIMIT_IMPORTANT=\"4-10\"/NUMBER_LIMIT_IMPORTANT=\"3\"/g' /etc/snapper/configs/root",
      "sed -i 's/NETCONFIG_NIS_SETDOMAINNAME=\"yes\"/NETCONFIG_NIS_SETDOMAINNAME=\"no\"/g' /etc/sysconfig/network/config",
      "sed -i 's/DHCLIENT_SET_HOSTNAME=\"yes\"/DHCLIENT_SET_HOSTNAME=\"no\"/g' /etc/sysconfig/network/dhcp",
    ]
  end

  private def add_microos_commands(commands)
    commands.concat(microos_commands)
  end

  private def generate_packages_str
    base_packages = %w[fail2ban]
    wireguard_package = @snapshot_os == "microos" ? "wireguard-tools" : "wireguard"
    all_packages = base_packages + [wireguard_package] + @additional_packages
    "'#{all_packages.join("', '")}'"
  end

  private def format_additional_commands(commands)
    commands.map do |command|
      command.includes?("\n") ? format_multiline_command(command) : self.class.runcmd_item(command)
    end
  end

  # A command is written into the `runcmd` list as it is, where YAML reads it before any shell
  # does: `curl -H "Accept: text/plain" ...` is a mapping there, `[ -f /x ] && rm /x` does not
  # parse, and either one makes cloud-init drop the whole list, the k3s setup included.
  #
  # Quoted only when YAML would not hand the command back as it was written, so that a command
  # YAML already read whole renders exactly as before and no cloud-init, nor the autoscaler
  # configuration built from it, changes for it. A command that already carries its own YAML
  # quotes is left alone. One kind of command that ran before is quoted now: one with a ` #`
  # in it, which YAML cut off as a comment. Harmless for a trailing comment, not for
  # `echo "a # b" > file`.
  def self.runcmd_item(command : String) : String
    parsed = begin
      YAML.parse("- #{command}")[0].raw
    rescue YAML::ParseException
      nil
    end

    return command if parsed == command.strip
    return command if parsed.is_a?(Array)
    return command if parsed.is_a?(String) && (command.starts_with?('"') || command.starts_with?('\''))

    command.to_json
  end

  private def format_multiline_command(command)
    lines = ["|"]
    command.split("\n").each { |line| lines << "  #{line}" }
    lines.join("\n")
  end
end
