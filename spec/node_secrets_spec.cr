require "./routing_spec_helper"
require "compress/gzip"
require "../src/kubernetes/local_firewall/setup"
require "../src/kubernetes/metadata_guard"
require "../src/kubernetes/software/metadata_service_policy"
require "../src/configuration/validators/networking_config/metadata_service"
require "../src/hetzner/instance/create"

# No Hetzner token may reach a node: not in cloud-init, not over SSH, not in a file. The local
# firewall learns the node addresses from a ConfigMap the masters publish, and pods cannot read the
# user data from the metadata service. Everything here runs offline; the shell is executed with
# stubbed commands in a temporary directory.

private def public_yaml(config_token : String = "config-token", ips_token : String? = "read-only-token", extra_networking : String = "", cni : String = "cilium")
  yaml = RoutingSpec.config(false, cni: cni).sub(%(hetzner_token: ""), "hetzner_token: #{config_token}")
  yaml = yaml.sub("public_network:\n", "public_network:\n    hetzner_ips_token: \"#{ips_token}\"\n    hetzner_ips_query_server_url: https://ips.example.com\n") if ips_token
  yaml = yaml.sub("networking:\n", "networking:\n#{extra_networking}") unless extra_networking.empty?
  yaml
end

private def with_clean_secrets(&)
  previous = Configuration::SecretEnvironment::KEYS.to_h { |name| {name, ENV[name]?} }
  Configuration::SecretEnvironment::KEYS.each { |name| ENV.delete(name) }
  Configuration::SecretEnvironment.reset
  yield
ensure
  Configuration::SecretEnvironment.reset
  previous.try &.each { |name, value| value.nil? ? ENV.delete(name) : (ENV[name] = value) }
end

private def second_master
  Hetzner::Instance.new(2, "running", "routing-test-master2", "10.20.0.6", "192.0.2.6")
end

private def deployed(yaml : String, master : Bool) : Array(String)
  commands = [] of String
  RoutingSpec.with_loader(yaml) do |loader|
    ssh = RoutingSpec::RecordingSSH.new("/nonexistent/test-key")
    Kubernetes::LocalFirewall::Setup.new(loader.settings, ssh).deploy(RoutingSpec.master, [RoutingSpec.master, second_master], nil, master: master)
    commands = ssh.commands
  end
  commands
end

private def decoded(script : String, path : String) : String
  line = script.lines.find { |l| l.includes?("> #{path}") }
  raise "no write for #{path}" unless line

  Base64.decode_string(line.split("'")[1])
end

private def cloud_init(yaml : String, static_node_ips : Array(String)) : String
  user_data = ""
  RoutingSpec.with_loader(yaml) do |loader|
    user_data = Hetzner::Instance::Create.cloud_init(loader.settings, 22, "default", [] of String, [] of String, [] of String, ["k3s install"], true, static_node_ips)
  end
  user_data
end

private def cloud_init_file(user_data : String, path : String) : String
  lines = user_data.lines
  path_index = lines.index { |line| line.includes?("path: #{path}") }
  raise "no cloud-init entry for #{path}" unless path_index

  content_index = (0..path_index).to_a.reverse.find { |i| lines[i].strip.starts_with?("- content:") }.not_nil!
  inline = lines[content_index].split("content:", 2)[1].strip
  payload = inline == "|" ? lines[(content_index + 1)...path_index].map(&.strip).reject(&.empty?).join : inline

  Compress::Gzip::Reader.open(IO::Memory.new(Base64.decode(payload))) { |gzip| gzip.gets_to_end }
end

# Every file cloud-init writes, decompressed, plus the user data itself.
private def everything_in(user_data : String) : String
  paths = user_data.lines.compact_map { |line| line.strip.lchop?("path: ") }
  ([user_data] + paths.map { |path| cloud_init_file(user_data, path) rescue "" }).join("\n")
end

private def run_bash(script : String, directory : String, env = {} of String => String) : NamedTuple(status: Process::Status, output: String)
  File.write("#{directory}/script.sh", script)
  output = IO::Memory.new
  status = Process.run("bash", ["#{directory}/script.sh"], env, output: output, error: output)
  {status: status, output: output.to_s}
