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
          loader = Configuration::Loader.new(config_path, nil, false, false, IO::Memory.new)
          loader.settings.hetzner_token.should eq("from-dotenv")
          loader.errors.should be_empty
        end
      end
    end
  end
end
