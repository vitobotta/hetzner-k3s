require "./routing_spec_helper"

private SECRET_NAMES = Configuration::SecretEnvironment::KEYS

# Clears every secret variable for the example and restores the caller's values afterwards, so a
# token exported on the machine running the specs cannot leak into the precedence checks.
private def with_secret_env(values : Hash(String, String) = {} of String => String, dot_env : Hash(String, String) = {} of String => String, &)
  previous = SECRET_NAMES.to_h { |name| {name, ENV[name]?} }
  SECRET_NAMES.each { |name| ENV.delete(name) }
  values.each { |name, value| ENV[name] = value }
  Configuration::SecretEnvironment.values = dot_env
  yield
ensure
  Configuration::SecretEnvironment.reset
  previous.try &.each { |name, value| value.nil? ? ENV.delete(name) : (ENV[name] = value) }
end

private def with_config_dir(dot_env : String?, mode : Int32 = 0o600, &)
  dir = File.join(Dir.tempdir, "hk3s-dotenv-#{Random::Secure.hex(6)}")
  Dir.mkdir_p(dir)
  config_path = File.join(dir, "cluster.yaml")
  File.write(config_path, RoutingSpec.config)

  if dot_env
    env_path = File.join(dir, ".env")
    File.write(env_path, dot_env)
    File.chmod(env_path, mode)
  end

  yield config_path, dir
ensure
  FileUtils.rm_rf(dir) if dir
end

# The routing config with its external pool switched to Robot, optionally with robot_user set there.
private def robot_cluster_yaml(robot_user : String? = nil) : String
  yaml = RoutingSpec.config
  line = yaml.lines.find(&.includes?("provider: generic")).not_nil!
  indent = line[0, line.index("provider").not_nil!]
  extra = robot_user ? "\n#{indent}robot_user: #{robot_user}" : ""
  yaml.sub("#{indent}provider: generic", "#{indent}provider: robot#{extra}")
end

private def robot(yaml : String = "provider: robot") : Configuration::Models::ExternalConfig
  Configuration::Models::ExternalConfig.from_yaml(yaml)
end

