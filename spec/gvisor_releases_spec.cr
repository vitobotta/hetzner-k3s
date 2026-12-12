require "./github_spec_helper"
require "../src/gvisor_releases"

private GITHUB_BODY = <<-JSON
  [
    {"tag_name": "release-20261130.0", "draft": false, "prerelease": false, "published_at": "2026-12-02T10:00:00Z"},
    {"tag_name": "release-20261207.3", "draft": false, "prerelease": false, "published_at": "2026-12-10T09:00:00Z"},
    {"tag_name": "release-20261207.0", "draft": false, "prerelease": false, "published_at": "2026-12-08T09:00:00Z"},
    {"tag_name": "release-20261214.0", "draft": true, "prerelease": false, "published_at": "2026-12-15T09:00:00Z"},
    {"tag_name": "release-20261213.0", "draft": false, "prerelease": true, "published_at": "2026-12-14T09:00:00Z"},
    {"tag_name": "go-branch-snapshot", "draft": false, "prerelease": false, "published_at": "2026-12-11T09:00:00Z"},
    {"tag_name": "release-20261116.0", "draft": false, "prerelease": false, "published_at": "2026-11-18T09:00:00Z"}
  ]
  JSON

private def releases
  GVisorReleases.parse(GITHUB_BODY)
end

# A fetcher that counts its calls, and fails with `error` when one is given.
private class CountingFetcher
  getter calls = 0

  def initialize(@error : Exception? = nil)
  end

  def fetcher : GVisorReleases::Fetcher
    GVisorReleases::Fetcher.new { fetch }
  end

  private def fetch : Array(GVisorReleases::Release)
    @calls += 1
    if error = @error
      raise error
    end
    releases
  end
end

private def notify(version : String, enabled : Bool = true, skip : Bool = false, fail : Bool = false)
  output = IO::Memory.new
  counting = CountingFetcher.new(fail ? IO::TimeoutError.new("Read timed out") : nil)
  previous = ENV[Hetzner::K3s::UpdateCheck::SKIP_VARIABLE]?
  ENV.delete(Hetzner::K3s::UpdateCheck::SKIP_VARIABLE)
  GitHubSpec.with_home do
    GVisorReleases.notify(version, enabled: enabled, skip: skip, output: output, fetcher: counting.fetcher)
  end
  {output: output.to_s, calls: counting.calls}
ensure
  ENV[Hetzner::K3s::UpdateCheck::SKIP_VARIABLE] = previous if previous
end

private def write_cache(content : String, age : Time::Span = 0.seconds)
  path = GVisorReleases.cache_path
  Dir.mkdir_p(File.dirname(path))
  File.write(path, content)
  File.utime(Time.utc - age, Time.utc - age, path)
end

describe GVisorReleases do
  it "keeps dated releases only, newest first" do
    releases.map(&.build).should eq(["20261207.3", "20261207.0", "20261130.0", "20261116.0"])
    releases.first.published.should eq("2026-12-10")
  end

  it "lists the release dates newer than a pinned date, with or without a point suffix" do
    GVisorReleases.newer_than("20261130", releases).try(&.map(&.build)).should eq(["20261207.3", "20261207.0"])
    GVisorReleases.newer_than("20261130.0", releases).try(&.map(&.build)).should eq(["20261207.3", "20261207.0"])
    GVisorReleases.newer_than("20261207", releases).should eq([] of GVisorReleases::Release)
    GVisorReleases.newer_than("latest", releases).should be_nil
  end

  it "lists one line per release date and marks the default" do
    lines = GVisorReleases.listing(releases, default: "20261130")

    lines.size.should eq(3)
    lines[0].should eq("20261207  newest build 20261207.3, published 2026-12-10")
    lines[1].should eq("20261130  newest build 20261130.0, published 2026-12-02  (default of this hetzner-k3s version)")
  end

  it "marks the release of the cluster next to the default" do
    lines = GVisorReleases.listing(releases, default: "20261130", cluster: "20261130")
    lines[1].should eq("20261130  newest build 20261130.0, published 2026-12-02  (this cluster, default of this hetzner-k3s version)")

    lines = GVisorReleases.listing(releases, default: "20261130", cluster: "20261207")
    lines[0].should eq("20261207  newest build 20261207.3, published 2026-12-10  (this cluster)")
  end

  it "prints the newer release dates on create" do
    result = notify("20261116.0")

    result[:output].should contain("Newer gVisor releases are available than 20261116.0")
    result[:output].should contain(": 20261207, 20261130.")
    result[:output].should contain("hetzner-k3s releases --gvisor")
  end

  it "prints nothing when the configured release is the newest" do
    notify("20261207")[:output].should be_empty
  end

  it "prints nothing for latest" do
    notify("latest")[:output].should be_empty
  end

  it "does not ask GitHub while gVisor is disabled or the check is skipped" do
    notify("20261116", enabled: false)[:calls].should eq(0)
    notify("20261116", skip: true)[:calls].should eq(0)
  end

  it "does not ask GitHub when the update check is skipped through the environment" do
    ENV[Hetzner::K3s::UpdateCheck::SKIP_VARIABLE] = "true"
    counting = CountingFetcher.new
    GVisorReleases.notify("20261116", enabled: true, output: IO::Memory.new, fetcher: counting.fetcher)
    counting.calls.should eq(0)
  ensure
    ENV.delete(Hetzner::K3s::UpdateCheck::SKIP_VARIABLE)
  end

  it "prints one line and carries on when GitHub does not answer" do
    notify("20261116", fail: true)[:output].should eq("[gVisor] Could not check for newer gVisor releases (Read timed out), continuing\n")
  end

  it "says the rate limit is used up and names GITHUB_TOKEN, instead of a bare 403" do
    output = IO::Memory.new
    GitHubSpec.with_home do
      GVisorReleases.notify("20261116", enabled: true, output: output, fetcher: CountingFetcher.new(GitHubSpec.refused).fetcher)
    end

    output.to_s.should contain("[gVisor] Could not check for newer gVisor releases (GitHub's limit of 60 requests an hour without a token is used up for this address until ")
    output.to_s.should contain("set GITHUB_TOKEN to lift it")
    output.to_s.should_not contain("403")
  end
