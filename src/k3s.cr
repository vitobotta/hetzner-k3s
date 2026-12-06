require "yaml"
require "uri"
require "crest"

module K3s
  # The k3s token could not be read from masters that may well have one.
  class TokenUnavailable < Exception
  end

  # The list of k3s releases could not be fetched and there is no cached copy to fall back on.
  class ReleasesUnavailable < Exception
  end

  private GITHUB_DELIM_LINKS  = ","
  private GITHUB_LINK_REGEX   = /<(?<link>[^>]+)>; rel="(?<rel>[^"]+)"/
  private RELEASES_URL        = "https://api.github.com/repos/k3s-io/k3s/tags?per_page=100"
  private RELEASES_MAX_AGE    = 7.days
  private CONNECT_TIMEOUT     = 5.seconds
  private READ_TIMEOUT        = 15.seconds
  private TOKEN_READ_ATTEMPTS = 3

  # The token ends up inside double quotes in the install scripts, which run as root on every
  # node, and it is read back from a node. Nothing a real token contains is in this set.
  private UNSAFE_TOKEN_CHARACTERS = /["$`\\\s]/

  @@k3s_token : String? = nil

  def self.releases_cache_path : String
    File.join(Path.home.to_s, ".hetzner-k3s", "k3s-releases.yaml")
  end

  # The k3s releases, oldest first. Cached for a week, because GitHub allows 60 unauthenticated
  # requests an hour per address and the list takes a dozen. When the refresh fails the cached
  # list is used, however old: a week old list of releases is still a list of releases, and
  # deleting it first (as this used to) left nothing to validate a version against.
  def self.available_releases : Array(String)
    available_releases { fetch_all_releases_from_github }
  end

  # With the fetch passed in, so the caching can be exercised without GitHub.
  def self.available_releases(& : -> Array(String)) : Array(String)
    cached = cached_releases
    return cached if cached && cache_fresh?

    begin
      releases = yield
      write_releases_cache(releases)
      releases
    rescue ex
      reason = ex.message.to_s.lines.first? || ex.class.name

      if cached
        STDERR.puts "[k3s releases] Could not refresh the list of k3s releases (#{reason}), using the cached one. A release published in the last few days may be missing from it."
        cached
      else
        raise ReleasesUnavailable.new("Could not fetch the list of k3s releases from GitHub: #{reason}. GitHub limits anonymous requests per address, so try again later, or set GITHUB_TOKEN.")
      end
    end
  end

  private def self.cache_fresh? : Bool
    Time.utc - File.info(releases_cache_path).modification_time <= RELEASES_MAX_AGE
  rescue File::Error
    false
  end

  # nil when there is no cache or it cannot be read as a list: an interrupted write must not
  # break every later run.
  private def self.cached_releases : Array(String)?
    path = releases_cache_path
    return nil unless File.exists?(path)

    releases = YAML.parse(File.read(path)).as_a?.try(&.compact_map(&.as_s?))
    releases unless releases.nil? || releases.empty?
  rescue YAML::ParseException | File::Error
    nil
  end

  # Written next to the cache and renamed over it, so a run that is interrupted, or a second one
  # reading at the same moment, never sees half a file.
  private def self.write_releases_cache(releases : Array(String)) : Nil
    path = releases_cache_path
    Dir.mkdir_p(File.dirname(path))

    temporary_path = "#{path}.#{Process.pid}.tmp"
    File.write(temporary_path, releases.to_yaml)
    File.rename(temporary_path, path)
  rescue File::Error
    # The list is still good for this run; the next one fetches it again.
  end

  private def self.fetch_all_releases_from_github : Array(String)
    releases = [] of String
    next_page_url = RELEASES_URL
    token = ENV["GITHUB_TOKEN"]?

    while url = next_page_url
      response = begin
        github_get(url, token)
      rescue ex : Crest::Unauthorized
        raise ex unless token

        # The list is public: a token that has expired, or one of another GitHub, must not be
        # the reason it cannot be read.
        STDERR.puts "[k3s releases] GitHub did not accept GITHUB_TOKEN, asking without it."
        token = nil
        github_get(url, token)
      end

      response_releases = JSON.parse(response.body).as_a
      releases.concat(response_releases.map { |release| release["name"].as_s })

      next_page_url = extract_next_github_page_url(response.headers["Link"]?)
    end

    # Raised, so that the caller keeps the list it has cached instead of replacing it with nothing.
    raise "GitHub returned an empty list of releases" if releases.empty?

    releases.reverse
  end

  private def self.github_get(url : String, token : String?)
    Crest.get(url, json: true, headers: github_headers(url, token), connect_timeout: CONNECT_TIMEOUT, read_timeout: READ_TIMEOUT)
  end

  # GITHUB_TOKEN, when set, lifts the limit of 60 anonymous requests an hour per address, which
  # shared CI runners exhaust. It is sent to api.github.com only: the next page comes from a
  # response header, and a token must not follow a link to another host.
  def self.github_headers(url : String, token : String? = ENV["GITHUB_TOKEN"]?) : Hash(String, String)
    headers = {"Accept" => "application/vnd.github+json"}
    token = token.try(&.strip).presence

    if token && URI.parse(url).host == "api.github.com" && url.starts_with?("https://")
      headers["Authorization"] = "Bearer #{token}"
    end

    headers
  end

  private def self.extract_next_github_page_url(link_header : (Array(String) | String | Nil)) : String?
    return nil unless link_header

    header_string = link_header.is_a?(Array) ? link_header.join(GITHUB_DELIM_LINKS) : link_header
    links = header_string.split(GITHUB_DELIM_LINKS, remove_empty: true)

    links.each do |link|
      captures = GITHUB_LINK_REGEX.match(link.strip).try &.named_captures
      return captures["link"] if captures && captures["rel"]? == "next"
    end

    nil
  end

  private def self.ssh_client(settings : Configuration::Main) : ::Util::SSH
    ::Util::SSH.new(
      settings.networking.ssh.private_key_path,
      settings.networking.ssh.public_key_path,
      settings.networking.ssh.use_private_ip,
      tailscale_hostname_suffix: settings.networking.tailscale.ssh_hostname_suffix
    )
  end

  # The token of one master, nil when it has none yet. Raises when the master cannot be asked:
  # "no token" and "no answer" are different things, and only the first one means a new cluster.
  def self.read_token_from_master(settings : Configuration::Main, master : Hetzner::Instance, ssh : ::Util::SSH = ssh_client(settings)) : String?
    result = ssh.run(
      master,
      settings.networking.ssh.port,
      "cat /var/lib/rancher/k3s/server/node-token 2>/dev/null || true",
      settings.networking.ssh.use_agent,
      print_output: false
    )

    # Extract token part (after the last colon)
    result.strip.split(":").last?.presence
  end

  # For comparing tokens between masters, where a master that cannot be asked is just not a match.
  def self.get_token_from_master(settings : Configuration::Main, master : Hetzner::Instance) : String?
    read_token_from_master(settings, master)
  rescue ex
    nil
  end

  def self.get_token_file_timestamp(settings : Configuration::Main, master : Hetzner::Instance) : Time?
    begin
      result = ssh_client(settings).run(
        master,
        settings.networking.ssh.port,
        "stat -c %Y /var/lib/rancher/k3s/server/node-token 2>/dev/null",
        settings.networking.ssh.use_agent,
        print_output: false
      )

      # Convert timestamp to Time object
      timestamp = result.strip.to_i64
      Time.unix(timestamp)
    rescue ex
      nil # Return nil if we can't get the timestamp
    end
  end

  def self.k3s_token(settings : Configuration::Main, masters : Array(Hetzner::Instance)) : String
    if token = @@k3s_token
      return token
    end

    tokens = [] of String
    unreachable = [] of String

    masters.each do |master|
      if token = read_token_with_retries(settings, master)
        tokens << token
      end
    rescue ex : IO::Error | ::Util::SSH::TailscaleError
      unreachable << "#{master.name} (#{ex.message.to_s.lines.first?})"
    end

    @@k3s_token = agreed_token(tokens, unreachable) || Random::Secure.hex
  end

  # The token the masters agree on, nil when none of them has one, which is a cluster that does
  # not exist yet and gets a new token.
  #
  # When no token was read and some master could not be asked, this raises instead: the cluster
  # may well exist, and a made up token rendered into the install scripts restarts k3s on every
  # node with a token its datastore was not bootstrapped with.
  def self.agreed_token(tokens : Array(String), unreachable : Array(String)) : String?
    unless tokens.empty?
      # The most common one, should the masters disagree.
      token, _ = tokens.tally.max_by { |_, count| count }
      raise TokenUnavailable.new("The k3s token read from the masters has characters a k3s token never has, refusing to use it") if token.matches?(UNSAFE_TOKEN_CHARACTERS)

      return token
    end

    return nil if unreachable.empty?

    raise TokenUnavailable.new("Could not read the k3s token from #{unreachable.join(", ")}. k3s was left as it is on every node. Run the command again once the masters can be reached over SSH.")
  end

  private def self.read_token_with_retries(settings : Configuration::Main, master : Hetzner::Instance) : String?
    attempt = 0

    loop do
      attempt += 1

      begin
        return read_token_from_master(settings, master)
      rescue ex : IO::Error
        raise ex if attempt >= TOKEN_READ_ATTEMPTS
        sleep 2.seconds
      end
    end
  end
end
