require "./routing_spec_helper"
require "compress/gzip"
require "../src/kubernetes/local_firewall/setup"
require "../src/kubernetes/metadata_guard"
require "../src/kubernetes/software/metadata_service_policy"
require "../src/configuration/validators/networking_config/metadata_service"
require "../src/hetzner/instance/create"
require "../src/kubernetes/installer"
require "../src/kubernetes/control_plane/setup"
require "../src/kubernetes/software/hetzner/cloud_controller_manager"
require "../src/configuration/validators/networking"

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

  it "stops the services of earlier firewall versions and deletes their unit files" do
    in_temp_directory do |directory|
      units = "#{directory}/units"
      Dir.mkdir(units)
      legacy = %w[firewall_updater iptables_restore ipset_restore firewall-updater]
      (legacy + %w[firewall k3s-agent]).each { |name| File.write("#{units}/#{name}.service", "[Service]\n") }
      File.write("#{units}/firewall_updater.service", %([Service]\nEnvironment="TOKEN=old-token"\n))

      script = deployed(public_yaml, master: false).last
      cleanup = script[0...script.index("# Remove old firewall scripts").not_nil!].gsub("/etc/systemd/system/", "#{units}/")
      stubs = <<-BASH
        systemctl() {
          echo "$*" >> "#{directory}/systemctl"
          if [ "$1" = "list-unit-files" ]; then ls "#{units}"; fi
        }
        BASH
      run_bash(stubs + "\n" + cleanup, directory)[:status].success?.should be_true

      Dir.children(units).sort.should eq(["firewall.service", "k3s-agent.service"])
      calls = File.read("#{directory}/systemctl")
      legacy.each do |name|
        calls.should contain("stop #{name}.service")
        calls.should contain("disable #{name}.service")
      end
    end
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
        File.write("#{directory}/configmap.json", {metadata: {name: "hetzner-k3s-node-ips"}, data: {ips: published}}.to_json)
        write_executable("#{directory}/k3s", %(echo "$*" >> "#{directory}/k3s-calls"\ncat "#{directory}/configmap.json"\n))
      else
        write_executable("#{directory}/k3s", "exit 1\n")
      end
      # A bare `ipset list -n` fails, as it does when grep closes the pipe early on a host with many
      # sets: the set has to be asked for by name.
      stubs = <<-BASH
        ipset() {
          case "$*" in
            "list -n nodes") echo nodes ;;
            "list nodes") printf 'Name: nodes\\nMembers:\\n%s\\n' "#{members}" ;;
            *) return 1 ;;
          esac
        }
        BASH
      output = run_bash(stubs + "\n" + without_main(rendered, "desired_node_ips"), directory)
      output[:status].success?.should be_true
      result = output[:output]
      if published
        File.read("#{directory}/k3s-calls").should contain("--kubeconfig #{directory}/kubelet.kubeconfig")
        # Read by its path, so kubectl sends no discovery requests first.
        File.read("#{directory}/k3s-calls").should contain("get --raw /api/v1/namespaces/kube-system/configmaps/hetzner-k3s-node-ips")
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

PUBLISHER_TOKEN = "secret-hcloud-token"

private def publisher_run(call : String, whoami : String, current : String, scenario : String = "normal")
  token = PUBLISHER_TOKEN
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

    case scenario
    when "paged"
      # A first page of 50 servers padded the way the API embeds the server type and the image,
      # about 150 KiB in total, so that no page or accumulated list fits in one argument.
      padding = "x" * 3000
      page_one = (1..50).map { |n| {id: 100 + n, server_type: {prices: padding}, public_net: {ipv4: {ip: "198.51.101.#{n}"}}} }
      servers = {servers: page_one, meta: {pagination: {next_page: 2}}}.to_json
      File.write("#{directory}/servers2.json", {servers: [{id: 200, server_type: {prices: padding}, public_net: {ipv4: {ip: "198.51.100.77"}}}],
                                                meta:    {pagination: {next_page: nil}}}.to_json)
    when "empty"
      servers = {servers: [] of String, meta: {pagination: {next_page: nil}}}.to_json
      group = servers
      load_balancers = {load_balancers: [] of String, meta: {pagination: {next_page: nil}}}.to_json
      nodes = {items: [{status: {conditions: [{type: "Ready", status: "False"}], addresses: [{type: "ExternalIP", address: "203.0.113.66"}]}}]}.to_json
    end

    File.write("#{directory}/servers.json", servers)
    File.write("#{directory}/group.json", group)
    # Without the file the stubbed curl fails for the load balancers, and only for them.
    File.write("#{directory}/lbs.json", load_balancers) unless scenario == "load_balancers_down"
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
          *servers*page=2*) cat "#{directory}/servers2.json" ;;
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

describe "the node address publisher" do
  token = PUBLISHER_TOKEN

  # A Hetzner API and a cluster in miniature: two servers of the cluster, one autoscaled server of
  # its node group, one load balancer in front of a cluster server and one in front of somebody
  # else's server; three nodes, one of them NotReady.

  it "publishes the cluster's servers, its load balancers and its Ready nodes, and nothing else" do
    result = publisher_run("run_once", "m1", "")

    result[:output].should contain("Published 6 node addresses")
    published = result[:applied]
    %w(198.51.100.1 198.51.100.2 198.51.100.3 198.51.100.20 198.51.100.50 198.51.100.60).each { |ip| published.should contain(ip) }
    published.should_not contain("203.0.113.99")
    published.should_not contain("203.0.113.66")
  end

  it "lists the cluster's servers and its node groups by label" do
    args = publisher_run("run_once", "m1", "")[:curl_args]

    args.should contain("label_selector=cluster%3Dc1")
    args.should contain("label_selector=hcloud%2Fnode-group%20in%20%28c1-auto%2Cc1-gpu%29")
  end

  it "hands the token to curl on stdin, never on the command line" do
    result = publisher_run("run_once", "m1", "")

    result[:headers].should contain("Authorization: Bearer #{token}")
    result[:curl_args].should_not contain(token)
    result[:applied].should_not contain(token)
    result[:output].should_not contain(token)
  end

  it "writes nothing when the list has not changed" do
    current = "198.51.100.1\n198.51.100.2\n198.51.100.20\n198.51.100.3\n198.51.100.50\n198.51.100.60"
    result = publisher_run("run_once", "m1", current)

    result[:applied].should eq("")
    result[:output].should_not contain("Published")
  end

  it "runs on the first Ready master only" do
    publisher_run(%(is_leader && echo leader || echo follower), "m1", "")[:output].should contain("leader")
    publisher_run(%(is_leader && echo leader || echo follower), "m2", "")[:output].should contain("follower")
  end

  it "reads every page of a list too large for one command line argument" do
    result = publisher_run("run_once && echo \"pages=$SERVER_PAGES lists=$SERVER_LISTS next=$(next_interval)\"", "m1", "", "paged")

    result[:output].should contain("Published")
    result[:applied].should contain("198.51.100.77")
    result[:applied].should contain("198.51.101.50")
    result[:curl_args].should contain("page=2")
    # Two pages of the cluster list and one of the node groups: the next run waits two intervals.
    result[:output].should contain("pages=3 lists=2 next=60")
  end

  it "waits one interval after a run that needed one page per list" do
    publisher_run("run_once && next_interval", "m1", "")[:output].should contain("\n30")
  end

  it "carries over the published addresses if the load balancers cannot be listed and none are known yet" do
    result = publisher_run("run_once; echo \"status=$?\"", "m1", "198.51.100.1\n198.51.100.50", "load_balancers_down")

    result[:output].should contain("none are known yet, carrying over the published addresses")
    result[:output].should contain("status=0")
    # The load balancer in the published list stays, and the servers of this run are added.
    result[:applied].should contain("198.51.100.50")
    result[:applied].should contain("198.51.100.3")
  end

  it "reuses the load balancers it knows if a later listing fails, and carries nothing over" do
    result = publisher_run("LOAD_BALANCERS_KNOWN=true; LOAD_BALANCER_IPS=198.51.100.50; run_once", "m1", "203.0.113.200", "load_balancers_down")

    result[:output].should contain("reusing the last known addresses")
    result[:applied].should contain("198.51.100.50")
    result[:applied].should contain("198.51.100.2")
    result[:applied].should_not contain("203.0.113.200")
  end

  it "publishes nothing when the cluster has no server, load balancer or Ready node" do
    result = publisher_run("run_once", "m1", "198.51.100.1", "empty")

    result[:applied].should eq("")
    result[:output].should contain("The computed list is empty, keeping the current one")
  end