end

private def in_temp_directory(&)
  directory = File.tempname("node-secrets-spec")
  Dir.mkdir(directory)
  begin
    yield directory
  ensure
    FileUtils.rm_rf(directory)
  end
end

private def without_main(script : String, call : String) : String
  lines = script.lines
  index = lines.rindex { |line| line.starts_with?(%(main "$@")) || line.starts_with?(%(if [ "${1:-}" = "once" ])) || line.starts_with?(%(case "${1:-}" in)) }.not_nil!
  lines[0...index].join("\n") + "\n" + call + "\n"
end

private def write_executable(path : String, body : String) : Nil
  File.write(path, "#!/bin/bash\n" + body)
  File.chmod(path, 0o755)
end

describe "the local firewall deployed over SSH" do
  around_each { |example| with_clean_secrets { example.run } }

  it "sends no Hetzner token, removes the old token file and writes the static addresses first" do
    script = deployed(public_yaml, master: false).first

    script.should_not contain("config-token")
    script.should_not contain(Base64.strict_encode("config-token"))
    script.should_not contain(Base64.strict_encode("read-only-token"))
    script.should contain("rm -f /etc/hetzner-k3s/hetzner-ips-token")
    script.index("/etc/hetzner-k3s/static-node-ips").not_nil!.should be < script.index("> /usr/local/bin/firewall.sh").not_nil!
    decoded(script, "/etc/hetzner-k3s/static-node-ips").should eq("192.0.2.5\n192.0.2.6")
  end

  it "renders a firewall script that knows nothing of tokens or the IP query server" do
    rendered = decoded(deployed(public_yaml, master: false).first, "/usr/local/bin/firewall.sh")

    rendered.should_not contain("ips.example.com")
    rendered.should_not contain("Hetzner-Token")
    rendered.should_not contain("curl -")
    rendered.should contain(%(readonly NODE_IPS_CONFIGMAP="hetzner-k3s-node-ips"))
  end

  it "installs the publisher on masters only" do
    master = deployed(public_yaml, master: true)
    worker = deployed(public_yaml, master: false)

    master.first.should contain("> /usr/local/bin/hetzner-k3s-node-ips-publisher")
    master.last.should contain("systemctl restart hetzner-k3s-node-ips-publisher.service")
    decoded(master.first, "/usr/local/bin/hetzner-k3s-node-ips-publisher").should contain(%(readonly CLUSTER_NAME="routing-test"))
    worker.join.should_not contain("node-ips-publisher")
  end

  it "adds the configured trusted networks to the static addresses" do
    yaml = public_yaml.sub("public_network:\n", "public_network:\n    additional_trusted_networks: [\"203.0.113.0/28\"]\n")
    decoded(deployed(yaml, master: false).first, "/etc/hetzner-k3s/static-node-ips").should eq("192.0.2.5\n192.0.2.6\n203.0.113.0/28")
  end

  it "lets every node read the one ConfigMap and nothing else" do
    manifest = Kubernetes::LocalFirewall::Setup.node_ips_reader_manifest
    role = YAML.parse_all(manifest).first

    role["rules"].as_a.size.should eq(1)
    role["rules"][0]["resourceNames"].as_a.map(&.as_s).should eq(["hetzner-k3s-node-ips"])
    role["rules"][0]["verbs"].as_a.map(&.as_s).should eq(["get"])
    YAML.parse_all(manifest).last["subjects"][0]["name"].as_s.should eq("system:nodes")
  end
end

describe "the cloud-init of a server on the public network" do
  around_each { |example| with_clean_secrets { example.run } }

  it "carries no Hetzner token in any file" do
    everything = everything_in(cloud_init(public_yaml, ["192.0.2.5"]))

    everything.should_not contain("config-token")
    everything.should_not contain("read-only-token")
    everything.should_not contain("hetzner-ips-token")
    everything.should_not contain("ips.example.com")
  end

  it "writes the static addresses for the firewall" do
    cloud_init_file(cloud_init(public_yaml, ["192.0.2.5", "192.0.2.6"]), "/etc/hetzner-k3s/static-node-ips").should eq("192.0.2.5\n192.0.2.6")
  end
