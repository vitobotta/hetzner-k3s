require "./routing_spec_helper"
require "../src/configuration/validators/port_range"
require "../src/configuration/validators/upgrade_settings"
require "../src/configuration/validators/addons_config/cluster_autoscaler"

# What a configuration file can get wrong, and what the user is told about it.
module ConfigurationValidationSpec
  LOCATIONS = ["fsn1", "nbg1", "hel1", "ash"].map_with_index do |name, index|
    Hetzner::Location.from_json({"id" => index, "name" => name, "network_zone" => name == "ash" ? "us-east" : "eu-central"}.to_json)
  end

  def self.masters(yaml : String = "") : Configuration::Models::MasterNodePool
    Configuration::Models::MasterNodePool.from_yaml("instance_type: cpx22\n#{yaml}")
  end

  def self.worker(yaml : String = "") : Configuration::Models::WorkerNodePool
    Configuration::Models::WorkerNodePool.from_yaml("name: web\ninstance_type: cpx22\n#{yaml}")
  end

  def self.location_errors(pool, pool_type : Symbol, masters_pool, private_network : Bool, datastore = "etcd") : Array(String)
    errors = [] of String
    Configuration::Validators::NodePoolConfig::Location.new(errors, pool, pool_type, masters_pool, LOCATIONS, private_network, datastore).validate
    errors
  end

  def self.firewall_rule_errors(yaml : String, index = 3) : Array(String)
    errors = [] of String
    rule = Configuration::Models::NetworkingConfig::FirewallRule.from_yaml(yaml)
    Configuration::Validators::NetworkingConfig::FirewallRule.new(errors, rule, index).validate
    errors
  end

  def self.ssh_errors(yaml : String) : Array(String)
    errors = [] of String
    model = Configuration::Models::NetworkingConfig::SSH.from_yaml(yaml)
    Configuration::Validators::NetworkingConfig::SSH.new(errors, model).validate
    errors
  end

  def self.etcd_errors(yaml : String) : Array(String)
    errors = [] of String
    validator = Configuration::Validators::DatastoreConfig::Etcd.new(errors, Configuration::Models::DatastoreConfig::Etcd.from_yaml(yaml))
    validator.validate_s3_settings
    validator.validate_etcd_settings
    errors
  end

  def self.taint_errors(value : String) : Array(String)
    errors = [] of String
    taints = [Configuration::Models::NodePoolConfig::Taint.from_yaml({"key" => "dedicated", "value" => value}.to_yaml)]
    Configuration::Validators::NodePoolConfig::Taints.new(errors, :workers, taints, "web").validate
    errors
  end
end

describe Configuration::UnknownKeys do
  it "finds nothing in a configuration made of known keys" do
    Configuration::Main.from_yaml(RoutingSpec.config).unknown_keys.should be_empty
  end

  it "reports a key no model reads, with the path it was found at" do
    yaml = RoutingSpec.config
      .sub("cluster_name: routing-test", "cluster_name: routing-test\ncluster_autoscaler:\n  scan_interval: 20s\nenable_public_net_ipv4: false")
      .sub("    use_local_firewall:", "    use_ssh_agent: true\n    use_local_firewall:")
      .sub("  instance_count: 3", "  instance_count: 3\n  location: fsn1")
      .sub("- name: external-workers", "- name: external-workers\n  instance_typ: cpx22")

    Configuration::Main.from_yaml(yaml).unknown_keys.sort.should eq([
      "cluster_autoscaler",
      "enable_public_net_ipv4",
      "masters_pool.location",
      "networking.public_network.use_ssh_agent",
      "worker_node_pools[0].instance_typ",
    ])
  end

  it "leaves out a key that only holds an anchor for other parts of the file" do
    yaml = RoutingSpec.config.sub("cluster_name: routing-test", "cluster_name: routing-test\nx-pool-defaults: &pool\n  instance_type: cpx22")

    Configuration::Main.from_yaml(yaml).unknown_keys.should be_empty
  end

  it "has the loader warn about it without stopping" do
    yaml = RoutingSpec.config.sub("cluster_name: routing-test", "cluster_name: routing-test\nk3s_verison: v1.30.0+k3s1")

    File.tempfile("unknown-keys", ".yaml") do |file|
      file.print(yaml)
      file.flush
      output = IO::Memory.new

      Configuration::Loader.new(file.path, nil, false, output).settings.cluster_name.should eq("routing-test")

      output.to_s.should contain("[Configuration] Warning: k3s_verison is not a setting hetzner-k3s knows, so it is ignored.")
    ensure
      file.delete
    end
  end