end

# Runs functions of the real guard script against an iptables that keeps its state in files: the
# OUTPUT rules, the PREROUTING jumps and the HETZNER-K3S-METADATA chain. `k3s: false` leaves the
# k3s binary out, `whoami: false` makes `kubectl auth whoami` fail as on Kubernetes before 1.28.
private def guard_run(call : String, csi_pod : String = "10.244.1.5", k3s : Bool = true, whoami : Bool = true,
                      cluster_cidr : String? = nil, restore_fails : Bool = false)
  result = {status: Process::Status.new(0), output: "", calls: [] of String, output_rules: [] of String, prerouting: [] of String,
            chain: [] of String, restore_input: "", pods_call: "", whoami_calls: 0, openssl_call: ""}
  in_temp_directory do |directory|
    rendered = ""
    RoutingSpec.with_loader(public_yaml(cni: "flannel")) { |loader| rendered = Kubernetes::MetadataGuard.render_script(loader.settings) }
    rendered = rendered.gsub("/usr/local/bin/k3s", "#{directory}/k3s")
      .gsub("/var/lib/rancher/k3s/agent/kubelet.kubeconfig", "#{directory}/kubelet.kubeconfig")
    if cluster_cidr
      rendered.should contain(%(readonly CLUSTER_CIDR="10.244.0.0/16"))
      rendered = rendered.sub(%(readonly CLUSTER_CIDR="10.244.0.0/16"), %(readonly CLUSTER_CIDR="#{cluster_cidr}"))
    end
    File.write("#{directory}/kubelet.kubeconfig", "")
    File.write("#{directory}/restore-fails", "") if restore_fails
    if k3s
      write_executable("#{directory}/k3s", <<-BASH)
        case "$*" in
          *"auth whoami"*) echo x >> "#{directory}/whoami-calls"; #{whoami ? %(echo "system:node:w1") : "exit 1"} ;;
          *"get --raw"*) echo "$*" > "#{directory}/pods-call"; printf '{"items":[{"status":{"podIP":"#{csi_pod}","podIPs":[{"ip":"#{csi_pod}"}]}}]}' ;;
          *) exit 1 ;;
        esac
        BASH
    end

    stubs = <<-BASH
      GUARD_SPEC=#{directory}
      iptables() {
        [ "$1" = "-w" ] && shift
        local args="$*"
        echo "$args" >> "$GUARD_SPEC/calls"
        case "$args" in
          "-C OUTPUT "*) grep -qxF -- "${args#-C OUTPUT }" "$GUARD_SPEC/output" 2>/dev/null ;;
          "-I OUTPUT 1 "*) echo "${args#-I OUTPUT 1 }" >> "$GUARD_SPEC/output" ;;
          "-t raw -C PREROUTING "*) grep -qxF -- "${args#-t raw -C PREROUTING }" "$GUARD_SPEC/prerouting" 2>/dev/null ;;
          "-t raw -I PREROUTING 1 "*) echo "${args#-t raw -I PREROUTING 1 }" >> "$GUARD_SPEC/prerouting" ;;
          "-t raw -S HETZNER-K3S-METADATA") [ -f "$GUARD_SPEC/chain" ] || return 1; echo "-N HETZNER-K3S-METADATA"; cat "$GUARD_SPEC/chain" ;;
          *) return 1 ;;
        esac
      }
      iptables-restore() {
        echo "restore $*" >> "$GUARD_SPEC/calls"
        cat > "$GUARD_SPEC/restore-input"
        [ -f "$GUARD_SPEC/restore-fails" ] && return 1
        grep '^-A HETZNER-K3S-METADATA ' "$GUARD_SPEC/restore-input" > "$GUARD_SPEC/chain"
        return 0
      }
      openssl() {
        echo "$*" > "$GUARD_SPEC/openssl-call"
        printf 'subject=\\n    commonName                = system:node:w2\\n'
      }
      BASH

    output = run_bash(stubs + "\n" + without_main(rendered, call), directory)
    read = ->(name : String) { File.exists?("#{directory}/#{name}") ? File.read("#{directory}/#{name}") : "" }
    lines = ->(name : String) { read.call(name).lines.reject(&.empty?) }
    result = {status: output[:status], output: output[:output], calls: lines.call("calls"), output_rules: lines.call("output"),
              prerouting: lines.call("prerouting"), chain: lines.call("chain"), restore_input: read.call("restore-input"),
              pods_call: read.call("pods-call"), whoami_calls: lines.call("whoami-calls").size, openssl_call: read.call("openssl-call")}
  end
  result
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
    result = guard_run("ensure_host_rule && update_pod_rules && ensure_host_rule && update_pod_rules")

    result[:status].success?.should be_true
    result[:output_rules].should eq(["-d 169.254.169.254/32 -m owner ! --uid-owner 0 -j REJECT --reject-with icmp-port-unreachable"])
    result[:chain].should eq(["-A HETZNER-K3S-METADATA -s 10.244.1.5/32 -j RETURN", "-A HETZNER-K3S-METADATA -s 10.244.0.0/16 -j DROP"])
    result[:prerouting].should eq(["-d 169.254.169.254/32 -j HETZNER-K3S-METADATA"])
    result[:pods_call].should contain("/api/v1/namespaces/kube-system/pods?")
    result[:pods_call].should contain("fieldSelector=spec.nodeName%3Dw1")
    result[:pods_call].should contain("labelSelector=app.kubernetes.io%2Fname%3Dhcloud-csi")
    # Answered from the API server's cache, also before Kubernetes 1.31.
    result[:pods_call].should contain("resourceVersion=0")
  end

  it "writes the chain in one transaction, before the jump to it" do
    result = guard_run("update_pod_rules")

    result[:restore_input].should eq("*raw\n:HETZNER-K3S-METADATA - [0:0]\n-A HETZNER-K3S-METADATA -s 10.244.1.5/32 -j RETURN\n-A HETZNER-K3S-METADATA -s 10.244.0.0/16 -j DROP\nCOMMIT\n")
    result[:calls].should_not contain("-t raw -F HETZNER-K3S-METADATA")
    result[:calls].count { |call| call.includes?(" -A HETZNER-K3S-METADATA") }.should eq(0)
    restore = result[:calls].index("restore -w --noflush").not_nil!
    jump = result[:calls].index("-t raw -I PREROUTING 1 -d 169.254.169.254/32 -j HETZNER-K3S-METADATA").not_nil!
    restore.should be < jump
  end

  it "rebuilds a chain that something else rewrote, such as an iptables restore" do
    stale = %(printf '%s\\n' '-A HETZNER-K3S-METADATA -s 10.244.1.5/32 -j RETURN' '-A HETZNER-K3S-METADATA -s 10.244.0.0/16 -j DROP' > "$GUARD_SPEC/chain")
    result = guard_run(%(update_pod_rules && #{stale} && update_pod_rules), csi_pod: "10.244.1.9")

    result[:chain].should eq(["-A HETZNER-K3S-METADATA -s 10.244.1.9/32 -j RETURN", "-A HETZNER-K3S-METADATA -s 10.244.0.0/16 -j DROP"])
    result[:calls].count("restore -w --noflush").should eq(2)
  end

  it "blocks pod traffic before k3s answers" do
    result = guard_run("update_pod_rules", k3s: false)

    result[:status].success?.should be_true
    result[:chain].should eq(["-A HETZNER-K3S-METADATA -s 10.244.0.0/16 -j DROP"])
    result[:prerouting].should eq(["-d 169.254.169.254/32 -j HETZNER-K3S-METADATA"])
  end

  it "drops the IPv4 pod network of a dual-stack cluster_cidr" do
    result = guard_run("update_pod_rules", cluster_cidr: "10.244.0.0/16,fd00:10:244::/56")

    result[:chain].should eq(["-A HETZNER-K3S-METADATA -s 10.244.1.5/32 -j RETURN", "-A HETZNER-K3S-METADATA -s 10.244.0.0/16 -j DROP"])
  end

  it "says the pod traffic is blocked only once the chain is written" do
    result = guard_run("update_pod_rules", restore_fails: true)

    result[:status].success?.should be_false
    result[:output].should_not contain("pod traffic blocked")
  end

  it "asks for the node name once" do
    result = guard_run("update_pod_rules && update_pod_rules && update_pod_rules")

    result[:whoami_calls].should eq(1)
  end

  it "takes the node name from the kubelet certificate when auth whoami is not available" do
    result = guard_run("update_pod_rules", whoami: false)

    result[:pods_call].should contain("spec.nodeName%3Dw2")
    result[:openssl_call].should contain("-in /var/lib/rancher/k3s/agent/client-kubelet.crt")
    result[:chain].first.should eq("-A HETZNER-K3S-METADATA -s 10.244.1.5/32 -j RETURN")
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

# Runs the real runner with `sh -c`, the way sshd starts it with a POSIX login shell.
private def run_remote_runner(input : String, directory : String, path : String? = nil)
  Dir.mkdir_p("#{directory}/tmp")
  output = IO::Memory.new
  env = {"TMPDIR" => "#{directory}/tmp", "SHELL" => "/bin/sh"}
  env["PATH"] = path if path
  status = Process.run("sh", ["-c", Util::SSH::REMOTE_RUNNER], env: env, input: IO::Memory.new(input), output: output, error: output)
  {status: status, output: output.to_s}
end

describe "the remote side of an SSH command" do
  it "reads the command from stdin, keeps its exit status and leaves no file behind" do
    in_temp_directory do |directory|
      result = run_remote_runner(Util::SSH.remote_payload("echo from-script\nif read line; then echo read-stdin; fi\nexit 7"), directory)

      result[:status].exit_code.should eq(7)
      result[:output].should contain("from-script")
      result[:output].should_not contain("read-stdin")
      Dir.children("#{directory}/tmp").should be_empty
    end
  end

  it "runs nothing when the command arrived without its last line" do
    in_temp_directory do |directory|
      payload = Util::SSH.remote_payload("echo step 1\necho step 2")
      result = run_remote_runner(payload.lines(chomp: false)[0..-2].join, directory)

      result[:status].exit_code.should eq(1)
      result[:output].should_not contain("step 1")
      result[:output].should contain("did not arrive whole")
      Dir.children("#{directory}/tmp").should be_empty
    end
  end

  it "runs nothing when the command could not be written whole" do
    in_temp_directory do |directory|
      # A cat that stops part way, as on a full disk.
      Dir.mkdir("#{directory}/bin")
      write_executable("#{directory}/bin/cat", "head -c 12\necho 'No space left on device' >&2\nexit 1\n")
      result = run_remote_runner(Util::SSH.remote_payload("echo step 1\necho step 2"), directory, "#{directory}/bin:#{ENV["PATH"]}")

      result[:status].exit_code.should eq(1)
      result[:output].should_not contain("step 1")
      Dir.children("#{directory}/tmp").should be_empty
    end
  end
end

describe Util::SSH do
  it "sends the command on stdin and keeps it off the ssh command line" do
    in_temp_directory do |directory|
      Dir.mkdir("#{directory}/bin")
      Dir.mkdir("#{directory}/tmp")
      # An ssh that records its arguments and stdin, then runs its last argument as the remote
      # login shell would.
      write_executable("#{directory}/bin/ssh", <<-BASH)
        printf '%s\\n' "$@" > "#{directory}/ssh-args"
        tee "#{directory}/ssh-stdin" | TMPDIR="#{directory}/tmp" SHELL=/bin/sh sh -c "${@: -1}"
        BASH
      previous_path = ENV["PATH"]
      ENV["PATH"] = "#{directory}/bin:#{previous_path}"
      begin
        output = Util::SSH.new("/nonexistent/test-key").run(RoutingSpec.master, 22, "echo ran-with-secret-k3s-token", false, capture_output: true)
      ensure
        ENV["PATH"] = previous_path
      end

      output.should eq("ran-with-secret-k3s-token")
      File.read("#{directory}/ssh-args").should_not contain("secret-k3s-token")
      File.read("#{directory}/ssh-args").lines.last.should eq(Util::SSH::REMOTE_RUNNER)
      File.read("#{directory}/ssh-stdin").should eq(Util::SSH.remote_payload("echo ran-with-secret-k3s-token"))
    end
  end
end

describe "the local firewall's saved state" do
  it "saves its own ipsets and its filter rules, and nothing of the metadata guard or of k3s" do
    in_temp_directory do |directory|
      rendered = ""
      RoutingSpec.with_loader(public_yaml) { |loader| rendered = Kubernetes::LocalFirewall::Setup.render_firewall_script(loader.settings) }
      rendered = rendered.gsub("/etc/iptables/", "#{directory}/")
      stubs = <<-BASH
        ipset() {
          echo "ipset $*" >> "#{directory}/calls"
          if [ "$1" = "save" ]; then
            if [ -n "${2:-}" ]; then echo "create $2 hash:net family inet"; else echo "create KUBE-SRC-POLICY hash:ip"; fi
          fi
        }
        iptables() { :; }
        iptables-save() { echo "iptables-save $*" >> "#{directory}/calls"; }
        BASH

      output = run_bash(stubs + "\n" + without_main(rendered, "save_ipsets && write_rules_file && restore_ipsets"), directory)
      output[:status].success?.should be_true

      File.read_lines("#{directory}/ipsets.v4").should eq([
        "create nodes hash:net family inet",
        "create allowed_networks_ssh hash:net family inet",
        "create allowed_networks_k8s_api hash:net family inet",
        "create external_nodes hash:net family inet",
      ])
      rules = File.read_lines("#{directory}/rules.v4")
      rules.first(6).should eq(["*filter", ":INPUT DROP [0:0]", ":FORWARD ACCEPT [0:0]", ":OUTPUT ACCEPT [0:0]",
                                ":HETZNER-K3S-INPUT - [0:0]", "-A INPUT -j HETZNER-K3S-INPUT"])
      rules.should contain("-A HETZNER-K3S-INPUT -m set --match-set nodes src -j ACCEPT")
      rules.last.should eq("COMMIT")
      rules.join("\n").should_not contain("HETZNER-K3S-METADATA")
      rules.join("\n").should_not contain("169.254.169.254")
      rules.join("\n").should_not contain("KUBE-")
      # Written from the script's own rules, never copied out of the live table.
      File.read("#{directory}/calls").should_not contain("iptables-save")
      File.read("#{directory}/calls").should contain("ipset restore -exist -f #{directory}/ipsets.v4")
    end
  end
end

# The rules the local firewall keeps in front of INPUT, applied against an iptables that keeps
# INPUT (with its policy) and the HETZNER-K3S-INPUT chain in files. `iptables-restore` applies the
# lines a --noflush transaction can carry here, as the real one does: ":INPUT X" sets the policy,
# ":HETZNER-K3S-INPUT" empties the chain, "-A" appends and "-D" removes the first matching rule.
private def firewall_rules_run(call : String, input : Array(String), chain : Array(String)? = nil,
                               restore_fails : Bool = false, yaml : String = public_yaml)
  result = {status: Process::Status.new(0), output: "", calls: [] of String, input: [] of String, chain: [] of String, restore_input: ""}
  in_temp_directory do |directory|
    rendered = ""
    RoutingSpec.with_loader(yaml) { |loader| rendered = Kubernetes::LocalFirewall::Setup.render_firewall_script(loader.settings) }
    rendered = rendered.gsub("/etc/iptables/", "#{directory}/")
    File.write("#{directory}/input", (input + [""]).join("\n"))
    File.write("#{directory}/chain", (chain + [""]).join("\n")) if chain
    File.write("#{directory}/restore-fails", "") if restore_fails

    stubs = <<-BASH
      FW=#{directory}
      iptables() {
        [ "$1" = "-w" ] && shift
        echo "$*" >> "$FW/calls"
        case "$*" in
          "-S INPUT") cat "$FW/input" ;;
          "-S HETZNER-K3S-INPUT") [ -f "$FW/chain" ] || return 1; echo "-N HETZNER-K3S-INPUT"; cat "$FW/chain" ;;
          *) return 0 ;;
        esac
      }
      iptables-restore() {
        echo "restore $*" >> "$FW/calls"
        cat > "$FW/restore-input"
        [ -f "$FW/restore-fails" ] && return 1
        local line rule
        while IFS= read -r line; do
          case "$line" in
            ":INPUT "*)
              rule=${line#:INPUT }
              awk -v p="-P INPUT ${rule%% *}" '/^-P INPUT / { print p; next } { print }' "$FW/input" > "$FW/input.new" && mv "$FW/input.new" "$FW/input" ;;
            ":HETZNER-K3S-INPUT "*) : > "$FW/chain" ;;
            "-A HETZNER-K3S-INPUT "*) echo "$line" >> "$FW/chain" ;;
            "-A INPUT "*) echo "$line" >> "$FW/input" ;;
            "-D INPUT "*)
              awk -v l="-A INPUT ${line#-D INPUT }" '!done && $0 == l { done = 1; next } { print }' "$FW/input" > "$FW/input.new" && mv "$FW/input.new" "$FW/input" ;;
          esac
        done < "$FW/restore-input"
      }
      iptables-save() { echo "iptables-save $*" >> "$FW/calls"; }
      sleep() { :; }
      BASH

    output = run_bash(stubs + "\n" + without_main(rendered, call), directory)
    read = ->(name : String) { File.exists?("#{directory}/#{name}") ? File.read("#{directory}/#{name}") : "" }
    lines = ->(name : String) { read.call(name).lines.reject(&.empty?) }
    result = {status: output[:status], output: output[:output], calls: lines.call("calls"), input: lines.call("input"),
              chain: lines.call("chain").reject(&.starts_with?("-N")), restore_input: read.call("restore-input")}
  end
  result