end

describe "the node address list on a node" do
  # Runs the functions of the real firewall script with the k3s binary, the kubelet kubeconfig, the
  # static file and ipset replaced. `published` is what the ConfigMap holds, nil when unreadable.
  run = ->(published : String?, members : String) do
    result = ""
    in_temp_directory do |directory|
      rendered = ""
      RoutingSpec.with_loader(public_yaml) { |loader| rendered = Kubernetes::LocalFirewall::Setup.render_firewall_script(loader.settings) }
      rendered = rendered.gsub("/usr/local/bin/k3s", "#{directory}/k3s")
        .gsub("/var/lib/rancher/k3s/agent/kubelet.kubeconfig", "#{directory}/kubelet.kubeconfig")
        .gsub("/etc/hetzner-k3s/static-node-ips", "#{directory}/static")
      File.write("#{directory}/kubelet.kubeconfig", "")
      File.write("#{directory}/static", "192.0.2.5\n")
      if published
        write_executable("#{directory}/k3s", %(echo "$*" >> "#{directory}/k3s-calls"\nprintf '%s' "#{published}"\n))
      else
        write_executable("#{directory}/k3s", "exit 1\n")
      end
      stubs = <<-BASH
        ipset() {
          if [ "$*" = "list -n" ]; then echo nodes; else printf 'Name: nodes\\nMembers:\\n%s\\n' "#{members}"; fi
        }
        BASH
      output = run_bash(stubs + "\n" + without_main(rendered, "desired_node_ips"), directory)
      output[:status].success?.should be_true
      result = output[:output]
      if published
        File.read("#{directory}/k3s-calls").should contain("--kubeconfig #{directory}/kubelet.kubeconfig")
        File.read("#{directory}/k3s-calls").should contain("get configmap hetzner-k3s-node-ips")
      end
    end
    result.split
  end

  it "is the published list plus the static addresses, and drops what is no longer listed" do
    run.call("203.0.113.10\n203.0.113.11", "198.51.100.9/32").should eq(["192.0.2.5/32", "203.0.113.10/32", "203.0.113.11/32"])
  end

  it "keeps every current member when the list cannot be read" do
    run.call(nil, "198.51.100.9/32").should eq(["192.0.2.5/32", "198.51.100.9/32"])
  end

  it "keeps every current member when the list is empty" do
    run.call("", "198.51.100.9/32").should eq(["192.0.2.5/32", "198.51.100.9/32"])
  end
end

