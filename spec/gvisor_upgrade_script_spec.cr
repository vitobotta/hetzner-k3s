require "spec"
require "file_utils"
require "../src/kubernetes/gvisor_plan"

# Runs templates/gvisor_upgrade.sh, the job of the gvisor plan, under /bin/sh with stubbed curl, gpg,
# dpkg, apt-get, apt-cache and runsc. The node paths it writes are moved into a temporary directory.
private def run_upgrade(version = "20261207-r2", release_status = "200", madison = [] of String,
                        runsc_present = true, install_fails = false, smoke_fails = false)
  directory = File.join(Dir.tempdir, "gvisor-upgrade-#{Random::Secure.hex(6)}")
  bin = File.join(directory, "bin")
  Dir.mkdir_p(bin)
  calls = File.join(directory, "calls")
  source = File.join(directory, "gvisor.list")
  File.write(source, "deb [arch=amd64 signed-by=/k] https://storage.googleapis.com/gvisor/releases 20261130 main\n")

  stub = ->(name : String, body : String) do
    File.write(File.join(bin, name), "#!/bin/sh\necho \"#{name} $*\" >> \"#{calls}\"\n#{body}\n")
    File.chmod(File.join(bin, name), 0o755)
  end

  runsc = <<-SH
    case "$*" in
      --version) cat "#{directory}/runsc-version" ;;
      *do*) exit #{smoke_fails ? 1 : 0} ;;
    esac
    SH

  File.write(File.join(directory, "runsc-version"), "runsc version release-20261130.0\n")
  stub.call("curl", %[case "$*" in *Release*) printf '#{release_status}' ;; *archive.key*) : ;; esac])
  stub.call("gpg", %(while [ $# -gt 0 ]; do [ "$1" = -o ] && : > "$2"; shift; done))
  stub.call("dpkg", "echo amd64")
  stub.call("apt-cache", madison.map { |line| "printf '%s\\n' '#{line}'" }.join("\n"))
  install = install_fails ? "exit 100" : %(echo "runsc version release-${*##*runsc=}" > "#{directory}/runsc-version")
  stub.call("apt-get", %[case "$*" in *runsc=*) #{install} ;; esac])
  stub.call("runsc", runsc) if runsc_present

  script = Kubernetes::GVisorPlan::UPGRADE_SCRIPT
    .gsub("/etc/apt/sources.list.d/gvisor.list", source)
    .gsub("/usr/share/keyrings/gvisor-archive-keyring.gpg", File.join(directory, "keyring.gpg"))

  output = IO::Memory.new
  status = Process.run("/bin/sh", ["-c", script],
    env: {"PATH" => "#{bin}:/usr/bin:/bin", "SYSTEM_UPGRADE_PLAN_LATEST_VERSION" => version},
    output: output, error: output)

  {
    success: status.success?,
    output:  output.to_s,
    calls:   File.exists?(calls) ? File.read_lines(calls) : [] of String,
    source:  File.read(source),
  }
ensure
  FileUtils.rm_rf(directory) if directory
end

private def madison(build : String, channel : String) : String
  "     runsc | #{build} | https://storage.googleapis.com/gvisor/releases #{channel}/main amd64 Packages"
end

private DISTRO = "     runsc | 0.0~20240212-1 | http://archive.ubuntu.com/ubuntu noble/universe amd64 Packages"

describe "templates/gvisor_upgrade.sh" do
  it "moves the node to the newest build of the plan's date and checks it with a sandbox" do
    result = run_upgrade(madison: [DISTRO, madison("20261207.3", "20261207")])

    result[:success].should be_true
    result[:source].should contain("https://storage.googleapis.com/gvisor/releases 20261207 main")
    result[:calls].should contain("curl --proto =https --proto-redir =https -s -o /dev/null -w %{http_code} https://storage.googleapis.com/gvisor/releases/dists/20261207/Release")
    result[:calls].any?(&.starts_with?("apt-get -o DPkg::Lock::Timeout=300 -o Dir::Etc::sourcelist=")).should be_true
    result[:calls].should contain("apt-get -o DPkg::Lock::Timeout=300 install -y --allow-downgrades runsc=20261207.3")
    result[:calls].should contain("runsc --network=none do /bin/true")
    result[:output].should contain("Installing runsc 20261207.3 on a node that has runsc version release-20261130.0")
    result[:output].should contain("runsc 20261207.3 passed its check")
  end

  it "takes the build of the plan's channel, not the newest one on the node" do
    result = run_upgrade(version: "20261130-r3", madison: [madison("20261207.3", "release"), madison("20261130.0", "20261130")])

    result[:success].should be_true
    result[:calls].should contain("apt-get -o DPkg::Lock::Timeout=300 install -y --allow-downgrades runsc=20261130.0")
  end

  it "leaves the apt source alone for a date gVisor never released" do
    result = run_upgrade(version: "20200101-r1", release_status: "404")

    result[:success].should be_false
    result[:output].should contain("the gVisor apt channel 20200101 does not exist")
    result[:source].should contain("releases 20261130 main")
    result[:calls].none?(&.starts_with?("apt-get")).should be_true
  end

  it "leaves the apt source alone when the repository cannot be reached" do
    result = run_upgrade(release_status: "000")

    result[:success].should be_false
    result[:output].should contain("could not reach the gVisor repository")
    result[:source].should contain("releases 20261130 main")
  end

  it "fails when the channel lists no build, without installing the distribution's runsc" do
    result = run_upgrade(madison: [DISTRO])

    result[:success].should be_false
    result[:output].should contain("lists no runsc build")
    result[:calls].none?(&.includes?("install")).should be_true
  end

  it "fails when apt cannot install the build" do
    result = run_upgrade(madison: [madison("20261207.3", "20261207")], install_fails: true)

    result[:success].should be_false
    result[:output].should_not contain("passed its check")
  end

  it "fails, so the node stays cordoned, when the new runsc cannot start a sandbox" do
    result = run_upgrade(madison: [madison("20261207.3", "20261207")], smoke_fails: true)

    result[:success].should be_false
    result[:output].should contain("runsc 20261207.3 failed its check (runsc do /bin/true), so this node stays cordoned")
  end

  it "does nothing on a node without runsc" do
    result = run_upgrade(runsc_present: false, madison: [madison("20261207.3", "20261207")])

    result[:success].should be_true
    result[:output].should contain("runsc is not installed on this node")
    result[:calls].should be_empty
  end
end