end

FIREWALL_CHAIN_RULES = [
  "-A HETZNER-K3S-INPUT -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT",
  "-A HETZNER-K3S-INPUT -i lo -j ACCEPT",
  "-A HETZNER-K3S-INPUT -p icmp -j ACCEPT",
  "-A HETZNER-K3S-INPUT -p tcp -m multiport --dports 30000:32767 -j ACCEPT",
  "-A HETZNER-K3S-INPUT -p udp -m multiport --dports 30000:32767 -j ACCEPT",
  "-A HETZNER-K3S-INPUT -s 10.244.0.0/16 -j ACCEPT",
  "-A HETZNER-K3S-INPUT -s 10.43.0.0/16 -j ACCEPT",
  "-A HETZNER-K3S-INPUT -m set --match-set nodes src -j ACCEPT",
  "-A HETZNER-K3S-INPUT -m set --match-set external_nodes src -j ACCEPT",
  "-A HETZNER-K3S-INPUT -p tcp -m tcp --dport 6443 -m set --match-set allowed_networks_k8s_api src -j ACCEPT",
  "-A HETZNER-K3S-INPUT -p tcp -m tcp --dport 22 -m set --match-set allowed_networks_ssh src -j ACCEPT",
]

# What versions before the chain left in INPUT, between the entries of k3s.
OLD_INPUT = [
  "-P INPUT DROP",
  %(-A INPUT -m comment --comment "kube-router netpol - 4IA2OSFRMVNDXBVV" -j KUBE-ROUTER-INPUT),
  %(-A INPUT -d 10.43.0.10/32 -p udp -m udp --dport 53 -m comment --comment "NodeLocal DNS Cache: allow DNS traffic" -j ACCEPT),
  "-A INPUT -j KUBE-FIREWALL",
] + FIREWALL_CHAIN_RULES.map(&.sub("-A HETZNER-K3S-INPUT ", "-A INPUT ")) + [
  "-A INPUT -p tcp -m tcp --dport 2222 -m set --match-set allowed_networks_ssh src -j ACCEPT",
]