describe Configuration::SecretEnvironment do
  describe ".parse" do
    it "reads KEY=value lines, with or without export" do
      values = Configuration::SecretEnvironment.parse("ROBOT_USER=alice\nexport ROBOT_PASSWORD = s3cret\n").values
      values.should eq({"ROBOT_USER" => "alice", "ROBOT_PASSWORD" => "s3cret"})
    end

    it "skips blank lines and comments" do
      parsed = Configuration::SecretEnvironment.parse("# a comment\n\n   # indented\nROBOT_USER=alice\n")
      parsed.values.should eq({"ROBOT_USER" => "alice"})
      parsed.invalid_lines.should be_empty
    end

    it "keeps quoted values as written and unescapes double quotes" do
      values = Configuration::SecretEnvironment.parse(%(A="p a#ss \\"q\\""\nB='lit #eral \\n'\n)).values
      values["A"].should eq(%(p a#ss "q"))
      values["B"].should eq("lit #eral \\n")
    end

    it "ends an unquoted value at a space before #, but keeps a # inside the value" do
      values = Configuration::SecretEnvironment.parse("A=abc # note\nB=pass#word\n").values
      values["A"].should eq("abc")
      values["B"].should eq("pass#word")
    end

    it "drops the quotes of a quoted value followed by a comment" do
      values = Configuration::SecretEnvironment.parse(%(A="pw with space" # robot\nB='x' # c\nC="a \\"q\\" b"\t# c\n)).values
      values["A"].should eq("pw with space")
      values["B"].should eq("x")
      values["C"].should eq(%(a "q" b))
    end

    it "reports malformed lines by number and lets a later line win" do
      parsed = Configuration::SecretEnvironment.parse("A=1\nnot a pair\nA=2\n1BAD=x\n")
      parsed.values.should eq({"A" => "2"})
      parsed.invalid_lines.should eq([2, 4])
    end
  end

  describe ".load" do
    it "reads the .env next to the configuration file and names the keys, never the values" do
      with_secret_env do
        with_config_dir("ROBOT_USER=alice\nROBOT_PASSWORD=s3cret\nUNRELATED=1\n") do |config_path, dir|
          output = IO::Memory.new
          Configuration::SecretEnvironment.load(config_path, output)

          Configuration::SecretEnvironment.fetch("ROBOT_USER").should eq("alice")
          Configuration::SecretEnvironment.from_dot_env("UNRELATED").should be_nil
          output.to_s.should contain("Read ROBOT_PASSWORD, ROBOT_USER from #{File.join(dir, ".env")}")
          output.to_s.should_not contain("s3cret")
          output.to_s.should_not contain("alice")
          ENV["ROBOT_USER"]?.should be_nil
        end
      end
    end

    it "is silent and empty without a .env" do
      with_secret_env(dot_env: {"ROBOT_USER" => "stale"}) do
        with_config_dir(nil) do |config_path|
          output = IO::Memory.new
          Configuration::SecretEnvironment.load(config_path, output)

          Configuration::SecretEnvironment.fetch("ROBOT_USER").should be_empty
          output.to_s.should be_empty
        end
      end
    end

    it "warns when other users can read the file" do
      with_secret_env do
        with_config_dir("ROBOT_USER=alice\n", mode: 0o644) do |config_path|
          output = IO::Memory.new
          Configuration::SecretEnvironment.load(config_path, output)

          output.to_s.should contain("can be read or changed by other users")
          output.to_s.should contain("chmod 600")
        end
      end
    end

    it "does not warn for a file only the owner can read" do
      with_secret_env do
        with_config_dir("ROBOT_USER=alice\n", mode: 0o600) do |config_path|
          output = IO::Memory.new
          Configuration::SecretEnvironment.load(config_path, output)

          output.to_s.should_not contain("other users")
        end
      end
    end

    it "names the line it ignores without printing it" do
      with_secret_env do
        with_config_dir("ROBOT_USER=alice\nthis is s3cret\n") do |config_path|
          output = IO::Memory.new
          Configuration::SecretEnvironment.load(config_path, output)

          output.to_s.should contain("Ignoring line 2 of")
          output.to_s.should_not contain("s3cret")
        end
      end
    end
  end

  describe "precedence for each secret" do
    it "takes the configuration file first" do
      with_secret_env({"ROBOT_USER" => "from-env"}, {"ROBOT_USER" => "from-dotenv"}) do
        robot("provider: robot\nrobot_user: from-config").robot_user.should eq("from-config")
      end
    end

    it "takes the environment over .env" do
      with_secret_env({"ROBOT_USER" => "from-env"}, {"ROBOT_USER" => "from-dotenv"}) do
        robot.robot_user.should eq("from-env")
      end
    end

    it "falls back to .env last" do
      with_secret_env(dot_env: {"ROBOT_USER" => "from-dotenv"}) do
        robot.robot_user.should eq("from-dotenv")
      end
    end

    it "treats blank values as unset at every step" do
      with_secret_env({"ROBOT_USER" => "  "}, {"ROBOT_USER" => "from-dotenv"}) do
        robot(%(provider: robot\nrobot_user: "")).robot_user.should eq("from-dotenv")
      end
    end

    it "resolves each secret on its own" do
      with_secret_env({"ROBOT_PASSWORD" => "pw-from-env"}, {"ROBOT_USER" => "user-from-dotenv", "ROBOT_PASSWORD" => "pw-from-dotenv"}) do
        config = robot
        config.robot_user.should eq("user-from-dotenv")
        config.robot_password.should eq("pw-from-env")
      end
    end

    it "applies to the read-only token for the local firewall" do
      with_secret_env({"HETZNER_IPS_TOKEN" => "ips-from-env"}, {"HETZNER_IPS_TOKEN" => "ips-from-dotenv"}) do
        Configuration::Models::NetworkingConfig::PublicNetwork.from_yaml(%(hetzner_ips_token: "")).hetzner_ips_token.should eq("ips-from-env")
        Configuration::Models::NetworkingConfig::PublicNetwork.from_yaml("hetzner_ips_token: ips-from-config").hetzner_ips_token.should eq("ips-from-config")
      end
    end

    it "applies to the Tailscale auth key" do
      with_secret_env(dot_env: {"TAILSCALE_AUTH_KEY" => "tskey-from-dotenv"}) do
        Configuration::Models::NetworkingConfig::Tailscale.from_yaml("enabled: true").auth_key.should eq("tskey-from-dotenv")
        Configuration::Models::NetworkingConfig::Tailscale.from_yaml("auth_key: tskey-from-config").auth_key.should eq("tskey-from-config")
      end
    end

    it "applies to the etcd S3 settings" do
      with_secret_env({"ETCD_S3_SECRET_KEY" => "secret-from-env"}, {"ETCD_S3_ACCESS_KEY" => "access-from-dotenv", "ETCD_S3_SECRET_KEY" => "secret-from-dotenv", "ETCD_S3_ENDPOINT" => "https://s3.example.com/x"}) do
        etcd = Configuration::Models::DatastoreConfig::Etcd.from_yaml("s3_bucket: from-config")
        etcd.s3_access_key_with_env_fallback.should eq("access-from-dotenv")
        etcd.s3_secret_key_with_env_fallback.should eq("secret-from-env")
        etcd.s3_endpoint_with_env_fallback.should eq("s3.example.com")
        etcd.s3_bucket_with_env_fallback.should eq("from-config")
      end
    end
  end

  describe "the notice for keys in .env that are not used" do
    it "names the variable that wins over the token in .env" do
      with_secret_env({"HCLOUD_TOKEN" => "token-for-other-project"}, {"HCLOUD_TOKEN" => "token-from-dotenv"}) do
        Configuration::Main.from_yaml(RoutingSpec.config).dot_env_notices.should eq(
          ["HCLOUD_TOKEN in /specs/.env is not used, the HCLOUD_TOKEN environment variable is set"]
        )
      end
    end

    it "names a placeholder token in the configuration file" do
      with_secret_env(dot_env: {"HCLOUD_TOKEN" => "token-from-dotenv"}) do
        settings = Configuration::Main.from_yaml(RoutingSpec.config.sub(%(hetzner_token: ""), "hetzner_token: placeholder"))
        settings.dot_env_notices.should eq(
          ["HCLOUD_TOKEN in /specs/.env is not used, hetzner_token in the configuration file has a value"]
        )
      end
    end

    it "says nothing while .env supplies the token" do
      with_secret_env(dot_env: {"HCLOUD_TOKEN" => "token-from-dotenv"}) do
        Configuration::Main.from_yaml(RoutingSpec.config).dot_env_notices.should be_empty
      end
    end

    it "names the configuration key that wins over a key in .env" do
      with_secret_env(dot_env: {"ETCD_S3_ACCESS_KEY" => "from-dotenv"}) do
        yaml = RoutingSpec.config + "datastore:\n  etcd:\n    s3_access_key: from-config\n"
        Configuration::Main.from_yaml(yaml).dot_env_notices.should eq(
          ["ETCD_S3_ACCESS_KEY in /specs/.env is not used, datastore.etcd.s3_access_key in the configuration file has a value"]
        )
      end
    end

    it "names the variable that wins over a key in .env" do
      with_secret_env({"TAILSCALE_AUTH_KEY" => "tskey-from-env"}, {"TAILSCALE_AUTH_KEY" => "tskey-from-dotenv"}) do
        Configuration::Main.from_yaml(RoutingSpec.config).dot_env_notices.should eq(
          ["TAILSCALE_AUTH_KEY in /specs/.env is not used, the TAILSCALE_AUTH_KEY environment variable is set"]
        )
      end
    end

    it "names the variable that wins over the read-only token in .env" do
      with_secret_env({"HETZNER_IPS_TOKEN" => "ips-from-env"}, {"HETZNER_IPS_TOKEN" => "ips-from-dotenv"}) do
        Configuration::Main.from_yaml(RoutingSpec.config).dot_env_notices.should eq(
          ["HETZNER_IPS_TOKEN in /specs/.env is not used, the HETZNER_IPS_TOKEN environment variable is set"]
        )
      end
    end

    it "names the read-only token in the configuration file that wins over .env" do
      with_secret_env(dot_env: {"HETZNER_IPS_TOKEN" => "ips-from-dotenv"}) do
        yaml = RoutingSpec.config.sub("public_network:\n", "public_network:\n    hetzner_ips_token: ips-from-config\n")
        Configuration::Main.from_yaml(yaml).dot_env_notices.should eq(
          ["HETZNER_IPS_TOKEN in /specs/.env is not used, networking.public_network.hetzner_ips_token in the configuration file has a value"]
        )
      end
    end

    it "says nothing while .env supplies the read-only token" do
      with_secret_env(dot_env: {"HETZNER_IPS_TOKEN" => "ips-from-dotenv"}) do
        Configuration::Main.from_yaml(RoutingSpec.config).dot_env_notices.should be_empty
      end
    end

    it "treats the robot credentials as shadowed only if the robot pools set them" do
      with_secret_env(dot_env: {"ROBOT_USER" => "from-dotenv", "ROBOT_PASSWORD" => "pw-from-dotenv"}) do
        Configuration::Main.from_yaml(robot_cluster_yaml).dot_env_notices.should be_empty
        # No Robot pool at all: nothing in the file has a value, so nothing shadows .env.
        Configuration::Main.from_yaml(RoutingSpec.config).dot_env_notices.should be_empty
        Configuration::Main.from_yaml(robot_cluster_yaml("from-config")).dot_env_notices.should eq(
          ["ROBOT_USER in /specs/.env is not used, external.robot_user in the configuration file has a value"]
        )
      end
    end

    it "is printed by the loader without any value" do
      with_secret_env({"HCLOUD_TOKEN" => "token-for-other-project"}) do
        with_config_dir("HCLOUD_TOKEN=token-from-dotenv\n") do |config_path, dir|
          output = IO::Memory.new
          Configuration::Loader.new(config_path, nil, false, output)

          output.to_s.should contain("[Configuration] HCLOUD_TOKEN in #{File.join(dir, ".env")} is not used, the HCLOUD_TOKEN environment variable is set")
          output.to_s.should_not contain("token-for-other-project")
          output.to_s.should_not contain("token-from-dotenv")
        end
      end
    end
  end

  describe "the notices for the retired IP query server settings" do
    token_notice = "networking.public_network.hetzner_ips_token (or HETZNER_IPS_TOKEN) is no longer used and no Hetzner token is written to the nodes any more. Remove it and revoke that token in the Hetzner Console"

    it "says that a read-only token from the environment can be revoked" do
      with_secret_env({"HETZNER_IPS_TOKEN" => "ips-from-env"}) do
        Configuration::Main.from_yaml(RoutingSpec.config(false)).legacy_firewall_notices.should eq([token_notice])
      end
    end

    it "says the same for a token in the configuration file" do
      with_secret_env do
        yaml = RoutingSpec.config(false).sub("public_network:\n", "public_network:\n    hetzner_ips_token: ips-from-config\n")
        Configuration::Main.from_yaml(yaml).legacy_firewall_notices.should eq([token_notice])
      end
    end

    it "and for a token from .env" do
      with_secret_env(dot_env: {"HETZNER_IPS_TOKEN" => "ips-from-dotenv"}) do
        Configuration::Main.from_yaml(RoutingSpec.config(false)).legacy_firewall_notices.should eq([token_notice])
      end
    end

    it "ignores the variable without the local firewall, where it may belong to another project" do
      with_secret_env({"HETZNER_IPS_TOKEN" => "ips-from-env"}) do
        Configuration::Main.from_yaml(RoutingSpec.config).legacy_firewall_notices.should be_empty
      end
    end

    it "says that the IP query server URL can go" do
      with_secret_env do
        yaml = RoutingSpec.config(false).sub("public_network:\n", "public_network:\n    hetzner_ips_query_server_url: https://ips.example.com\n")
        notices = Configuration::Main.from_yaml(yaml).legacy_firewall_notices
        notices.size.should eq(1)
        notices.first.should contain("hetzner_ips_query_server_url is no longer used")
      end
    end

    it "is printed by the loader without the value" do
      with_secret_env({"HETZNER_IPS_TOKEN" => "ips-from-env"}) do
        File.tempfile("ips-notice", ".yaml") do |file|
          file.print(RoutingSpec.config(false))
          file.flush
          output = IO::Memory.new
          Configuration::Loader.new(file.path, nil, false, output)

          output.to_s.should contain("[Configuration] #{token_notice}")
          output.to_s.should_not contain("ips-from-env")
        end
      end
    end
  end

  describe "the Hetzner token" do
    it "keeps HCLOUD_TOKEN ahead of the configuration file" do
      with_secret_env({"HCLOUD_TOKEN" => "from-env"}, {"HCLOUD_TOKEN" => "from-dotenv"}) do
        Configuration::Main.from_yaml(RoutingSpec.config.sub(%(hetzner_token: ""), "hetzner_token: from-config")).hetzner_token.should eq("from-env")
      end
    end

    it "keeps the configuration file ahead of .env" do
      with_secret_env(dot_env: {"HCLOUD_TOKEN" => "from-dotenv"}) do
        settings = Configuration::Main.from_yaml(RoutingSpec.config.sub(%(hetzner_token: ""), "hetzner_token: from-config"))
        settings.hetzner_token.should eq("from-config")
        settings.token_precedence_notice.should be_nil
      end
    end

    it "comes from .env when neither of the others has it" do
      with_secret_env(dot_env: {"HCLOUD_TOKEN" => "from-dotenv"}) do
        Configuration::Main.from_yaml(RoutingSpec.config).hetzner_token.should eq("from-dotenv")
      end
    end

    it "satisfies the loader from a .env next to the configuration file" do
      with_secret_env do
        with_config_dir("HCLOUD_TOKEN=from-dotenv\n") do |config_path|
          loader = Configuration::Loader.new(config_path, nil, false, IO::Memory.new)
          loader.settings.hetzner_token.should eq("from-dotenv")
          loader.errors.should be_empty
        end
      end
    end
  end
end
