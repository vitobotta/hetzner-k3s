require "./routing_spec_helper"

# gVisor is opt-in and adds a runtime to containerd, which k3s reads only at startup. These examples
# pin the three things the addon has to get right: it stays out of the rendered script while disabled,
# it installs runsc from the right apt channel and registers the runtime when enabled, and it restarts
# k3s on a node that already exists so the runtime is actually loaded.
GVISOR_STUBS = <<-BASH
  apt-get() { :; }
  gpg() { :; }
  dpkg() { echo amd64; }
  runsc() { :; }
  BASH

# What `apt-cache madison runsc` prints on a Ubuntu 24.04 node: the distribution's own old build comes
# first, so a script that took the first line would install it instead of the gVisor one.
DISTRO_RUNSC  = "     runsc | 0.0~20230807.0-4ubuntu0.24.04.3 | http://archive.ubuntu.com/ubuntu noble-updates/universe amd64 Packages"
RELEASE_RUNSC = "     runsc | 20261207.3 | https://storage.googleapis.com/gvisor/releases release/main amd64 Packages"
DATED_RUNSC   = "     runsc | 20261116.1 | https://storage.googleapis.com/gvisor/releases 20261116/main amd64 Packages"
# Another apt repository whose suite is also called "release": only the gVisor repository counts.
OTHER_RUNSC = "     runsc | 99990101.0 | https://apt.example.com/debian release/main amd64 Packages"

# apt stubs for a node without runsc: every apt-get call is recorded, and installing runsc is what
# makes the command exist, so the script's final presence check sees the result of the install. They
# are executables on PATH rather than shell functions, because dash, the sh cloud-init uses on Ubuntu,
# rejects a function named apt-get. They live next to the harness's calls file, which it deletes.
private def gvisor_apt_stubs(madison : Array(String), install_fails = false, runsc_present = false, release_status = "404") : String
  create_runsc = %(printf '#!/bin/sh\\n' > "$GVISOR_BIN/runsc"; chmod +x "$GVISOR_BIN/runsc")
  install = install_fails ? "exit 100" : create_runsc
  madison_lines = madison.map { |line| "printf '%s\\n' '#{line}'" }.join("; ")

  <<-SH
    GVISOR_BIN="$(dirname "$TEST_CALLS")/gvisor-bin"
    mkdir -p "$GVISOR_BIN"
    printf '#!/bin/sh\\n' > "$GVISOR_BIN/gpg"
    printf '#!/bin/sh\\necho amd64\\n' > "$GVISOR_BIN/dpkg"
    cat > "$GVISOR_BIN/apt-get" <<STUB
    #!/bin/sh
    echo "apt-get \\$*" >> "$TEST_CALLS"
    case "\\$*" in
      *runsc=*) #{install} ;;
    esac
    STUB
    cat > "$GVISOR_BIN/apt-cache" <<'STUB'
    #!/bin/sh
    #{madison_lines}
    STUB
    chmod +x "$GVISOR_BIN/gpg" "$GVISOR_BIN/dpkg" "$GVISOR_BIN/apt-get" "$GVISOR_BIN/apt-cache"
    #{runsc_present ? create_runsc : ""}
    PATH="$GVISOR_BIN:$PATH"
    export PATH
    TEST_GVISOR_RELEASE_STATUS=#{release_status}
    SH
end

private def gvisor_validator_errors(version : String, enabled = true, upgrade_controller = true) : Array(String)
  errors = [] of String
  model = Configuration::Models::AddonsConfig::GVisor.new(enabled, version)
  controller = Configuration::Models::AddonsConfig::SystemUpgradeController.from_yaml("enabled: #{upgrade_controller}")
  Configuration::Validators::AddonsConfig::GVisor.new(errors, model, controller).validate
  errors
end

private def gvisor_yaml(enabled : Bool = true, schedulable : Bool = false, version : String? = nil)
  builder = String::Builder.new
  builder << "addons:\n  gvisor:\n    enabled: #{enabled}\n"
  builder << "    version: \"#{version}\"\n" if version
  builder << "schedule_workloads_on_masters: #{schedulable}\n"

  RoutingSpec.config + "\n" + builder.to_s
end