K3S_INPUT = OLD_INPUT.first(4)

describe "the local firewall's rules" do
  around_each { |example| with_clean_secrets { example.run } }

  it "applies them in one --noflush transaction and never flushes INPUT or adds to it one rule at a time" do
    result = firewall_rules_run("apply_rules", input: ["-P INPUT ACCEPT"])

    result[:status].success?.should be_true
    result[:restore_input].should eq((["*filter", ":INPUT DROP [0:0]", ":OUTPUT ACCEPT [0:0]", ":HETZNER-K3S-INPUT - [0:0]"] +
                                      FIREWALL_CHAIN_RULES + ["-A INPUT -j HETZNER-K3S-INPUT", "COMMIT"]).join("\n") + "\n")
    result[:calls].should contain("restore -w --noflush")
    result[:calls].none? { |call| call.matches?(/^(-F|-P|-A|-I|-D)( |$)/) }.should be_true
    result[:input].should eq(["-P INPUT DROP", "-A INPUT -j HETZNER-K3S-INPUT"])
    result[:chain].should eq(FIREWALL_CHAIN_RULES)
  end

  it "moves the rules older versions kept in INPUT into the chain in the same transaction, and leaves the entries of k3s alone" do
    result = firewall_rules_run("apply_rules", input: OLD_INPUT)

    result[:status].success?.should be_true
    deletes = result[:restore_input].lines.select(&.starts_with?("-D INPUT "))
    deletes.size.should eq(FIREWALL_CHAIN_RULES.size + 1)
    deletes.should contain("-D INPUT -p tcp -m tcp --dport 2222 -m set --match-set allowed_networks_ssh src -j ACCEPT")
    result[:input].should eq(K3S_INPUT + ["-A INPUT -j HETZNER-K3S-INPUT"])
    result[:chain].should eq(FIREWALL_CHAIN_RULES)
  end

  it "removes the NodePort entries an older version left in INPUT after the NodePort setting changed" do
    old_nodeports = ["-A INPUT -p tcp -m multiport --dports 30000:32767 -j ACCEPT",
                     "-A INPUT -p udp -m multiport --dports 30000:32767 -j ACCEPT"]
    {
      "turned off"  => "  node_port_firewall_enabled: false\n",
      "a new range" => "  node_port_range: \"31000-31999\"\n",
    }.each do |_change, networking|
      result = firewall_rules_run("apply_rules && rules_in_place", input: K3S_INPUT + old_nodeports,
        yaml: public_yaml(extra_networking: networking))

      result[:status].success?.should be_true
      result[:input].should eq(K3S_INPUT + ["-A INPUT -j HETZNER-K3S-INPUT"])
      result[:chain].none?(&.includes?("30000:32767")).should be_true
    end
  end

  it "adds the jump only when it is missing, and removes a second one" do
    once = firewall_rules_run("apply_rules", input: K3S_INPUT + ["-A INPUT -j HETZNER-K3S-INPUT"], chain: FIREWALL_CHAIN_RULES)
    once[:restore_input].should_not contain("INPUT -j HETZNER-K3S-INPUT")
    once[:input].should eq(K3S_INPUT + ["-A INPUT -j HETZNER-K3S-INPUT"])

    twice = firewall_rules_run("apply_rules", input: K3S_INPUT + ["-A INPUT -j HETZNER-K3S-INPUT"] * 2, chain: FIREWALL_CHAIN_RULES)
    twice[:restore_input].lines.count("-D INPUT -j HETZNER-K3S-INPUT").should eq(1)
    twice[:input].count("-A INPUT -j HETZNER-K3S-INPUT").should eq(1)
  end

  it "accepts only the IPv4 networks of a dual-stack cluster_cidr" do
    yaml = public_yaml(extra_networking: "  cluster_cidr: 10.244.0.0/16,fd00:10:244::/56\n")
    result = firewall_rules_run("apply_rules", input: ["-P INPUT ACCEPT"], yaml: yaml)

    result[:chain].should contain("-A HETZNER-K3S-INPUT -s 10.244.0.0/16 -j ACCEPT")
    result[:restore_input].should_not contain("fd00")
  end

  it "fails after three attempts when every transaction is refused, and changes nothing" do
    result = firewall_rules_run("apply_rules", input: OLD_INPUT, restore_fails: true)

    result[:status].success?.should be_false
    result[:calls].count("restore -w --noflush").should eq(3)
    result[:input].should eq(OLD_INPUT)
  end

  {
    "the jump was removed"                   => "iptables_drop_jump",
    "the chain was emptied"                  => ": > \"$FW/chain\"",
    "the policy was set to ACCEPT"           => "awk '{ sub(/^-P INPUT DROP$/, \"-P INPUT ACCEPT\"); print }' \"$FW/input\" > \"$FW/i\" && mv \"$FW/i\" \"$FW/input\"",
    "an old copy put a rule back into INPUT" => "echo '-A INPUT -p icmp -j ACCEPT' >> \"$FW/input\"",
    "a second jump appeared"                 => "echo '-A INPUT -j HETZNER-K3S-INPUT' >> \"$FW/input\"",
  }.each do |change, command|
    it "applies them again when #{change}" do
      drop_jump = %(iptables_drop_jump() { grep -vxF -- "-A INPUT -j HETZNER-K3S-INPUT" "$FW/input" > "$FW/i"; mv "$FW/i" "$FW/input"; })
      result = firewall_rules_run("#{drop_jump}\napply_rules && rules_in_place && #{command} && ! rules_in_place && ensure_rules && rules_in_place",
        input: K3S_INPUT)

      result[:status].success?.should be_true
      result[:calls].count("restore -w --noflush").should eq(2)
      result[:output].should contain("The firewall rules are missing or were changed, applying them again")
      result[:input].should eq(K3S_INPUT + ["-A INPUT -j HETZNER-K3S-INPUT"])
      result[:chain].should eq(FIREWALL_CHAIN_RULES)
    end
  end

  it "leaves rules that are in place alone" do
    result = firewall_rules_run("apply_rules && ensure_rules && ensure_rules", input: K3S_INPUT)

    result[:calls].count("restore -w --noflush").should eq(1)
  end

  it "checks the rules on every pass of the daemon" do
    rendered = ""
    RoutingSpec.with_loader(public_yaml) { |loader| rendered = Kubernetes::LocalFirewall::Setup.render_firewall_script(loader.settings) }
    loop_body = rendered[rendered.index("run_update_loop() {").not_nil!..]
    loop_body = loop_body[0..loop_body.index("\n}").not_nil!]
    loop_body.should contain(%(ensure_rules || log "Warning: applying the firewall rules failed, will retry"))
  end

  it "builds the rules from the script when the daemon starts, never from a saved copy of the whole table" do
    result = firewall_rules_run("ipset() { :; }\nstart_from_saved_state", input: K3S_INPUT)

    result[:status].success?.should be_true
    result[:calls].select(&.starts_with?("restore")).should eq(["restore -w --noflush"])
    result[:input].should eq(K3S_INPUT + ["-A INPUT -j HETZNER-K3S-INPUT"])
  end
