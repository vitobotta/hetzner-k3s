require "spec"
require "file_utils"
require "colorize"
require "../src/configuration/loader"
require "../src/configuration/validators/external_routing"
require "../src/configuration/validators/external_node_pool"
require "../src/k3s"
require "../src/kubernetes/script/master_generator"
require "../src/kubernetes/script/worker_generator"
require "../src/cluster/run"
require "../src/kubernetes/local_firewall/setup"

module RoutingSpec
  # Synthetic topology only. Tests never load operator credentials or call APIs/SSH.
  def self.config(private_network = true, routing = true, cni = "cilium", host = "10.10.0.10", ip : String? = nil)
    node = {
      "host"                 => host,
      "ssh_user"             => "operator",
      "ssh_port"             => 2222,
      "ssh_private_key_path" => "/nonexistent/test-key",
      "manage_hostname"      => false,
      "index"                => 1,
    }
    node["ip"] = ip unless ip.nil?
    {
      "config_format_version" => 1,
      "hetzner_token"         => "",
      "cluster_name"          => "routing-test",
      "kubeconfig_path"       => "/nonexistent/kubeconfig",
      "k3s_version"           => "v1.35.0+k3s1",
      "networking"            => {
        "private_network" => {"enabled" => private_network, "external_routing" => routing, "subnet" => "10.20.0.0/16"},
        "public_network"  => {"use_local_firewall" => !private_network},
        "cni"             => {"enabled" => true, "mode" => cni, "encryption" => false},
      },
      "masters_pool"      => {"instance_type" => "cpx22", "instance_count" => 3},
      "worker_node_pools" => [{
        "name"           => "external-workers",
        "instance_type"  => "external",
        "instance_count" => 1,
        "external"       => {"provider" => "generic", "nodes" => [node]},
      }],
    }.to_yaml
  end

  def self.with_loader(yaml = config, &)
    File.tempfile("routing-spec", ".yaml") do |file|
      file.print(yaml)
      file.flush
      yield Configuration::Loader.new(file.path)
    end
  end

  def self.errors(settings)
    errors = [] of String
    Configuration::Validators::ExternalRouting.new(errors, settings).validate
    settings.worker_node_pools.select(&.external?).each do |pool|
      Configuration::Validators::ExternalNodePool.new(errors, pool, settings).validate
    end
    errors
  end

  def self.master
    Hetzner::Instance.new(1, "running", "routing-test-master1", "10.20.0.5", "192.0.2.5")
  end

  class WorkerGenerator < Kubernetes::Script::WorkerGenerator
    private def generate_k3s_token(masters, first_master)
      "synthetic-test-token"
    end
  end

  class MasterGenerator < Kubernetes::Script::MasterGenerator
    private def generate_k3s_token(masters, first_master)
      "synthetic-test-token"
    end
  end

  class KubeconfigManager
    def generate_tls_sans(masters, first_master, load_balancer)
      ""
    end
  end

  class Run < Cluster::Run
    def ssh_target(instance)
      resolve_ssh_for_instance(instance, instance.host_ip_address.not_nil!)
    end
  end

  class RecordingSSH < Util::SSH
    getter commands = [] of String

    def run(instance, port, command, use_ssh_agent, print_output = true, disable_log_prefix = false, capture_output = false)
      @commands << command
      ""
    end
  end

  def self.worker_script(loader)
    pool = loader.settings.worker_node_pools.first
    WorkerGenerator.new(loader, loader.settings).generate_script([master], master, pool, pool.external.try(&.nodes.first?))
  end

  # What the worker script writes into registries.yaml, newline included.
  def self.registries(loader)
    "#{loader.settings.addons.embedded_registry_mirror.private_registry_config.to_s.strip}\n"
  end

  def self.master_script(loader)
    MasterGenerator.new(loader, loader.settings).generate_script(master, [master], master, nil, KubeconfigManager.new)
  end

  # Execute the actual generated shell with an inert installer and synthetic network and systemd
  # commands. Redirect every installer filesystem target into a disposable directory.
  # No real curl, ip, SSH, package installation, k3s or systemctl command is executed.
  # `shell` is the interpreter the generated script is fed to; cloud-init uses sh.
  # `installer_exit` is what the inert installer returns; `agent_state` is what systemctl reports
  # for k3s-agent, one word per `is-active` call in order with the last one repeating ("inactive
  # active": inactive before the installer, active afterwards); `start_exit` is what `systemctl
  # start` returns; `allow_sleep` lets the script's retry loops run (without waiting); `registries`
  # and `unit_present` pre-seed the registries file and the k3s-agent unit of a node that already
  # exists; `extra_stubs` adds shell functions for a script that calls commands the stubs above do not
  # cover (a package manager, for example), and `containerd_template` pre-seeds the containerd config
  # template that the gVisor addon compares against. `apt_source` in the result is the gVisor apt
  # source line the script wrote, if any.
  def self.install(script, host_ips = "192.0.2.10 10.10.0.10", addresses = "2: eth0 inet 192.0.2.10/24\n3: vpn0 inet 10.10.0.10/24\n4: enp7s0 inet 10.20.0.5/32\n", agent_state = "active", installer_exit = 0, allow_sleep = false, start_exit = 0, shell = "bash", registries : String? = nil, unit_present = false, download_fails = false, extra_stubs = "", containerd_template : String? = nil)
    directory = File.tempname("routing-install-spec")
    Dir.mkdir(directory)
    begin
      script = script.gsub("/etc/initialized", "#{directory}/initialized")
        .gsub("/var/lib/rancher/k3s", "#{directory}/k3s-var")
        .gsub("/etc/rancher/k3s", "#{directory}/k3s")
        .gsub("/etc/systemd/system/k3s-agent.service", "#{directory}/k3s-agent.service")
        .gsub("/var/log/hetzner-k3s.log", "#{directory}/install.log")
        .gsub("/usr/local/bin/hetzner-k3s-metadata-guard", "#{directory}/metadata-guard")
        .gsub("/etc/systemd/system/hetzner-k3s-metadata-guard.service", "#{directory}/metadata-guard.service")
        .gsub("/etc/apt/sources.list.d/gvisor.list", "#{directory}/gvisor.list")
      Dir.mkdir("#{directory}/k3s")
      Dir.mkdir_p("#{directory}/k3s-var/agent/etc/containerd")
      File.write("#{directory}/k3s-var/agent/etc/containerd/config.toml.tmpl", containerd_template) if containerd_template
      File.write("#{directory}/k3s/registries.yaml", registries) if registries
      File.write("#{directory}/k3s-agent.service", "") if unit_present
      stubs = <<-'BASH'
        hostname() {
          if [ "$1" = "-I" ]; then printf '%s\n' "$TEST_HOST_IPS"; else echo test-worker; fi
        }
        ip() {
          if [ "$*" = '-o link show' ]; then
            echo '4: enp7s0: <UP> mtu 1450 state UP'
          elif [ "$*" = '-4 -o addr show dev enp7s0' ]; then
            printf '%s\n' "$TEST_ADDRESSES" | grep 'enp7s0 '
          elif [ "$*" = '-4 -o addr show' ]; then
            printf '%s\n' "$TEST_ADDRESSES"
          else
            echo "Unexpected ip command: $*" >&2
            return 1
          fi
        }
        curl() {
          case "$*" in
            *169.254.169.254*) echo 123 ;;
            */gvisor/releases/dists/*) printf '%s' "${TEST_GVISOR_RELEASE_STATUS:-404}" ;;
            *get.k3s.io*)
              if [ "$TEST_DOWNLOAD_FAILS" = true ]; then return 22; fi
              while [ $# -gt 0 ]; do
                [ "$1" = "-o" ] && printf '%s\n' '# inert installer' > "$2"
                shift
              done ;;
            *) echo '# inert installer' ;;
          esac
        }
        sh() { printf '%s\n' "$@" > "$TEST_INSTALL_ARGS"; return "$TEST_INSTALLER_EXIT"; }
        sleep() { if [ "$TEST_ALLOW_SLEEP" = true ]; then :; else echo 'Unexpected retry' >&2; exit 1; fi; }
        systemctl() {
          echo "systemctl $*" >> "$TEST_CALLS"
          case "$1" in
            is-active)
              state=$(head -n 1 "$TEST_AGENT_STATES")
              [ "$(wc -l < "$TEST_AGENT_STATES")" -gt 1 ] && sed -i 1d "$TEST_AGENT_STATES"
              [ "$2" = "--quiet" ] || echo "$state"
              [ "$state" = active ] ;;
            start)
              return "$TEST_START_EXIT" ;;
          esac
        }
        journalctl() { echo "journalctl $*" >> "$TEST_CALLS"; }
        BASH
      output = IO::Memory.new
      args_path = "#{directory}/args"
      calls_path = "#{directory}/calls"
      states_path = "#{directory}/agent_states"
      File.write(states_path, agent_state.split.join("\n") + "\n")
      status = Process.run(shell, ["-c", stubs + "\n" + extra_stubs + "\n" + script],
        env: {"TEST_HOST_IPS" => host_ips, "TEST_ADDRESSES" => addresses, "TEST_INSTALL_ARGS" => args_path,
              "TEST_CALLS" => calls_path, "TEST_AGENT_STATES" => states_path, "TEST_INSTALLER_EXIT" => installer_exit.to_s,
              "TEST_START_EXIT" => start_exit.to_s, "TEST_ALLOW_SLEEP" => allow_sleep.to_s,
              "TEST_DOWNLOAD_FAILS" => download_fails.to_s},
        output: output, error: output)
      args = File.exists?(args_path) ? File.read_lines(args_path) : [] of String
      calls = File.exists?(calls_path) ? File.read_lines(calls_path) : [] of String
      registries_path = "#{directory}/k3s/registries.yaml"
      registries = File.exists?(registries_path) ? File.read(registries_path) : nil
      containerd_template_path = "#{directory}/k3s-var/agent/etc/containerd/config.toml.tmpl"
      written_containerd_template = File.exists?(containerd_template_path) ? File.read(containerd_template_path) : nil
      marker_path = "#{directory}/initialized"
      initialized = File.exists?(marker_path) ? File.read(marker_path) : nil
      apt_source_path = "#{directory}/gvisor.list"
      apt_source = File.exists?(apt_source_path) ? File.read(apt_source_path) : nil
      {success: status.success?, args: args, output: output.to_s, calls: calls, initialized: initialized, registries: registries, containerd_template: written_containerd_template, apt_source: apt_source}
    ensure
      FileUtils.rm_rf(directory)
    end
  end
end