describe "the node address publisher" do
  token = "secret-hcloud-token"

  # A Hetzner API and a cluster in miniature: two servers of the cluster, one autoscaled server of
  # its node group, one load balancer in front of a cluster server and one in front of somebody
  # else's server; three nodes, one of them NotReady.
  run = ->(call : String, whoami : String, current : String) do
    result = {output: "", applied: "", curl_args: "", headers: ""}
    in_temp_directory do |directory|
      rendered = Crinja.render(Kubernetes::LocalFirewall::Setup::PUBLISHER_SCRIPT, {cluster_name: "c1", node_groups: "c1-auto c1-gpu"})
        .gsub("/usr/local/bin/k3s", "#{directory}/k3s")
        .gsub("/etc/rancher/k3s/k3s.yaml", "#{directory}/admin.kubeconfig")
        .gsub("/var/lib/rancher/k3s/agent/kubelet.kubeconfig", "#{directory}/kubelet.kubeconfig")

      servers = {servers: [{id: 1, labels: {role: "master"}, public_net: {ipv4: {ip: "198.51.100.1"}}},
                           {id: 2, labels: {role: "worker"}, public_net: {ipv4: {ip: "198.51.100.2"}}}],
                 meta: {pagination: {next_page: nil}}}.to_json
      group = {servers: [{id: 3, labels: {"hcloud/node-group" => "c1-auto"}, public_net: {ipv4: {ip: "198.51.100.3"}}}],
               meta:    {pagination: {next_page: nil}}}.to_json
      load_balancers = {load_balancers: [
        {public_net: {ipv4: {ip: "198.51.100.50"}}, targets: [{type: "server", server: {id: 2}}]},
        {public_net: {ipv4: {ip: "198.51.100.60"}}, targets: [{type: "label_selector", label_selector: {selector: "cluster=c1,role=master"}}]},
        {public_net: {ipv4: {ip: "203.0.113.99"}}, targets: [{type: "server", server: {id: 77}}]},
      ], meta: {pagination: {next_page: nil}}}.to_json
      nodes = {items: [
        {status: {conditions: [{type: "Ready", status: "True"}], addresses: [{type: "ExternalIP", address: "198.51.100.1"}, {type: "Hostname", address: "m1"}]}},
        {status: {conditions: [{type: "Ready", status: "True"}], addresses: [{type: "InternalIP", address: "198.51.100.20"}]}},
        {status: {conditions: [{type: "Ready", status: "False"}], addresses: [{type: "ExternalIP", address: "203.0.113.66"}]}},
      ]}.to_json

      File.write("#{directory}/servers.json", servers)
      File.write("#{directory}/group.json", group)
      File.write("#{directory}/lbs.json", load_balancers)
      File.write("#{directory}/nodes.json", nodes)
      File.write("#{directory}/current", current)

      write_executable("#{directory}/k3s", <<-BASH)
        d=#{directory}
        case "$*" in
          *"auth whoami"*) echo "system:node:#{whoami}" ;;
          *"get nodes -l node-role.kubernetes.io/control-plane=true"*) printf 'm1 True\\nm2 True\\nm0 False\\n' ;;
          *"get secret hcloud"*) printf '%s' "$(printf '%s' '#{token}' | base64)" ;;
          *"get nodes -o json"*) cat "$d/nodes.json" ;;
          *"get configmap hetzner-k3s-node-ips"*) cat "$d/current" ;;
          *"create configmap"*) cat ;;
          *"apply -f -"*) cat > "$d/applied" ;;
          *) echo "unexpected k3s $*" >&2; exit 1 ;;
        esac
        BASH

      stubs = <<-BASH
        curl() {
          echo "$*" >> "#{directory}/curl-args"
          cat >> "#{directory}/headers"
          case "$*" in
            *servers*node-group*) cat "#{directory}/group.json" ;;
            *servers*) cat "#{directory}/servers.json" ;;
            *load_balancers*) cat "#{directory}/lbs.json" ;;
          esac
        }
        BASH

      output = run_bash(stubs + "\n" + without_main(rendered, call), directory)
      read = ->(name : String) { File.exists?("#{directory}/#{name}") ? File.read("#{directory}/#{name}") : "" }
      result = {output: output[:output] + (output[:status].success? ? "" : "\nexit=#{output[:status].exit_code}"),
                applied: read.call("applied"), curl_args: read.call("curl-args"), headers: read.call("headers")}
    end
    result
  end

  it "publishes the cluster's servers, its load balancers and its Ready nodes, and nothing else" do
    result = run.call("run_once", "m1", "")

    result[:output].should contain("Published 6 node addresses")
    published = result[:applied]
    %w(198.51.100.1 198.51.100.2 198.51.100.3 198.51.100.20 198.51.100.50 198.51.100.60).each { |ip| published.should contain(ip) }
    published.should_not contain("203.0.113.99")
    published.should_not contain("203.0.113.66")
  end

  it "lists the cluster's servers and its node groups by label" do
    args = run.call("run_once", "m1", "")[:curl_args]

    args.should contain("label_selector=cluster%3Dc1")
    args.should contain("label_selector=hcloud%2Fnode-group%20in%20%28c1-auto%2Cc1-gpu%29")
  end

  it "hands the token to curl on stdin, never on the command line" do
    result = run.call("run_once", "m1", "")

    result[:headers].should contain("Authorization: Bearer #{token}")
    result[:curl_args].should_not contain(token)
    result[:applied].should_not contain(token)
    result[:output].should_not contain(token)
  end

  it "writes nothing when the list has not changed" do
    current = "198.51.100.1\n198.51.100.2\n198.51.100.20\n198.51.100.3\n198.51.100.50\n198.51.100.60"
    result = run.call("run_once", "m1", current)

    result[:applied].should eq("")
    result[:output].should_not contain("Published")
  end

  it "runs on the first Ready master only" do
    run.call(%(is_leader && echo leader || echo follower), "m1", "")[:output].should contain("leader")
    run.call(%(is_leader && echo leader || echo follower), "m2", "")[:output].should contain("follower")
  end