end

describe Kubernetes::Software::Hetzner::CloudControllerManager do
  around_each { |example| with_clean_secrets { example.run } }

  manifest = <<-YAML
    containers:
      - name: hcloud-cloud-controller-manager
        args:
          - "--cluster-cidr=10.244.0.0/16"
        env:
          - name: HCLOUD_TOKEN
            valueFrom:
              secretKeyRef:
                key: token
                name: hcloud
          - name: HCLOUD_NETWORK
            valueFrom:
              secretKeyRef:
                key: network
                name: hcloud
          - name: HCLOUD_NETWORK_ROUTES_ENABLED
            value: "true"
    YAML

  env_for = ->(yaml : String) do
    names = {} of String => String?
    RoutingSpec.with_loader(yaml) do |loader|
      patched = Kubernetes::Software::Hetzner::CloudControllerManager.new(loader, loader.settings).patch_manifest(manifest)
      YAML.parse(patched)["containers"][0]["env"].as_a.each { |item| names[item["name"].as_s] = item["value"]?.try(&.as_s) }
    end
    names
  end

  it "skips the CCM's metadata check on a private network while pods are kept off the metadata service" do
    env = env_for.call(RoutingSpec.config(true))

    env["HCLOUD_NETWORK_DISABLE_ATTACHED_CHECK"]?.should eq("true")
    env.keys.index("HCLOUD_NETWORK_DISABLE_ATTACHED_CHECK").should eq(env.keys.index("HCLOUD_NETWORK").not_nil! + 1)
  end

  it "leaves the check on when the metadata service is not restricted" do
    env_for.call(RoutingSpec.config(true).sub("networking:\n", "networking:\n  restrict_metadata_service: false\n")).has_key?("HCLOUD_NETWORK_DISABLE_ATTACHED_CHECK").should be_false
  end
