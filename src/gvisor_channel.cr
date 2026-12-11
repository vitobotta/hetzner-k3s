require "crest"

# gVisor's apt repository, read from the machine running hetzner-k3s. Every release date is an apt
# channel of its own, and the "release" channel serves the newest release, so create can tell a date
# that gVisor never released from a typo-free one, and turn "latest" into the date of the newest
# release, before any node is touched. This is Google's storage, not the GitHub API, so the GitHub
# rate limit does not apply.
module GVisorChannel
  BASE_URL        = "https://storage.googleapis.com/gvisor/releases/dists"
  LATEST_CHANNEL  = "release"
  BUILD_FORMAT    = /\A(\d{8})\.(\d+)\z/
  CONNECT_TIMEOUT = 5.seconds
  READ_TIMEOUT    = 10.seconds

  # The status code and body of a GET.
  alias Fetcher = Proc(String, Tuple(Int32, String))

  # The channel could not be read, for a reason other than the channel not existing.
  class Unreadable < Exception
  end

  def self.fetch(url : String) : Tuple(Int32, String)
    response = Crest.get(url, connect_timeout: CONNECT_TIMEOUT, read_timeout: READ_TIMEOUT, handle_errors: false)
    {response.status_code, response.body}
  end

  # Every channel serves the same builds for amd64 and arm64, so one index answers for both.
  def self.packages_url(channel : String) : String
    "#{BASE_URL}/#{channel}/main/binary-amd64/Packages"
  end

  # The newest runsc build the channel serves (20261207.3), or nil when the channel does not exist,
  # which only a 404 means. Any other failure raises Unreadable.
  def self.newest_build(channel : String, fetcher : Fetcher = Fetcher.new { |url| fetch(url) }) : String?
    status, body = begin
      fetcher.call(packages_url(channel))
    rescue ex
      raise Unreadable.new(ex.message.presence || ex.class.name)
    end

    return nil if status == 404
    raise Unreadable.new("HTTP status #{status}") unless status == 200

    # Stanzas are separated by blank lines; only the runsc ones count.
    builds = body.split(/\r?\n\s*\r?\n/).compact_map do |stanza|
      fields = stanza.lines.to_h { |line| {line.partition(":")[0].strip, line.partition(":")[2].strip} }
      next unless fields["Package"]? == "runsc"

      match = BUILD_FORMAT.match(fields["Version"]? || "")
      {match[1], match[2].to_i} if match
    end
    raise Unreadable.new("the channel lists no runsc build") if builds.empty?

    date, point = builds.max
    "#{date}.#{point}"
  end
end