end

describe Kubernetes::MetadataGuard do
  around_each { |example| with_clean_secrets { example.run } }

  it "is installed by the master and the worker scripts by default" do
    RoutingSpec.with_loader(public_yaml) do |loader|
      loader.settings.networking.restrict_metadata_service.should be_true
      RoutingSpec.master_script(loader).should contain("HETZNER_K3S_METADATA_GUARD")
      RoutingSpec.worker_script(loader).should contain("HETZNER_K3S_METADATA_GUARD")
    end
  end

  it "is removed again when restrict_metadata_service is off" do
    RoutingSpec.with_loader(public_yaml(extra_networking: "  restrict_metadata_service: false\n")) do |loader|
      script = RoutingSpec.worker_script(loader)
      script.should_not contain("HETZNER_K3S_METADATA_GUARD")
      script.should contain("systemctl disable --now hetzner-k3s-metadata-guard.service")
    end
  end

  it "filters pod traffic on the node with Flannel only" do
    RoutingSpec.with_loader(public_yaml(cni: "flannel")) { |loader| Kubernetes::MetadataGuard.filter_pod_traffic?(loader.settings).should be_true }
    RoutingSpec.with_loader(public_yaml(cni: "cilium")) { |loader| Kubernetes::MetadataGuard.filter_pod_traffic?(loader.settings).should be_false }
  end

  it "is written and started by the worker install script" do
    RoutingSpec.with_loader(RoutingSpec.config(private_network: false, routing: false)) do |loader|
      result = RoutingSpec.install(RoutingSpec.worker_script(loader), allow_sleep: true)

      result[:success].should be_true
      result[:calls].should contain("systemctl enable hetzner-k3s-metadata-guard.service")
      result[:calls].should contain("systemctl restart hetzner-k3s-metadata-guard.service")
    end
  end

  it "rejects non-root processes and lets only the hcloud-csi pods of the node through" do
    in_temp_directory do |directory|
      rendered = ""
      RoutingSpec.with_loader(public_yaml(cni: "flannel")) { |loader| rendered = Kubernetes::MetadataGuard.render_script(loader.settings) }
      rendered = rendered.gsub("/usr/local/bin/k3s", "#{directory}/k3s")
        .gsub("/var/lib/rancher/k3s/agent/kubelet.kubeconfig", "#{directory}/kubelet.kubeconfig")
      File.write("#{directory}/kubelet.kubeconfig", "")
      write_executable("#{directory}/k3s", <<-BASH)
        case "$*" in
          *"auth whoami"*) echo "system:node:w1" ;;
          *"get pods"*) echo "$*" > "#{directory}/pods-call"; printf '10.244.1.5\\n' ;;
        esac
        BASH
      stubs = <<-BASH
        iptables() {
          shift
          echo "$*" >> "#{directory}/iptables"
          case "$*" in
            "-S OUTPUT"|"-t raw -S PREROUTING") echo "-P X ACCEPT" ;;
            "-C "*|*" -C "*|"-D "*|*" -D "*) return 1 ;;
          esac
        }
        BASH

      output = run_bash(stubs + "\n" + without_main(rendered, "ensure_host_rule; update_pod_rules"), directory)
      output[:status].success?.should be_true

      calls = File.read_lines("#{directory}/iptables")
      calls.should contain("-I OUTPUT 1 -d 169.254.169.254/32 -m owner ! --uid-owner 0 -j REJECT --reject-with icmp-port-unreachable")
      calls.should contain("-t raw -I PREROUTING 1 -d 169.254.169.254/32 -j HETZNER-K3S-METADATA")
      allow = calls.index("-t raw -A HETZNER-K3S-METADATA -s 10.244.1.5/32 -j RETURN").not_nil!
      drop = calls.index("-t raw -A HETZNER-K3S-METADATA -s 10.244.0.0/16 -j DROP").not_nil!
      allow.should be < drop
      File.read("#{directory}/pods-call").should contain("spec.nodeName=w1")
      File.read("#{directory}/pods-call").should contain("app.kubernetes.io/name=hcloud-csi")
      File.read("#{directory}/pods-call").should contain("-n kube-system")
    end
  end