end

describe "the notice for a cluster with its own CNI" do
  around_each { |example| with_clean_secrets { example.run } }

  notice_for = ->(yaml : String) do
    notice = nil.as(String?)
    RoutingSpec.with_loader(yaml) { |loader| notice = loader.settings.metadata_service_notice }
    notice
  end

  it "says that pods can still reach the metadata service" do
    notice_for.call(public_yaml.sub(%(enabled: true\n    mode: cilium), %(enabled: false\n    mode: cilium))).not_nil!.should contain("block 169.254.169.254/32 for pods")
  end

  it "says nothing with Flannel or Cilium, or when the restriction is off" do
    notice_for.call(public_yaml(cni: "flannel")).should be_nil
    notice_for.call(public_yaml).should be_nil
    notice_for.call(public_yaml(extra_networking: "  restrict_metadata_service: false\n").sub(%(enabled: true\n    mode: cilium), %(enabled: false\n    mode: cilium))).should be_nil
  end
end

describe Configuration::Validators::Networking do
  around_each { |example| with_clean_secrets { example.run } }

  it "checks the Cilium version the metadata service policy needs" do
    yaml = RoutingSpec.config(cni: "cilium").sub("encryption: false\n", "encryption: false\n    cilium:\n      chart_version: v1.15.9\n")
    errors = [] of String
    RoutingSpec.with_loader(yaml) do |loader|
      settings = loader.settings
      Configuration::Validators::Networking.new(errors, settings.networking, settings, Hetzner::Client.new(""),
        settings.networking.private_network, skip_current_ip_validation: true).validate
    end

    errors.join("\n").should contain("networking.restrict_metadata_service needs Cilium 1.16 or newer")
  end
end

