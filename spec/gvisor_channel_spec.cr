require "spec"
require "../src/gvisor_channel"
require "../src/kubernetes/software/gvisor"

private PACKAGES = <<-TEXT
  Package: runsc
  Version: 20261207.0
  Architecture: amd64

  Package: runsc
  Version: 20261207.10
  Architecture: amd64

  Package: runsc
  Version: 20261207.3
  Architecture: amd64

  Package: containerd-shim-runsc-v1
  Version: 20261214.0
  TEXT

# Answers each URL from `responses` (status and body), 404 for any other, and records the URLs.
private class FakeRepository
  getter urls = [] of String

  def initialize(@responses = {} of String => Tuple(Int32, String), @error : Exception? = nil)
  end

  def fetcher : GVisorChannel::Fetcher
    GVisorChannel::Fetcher.new do |url|
      @urls << url
      if error = @error
        raise error
      end
      @responses[url]? || {404, "NoSuchKey"}
    end
  end
end

private def channel_url(channel : String) : String
  "https://storage.googleapis.com/gvisor/releases/dists/#{channel}/main/binary-amd64/Packages"
end

private def gvisor_model(version : String, enabled = true) : Configuration::Models::AddonsConfig::GVisor
  Configuration::Models::AddonsConfig::GVisor.from_yaml("enabled: #{enabled}\nversion: \"#{version}\"\n")
end

private def resolve(gvisor, repository : FakeRepository, plan_version : String? = nil) : String
  output = IO::Memory.new
  Kubernetes::Software::GVisor.resolve_version(gvisor, -> { plan_version }, output, repository.fetcher)
  output.to_s
end

describe GVisorChannel do
  it "reads the newest build of a channel, points compared as numbers" do
    repository = FakeRepository.new({channel_url("20261207") => {200, PACKAGES}})

    GVisorChannel.newest_build("20261207", repository.fetcher).should eq("20261207.10")
  end

  it "answers nil only for a channel that does not exist" do
    GVisorChannel.newest_build("20200101", FakeRepository.new.fetcher).should be_nil
  end

  it "raises Unreadable for any other answer, a failed request, or an index without a build" do
    [
      FakeRepository.new({channel_url("release") => {503, ""}}),
      FakeRepository.new({channel_url("release") => {200, "Package: runsc\n"}}),
      FakeRepository.new(error: IO::TimeoutError.new("read timed out")),
    ].each do |repository|
      expect_raises(GVisorChannel::Unreadable) do
        GVisorChannel.newest_build("release", repository.fetcher)
      end
    end
  end
end

describe "Kubernetes::Software::GVisor.resolve_version" do
  it "keeps a release date gVisor published" do
    gvisor = gvisor_model("20261207.0")
    repository = FakeRepository.new({channel_url("20261207") => {200, PACKAGES}})

    resolve(gvisor, repository).should be_empty

    gvisor.resolved_date.should eq("20261207")
    gvisor.resolved_build.should eq("20261207.10")
    gvisor.channel.should eq("20261207")
  end

  it "stops on a date gVisor never published, before any node is touched" do
    error = expect_raises(Kubernetes::GVisorPlan::Error) do
      resolve(gvisor_model("20200101"), FakeRepository.new)
    end

    error.message.to_s.should contain("addons.gvisor.version is 20200101, but gVisor published no release on 20200101")
    error.message.to_s.should contain("hetzner-k3s releases --gvisor")
  end

  it "goes on with a configured date when the repository cannot be read" do
    gvisor = gvisor_model("20261207")

    output = resolve(gvisor, FakeRepository.new({channel_url("20261207") => {500, ""}}))

    output.should contain("Could not check that 20261207 is a gVisor release (HTTP status 500), continuing")
    gvisor.channel.should eq("20261207")
    gvisor.resolved_build.should be_nil
  end

  it "turns latest into the date of the newest release" do
    gvisor = gvisor_model("latest")
    repository = FakeRepository.new({channel_url("release") => {200, PACKAGES}})

    resolve(gvisor, repository, plan_version: "20261130-r1").should contain("addons.gvisor.version is latest, and the newest gVisor release is 20261207.10")

    gvisor.resolved_date.should eq("20261207")
    gvisor.resolved_build.should eq("20261207.10")
    gvisor.version.should eq("latest")
  end

  it "keeps the date of the cluster's plan for latest when the repository cannot be read" do
    gvisor = gvisor_model("latest")

    output = resolve(gvisor, FakeRepository.new(error: IO::TimeoutError.new("read timed out")), plan_version: "20261130-r3")

    output.should contain("Could not look up the newest gVisor release (read timed out), keeping 20261130")
    gvisor.channel.should eq("20261130")
    gvisor.resolved_build.should be_nil
  end

  it "stops for latest when the repository cannot be read and the cluster has no plan" do
    gvisor = gvisor_model("latest")

    expect_raises(Kubernetes::GVisorPlan::Error, /Could not look up the newest gVisor release \(HTTP status 503\), and the cluster has no gVisor upgrade plan/) do
      resolve(gvisor, FakeRepository.new({channel_url("release") => {503, ""}}))
    end
    gvisor.resolved_date.should be_nil
  end

  it "reads nothing while gVisor is disabled" do
    repository = FakeRepository.new

    resolve(gvisor_model("latest", enabled: false), repository)

    repository.urls.should be_empty
  end
end
