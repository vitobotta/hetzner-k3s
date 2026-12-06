require "crest"
require "json"
require "retriable"

require "./location"
require "./locations_list"
require "./instance_type"
require "./instance_types_list"

class Hetzner::Client
  # A request that failed for good, with what the API answered.
  class Error < Exception
  end

  # The most the API returns per page; 25 is its default.
  PAGE_SIZE = 50
  # A stop for a listing whose pagination never ends: 200 pages are 10,000 resources.
  MAX_PAGES = 200
  # How often one page of a listing is asked for before the listing is given up on.
  PAGE_ATTEMPTS = 3
  # The longest single wait on a 429. The limit refills continuously (one request a second at
  # the default 3600 an hour), so waiting for the full reset, up to an hour, is never needed.
  MAX_RATE_LIMIT_WAIT = 60.seconds

  getter token : String?

  private getter api_url : String = "https://api.hetzner.cloud/v1"
  private getter mutex : Mutex = Mutex.new
  # When the API said to come back, shared by every fibre using this client.
  @rate_limited_until : Time?
  private getter connect_timeout : Time::Span = 10.seconds
  private getter read_timeout : Time::Span = 30.seconds
  private getter write_timeout : Time::Span = 30.seconds
  @locations : Array(Location)?
  @instance_types : Array(InstanceType)?

  def initialize(token)
    @token = token
  end

  def locations : Array(Location)
    @locations ||= fetch_locations
  end

  def instance_types : Array(InstanceType)
    @instance_types ||= fetch_instance_types
  end

  private def fetch_locations : Array(Location)
    success, response = get("/locations")

    if success
      Hetzner::LocationsList.from_json(response).locations
    else
      puts "[Preflight checks] Unable to fetch locations via Hetzner API"
      exit 1
    end
  end

  private def fetch_instance_types : Array(InstanceType)
    instance_types = [] of InstanceType
    page = 1

    while true
      success, response = get("/server_types", {:page => page.to_s})

      unless success
        puts "[Preflight checks] Unable to fetch instance types via Hetzner API"
        exit 1
      end

      list = Hetzner::InstanceTypesList.from_json(response)
      instance_types.concat(list.server_types)

      next_page = list.meta.try &.pagination.try &.next_page

      break unless next_page

      page = next_page
    end

    instance_types
  end

  def get(path, params : Hash = {} of Symbol => String | Bool | Nil)
    response = with_rate_limit do
      Crest.get(
        "#{api_url}#{path}",
        params: params,
        json: true,
        headers: headers,
        handle_errors: false,
        connect_timeout: connect_timeout,
        read_timeout: read_timeout,
        write_timeout: write_timeout
      )
    end

    handle_response(response)
  end

  # Every item of a list endpoint, following its pagination: the API returns one page of 25 by
  # default, so a single `get` silently misses whatever comes after. `key` is the name of the
  # array in the response ("servers", "placement_groups"). Raises `Error` when a page cannot be
  # fetched, because a partial list read as a complete one is how resources get left behind.
  # Each page gets PAGE_ATTEMPTS tries first: the callers are in the middle of a `create` or a
  # `delete`, where one 502 should not be what ends the command.
  def get_all(path : String, key : String, params : Hash(Symbol, String) = {} of Symbol => String) : Array(JSON::Any)
    items = [] of JSON::Any
    page = 1

    MAX_PAGES.times do
      success, response = get_page(path, params, page)
      raise Error.new("Failed to list #{path} #{params.values.join(", ")}: #{response}".squeeze(' ')) unless success

      body = JSON.parse(response)
      items.concat(body[key].as_a)

      next_page = body["meta"]?.try(&.["pagination"]?).try(&.["next_page"]?).try(&.as_i?)
      return items unless next_page

      page = next_page
    end

    raise Error.new("Listing #{path} did not end after #{MAX_PAGES} pages")
  end

  private def get_page(path : String, params : Hash(Symbol, String), page : Int32) : Tuple(Bool, String)
    attempt = 0

    loop do
      attempt += 1
      success, response = get(path, params.merge({:page => page.to_s, :per_page => PAGE_SIZE.to_s}))
      return {success, response} if success || attempt >= PAGE_ATTEMPTS

      sleep page_retry_pause
    end
  end

  protected def page_retry_pause : Time::Span
    2.seconds
  end

  def post(path, params = {} of KeyType => ValueType)
    response = with_rate_limit do
      Crest.post(
        "#{api_url}#{path}",
        params,
        json: true,
        headers: headers,
        handle_errors: false,
        connect_timeout: connect_timeout,
        read_timeout: read_timeout,
        write_timeout: write_timeout
      )
    end

    handle_response(response)
  end

  def delete(path, id)
    response = with_rate_limit do
      Crest.delete(
        "#{api_url}#{path}/#{id}",
        json: true,
        headers: headers,
        handle_errors: false,
        connect_timeout: connect_timeout,
        read_timeout: read_timeout,
        write_timeout: write_timeout
      )
    end

    handle_response(response)
  end

  private def headers
    @headers ||= {
      "Authorization" => "Bearer #{token}",
    }
  end

  # Notes when requests may go out again. One time for the whole client and no sleep under the
  # lock: fibres that are refused together then wait together, where each used to take its own
  # turn at waiting, a minute after the one before it.
  private def handle_rate_limit(response)
    now = Time.utc
    # From the raw response: its headers are case insensitive, the hash Crest builds is not.
    wait = self.class.rate_limit_wait(response.http_client_res.headers["RateLimit-Reset"]?, now)

    mutex.synchronize do
      current = @rate_limited_until
      puts "[Hetzner API] Rate limit hit, waiting #{wait.total_seconds.to_i} seconds before trying again..." if current.nil? || current <= now
      @rate_limited_until = self.class.later_of(current, now + wait)
    end
  end

  def self.later_of(current : Time?, candidate : Time) : Time
    current && current > candidate ? current : candidate
  end

  private def wait_out_rate_limit
    resume_at = @rate_limited_until
    return unless resume_at

    remaining = resume_at - Time.utc
    sleep(remaining) if remaining > 0.seconds
  end

  # How long to wait after a 429: until the reset the API names, but at least a second (a reset in
  # the past or within this second must not turn into a busy loop) and at most
  # MAX_RATE_LIMIT_WAIT, which is also the wait when the header is missing or unreadable.
  def self.rate_limit_wait(reset_header : String?, now : Time) : Time::Span
    reset_timestamp = reset_header.try(&.strip.to_i64?)
    return MAX_RATE_LIMIT_WAIT unless reset_timestamp

    (Time.unix(reset_timestamp) - now).clamp(1.second, MAX_RATE_LIMIT_WAIT)
  end

  private def with_rate_limit
    while true
      wait_out_rate_limit
      response = with_network_retry { yield }
      return response unless response.status_code == 429

      handle_rate_limit(response)
    end
  end

  private def with_network_retry
    Retriable.retry(
      max_attempts: 3,
      backoff: false,
      base_interval: 2.seconds,
      on: {IO::Error, Socket::Error, IO::TimeoutError},
      on_retry: ->(ex : Exception, attempt : Int32, _elapsed : Time::Span, _next : Time::Span) {
        puts "[Hetzner API] Network error (#{ex.class}), retrying in 2s (attempt #{attempt}/3)..."
      }
    ) do
      yield
    end
  end

  private def handle_response(response) : Tuple(Bool, String)
    {response.success?, response.body.to_s}
  end
end
