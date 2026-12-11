require "spec"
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

private def notify(version : String, enabled : Bool = true, skip : Bool = false, fail : Bool = false)
  output = IO::Memory.new
  calls = 0
  fetcher = GVisorReleases::Fetcher.new do
    calls += 1
    raise IO::TimeoutError.new("Read timed out") if fail
    releases
  end
  previous = ENV[Hetzner::K3s::UpdateCheck::SKIP_VARIABLE]?
  ENV.delete(Hetzner::K3s::UpdateCheck::SKIP_VARIABLE)
  GVisorReleases.notify(version, enabled: enabled, skip: skip, output: output, fetcher: fetcher)
  {output: output.to_s, calls: calls}
ensure
  ENV[Hetzner::K3s::UpdateCheck::SKIP_VARIABLE] = previous if previous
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
    calls = 0
    GVisorReleases.notify("20261116", enabled: true, output: IO::Memory.new, fetcher: GVisorReleases::Fetcher.new { calls += 1; releases })
    calls.should eq(0)
  ensure
    ENV.delete(Hetzner::K3s::UpdateCheck::SKIP_VARIABLE)
  end

  it "prints one line and carries on when GitHub does not answer" do
    notify("20261116", fail: true)[:output].should eq("[gVisor] Could not check for newer gVisor releases (Read timed out), continuing\n")
  end
end