end

describe Configuration::Models::DatastoreConfig::Etcd do
  it "has one default snapshot schedule, whether or not the etcd block is there" do
    from_block = Configuration::Models::DatastoreConfig::Etcd.from_yaml("s3_enabled: false")

    from_block.snapshot_schedule_cron.should eq("0 * * * *")
    from_block.snapshot_schedule_cron.should eq(Configuration::Models::DatastoreConfig::Etcd.new.snapshot_schedule_cron)
    from_block.generate_etcd_args.should contain("--etcd-snapshot-schedule-cron='0 * * * *'")
  end

  it "keeps the port of an S3 endpoint given as a URL" do
    endpoint = ->(value : String) { Configuration::Models::DatastoreConfig::Etcd.from_yaml({"s3_endpoint" => value}.to_yaml).s3_endpoint_with_env_fallback }

    endpoint.call("https://minio.example.com:9000").should eq("minio.example.com:9000")
    endpoint.call("https://s3.example.com").should eq("s3.example.com")
    endpoint.call("minio.example.com:9000").should eq("minio.example.com:9000")
    endpoint.call("s3.example.com").should eq("s3.example.com")
  end

  it "renders ordinary S3 values as they are, and quotes the ones a shell would split" do
    yaml = {
      "s3_enabled" => true, "s3_endpoint" => "s3.example.com", "s3_region" => "eu-central-1", "s3_bucket" => "backups",
      "s3_access_key" => "AKIA+/=", "s3_secret_key" => "p@ss word; $(reboot) 'x'", "s3_folder" => "clusters/prod",
    }.to_yaml

    arguments = Configuration::Models::DatastoreConfig::Etcd.from_yaml(yaml).generate_etcd_args

    arguments.should contain("--etcd-s3-endpoint=s3.example.com --etcd-s3-region=eu-central-1 --etcd-s3-bucket=backups --etcd-s3-access-key=AKIA+/= ")
    arguments.should contain(%q(--etcd-s3-secret-key='p@ss word; $(reboot) '\''x'\''' ))
    arguments.should end_with("--etcd-s3-folder=clusters/prod")
  end
end

describe Configuration::Validators::DatastoreConfig::Etcd do
  it "accepts five fields and descriptors" do
    ["0 * * * *", "*/15  3 * * 1-5", " 0 0 * * 0 ", "@hourly", "@every 6h", ""].each do |schedule|
      ConfigurationValidationSpec.etcd_errors({"snapshot_schedule_cron" => schedule}.to_yaml).should be_empty
    end
  end

  it "rejects what is not a schedule" do
    ["0.hourly", "hourly", "0 * * *", "0 * * * * *"].each do |schedule|
      ConfigurationValidationSpec.etcd_errors({"snapshot_schedule_cron" => schedule}.to_yaml).join.should contain("datastore.etcd.snapshot_schedule_cron must have exactly 5 fields")
    end
  end
end

describe "addon blocks" do
  it "parse without repeating enabled" do
    yaml = <<-YAML
    csi_driver:
      manifest_url: https://example.com/csi.yml
    cloud_controller_manager:
      manifest_url: https://example.com/ccm.yml
    system_upgrade_controller:
      crd_manifest_url: https://example.com/crd.yml
    embedded_registry_mirror:
      private_registry_config: ""
    traefik: {}
    YAML

    addons = Configuration::Models::Addons.from_yaml(yaml)

    addons.csi_driver.enabled?.should be_true
    addons.csi_driver.manifest_url.should eq("https://example.com/csi.yml")
    addons.cloud_controller_manager.enabled?.should be_true
    addons.system_upgrade_controller.enabled?.should be_true
    addons.embedded_registry_mirror.enabled?.should be_true
    addons.traefik.enabled?.should be_false
  end

  it "keep their defaults when absent" do
    addons = Configuration::Models::Addons.from_yaml("{}")

    addons.csi_driver.enabled?.should be_true
    addons.embedded_registry_mirror.enabled?.should be_true
    addons.traefik.enabled?.should be_false
    addons.servicelb.enabled?.should be_false
    addons.metrics_server.enabled?.should be_false
  end
end

describe Configuration::Validators::PortRange do
  it "reads a port or a range" do
    Configuration::Validators::PortRange.parse("443").should eq({443, 443})
    Configuration::Validators::PortRange.parse("30000-32767").should eq({30000, 32767})
    Configuration::Validators::PortRange.parse("1-65535").should eq({1, 65535})
  end

  it "is nil for anything else, without raising" do
    ["0", "65536", "99999999999", "443-80", "80-", "-80", "any", "80,443", "80\n", " 80", ""].each do |value|
      Configuration::Validators::PortRange.parse(value).should be_nil
    end
  end
end

describe Configuration::Validators::NetworkingConfig::NodePortRange do
  it "reports a range it cannot use instead of raising on it" do
    ["99999999999", "32767-30000", "0-100", "abc"].each do |value|
      errors = [] of String
      Configuration::Validators::NetworkingConfig::NodePortRange.new(errors, value).validate
      errors.join.should contain("networking.node_port_range must be")
      errors.join.should contain("(given #{value})")
    end
  end

  it "accepts the default" do
    errors = [] of String
    Configuration::Validators::NetworkingConfig::NodePortRange.new(errors, "30000-32767").validate
    errors.should be_empty
  end
end

describe Configuration::Validators::NetworkingConfig::FirewallRule do
  it "accepts a rule that is fine" do
    ConfigurationValidationSpec.firewall_rule_errors("port: \"8000-8100\"\nsource_ips: [\"0.0.0.0/0\"]").should be_empty
    ConfigurationValidationSpec.firewall_rule_errors("protocol: icmp\nsource_ips: [\"0.0.0.0/0\"]").should be_empty
    ConfigurationValidationSpec.firewall_rule_errors("direction: out\nport: \"25\"\ndestination_ips: [\"0.0.0.0/0\"]").should be_empty
  end

  it "says which rule and which key is wrong" do
    ["0", "99999", "443-80"].each do |port|
      ConfigurationValidationSpec.firewall_rule_errors("port: \"#{port}\"\nsource_ips: [\"0.0.0.0/0\"]").should eq([
        "networking.allowed_networks.custom_firewall_rules[3].port must be a port (\"443\"), a range with the lower port first (\"8000-8100\"), both between 1 and 65535, or \"any\" (given #{port})",
      ])
    end
  end

  it "reports a wrong direction once, not as missing networks as well" do
    ConfigurationValidationSpec.firewall_rule_errors("direction: inbound\nsource_ips: [\"0.0.0.0/0\"]").should eq([
      "networking.allowed_networks.custom_firewall_rules[3].direction must be 'in' or 'out' (given inbound)",
    ])
  end

  it "asks for the networks of the rule's direction" do
    ConfigurationValidationSpec.firewall_rule_errors("direction: out\nsource_ips: [\"0.0.0.0/0\"]").should eq([
      "networking.allowed_networks.custom_firewall_rules[3].destination_ips must contain at least one CIDR",
    ])
  end
end

describe Configuration::Validators::NetworkingConfig::SSH do
  it "does not ask for a private key file when the agent holds the key" do
    public_key = File.join(__DIR__, "fixtures", "test_ssh_key.pub")

    with_agent = ConfigurationValidationSpec.ssh_errors("use_agent: true\nprivate_key_path: /nonexistent/key\npublic_key_path: #{public_key}")
    without_agent = ConfigurationValidationSpec.ssh_errors("private_key_path: /nonexistent/key\npublic_key_path: #{public_key}")

    with_agent.should be_empty
    without_agent.should eq(["networking.ssh.private_key_path: there is no file at /nonexistent/key"])
  end

  it "names the key and the path of a key that is a directory" do
    errors = ConfigurationValidationSpec.ssh_errors("private_key_path: #{__DIR__}\npublic_key_path: #{__DIR__}")

    errors.should eq([
      "networking.ssh.private_key_path: #{__DIR__} is a directory, not a private key file",
      "networking.ssh.public_key_path: #{__DIR__} is a directory, not a public key file",
    ])
  end

  it "rejects a port sshd cannot listen on" do
    [0, 70000, -1].each do |port|
      ConfigurationValidationSpec.ssh_errors("use_agent: true\nport: #{port}\npublic_key_path: #{File.join(__DIR__, "fixtures", "test_ssh_key.pub")}").should eq([
        "networking.ssh.port must be between 1 and 65535 (given #{port})",
      ])
    end
  end
end

describe Configuration::Validators::NodePoolConfig::Autoscaling do
  it "rejects a negative minimum and shows the bounds it was given" do
    errors = [] of String
    pool = ConfigurationValidationSpec.worker("autoscaling:\n  enabled: true\n  min_instances: -1\n  max_instances: 3")
    Configuration::Validators::NodePoolConfig::Autoscaling.new(errors, pool).validate
    errors.should eq(["Autoscaling settings for pool web are invalid: min_instances cannot be negative (given -1)"])

    errors = [] of String
    pool = ConfigurationValidationSpec.worker("autoscaling:\n  enabled: true\n  min_instances: 3\n  max_instances: 2")
    Configuration::Validators::NodePoolConfig::Autoscaling.new(errors, pool).validate
    errors.join.should contain("(given min_instances 3, max_instances 2)")
  end
end

describe Configuration::Validators::NodePoolConfig::Taints do
  it "accepts a value with or without one of the three effects" do
    ["gpu", "gpu:NoSchedule", "gpu:PreferNoSchedule", "gpu:NoExecute", ":NoSchedule"].each do |value|
      ConfigurationValidationSpec.taint_errors(value).should be_empty
    end
  end

  it "rejects an effect the kubelet does not know, and says which pool and taint" do
    ["gpu:NoSchedul", "gpu:noschedule", "gpu:NoSchedule:extra"].each do |value|
      ConfigurationValidationSpec.taint_errors(value).should eq([
        "Worker node pool 'web' has the taint dedicated=#{value}, whose effect must be one of NoSchedule, PreferNoSchedule, NoExecute (written as value:Effect)",
      ])
    end
  end
end

describe Configuration::Validators::NodePoolConfig::Location do
  it "rejects a location that does not exist even without a private network" do
    masters = ConfigurationValidationSpec.masters
    pool = ConfigurationValidationSpec.worker("location: fns1")

    ConfigurationValidationSpec.location_errors(pool, :workers, masters, false).should eq([
      "Worker node pool 'web': fns1 is not a Hetzner location (available: ash, fsn1, hel1, nbg1)",
    ])
  end

  it "wants a location for every master, whatever the network and the datastore" do
    masters = ConfigurationValidationSpec.masters("instance_count: 3\nlocations: [fsn1]")

    [true, false].each do |private_network|
      ConfigurationValidationSpec.location_errors(masters, :masters, masters, private_network, "external").should eq([
        "masters_pool.locations must list one location per master (1 given for 3 masters)",
      ])
    end
  end

  it "still ignores spare master locations where it always did" do
    masters = ConfigurationValidationSpec.masters("instance_count: 1\nlocations: [fsn1, nbg1]")

    ConfigurationValidationSpec.location_errors(masters, :masters, masters, false, "external").should be_empty
    ConfigurationValidationSpec.location_errors(masters, :masters, masters, true, "external").join.should contain("one location per master")
  end

  it "names a master location that does not exist" do
    masters = ConfigurationValidationSpec.masters("instance_count: 3\nlocations: [fsn1, nbg, hel1]")

    ConfigurationValidationSpec.location_errors(masters, :masters, masters, false, "external").should eq([
      "masters_pool.locations: nbg is not a Hetzner location (available: ash, fsn1, hel1, nbg1)",
    ])
  end

  it "keeps the network zone rule to the cases it applies to" do
    masters = ConfigurationValidationSpec.masters("instance_count: 3\nlocations: [fsn1, nbg1, ash]")
    pool = ConfigurationValidationSpec.worker("location: ash")
    european_masters = ConfigurationValidationSpec.masters

    ConfigurationValidationSpec.location_errors(masters, :masters, masters, true).join.should contain("spans eu-central, us-east")
    ConfigurationValidationSpec.location_errors(masters, :masters, masters, false, "external").should be_empty
    ConfigurationValidationSpec.location_errors(pool, :workers, european_masters, true).join.should contain("is in ash (network zone us-east)")
    ConfigurationValidationSpec.location_errors(pool, :workers, european_masters, false).should be_empty
  end

  it "does not raise for a worker pool when the masters have no location at all" do
    masters = ConfigurationValidationSpec.masters("locations: []")

    ConfigurationValidationSpec.location_errors(ConfigurationValidationSpec.worker, :workers, masters, true).should be_empty
    ConfigurationValidationSpec.location_errors(masters, :masters, masters, true).join.should contain("0 given for 1 masters")
  end
end

describe Configuration::Validators::NetworkingConfig::PublicNetwork do
  # The local firewall no longer asks a server for the node addresses, so the URL is optional and
  # an existing one is accepted (the loader says it can go).
  it "no longer wants an IP query server, and still accepts one" do
    with_url = RoutingSpec.config(false).sub("use_local_firewall: true", "use_local_firewall: true\n    hetzner_ips_query_server_url: https://ips.example.com")
    [RoutingSpec.config(false), with_url, RoutingSpec.config(true)].each do |config|
      settings = Configuration::Main.from_yaml(config)
      errors = [] of String

      Configuration::Validators::NetworkingConfig::PublicNetwork.new(errors, settings.networking.public_network, settings).validate

      errors.should be_empty
    end
  end

  it "accepts IPv4 addresses and networks as additional trusted networks" do
    yaml = RoutingSpec.config(false).sub("use_local_firewall: true", "use_local_firewall: true\n    additional_trusted_networks: [\"203.0.113.7\", \"198.51.100.0/24\"]")
    settings = Configuration::Main.from_yaml(yaml)
    errors = [] of String

    Configuration::Validators::NetworkingConfig::PublicNetwork.new(errors, settings.networking.public_network, settings).validate

    errors.should be_empty
    settings.networking.public_network.additional_trusted_networks.should eq(["203.0.113.7", "198.51.100.0/24"])
  end

  it "rejects additional trusted networks that are invalid, IPv6 or the whole internet" do
    {
      "not-a-network" => "is not a valid IPv4 address or network",
      "2001:db8::/32" => "is not an IPv4 address or network",
      "0.0.0.0/0"     => "would trust the whole internet",
    }.each do |cidr, message|
      yaml = RoutingSpec.config(false).sub("use_local_firewall: true", "use_local_firewall: true\n    additional_trusted_networks: [\"#{cidr}\"]")
      settings = Configuration::Main.from_yaml(yaml)
      errors = [] of String

      Configuration::Validators::NetworkingConfig::PublicNetwork.new(errors, settings.networking.public_network, settings).validate

      errors.join.should contain("#{cidr} #{message}")
    end
  end
end

describe Configuration::Validators::AddonsConfig::ClusterAutoscaler do
  it "checks the local manifest path before anything is created" do
    errors = [] of String
    model = Configuration::Models::AddonsConfig::ClusterAutoscaler.from_yaml("local_manifest_path: /nonexistent/autoscaler.yaml")
    Configuration::Validators::AddonsConfig::ClusterAutoscaler.new(errors, model).validate
    errors.should eq(["addons.cluster_autoscaler.local_manifest_path: there is no file at /nonexistent/autoscaler.yaml"])

    errors = [] of String
    model = Configuration::Models::AddonsConfig::ClusterAutoscaler.from_yaml("local_manifest_path: #{__FILE__}")
    Configuration::Validators::AddonsConfig::ClusterAutoscaler.new(errors, model).validate
    errors.should be_empty
  end

  it "does not look for a manifest the disabled addon will never read" do
    errors = [] of String
    model = Configuration::Models::AddonsConfig::ClusterAutoscaler.from_yaml("enabled: false\nlocal_manifest_path: /nonexistent/autoscaler.yaml")
    Configuration::Validators::AddonsConfig::ClusterAutoscaler.new(errors, model).validate
    errors.should be_empty
  end
end