module NodeSecretsSpec
  class_getter events = [] of String

  class Reader < Kubernetes::LocalFirewall::NodeIpsReader
    def apply_manifest_from_yaml(yaml : String, error_message = "Failed to apply manifest") : Util::Shell::CommandResult
      NodeSecretsSpec.events << "apply #{YAML.parse_all(yaml).map { |doc| "#{doc["kind"]}/#{doc["metadata"]["name"]}" }.join(",")}"
      Util::Shell::CommandResult.new("", 0)
    end

    def wait_for_list(timeout : Time::Span = 3.minutes) : Nil
      NodeSecretsSpec.events << "wait for the list"
    end
  end

  class Firewall < Kubernetes::LocalFirewall::Setup
    def deploy(instance : Hetzner::Instance, masters : Array(Hetzner::Instance), load_balancer : Hetzner::LoadBalancer? = nil, master : Bool = false) : Nil
      NodeSecretsSpec.events << "deploy #{instance.name} master=#{master}"
    end

    def deploy_to_all_nodes(first_master : Hetzner::Instance, masters : Array(Hetzner::Instance)) : Nil
      NodeSecretsSpec.events << "deploy to all nodes"
    end
  end

  class Software < Kubernetes::Software::Installer
    def install_all(first_master, masters, ssh, autoscaling_worker_node_pools)
      NodeSecretsSpec.events << "install the addons"
    end
  end

  class Installer < Kubernetes::Installer
    def set_up(masters : Array(Hetzner::Instance))
      @masters = masters
      @first_master_instance = masters.first
      set_up_firewall_and_software
    end

    private def node_ips_reader : Kubernetes::LocalFirewall::NodeIpsReader
      Reader.new(configuration, settings)
    end

    private def local_firewall_setup : Kubernetes::LocalFirewall::Setup
      Firewall.new(settings, ssh)
    end

    private def software_installer : Kubernetes::Software::Installer
      Software.new(configuration, settings)
    end
  end

  # Every step of install_all, by name, in the order it runs.
  class Steps < Kubernetes::Software::Installer
    private def install_cni_if_needed
      NodeSecretsSpec.events << "cni"
    end

    private def install_metadata_service_policy
      NodeSecretsSpec.events << "metadata service policy"
    end

    private def create_hetzner_secret
      NodeSecretsSpec.events << "hcloud secret"
    end

    private def install_hetzner_cloud_controller_manager_if_enabled
      NodeSecretsSpec.events << "ccm"
    end

    private def configure_coredns
      NodeSecretsSpec.events << "coredns"
    end

    private def configure_local_path_storage_class
    end

    private def install_hetzner_csi_driver_if_enabled
    end

    private def install_system_upgrade_controller_if_enabled
    end

    private def install_gvisor_if_enabled
    end

    private def install_cluster_autoscaler_if_enabled(first_master, masters, ssh, autoscaling_worker_node_pools)
    end
  end

  class Policy < Kubernetes::Software::MetadataServicePolicy
    def apply_manifest_from_yaml(yaml : String, error_message = "Failed to apply manifest") : Util::Shell::CommandResult
      NodeSecretsSpec.events << yaml
      Util::Shell::CommandResult.new("", 0)
    end
  end

  class Generator < Kubernetes::Script::MasterGenerator
    def generate_script(master, masters, first_master, load_balancer, kubeconfig_manager)
      ""
    end
  end

  class ControlPlane < Kubernetes::ControlPlane::Setup
    def initialize(configuration, settings, ssh, master_generator, kubeconfig_manager)
      super
      @local_firewall_setup = Firewall.new(settings, ssh)
    end

    def wait_for_cloud_init(instance : Hetzner::Instance)
    end

    def deploy_to_instance(instance : Hetzner::Instance, script : String) : String
      "No change detected"
    end

    private def validate_first_master_setup!(masters : Array(Hetzner::Instance), first_master : Hetzner::Instance, load_balancer)
    end

    private def identify_first_master(masters : Array(Hetzner::Instance)) : Hetzner::Instance
      masters.first
    end
  end

  def self.masters
    (1..3).map { |index| Hetzner::Instance.new(index, "running", "routing-test-master#{index}", "10.20.0.#{index}", "192.0.2.#{index}") }
  end
end

describe "the order of a create" do
  around_each { |example| with_clean_secrets { NodeSecretsSpec.events.clear; example.run } }

  it "lets the nodes read the list before they get the firewall, and waits for the list after the addons" do
    RoutingSpec.with_loader(public_yaml) do |loader|
      ssh = RoutingSpec::RecordingSSH.new("/nonexistent/test-key")
      NodeSecretsSpec::Installer.new(loader, nil, ssh, [] of Configuration::Models::WorkerNodePool).set_up(NodeSecretsSpec.masters)
    end

    NodeSecretsSpec.events.should eq([
      "apply Role/hetzner-k3s:node-ips-reader,RoleBinding/hetzner-k3s:node-ips-reader",
      "deploy to all nodes",
      "install the addons",
      "wait for the list",
    ])
  end

  it "applies the metadata service policy right after the CNI, before any other addon" do
    RoutingSpec.with_loader(public_yaml) do |loader|
      ssh = RoutingSpec::RecordingSSH.new("/nonexistent/test-key")
      NodeSecretsSpec::Steps.new(loader, loader.settings).install_all(nil, [] of Hetzner::Instance, ssh, [] of Configuration::Models::WorkerNodePool)
    end

    NodeSecretsSpec.events.should eq(["cni", "metadata service policy", "hcloud secret", "ccm", "coredns"])
  end

  it "applies the policy manifest with Cilium" do
    RoutingSpec.with_loader(public_yaml) { |loader| NodeSecretsSpec::Policy.new(loader, loader.settings).install }

    NodeSecretsSpec.events.should eq([Kubernetes::Software::MetadataServicePolicy.manifest])
  end

  it "deploys the firewall to every master as a master, with the publisher" do
    RoutingSpec.with_loader(public_yaml) do |loader|
      ssh = RoutingSpec::RecordingSSH.new("/nonexistent/test-key")
      kubeconfig_manager = Kubernetes::KubeconfigManager.new(loader, loader.settings, ssh)
      control_plane = NodeSecretsSpec::ControlPlane.new(loader, loader.settings, ssh, NodeSecretsSpec::Generator.new(loader, loader.settings), kubeconfig_manager)
      queue = Channel(Hetzner::Instance).new(3)
      NodeSecretsSpec.masters.each { |master| queue.send(master) }

      control_plane.set_up_control_plane(queue, 3, nil)
    end

    NodeSecretsSpec.events.sort.should eq((1..3).map { |index| "deploy routing-test-master#{index} master=true" })
  end
end

AGENT_LB_STATE_PATH = "/var/lib/rancher/k3s/agent/etc/k3s-agent-load-balancer.json"

private def agent_lb_state(addresses : Array(String)?, server_url : String = "https://203.0.113.50:6443") : String
  {ServerURL: server_url, ServerAddresses: addresses}.to_pretty_json
end