end

describe "GVisorReleases.available" do
  it "fetches and caches the list, then reads the cache without asking GitHub for a day" do
    GitHubSpec.with_home do
      counting = CountingFetcher.new
      GVisorReleases.available(IO::Memory.new, counting.fetcher).should eq(releases)
      GVisorReleases.available(IO::Memory.new, counting.fetcher).should eq(releases)

      counting.calls.should eq(1)
      Dir.children(File.dirname(GVisorReleases.cache_path)).should eq(["gvisor-releases.json"])
    end
  end

  it "refreshes a cache older than a day" do
    GitHubSpec.with_home do
      write_cache(releases.last(1).to_json, 25.hours)
      counting = CountingFetcher.new

      GVisorReleases.available(IO::Memory.new, counting.fetcher).should eq(releases)
      counting.calls.should eq(1)
    end
  end

  it "falls back to an old cache with one line when GitHub refuses" do
    GitHubSpec.with_home do
      write_cache(releases.last(1).to_json, 30.days)
      output = IO::Memory.new

      GVisorReleases.available(output, CountingFetcher.new(GitHubSpec.refused).fetcher).should eq(releases.last(1))
      output.to_s.should contain("[gVisor] Could not refresh the list of gVisor releases (GitHub's limit of 60 requests an hour")
      output.to_s.should contain("using the one fetched on ")
    end
  end

  it "fetches again when the cache cannot be read as a list" do
    GitHubSpec.with_home do
      ["", "[", "{}", "[]", %([{"date": 1}])].each do |content|
        write_cache(content)
        counting = CountingFetcher.new

        GVisorReleases.available(IO::Memory.new, counting.fetcher).should eq(releases)
        counting.calls.should eq(1)
      end
    end
  end

  it "says why, naming GITHUB_TOKEN, when there is neither a cache nor an answer" do
    GitHubSpec.with_home do
      error = expect_raises(GVisorReleases::Unavailable) do
        GVisorReleases.available(IO::Memory.new, CountingFetcher.new(GitHubSpec.refused).fetcher)
      end

      error.message.to_s.should start_with("Could not fetch the list of gVisor releases from GitHub: GitHub's limit of 60 requests an hour")
      error.message.to_s.should contain("set GITHUB_TOKEN to lift it")
      File.exists?(GVisorReleases.cache_path).should be_false
    end
  end

  it "does not cache an empty list" do
    GitHubSpec.with_home do
      expect_raises(GVisorReleases::Unavailable, "GitHub listed no dated gVisor releases") do
        GVisorReleases.available(IO::Memory.new, GVisorReleases::Fetcher.new { [] of GVisorReleases::Release })
      end
      File.exists?(GVisorReleases.cache_path).should be_false
    end
  end
end
