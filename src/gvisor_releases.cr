require "crest"
require "json"
require "./github_api"
require "./update_check"
require "./configuration/models/addons_config/gvisor"

# The gVisor releases published on GitHub, so a user can see which ones are newer than the release
# the configuration installs: `releases --gvisor` lists them, and `create` prints one line when a
# newer one exists. A gVisor release is named after its date (release-20261207.3), and the date is
# what addons.gvisor.version takes, because each date has its own apt channel that serves the
# newest point release of that date.
class GVisorReleases
  RELEASES_URL    = "https://api.github.com/repos/gvisor/gvisor/releases?per_page=30"
  RELEASES_PAGE   = "https://github.com/gvisor/gvisor/releases"
  CONNECT_TIMEOUT = 5.seconds
  READ_TIMEOUT    = 5.seconds
  LOG_PREFIX      = "[gVisor]"
  TAG_FORMAT      = /\Arelease-(\d{8})\.(\d+)\z/
  CACHE_MAX_AGE   = 1.day

  record Release, date : String, point : Int32, published : String do
    include JSON::Serializable

    def build : String
      "#{date}.#{point}"
    end
  end

  alias Fetcher = Proc(Array(Release))

  # The list could not be fetched and there is no cached copy to fall back on. `reason` is the
  # failure without the sentence around it, for callers that print their own.
  class Unavailable < Exception
    getter reason : String

    def initialize(@reason : String)
      super("Could not fetch the list of gVisor releases from GitHub: #{@reason}")
    end
  end

  def self.fetch : Array(Release)
    parse(GitHubApi.get(RELEASES_URL, CONNECT_TIMEOUT, READ_TIMEOUT).body)
  end

  def self.cache_path : String
    File.join(Path.home.to_s, ".hetzner-k3s", "gvisor-releases.json")
  end

  # The releases, newest first, cached for a day: `create` asks on every run, and GitHub allows 60
  # requests an hour per address without a token. gVisor publishes about once a week, so a day old
  # list misses little. When the refresh fails the cached list is used, however old, with one line
  # on `output` saying so.
  def self.available(output : IO = STDERR, fetcher : Fetcher = Fetcher.new { fetch }) : Array(Release)
    cached = cached_releases
    return cached if cached && cache_fresh?

    begin
      releases = fetcher.call
      raise "GitHub listed no dated gVisor releases" if releases.empty?

      write_cache(releases)
      releases
    rescue ex
      reason = Hetzner::K3s::UpdateCheck.reason(ex)
      raise Unavailable.new(reason) unless cached

      output.puts "#{LOG_PREFIX} Could not refresh the list of gVisor releases (#{reason}), using the one fetched on #{cache_date}."
      cached
    end
  end

  private def self.cache_fresh? : Bool
    Time.utc - File.info(cache_path).modification_time <= CACHE_MAX_AGE
  rescue File::Error
    false
  end

  private def self.cache_date : String
    File.info(cache_path).modification_time.to_local.to_s("%Y-%m-%d")
  rescue File::Error
    "an earlier run"
  end

  # Nil when there is no cache or it cannot be read as a list: an interrupted write must not break
  # every later run.
  private def self.cached_releases : Array(Release)?
    path = cache_path
    return nil unless File.exists?(path)

    releases = Array(Release).from_json(File.read(path))
    releases unless releases.empty?
  rescue JSON::ParseException | File::Error
    nil
  end

  # Written next to the cache and renamed over it, so a run that is interrupted, or a second one
  # reading at the same moment, never sees half a file.
  private def self.write_cache(releases : Array(Release)) : Nil
    path = cache_path
    Dir.mkdir_p(File.dirname(path))

    temporary_path = "#{path}.#{Process.pid}.tmp"
    File.write(temporary_path, releases.to_json)
    File.rename(temporary_path, path)
  rescue File::Error
    # The list is still good for this run; the next one fetches it again.
  end

  # Newest first. Drafts, prereleases and tags that do not name a dated build are left out.
  def self.parse(body : String) : Array(Release)
    releases = JSON.parse(body).as_a.compact_map do |release|
      next if release["draft"]?.try(&.as_bool?) || release["prerelease"]?.try(&.as_bool?)

      match = TAG_FORMAT.match(release["tag_name"]?.try(&.as_s?) || "")
      next unless match

      published = release["published_at"]?.try(&.as_s?) || ""
      Release.new(match[1], match[2].to_i, published[0, 10]? || published)
    end

    releases.sort_by { |release| {release.date, release.point} }.reverse
  end

  # The releases on a later date than `version`, newest first. Nil for "latest", which does not
  # say which build a node has: that depends on when the node was set up.
  def self.newer_than(version : String, releases : Array(Release)) : Array(Release)?
    return nil if version == "latest"

    date = version.split(".").first
    releases.select { |release| release.date > date }
  end

  # One line per release date, newest first, since a date is what the configuration takes. `cluster`
  # is the date of a cluster's gVisor upgrade plan, when the listing was asked for one.
  def self.listing(releases : Array(Release), default : String = Configuration::Models::AddonsConfig::GVisor::DEFAULT_VERSION, cluster : String? = nil) : Array(String)
    releases.group_by(&.date).map do |date, builds|
      newest = builds.max_by(&.point)
      notes = [] of String
      notes << "this cluster" if date == cluster
      notes << "default of this hetzner-k3s version" if date == default.split(".").first
      line = "#{date}  newest build #{newest.build}, published #{newest.published}"
      notes.empty? ? line : "#{line}  (#{notes.join(", ")})"
    end
  end

  # Prints one line on `create` when releases newer than the configured one exist. Never stops
  # the run: an unreachable or rate-limited GitHub prints one line and the run goes on, and a cached
  # list is used when there is one.
  def self.notify(
    version : String,
    enabled : Bool,
    skip : Bool = false,
    output : IO = STDOUT,
    fetcher : Fetcher = Fetcher.new { fetch }
  ) : Nil
    return unless enabled
    return if skip || Hetzner::K3s::UpdateCheck.skipped_by_environment?

    releases = begin
      available(output, fetcher)
    rescue ex : Unavailable
      output.puts "#{LOG_PREFIX} Could not check for newer gVisor releases (#{ex.reason}), continuing"
      return
    end

    newer = newer_than(version, releases)
    return if newer.nil? || newer.empty?

    dates = newer.map(&.date).uniq
    output.puts "#{LOG_PREFIX} #{dates.size == 1 ? "A newer gVisor release is" : "Newer gVisor releases are"} available than #{version}, " \
                "the one this configuration installs: #{dates.join(", ")}. " \
                "To upgrade, set addons.gvisor.version to a newer date and run create again. " \
                "`hetzner-k3s releases --gvisor` lists them, and #{RELEASES_PAGE} has the release notes."
  end
end