end

describe Kubernetes::Software::MetadataServicePolicy do
  it "denies the metadata service to every pod but the CSI driver's, and nothing else" do
    policies = YAML.parse_all(Kubernetes::Software::MetadataServicePolicy.manifest)
    policies.size.should eq(2)

    policies.each do |policy|
      policy["kind"].as_s.should eq("CiliumClusterwideNetworkPolicy")
      policy["spec"]["enableDefaultDeny"]["egress"].as_bool.should be_false
      policy["spec"]["enableDefaultDeny"]["ingress"].as_bool.should be_false
      policy["spec"]["egressDeny"].as_a.size.should eq(1)
      policy["spec"]["egressDeny"][0]["toCIDR"].as_a.map(&.as_s).should eq(["169.254.169.254/32"])
      policy["spec"]["egress"]?.should be_nil
    end

    policies[0]["spec"]["endpointSelector"]["matchExpressions"][0]["values"].as_a.map(&.as_s).should eq(["kube-system"])
    policies[1]["spec"]["endpointSelector"]["matchLabels"]["k8s:io.kubernetes.pod.namespace"].as_s.should eq("kube-system")
    policies[1]["spec"]["endpointSelector"]["matchExpressions"][0]["values"].as_a.map(&.as_s).should eq(["hcloud-csi"])
  end
end

describe Configuration::Validators::NetworkingConfig::MetadataService do
  errors_for = ->(chart_version : String, restrict : Bool) do
    yaml = RoutingSpec.config(cni: "cilium")
      .sub("encryption: false\n", "encryption: false\n    cilium:\n      chart_version: #{chart_version}\n")
      .sub("networking:\n", "networking:\n  restrict_metadata_service: #{restrict}\n")
    errors = [] of String
    Configuration::Validators::NetworkingConfig::MetadataService.new(errors, Configuration::Main.from_yaml(yaml).networking).validate
    errors
  end

  it "wants Cilium 1.16 or newer for the policy" do
    errors_for.call("v1.15.9", true).join.should contain("needs Cilium 1.16 or newer")
    errors_for.call("v1.16.0", true).should be_empty
    errors_for.call("v1.17.2", true).should be_empty
  end

  it "says nothing when the restriction is off" do
    errors_for.call("v1.15.9", false).should be_empty
  end
end

describe "the remote side of an SSH command" do
  it "reads the command from stdin, keeps its exit status and leaves no file behind" do
    in_temp_directory do |directory|
      Dir.mkdir("#{directory}/tmp")
      output = IO::Memory.new
      status = Process.run("sh", ["-c", Util::SSH::REMOTE_RUNNER],
        env: {"TMPDIR" => "#{directory}/tmp", "SHELL" => "/bin/sh"},
        input: IO::Memory.new("echo from-script\nif read line; then echo read-stdin; fi\nexit 7\n"),
        output: output, error: output)

      status.exit_code.should eq(7)
      output.to_s.should contain("from-script")
      output.to_s.should_not contain("read-stdin")
      Dir.children("#{directory}/tmp").should be_empty
    end
  end

  it "is the only command on the ssh command line" do
    Util::SSH::REMOTE_RUNNER.should_not contain("k3s")
    Util::SSH::REMOTE_RUNNER.should contain(%(cat > "$f"))
  end
end