describe Configuration::Models::AddonsConfig::GVisor do
  it "is disabled by default and pins a gVisor release date" do
    model = Configuration::Models::AddonsConfig::GVisor.new

    model.enabled?.should be_false
    model.version.should eq(Configuration::Models::AddonsConfig::GVisor::DEFAULT_VERSION)
    model.version.should match(/\A\d{8}\z/)
    Configuration::Main.from_yaml(RoutingSpec.config).addons.gvisor.enabled?.should be_false
  end

  it "reads the toggle and the version" do
    settings = Configuration::Main.from_yaml(gvisor_yaml(version: "20250101.0"))

    settings.addons.gvisor.enabled?.should be_true
    settings.addons.gvisor.version.should eq("20250101.0")
  end
end

describe Configuration::Validators::AddonsConfig::GVisor do
  it "accepts latest and a release date with or without its point suffix" do
    ["latest", "20261116", "20261116.0", "20261207.3"].each do |version|
      gvisor_validator_errors(version).should be_empty
    end
  end

  it "rejects anything that does not name an apt channel" do
    ["", "release", "2026-11-16", "20261116.", "v20261116", "20261116.0; reboot", "LATEST"].each do |version|
      errors = gvisor_validator_errors(version)
      errors.size.should eq(1)
      errors.first.should contain(%(addons.gvisor.version must be "latest" or a gVisor release date))
      errors.first.should contain(version.inspect)
    end
  end

  it "ignores the version while the addon is disabled" do
    gvisor_validator_errors("release", enabled: false).should be_empty
  end

  it "needs the System Upgrade Controller, which upgrades runsc on the nodes" do
    errors = gvisor_validator_errors("latest", upgrade_controller: false)

    errors.should eq(["addons.gvisor needs addons.system_upgrade_controller.enabled: true, since the System Upgrade Controller is what upgrades runsc on the nodes"])
    gvisor_validator_errors("latest", enabled: false, upgrade_controller: false).should be_empty
  end

  it "runs from the create settings validator" do
    cache_path = File.expand_path("#{ENV["HOME"]}/.hetzner-k3s/k3s-releases.yaml")
    unless File.exists?(cache_path) && Time.utc - File.info(cache_path).modification_time <= 7.days
      Dir.mkdir_p(File.dirname(cache_path))
      File.write(cache_path, ["v1.35.0+k3s1"].to_yaml)
    end

    yaml = gvisor_yaml(version: "release").sub("hetzner_token: \"\"", "hetzner_token: fake")

    RoutingSpec.with_loader(yaml) do |loader|
      errors = [] of String
      Configuration::Validators::CreateSettings.new(
        errors: errors,
        settings: loader.settings,
        kubeconfig_path: loader.kubeconfig_path,
        hetzner_client: loader.hetzner_client,
        masters_pool: loader.masters_pool,
        instance_types: [] of Hetzner::InstanceType,
        all_locations: [] of Hetzner::Location
      ).validate

      errors.any?(&.includes?("addons.gvisor.version must be")).should be_true
    end
  end
end

