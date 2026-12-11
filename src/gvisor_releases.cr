require "crest"
require "json"
require "./k3s"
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

  record Release, date : String, point : Int32, published : String do
    def build : String
      "#{date}.#{point}"
    end
  end

  alias Fetcher = Proc(Array(Release))

  def self.fetch : Array(Release)
    response = Crest.get(
      RELEASES_URL,
      headers: K3s.github_headers(RELEASES_URL),
      connect_timeout: CONNECT_TIMEOUT,
      read_timeout: READ_TIMEOUT
    )
    parse(response.body)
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

  # One line per release date, newest first, since a date is what the configuration takes.
  def self.listing(releases : Array(Release), default : String = Configuration::Models::AddonsConfig::GVisor::DEFAULT_VERSION) : Array(String)
    releases.group_by(&.date).map do |date, builds|
      newest = builds.max_by(&.point)
      line = "#{date}  newest build #{newest.build}, published #{newest.published}"
      date == default.split(".").first ? "#{line}  (default of this hetzner-k3s version)" : line
    end
  end

  # Prints one line on `create` when releases newer than the configured one exist. Never stops
  # the run: an unreachable or rate-limited GitHub prints one line and the run goes on.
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
      fetcher.call
    rescue ex
      output.puts "#{LOG_PREFIX} Could not check for newer gVisor releases (#{Hetzner::K3s::UpdateCheck.reason(ex)}), continuing"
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