# Runs `call` against the functions of the rendered firewall script or metadata service guard, with
# a kubelet kubeconfig pointing at `server`, the agent load balancer state `state` (none when nil)
# and a k3s that records its arguments and fails for the servers in `down`.
private def node_kubectl_run(script : String, server : String, state : String?, down : Array(String) = [] of String,
                             call : String = "node_kubectl get --raw /api/v1/x || echo failed")
  result = {status: Process::Status.new(0), output: "", calls: [] of String}
  in_temp_directory do |directory|
    rendered = ""
    RoutingSpec.with_loader(public_yaml(cni: "flannel")) do |loader|
      rendered = script == "firewall" ? Kubernetes::LocalFirewall::Setup.render_firewall_script(loader.settings) : Kubernetes::MetadataGuard.render_script(loader.settings)
    end
    rendered.should contain(AGENT_LB_STATE_PATH)
    rendered = rendered.gsub("/usr/local/bin/k3s", "#{directory}/k3s")
      .gsub("/var/lib/rancher/k3s/agent/kubelet.kubeconfig", "#{directory}/kubelet.kubeconfig")
      .gsub(AGENT_LB_STATE_PATH, "#{directory}/lb.json")
    File.write("#{directory}/kubelet.kubeconfig", "apiVersion: v1\nclusters:\n- cluster:\n    certificate-authority: /var/lib/rancher/k3s/agent/server-ca.crt\n    server: #{server}\n  name: local\n")
    File.write("#{directory}/lb.json", state) if state
    down_patterns = down.map { |address| %(*"--server https://#{address} "*) }
    write_executable("#{directory}/k3s", <<-BASH)
      echo "$*" >> "#{directory}/calls"
      case "$*" in
        #{down_patterns.empty? ? "--never--" : down_patterns.join(" | ")}) exit 1 ;;
      esac
      echo answered
      BASH

    output = run_bash(without_main(rendered, call), directory)
    calls = File.exists?("#{directory}/calls") ? File.read("#{directory}/calls").lines.reject(&.empty?) : [] of String
    result = {status: output[:status], output: output[:output], calls: calls.map(&.gsub(directory, "D"))}
  end
  result
end

private def server_of(call : String) : String?
  call.match(/--server https:\/\/(\S+) /).try(&.[1])
end

describe "API access from the node scripts" do
  around_each { |example| with_clean_secrets { example.run } }

  addresses = ["10.0.0.2:6443", "10.0.0.3:6443", "10.0.0.4:6443"]

  %w[firewall guard].each do |script|
    it "uses the local API server as it is on a master (#{script})" do
      result = node_kubectl_run(script, "https://127.0.0.1:6443", agent_lb_state(addresses))

      result[:output].should eq("answered\n")
      result[:calls].should eq(["kubectl --kubeconfig D/kubelet.kubeconfig --request-timeout=10s get --raw /api/v1/x"])
    end

    it "connects an agent straight to an API server, never through the agent load balancer (#{script})" do
      result = node_kubectl_run(script, "https://127.0.0.1:6444", agent_lb_state(addresses))

      result[:output].should eq("answered\n")
      result[:calls].size.should eq(1)
      result[:calls][0].should start_with("kubectl --kubeconfig D/kubelet.kubeconfig --server https://")
      result[:calls][0].should end_with(" --request-timeout=10s get --raw /api/v1/x")
      addresses.should contain(server_of(result[:calls][0]))
    end
  end

  it "tries every server the load balancer knows, then the address the node joined with" do
    result = node_kubectl_run("guard", "https://127.0.0.1:6444", agent_lb_state(addresses), down: addresses)

    result[:output].should eq("answered\n")
    servers = result[:calls].map { |call| server_of(call) }
    servers[0, 3].compact.sort.should eq(addresses)
    servers[3].should eq("203.0.113.50:6443")
    servers.size.should eq(4)
  end

  it "fails when no server answers, without falling back to the load balancer" do
    result = node_kubectl_run("firewall", "https://127.0.0.1:6444", agent_lb_state(addresses), down: addresses + ["203.0.113.50:6443"])

    result[:output].should eq("failed\n")
    result[:calls].size.should eq(4)
    result[:calls].each { |call| server_of(call).should_not be_nil }
  end

  it "fails without calling anything when the agent knows no server" do
    result = node_kubectl_run("guard", "https://127.0.0.1:6444", nil)

    result[:output].should eq("failed\n")
    result[:calls].should be_empty
  end

  it "uses the address the node joined with while the load balancer lists no server" do
    result = node_kubectl_run("guard", "https://127.0.0.1:6444", agent_lb_state(nil, "https://10.0.0.2:6443"))

    result[:output].should eq("answered\n")
    result[:calls].map { |call| server_of(call) }.should eq(["10.0.0.2:6443"])
  end

  it "keeps bracketed IPv6 servers intact" do
    result = node_kubectl_run("firewall", "https://[::1]:6444", agent_lb_state(["[2001:db8::2]:6443"], "https://[2001:db8::2]:6443"))

    result[:output].should eq("answered\n")
    result[:calls].map { |call| server_of(call) }.should eq(["[2001:db8::2]:6443"])
  end

  it "tries an address once when the load balancer lists the one the node joined with" do
    result = node_kubectl_run("firewall", "https://127.0.0.1:6444", agent_lb_state(addresses, "https://10.0.0.3:6443"), down: addresses)

    result[:output].should eq("failed\n")
    result[:calls].map { |call| server_of(call) }.compact.sort.should eq(addresses)
  end

  it "does not start with the same server every time" do
    result = node_kubectl_run("guard", "https://127.0.0.1:6444", agent_lb_state(addresses), call: "for i in $(seq 20); do agent_api_servers | sed -n 1p; done")

    result[:output].lines.size.should eq(20)
    result[:output].lines.uniq.size.should be > 1
  end

  it "writes the same firewall script to a new server as create deploys" do
    yaml = public_yaml(cni: "flannel")
    entry = YAML.parse(cloud_init(yaml, ["192.0.2.5"]))["write_files"].as_a.find { |file| file["path"].as_s == "/usr/local/bin/firewall.sh" }.not_nil!
    from_cloud_init = Compress::Gzip::Reader.open(IO::Memory.new(Base64.decode(entry["content"].as_s))) { |gzip| gzip.gets_to_end }
    RoutingSpec.with_loader(yaml) do |loader|
      from_cloud_init.should eq(Kubernetes::LocalFirewall::Setup.render_firewall_script(loader.settings))
    end
  end

  it "goes through node_kubectl for every kubectl call of the firewall and the guard" do
    RoutingSpec.with_loader(public_yaml(cni: "flannel")) do |loader|
      [Kubernetes::LocalFirewall::Setup.render_firewall_script(loader.settings), Kubernetes::MetadataGuard.render_script(loader.settings)].each do |rendered|
        # Inserted as it is, not escaped by the template engine.
        rendered.should contain(Kubernetes::NodeKubectl::FUNCTIONS.chomp)
        # The two calls inside node_kubectl itself, and no other.
        rendered.scan(/"\$K3S_BIN" kubectl/).size.should eq(2)
      end
    end
  end
end
