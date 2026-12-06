require "../configuration/loader"
require "base64"
require "../configuration/models/external_node"
require "../util/ssh"
require "./node_detection"

class Cluster::Run
  include Util
  include Util::Shell
  include Kubernetes::Util
  include NodeDetection

  # A script travels as one argument of the ssh command line, base64 encoded, and Linux caps a
  # single argument at 128 KiB.
  MAX_PAYLOAD_BYTES = 90_000

  # What ran on one node: the exit status of the command or script (nil when the node never
  # reported one) and everything it printed.
  record Outcome, exit_status : Int32?, output : String do
    def success? : Bool
      exit_status == 0
    end
  end

  def run_command(command : String)
    run_payload(command, nil, "Command", "Command to execute: #{command}", "execute this command")
  end

  def run_command_on_instance(command : String, instance_name : String)
    run_payload(command, instance_name, "Command", "Command to execute: #{command}", "execute this command")
  end

  def run_script(script_path : String)
    run_script_internal(script_path, nil)
  end

  def run_script_on_instance(script_path : String, instance_name : String)
    run_script_internal(script_path, instance_name)
  end

  # The shell a node runs for a command or a script. One round trip: the payload is decoded into
  # a private temporary file, run with bash, and removed whatever happens. Encoding it means
  # nothing in the payload (quotes, a here-document of its own) can end the upload early, which a
  # here-document with a fixed delimiter did. The exit status comes back on a marker line, with
  # stdout and stderr above it, so a failure shows what the payload printed.
  #
  # A payload that could not be written whole (a full disk, no `base64`) is a failure with its
  # reason, never a run of half a script. The signal trap is there for shells that skip the
  # EXIT trap when a signal ends them, which would leave the file behind.
  def self.remote_shell(payload : String, use_sudo : Bool, marker : String) : String
    sudo = use_sudo ? "sudo " : ""

    <<-SH
    exec 2>&1
    payload=$(mktemp) || { printf '\\n%s:%s\\n' '#{marker}' 1; exit 0; }
    trap 'rm -f "$payload"' EXIT
    trap 'exit 1' HUP INT TERM
    echo '#{Base64.strict_encode(payload)}' | base64 -d > "$payload" || { echo 'Could not write the command to a temporary file on this node, so it was not run.'; printf '\\n%s:%s\\n' '#{marker}' 1; exit 0; }
    #{sudo}bash "$payload" 2>&1
    printf '\\n%s:%s\\n' '#{marker}' "$?"
    SH
  end

  # Splits what `remote_shell` printed into the payload's output and its exit status. The marker
  # is random per run, so nothing the payload prints can pass for it.
  #
  # Scrubbed first: a payload may print bytes that are not UTF-8, and matching those raises. The
  # marker need not be the last line either, because a process the payload left in the
  # background can still print after it.
  def self.parse_outcome(raw : String, marker : String) : Outcome
    raw = raw.scrub

    if match = raw.match(/(?:\A|\n)#{Regex.escape(marker)}:(\d+)[ \t\r]*(?:\n|\z)/)
      output = [match.pre_match.rstrip, match.post_match.strip].reject(&.empty?).join("\n")
      Outcome.new(match[1].to_i, output)
    else
      Outcome.new(nil, raw.rstrip)
    end
  end

  private def run_script_internal(script_path : String, instance_name : String?)
    validate_script_file(script_path)

    run_payload(File.read(script_path), instance_name, "Script", "Script to upload and execute: #{script_path}", "upload and execute this script")
  end

  private def run_payload(payload : String, instance_name : String?, action_type : String, action_description : String, confirmation_prompt : String)
    validate_payload_size(payload, action_type)

    instances = target_instances(instance_name)
    scope = instance_name ? "on instance" : "on all nodes"

    print_plan(instances, action_description, single: !instance_name.nil?)
    request_user_confirmation("#{confirmation_prompt} #{scope}", "#{action_type} execution cancelled.")

    failed = execute_on_each_instance(instances, action_type, payload)
    print_execution_summary(instances.size, failed) unless instance_name

    exit 1 unless failed.empty?
  end

  private def validate_payload_size(payload : String, action_type : String)
    return if payload.bytesize <= MAX_PAYLOAD_BYTES

    puts "Error: #{action_type} is #{payload.bytesize} bytes, and at most #{MAX_PAYLOAD_BYTES} can be sent to a node. Copy a script this large to the nodes yourself and run it with --command.".colorize(:red)
    exit 1
  end

  private def target_instances(instance_name : String?) : Array(Hetzner::Instance)
    instances = detect_instances_with_ips
    return instances unless instance_name

    target_instance = instances.find { |instance| instance.name == instance_name }

    unless target_instance
      puts "Error: Instance '#{instance_name}' not found in the cluster".colorize(:red)
      exit 1
    end

    [target_instance]
  end

  private def validate_script_file(script_path : String)
    unless File.exists?(script_path)
      puts "Error: Script file '#{script_path}' does not exist".colorize(:red)
      exit 1
    end

    unless File.file?(script_path)
      puts "Error: '#{script_path}' is not a file".colorize(:red)
      exit 1
    end

    unless File::Info.readable?(script_path)
      puts "Error: Script file '#{script_path}' is not readable".colorize(:red)
      exit 1
    end
  end

  private def print_plan(instances : Array(Hetzner::Instance), action_description : String, single : Bool)
    puts single ? "Found instance in the cluster" : "Found #{instances.size} instances in the cluster"
    puts action_description
    puts

    puts single ? "Node that will be affected:" : "Nodes that will be affected:"
    instances.each do |instance|
      host_ip_address = instance.host_ip_address(settings.networking.ssh.use_private_ip)
      if host_ip_address
        puts "  - #{instance.name} (#{host_ip_address})"
      else
        puts "  - #{instance.name} (no IP address - will be skipped)"
      end
    end
    puts
  end

  private def request_user_confirmation(confirmation_prompt : String, cancellation_message : String)
    print "Type 'continue' to #{confirmation_prompt}: "
    input = gets.try(&.strip)

    # End of input, as in a pipeline with nothing piped in: not a decision to cancel, so not a success.
    if input.nil?
      puts "\nNo input to confirm with. Pipe the word in to run unattended: echo continue | hetzner-k3s run ...".colorize(:red)
      exit 1
    end

    if input != "continue"
      puts "#{cancellation_message}".colorize(:yellow)
      exit 0
    end

    puts
  end

  # Runs the payload on every instance at once and returns the names of those it failed on.
  private def execute_on_each_instance(instances : Array(Hetzner::Instance), action_type : String, payload : String) : Array(String)
    channel = Channel({String, Bool}).new(instances.size)

    instances.each do |instance|
      spawn do
        channel.send({instance.name, execute_on_instance(instance, action_type, payload)})
      end
    end

    failed = [] of String

    instances.size.times do
      name, success = channel.receive
      failed << name unless success
    end

    failed.sort
  end

  private def execute_on_instance(instance : Hetzner::Instance, action_type : String, payload : String) : Bool
    host_ip_address = instance.host_ip_address(settings.networking.ssh.use_private_ip)

    unless host_ip_address
      print_skipped_instance(instance)
      return false
    end

    output_lines = ["=== Instance: #{instance.name} (#{host_ip_address}) ==="]
    success = false

    begin
      outcome = run_remotely(instance, host_ip_address, payload)
      success = outcome.success?
      output_lines << outcome.output unless outcome.output.empty?
      output_lines << result_line(outcome, action_type)
    rescue ex : IO::Error
      output_lines << "Could not run on #{instance.name}: #{ex.message}".colorize(:red).to_s
    rescue ex
      output_lines << "Unexpected error: #{ex.message}".colorize(:red).to_s
    end

    output_lines << ""

    # One write per instance, so the output of two nodes never interleaves.
    print output_lines.join("\n"), "\n"
    success
  end

  private def run_remotely(instance : Hetzner::Instance, host_ip_address : String, payload : String) : Outcome
    ssh, ssh_instance, port, use_agent, use_sudo = resolve_ssh_for_instance(instance, host_ip_address)
    marker = "hetzner-k3s-exit-status-#{Random::Secure.hex(8)}"

    raw = ssh.run(ssh_instance, port, self.class.remote_shell(payload, use_sudo, marker), use_agent, false, disable_log_prefix: true, capture_output: true)

    self.class.parse_outcome(raw, marker)
  end

  private def result_line(outcome : Outcome, action_type : String) : String
    return "#{action_type} completed successfully" if outcome.success?

    reason = (status = outcome.exit_status) ? "exit code #{status}" : "no exit status reported"
    "#{action_type} failed (#{reason})".colorize(:red).to_s
  end

  private def resolve_ssh_for_instance(instance, host_ip_address) : {Util::SSH, Hetzner::Instance, Int32, Bool, Bool}
    external_node = find_external_node(instance, host_ip_address)
    if external_node
      ssh = Util::SSH.new(external_node.ssh_private_key_path, "", false, external_node.ssh_user)
      use_sudo = external_node.ssh_user != "root"
      ssh_instance = Hetzner::Instance.new(instance.id, instance.status, instance.name, external_node.host, external_node.host)
      {ssh, ssh_instance, external_node.ssh_port, false, use_sudo}
    else
      ssh = Util::SSH.new(
        settings.networking.ssh.private_key_path,
        settings.networking.ssh.public_key_path,
        settings.networking.ssh.use_private_ip,
        tailscale_hostname_suffix: settings.networking.tailscale.ssh_hostname_suffix
      )
      {ssh, instance, settings.networking.ssh.port, settings.networking.ssh.use_agent, false}
    end
  end

  # Match routed cluster IPs before SSH endpoints, which may differ from InternalIP.
  # Then match by host IP or instance name (the k8s node name).
  # When manage_hostname: true, the node name is the generated hostname.
  # When manage_hostname: false, we fall back to IP matching only.
  private def find_external_node(instance, host_ip_address) : Configuration::Models::ExternalNode?
    if settings.networking.private_network.enabled && settings.networking.private_network.external_routing
      settings.worker_node_pools.each do |pool|
        next unless pool.external?
        if node = pool.external.try(&.nodes.find { |n| n.cluster_ip == instance.private_ip_address })
          return node
        end
      end
    end

    # Try IP match first
    if node = find_external_node_by_ip(host_ip_address)
      return node
    end

    # Try instance name match (k8s node name = hostname)
    find_external_node_by_instance_name(instance.name)
  end

  private def find_external_node_by_ip(ip : String) : Configuration::Models::ExternalNode?
    settings.worker_node_pools.each do |pool|
      next unless pool.external?
      if node = pool.external.try(&.nodes.find { |n| n.host == ip })
        return node
      end
    end
    nil
  end

  private def find_external_node_by_instance_name(instance_name : String) : Configuration::Models::ExternalNode?
    settings.worker_node_pools.each do |pool|
      next unless pool.external?
      pool.external.try(&.nodes.each do |node|
        next unless node.manage_hostname
        if settings.external_worker_hostname(pool, node.index) == instance_name
          return node
        end
      end)
    end
    nil
  end

  private def print_skipped_instance(instance)
    output_lines = [
      "=== Instance: #{instance.name} ===",
      "Instance has no IP address, skipping...",
      "",
    ]
    output_lines.each { |line| puts line }
  end

  private def print_execution_summary(total : Int32, failed : Array(String))
    successful = total - failed.size

    puts
    puts "=" * 50
    puts "Execution Summary"
    puts "=" * 50
    puts "Total nodes:     #{total}"
    puts "Successful:      #{successful} #{successful_color(successful, total)}"
    puts "Failed:          #{failed.size} #{failed_color(failed.size)}"
    puts "Failed nodes:    #{failed.join(", ")}" unless failed.empty?
    puts "=" * 50
  end

  private def successful_color(successful : Int32, total : Int32) : String
    if successful == total
      "(#{'✓'.colorize(:green)})"
    else
      "(#{'⚠'.colorize(:yellow)})"
    end
  end

  private def failed_color(failed : Int32) : String
    if failed > 0
      "(#{'✗'.colorize(:red)})"
    else
      ""
    end
  end

  private def default_log_prefix
    "Cluster run"
  end
end