describe "gVisor node scripts" do
  it "renders nothing for gVisor while the addon is disabled" do
    RoutingSpec.with_loader(gvisor_yaml(enabled: false)) do |loader|
      [RoutingSpec.worker_script(loader), RoutingSpec.master_script(loader)].each do |script|
        script.should_not contain("runsc")
        script.should_not contain("agent/etc/containerd")
      end
    end
  end

  it "installs the pinned default release through its dated channel" do
    default = Configuration::Models::AddonsConfig::GVisor::DEFAULT_VERSION
    channel_build = "     runsc | #{default}.3 | https://storage.googleapis.com/gvisor/releases #{default}/main amd64 Packages"

    RoutingSpec.with_loader(gvisor_yaml) do |loader|
      script = RoutingSpec.worker_script(loader)
      script.should contain(%(GVISOR_CHANNEL="#{default}"))

      result = RoutingSpec.install(script, unit_present: true, registries: RoutingSpec.registries(loader),
        extra_stubs: gvisor_apt_stubs([DISTRO_RUNSC, RELEASE_RUNSC, channel_build]))

      result[:success].should be_true
      result[:apt_source].as(String).should contain("https://storage.googleapis.com/gvisor/releases #{default} main")
      result[:calls].should contain("apt-get install -y runsc=#{default}.3")
    end
  end

  it "renders the channel of the configured date and registers the containerd runtime" do
    RoutingSpec.with_loader(gvisor_yaml(version: "20250101.0")) do |loader|
      [RoutingSpec.worker_script(loader), RoutingSpec.master_script(loader)].each do |script|
        script.should contain(%(GVISOR_CHANNEL="20250101"))
        script.should_not contain("GVISOR_UPGRADED_BY_PLAN")
        script.should contain(%(apt-get install -y "runsc=$GVISOR_BUILD"))
        script.should contain(%([plugins."io.containerd.grpc.v1.cri".containerd.runtimes.runsc]))
        script.should contain("command -v apt-get")
        script.should contain("containerd_changed=false")
      end
    end
  end

  it "restarts k3s-agent on an existing worker when the containerd template is new" do
    RoutingSpec.with_loader(gvisor_yaml(version: "latest")) do |loader|
      result = RoutingSpec.install(RoutingSpec.worker_script(loader),
        unit_present: true, registries: RoutingSpec.registries(loader), extra_stubs: GVISOR_STUBS)

      result[:success].should be_true
      result[:output].should contain("containerd gVisor configuration changed; restarting k3s-agent")
      result[:calls].should contain("systemctl restart k3s-agent")
      result[:containerd_template].as(String).should contain(%(runtime_type = "io.containerd.runsc.v1"))
    end
  end

  it "leaves systemd alone on a worker that already has the template" do
    RoutingSpec.with_loader(gvisor_yaml(version: "latest")) do |loader|
      script = RoutingSpec.worker_script(loader)
      first = RoutingSpec.install(script,
        unit_present: true, registries: RoutingSpec.registries(loader), extra_stubs: GVISOR_STUBS)
      template = first[:containerd_template].as(String)

      second = RoutingSpec.install(script,
        unit_present: true, registries: RoutingSpec.registries(loader), extra_stubs: GVISOR_STUBS,
        containerd_template: template)

      second[:success].should be_true
      second[:output].should_not contain("containerd gVisor configuration changed")
      second[:calls].should_not contain("systemctl restart k3s-agent")
      second[:containerd_template].should eq(template)
    end
  end

  it "restarts k3s on a master that can schedule workloads" do
    RoutingSpec.with_loader(gvisor_yaml(schedulable: true, version: "latest")) do |loader|
      result = RoutingSpec.install(RoutingSpec.master_script(loader), agent_state: "active", extra_stubs: GVISOR_STUBS)

      result[:success].should be_true
      result[:calls].should contain("systemctl restart k3s")
      result[:output].should contain("restarting k3s so runsc is loaded")
    end
  end

  it "keeps the new template without restarting a master that cannot schedule workloads" do
    RoutingSpec.with_loader(gvisor_yaml(schedulable: false, version: "latest")) do |loader|
      result = RoutingSpec.install(RoutingSpec.master_script(loader), agent_state: "active", extra_stubs: GVISOR_STUBS)

      result[:success].should be_true
      result[:calls].should_not contain("systemctl restart k3s")
      result[:output].should contain("takes effect when k3s next restarts on this master")
      result[:containerd_template].as(String).should contain(%(runtime_type = "io.containerd.runsc.v1"))
    end
  end

  it "installs the release channel's gVisor build on a node without runsc, under bash and sh" do
    RoutingSpec.with_loader(gvisor_yaml(version: "latest")) do |loader|
      [RoutingSpec.worker_script(loader), RoutingSpec.master_script(loader)].each do |script|
        ["bash", "sh"].each do |shell|
          result = RoutingSpec.install(script, shell: shell, unit_present: true, registries: RoutingSpec.registries(loader),
            extra_stubs: gvisor_apt_stubs([DISTRO_RUNSC, OTHER_RUNSC, RELEASE_RUNSC]))

          result[:success].should be_true
          result[:apt_source].as(String).should contain("https://storage.googleapis.com/gvisor/releases release main")
          result[:calls].should contain("apt-get install -y runsc=20261207.3")
          result[:calls].none?(&.includes?("0.0~20230807")).should be_true
          result[:calls].none?(&.includes?("99990101.0")).should be_true
          result[:containerd_template].as(String).should contain(%(runtime_type = "io.containerd.runsc.v1"))
        end
      end
    end
  end

  it "leaves an installed runsc to the upgrade plan, whatever the version" do
    ["latest", "20261116"].each do |version|
      RoutingSpec.with_loader(gvisor_yaml(version: version)) do |loader|
        [RoutingSpec.worker_script(loader), RoutingSpec.master_script(loader)].each do |script|
          result = RoutingSpec.install(script, unit_present: true, registries: RoutingSpec.registries(loader),
            extra_stubs: gvisor_apt_stubs([DISTRO_RUNSC, RELEASE_RUNSC, DATED_RUNSC], runsc_present: true), shell: "sh")

          result[:success].should be_true
          result[:output].should contain("the gvisor plan of the System Upgrade Controller upgrades it")
          result[:calls].none?(&.starts_with?("apt-get")).should be_true
          result[:apt_source].should be_nil
          result[:containerd_template].as(String).should contain(%(runtime_type = "io.containerd.runsc.v1"))
        end
      end
    end
  end

  it "installs the date create resolved for latest" do
    RoutingSpec.with_loader(gvisor_yaml(version: "latest")) do |loader|
      loader.settings.addons.gvisor.resolved_date = "20261116"
      script = RoutingSpec.worker_script(loader)
      script.should contain(%(GVISOR_CHANNEL="20261116"))

      result = RoutingSpec.install(script, unit_present: true, registries: RoutingSpec.registries(loader),
        extra_stubs: gvisor_apt_stubs([DISTRO_RUNSC, RELEASE_RUNSC, DATED_RUNSC]))

      result[:success].should be_true
      result[:apt_source].as(String).should contain("https://storage.googleapis.com/gvisor/releases 20261116 main")
      result[:calls].should contain("apt-get install -y runsc=20261116.1")
    end
  end

  it "installs the channel's build whatever the point suffix of the configured date" do
    RoutingSpec.with_loader(gvisor_yaml(version: "20261116.0")) do |loader|
      [RoutingSpec.worker_script(loader), RoutingSpec.master_script(loader)].each do |script|
        result = RoutingSpec.install(script, unit_present: true, registries: RoutingSpec.registries(loader),
          extra_stubs: gvisor_apt_stubs([DISTRO_RUNSC, RELEASE_RUNSC, DATED_RUNSC]))

        result[:success].should be_true
        result[:apt_source].as(String).should contain("https://storage.googleapis.com/gvisor/releases 20261116 main")
        result[:calls].should contain("apt-get install -y runsc=20261116.1")
        result[:calls].none?(&.includes?("runsc=20261207.3")).should be_true
      end
    end
  end

  {"master" => true, "worker" => false}.each do |role, master|
    it "stops the #{role} and removes the apt source when the channel does not exist" do
      RoutingSpec.with_loader(gvisor_yaml(version: "20200101")) do |loader|
        script = master ? RoutingSpec.master_script(loader) : RoutingSpec.worker_script(loader)
        result = RoutingSpec.install(script, unit_present: true, registries: RoutingSpec.registries(loader),
          extra_stubs: gvisor_apt_stubs([DISTRO_RUNSC]))

        result[:success].should be_false
        result[:output].should contain("ERROR: the gVisor apt channel 20200101 does not exist; check addons.gvisor.version")
        result[:output].should_not contain("could not reach")
        result[:calls].none?(&.includes?("runsc=")).should be_true
        result[:apt_source].should be_nil
        result[:containerd_template].should be_nil
      end
    end
  end

  {"master" => true, "worker" => false}.each do |role, master|
    it "blames the network, not the version, if the #{role} cannot read an existing channel" do
      RoutingSpec.with_loader(gvisor_yaml(version: "20261207")) do |loader|
        script = master ? RoutingSpec.master_script(loader) : RoutingSpec.worker_script(loader)
        result = RoutingSpec.install(script, unit_present: true, registries: RoutingSpec.registries(loader),
          extra_stubs: gvisor_apt_stubs([DISTRO_RUNSC], release_status: "000"), shell: "sh")

        result[:success].should be_false
        result[:output].should contain("ERROR: runsc could not be read from the gVisor apt channel 20261207: the node could not reach the gVisor repository or its signing key")
        result[:output].should contain("answered HTTP status 000")
        result[:output].should_not contain("check addons.gvisor.version")
        result[:apt_source].should be_nil
      end
    end
  end

  it "stops when apt cannot install the build" do
    RoutingSpec.with_loader(gvisor_yaml(version: "20261116")) do |loader|
      result = RoutingSpec.install(RoutingSpec.worker_script(loader), unit_present: true, registries: RoutingSpec.registries(loader),
        extra_stubs: gvisor_apt_stubs([DATED_RUNSC], install_fails: true))

      result[:success].should be_false
      result[:output].should contain("ERROR: gVisor (runsc 20261116.1) could not be installed")
      result[:containerd_template].should be_nil
    end
  end
end
