require "./routing_spec_helper"
require "./github_spec_helper"

# The two things `K3s` decides on its own: which token a cluster has, and which k3s releases exist.
module K3sSpec
  # Runs the block with an empty home directory, so the releases cache is this example's own.
  def self.with_home(&)
    directory = File.tempname("k3s-spec-home")
    Dir.mkdir(directory)
    home = ENV["HOME"]?

    begin
      ENV["HOME"] = directory
      yield
    ensure
      ENV["HOME"] = home
      FileUtils.rm_rf(directory)
    end
  end

  def self.write_cache(content : String, age : Time::Span = 0.seconds)
    path = K3s.releases_cache_path
    Dir.mkdir_p(File.dirname(path))
    File.write(path, content)
    File.utime(Time.utc - age, Time.utc - age, path)
  end

  # Answers the token read with a canned output, or fails like an unreachable node does.
  class SSH < Util::SSH
    property output = ""
    property failures = 0
    getter commands = [] of String

    def initialize
      super("/nonexistent/test-key")
    end

    def run(instance, port, command, use_ssh_agent, print_output = true, disable_log_prefix = false, capture_output = false)
      @commands << command

      if failures > 0
        @failures -= 1
        raise IO::Error.new("SSH command failed on #{instance.name}: connection refused")
      end

      output
    end
  end
end

describe "K3s.agreed_token" do
  it "is nil for a cluster that has no token anywhere: a new cluster" do
    K3s.agreed_token([] of String, [] of String).should be_nil
  end

  it "is the token the masters have" do
    K3s.agreed_token(["abc", "abc"], [] of String).should eq("abc")
    K3s.agreed_token(["old", "abc", "abc"], [] of String).should eq("abc")
  end

  it "uses the token it could read even when a master is down" do
    K3s.agreed_token(["abc"], ["master2 (connection refused)"]).should eq("abc")
  end

  it "refuses to make up a token when the masters could not be asked" do
    error = expect_raises(K3s::TokenUnavailable) do
      K3s.agreed_token([] of String, ["routing-test-master1 (connection refused)"])
    end

    error.message.to_s.should contain("Could not read the k3s token from routing-test-master1 (connection refused)")
    error.message.to_s.should contain("k3s was left as it is on every node")
  end

  it "refuses a token that would break out of the quotes it is rendered into" do
    [%(abc"; reboot; "), "abc$(reboot)", "abc`reboot`", "abc def", "abc\\"].each do |token|
      expect_raises(K3s::TokenUnavailable, "characters a k3s token never has") do
        K3s.agreed_token([token], [] of String)
      end
    end
  end
end

describe "K3s.read_token_from_master" do
  it "reads the part after the last colon, without printing it" do
    RoutingSpec.with_loader do |loader|
      ssh = K3sSpec::SSH.new
      ssh.output = "K10abc::server:secret-part\n"

      K3s.read_token_from_master(loader.settings, RoutingSpec.master, ssh).should eq("secret-part")
      ssh.commands.should eq(["cat /var/lib/rancher/k3s/server/node-token 2>/dev/null || true"])
    end
  end

  it "is nil when the master has no token file" do
    RoutingSpec.with_loader do |loader|
      K3s.read_token_from_master(loader.settings, RoutingSpec.master, K3sSpec::SSH.new).should be_nil
    end
  end

  it "raises when the master cannot be reached, which is not the same as having no token" do
    RoutingSpec.with_loader do |loader|
      ssh = K3sSpec::SSH.new
      ssh.failures = 1

      expect_raises(IO::Error, "connection refused") do
        K3s.read_token_from_master(loader.settings, RoutingSpec.master, ssh)
      end
    end
  end
end

describe "K3s.github_headers" do
  it "sends GITHUB_TOKEN to the GitHub API and nowhere else" do
    K3s.github_headers("https://api.github.com/repos/k3s-io/k3s/tags?page=2", " tok ")["Authorization"]?.should eq("Bearer tok")
    K3s.github_headers("https://api.github.com/repos/k3s-io/k3s/tags", nil).has_key?("Authorization").should be_false
    K3s.github_headers("https://api.github.com/repos/k3s-io/k3s/tags", " ").has_key?("Authorization").should be_false
    K3s.github_headers("https://example.com/repos/k3s-io/k3s/tags", "tok").has_key?("Authorization").should be_false
    K3s.github_headers("http://api.github.com/repos/k3s-io/k3s/tags", "tok").has_key?("Authorization").should be_false
    K3s.github_headers("https://api.github.com.example.com/tags", "tok").has_key?("Authorization").should be_false
  end
end

describe "K3s.available_releases" do
  it "uses a fresh cache without asking GitHub" do
    K3sSpec.with_home do
      K3sSpec.write_cache(["v1.30.0+k3s1"].to_yaml)

      K3s.available_releases { raise "must not fetch" }.should eq(["v1.30.0+k3s1"])
    end
  end

  it "fetches and caches when there is no cache" do
    K3sSpec.with_home do
      K3s.available_releases { ["v1.31.0+k3s1"] }.should eq(["v1.31.0+k3s1"])
      K3s.available_releases { raise "must not fetch" }.should eq(["v1.31.0+k3s1"])
      Dir.children(File.dirname(K3s.releases_cache_path)).should eq(["k3s-releases.yaml"])
    end
  end

  it "refreshes a cache older than a week" do
    K3sSpec.with_home do
      K3sSpec.write_cache(["v1.30.0+k3s1"].to_yaml, 8.days)

      K3s.available_releases { ["v1.30.0+k3s1", "v1.31.0+k3s1"] }.should eq(["v1.30.0+k3s1", "v1.31.0+k3s1"])
      K3s.available_releases { raise "must not fetch" }.size.should eq(2)
    end
  end

  it "keeps an old cache when GitHub cannot be reached, instead of deleting it first" do
    K3sSpec.with_home do
      K3sSpec.write_cache(["v1.30.0+k3s1"].to_yaml, 30.days)

      K3s.available_releases { raise IO::Error.new("rate limit exceeded") }.should eq(["v1.30.0+k3s1"])
      File.exists?(K3s.releases_cache_path).should be_true
    end
  end

  it "fetches again when the cache is not a list, such as after an interrupted write" do
    K3sSpec.with_home do
      ["", "--- [", "foo: bar", "[]"].each do |content|
        K3sSpec.write_cache(content)

        K3s.available_releases { ["v1.31.0+k3s1"] }.should eq(["v1.31.0+k3s1"])
      end
    end
  end

  it "says why when there is neither a cache nor an answer" do
    K3sSpec.with_home do
      error = expect_raises(K3s::ReleasesUnavailable) do
        K3s.available_releases { raise IO::Error.new("rate limit exceeded") }
      end

      error.message.to_s.should contain("Could not fetch the list of k3s releases from GitHub: rate limit exceeded")
    end
  end

  it "says when GitHub's rate limit is the reason, with the reset time and GITHUB_TOKEN" do
    K3sSpec.with_home do
      error = expect_raises(K3s::ReleasesUnavailable) do
        K3s.available_releases { raise GitHubSpec.refused }
      end

      error.message.to_s.should start_with("Could not fetch the list of k3s releases from GitHub: GitHub's limit of 60 requests an hour without a token is used up for this address until ")
      error.message.to_s.should end_with("for example GITHUB_TOKEN=$(gh auth token).")
    end
  end
end
