require "crest"
require "uri"

# The GitHub API requests hetzner-k3s makes: the update check, the k3s release list and the gVisor
# release list. GitHub allows 60 requests an hour per address without a token and 5,000 with one, so
# every request sends GITHUB_TOKEN when it is set, and a used-up limit is reported as such instead of
# as a bare "HTTP status code 403: Forbidden".
module GitHubApi
  ANONYMOUS_LIMIT = "60"
  TOKEN_HINT      = "set GITHUB_TOKEN to lift it, for example GITHUB_TOKEN=$(gh auth token)"

  # The token is sent to api.github.com only: the k3s list follows a next-page link from a response
  # header, and a token must not follow a link to another host.
  def self.headers(url : String, token : String? = ENV["GITHUB_TOKEN"]?) : Hash(String, String)
    headers = {"Accept" => "application/vnd.github+json"}
    token = token.try(&.strip).presence

    if token && URI.parse(url).host == "api.github.com" && url.starts_with?("https://")
      headers["Authorization"] = "Bearer #{token}"
    end

    headers
  end

  # A GET with GITHUB_TOKEN when it is set. A token GitHub does not accept (expired, or one for
  # another GitHub) is dropped and the request made again without it: everything read here is
  # public, and a stale token must not be the reason it cannot be read.
  def self.get(url : String, connect_timeout : Time::Span, read_timeout : Time::Span, token : String? = ENV["GITHUB_TOKEN"]?) : Crest::Response
    Crest.get(url, headers: headers(url, token), connect_timeout: connect_timeout, read_timeout: read_timeout)
  rescue ex : Crest::Unauthorized
    raise ex unless headers(url, token).has_key?("Authorization")

    Crest.get(url, headers: headers(url, nil), connect_timeout: connect_timeout, read_timeout: read_timeout)
  end

  # Why GitHub refused the request, when the reason is a used-up rate limit, with the time it
  # resets. Nil for any other failure, which keeps its own message.
  def self.rate_limit_reason(ex : Exception, location : Time::Location = Time::Location.local) : String?
    return nil unless ex.is_a?(Crest::RequestFailed)
    return nil unless {403, 429}.includes?(ex.http_code)

    headers = ex.response.headers
    return nil unless header(headers, "X-RateLimit-Remaining") == "0"

    reset = header(headers, "X-RateLimit-Reset").try(&.to_i64?)
    until_time = reset ? " until #{Time.unix(reset).in(location).to_s("%H:%M")}" : ""

    if header(headers, "X-RateLimit-Limit") == ANONYMOUS_LIMIT
      "GitHub's limit of 60 requests an hour without a token is used up for this address#{until_time}; #{TOKEN_HINT}"
    else
      "GitHub's rate limit for GITHUB_TOKEN is used up#{until_time}"
    end
  end

  # Header names are matched without regard to case: HTTP/2 answers carry them in lowercase.
  private def self.header(headers : Hash(String, String | Array(String)), name : String) : String?
    headers.each do |key, value|
      next unless key.compare(name, case_insensitive: true) == 0

      return value.is_a?(Array) ? value.first? : value
    end

    nil
  end
end
