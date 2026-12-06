require "./routing_spec_helper"

# `run` used to upload a script inside a here-document ending at `EOF`, report a script that
# failed as a success, and always exit 0. These examples run the generated shell for real, locally,
# in place of a node.
module RunCommandSpec
  MARKER = "hetzner-k3s-exit-status-0123456789abcdef"

  # Runs what a node would run, and returns what SSH would have captured.
  def self.on_node(payload : String) : String
    output = IO::Memory.new
    Process.run("bash", ["-c", Cluster::Run.remote_shell(payload, false, MARKER)], output: output, error: output)
    output.to_s
  end

  def self.outcome(payload : String) : Cluster::Run::Outcome
    Cluster::Run.parse_outcome(on_node(payload), MARKER)
  end

  # The same, on a node where no file can be written.
  def self.outcome_without_disk_space(payload : String) : Cluster::Run::Outcome
    output = IO::Memory.new
    Process.run("bash", ["-c", "ulimit -f 0\n" + Cluster::Run.remote_shell(payload, false, MARKER)], output: output, error: output)
    Cluster::Run.parse_outcome(output.to_s, MARKER)
  end

  # Stands in for SSH: runs the command locally, and fails like SSH does for a node named "down".
  class LocalSSH < Util::SSH
    def run(instance, port, command, use_ssh_agent, print_output = true, disable_log_prefix = false, capture_output = false)
      raise IO::Error.new("SSH command failed on #{instance.name}: connection refused") if instance.name == "down"

      output = IO::Memory.new
      Process.run("bash", ["-c", command], output: output, error: output)
      output.to_s.strip
    end
  end

  class Run < Cluster::Run
    getter printed = IO::Memory.new

    def failed(instances, payload)
      execute_on_each_instance(instances, "Script", payload)
    end

    private def print(*objects) : Nil
      @printed.print(*objects)
    end

    private def resolve_ssh_for_instance(instance, host_ip_address) : {Util::SSH, Hetzner::Instance, Int32, Bool, Bool}
      {LocalSSH.new("/nonexistent/test-key"), instance, 22, false, false}
    end
  end

  def self.instance(name)
    Hetzner::Instance.new(1, "running", name, "10.20.0.5", "192.0.2.5")
  end
end

describe Cluster::Run do
  describe ".remote_shell" do
    it "runs a script that has a here-document ending at EOF of its own, whole" do
      script = "cat <<EOF\nfrom the here-document\nEOF\necho after the here-document\n"

      outcome = RunCommandSpec.outcome(script)

      outcome.exit_status.should eq(0)
      outcome.output.should eq("from the here-document\nafter the here-document")
    end

    it "passes quotes and dollar signs through untouched" do
      outcome = RunCommandSpec.outcome(%q(name='it'"'"'s'; echo "$name" '$HOME'))

      outcome.output.should eq("it's $HOME")
    end

    it "reports the exit status of a script that fails, with what it printed" do
      outcome = RunCommandSpec.outcome("echo to stdout\necho to stderr >&2\nexit 3\n")

      outcome.exit_status.should eq(3)
      outcome.success?.should be_false
      outcome.output.should eq("to stdout\nto stderr")
    end

    it "is not fooled by a script that prints a line looking like a success" do
      outcome = RunCommandSpec.outcome("echo 'Exit code: 0'\nexit 1\n")

      outcome.exit_status.should eq(1)
    end

    it "keeps the last line of output that has no trailing newline" do
      outcome = RunCommandSpec.outcome("printf 'no newline'")

      outcome.exit_status.should eq(0)
      outcome.output.should eq("no newline")
    end

    it "leaves no temporary file behind" do
      outcome = RunCommandSpec.outcome("echo \"$0\"")

      File.exists?(outcome.output).should be_false
    end

    it "reports a failure, and runs nothing, when the payload cannot be written to the node" do
      outcome = RunCommandSpec.outcome_without_disk_space("echo this must not run")

      outcome.exit_status.should eq(1)
      outcome.output.should contain("Could not write the command to a temporary file on this node")
      outcome.output.should_not contain("this must not run\n")
    end

    it "runs the payload with sudo when asked to" do
      Cluster::Run.remote_shell("true", true, RunCommandSpec::MARKER).should contain(%(\nsudo bash "$payload" 2>&1\n))
    end
  end

  describe ".parse_outcome" do
    it "has no exit status when the node never reported one" do
      outcome = Cluster::Run.parse_outcome("bash: something went wrong\n", RunCommandSpec::MARKER)

      outcome.exit_status.should be_nil
      outcome.success?.should be_false
      outcome.output.should eq("bash: something went wrong")
    end

    it "reads the status of a payload that printed bytes that are not UTF-8" do
      outcome = Cluster::Run.parse_outcome("caf\xff\n#{RunCommandSpec::MARKER}:0\n", RunCommandSpec::MARKER)

      outcome.exit_status.should eq(0)
      outcome.output.should start_with("caf")
    end

    it "reads the status when something was printed after it" do
      outcome = Cluster::Run.parse_outcome("done\n\n#{RunCommandSpec::MARKER}:0\nfrom a background job\n", RunCommandSpec::MARKER)

      outcome.exit_status.should eq(0)
      outcome.output.should eq("done\nfrom a background job")
    end
  end

  it "counts a node whose script fails, and a node it cannot reach, as failed" do
    RoutingSpec.with_loader do |loader|
      run = RunCommandSpec::Run.new(loader)
      instances = [RunCommandSpec.instance("up"), RunCommandSpec.instance("down")]

      run.failed(instances, "exit 0").should eq(["down"])
      run.failed(instances, "echo broken; exit 2").should eq(["down", "up"])
      run.failed([RunCommandSpec.instance("up")], "exit 0").should be_empty

      printed = run.printed.to_s
      printed.should contain("=== Instance: up (192.0.2.5) ===\nbroken\n")
      printed.should contain("Script failed (exit code 2)")
      printed.should contain("Could not run on down: SSH command failed on down: connection refused")
      printed.should contain("=== Instance: up (192.0.2.5) ===\nScript completed successfully\n\n")
    end
  end
end
