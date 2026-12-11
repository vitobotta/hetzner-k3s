require "crest"
require "json"
require "semantic_version"
require "./github_api"

# Asks GitHub for the latest hetzner-k3s release before a command changes anything, and asks
# whether to go on when a newer one exists. Never blocks a run it cannot complete: an unreachable
# or rate-limited GitHub prints one line and the command continues, and so does a run without a
# terminal to ask on.
class Hetzner::K3s::UpdateCheck
  LATEST_RELEASE_URL = "https://api.github.com/repos/vitobotta/hetzner-k3s/releases/latest"
  RELEASES_PAGE      = "https://github.com/vitobotta/hetzner-k3s/releases/latest"
  SKIP_FLAG          = "--skip-update-check"
  SKIP_VARIABLE      = "HETZNER_K3S_SKIP_UPDATE_CHECK"
  CONNECT_TIMEOUT    = 5.seconds
  READ_TIMEOUT       = 5.seconds
  MAX_REASON         = 200
  LOG_PREFIX         = "[Update check]"

  record Release, version : String, url : String

  alias Fetcher = Proc(Release)

  def initialize(
    @current_version : String = Hetzner::K3s::CLI::VERSION,
    fetcher : Fetcher? = nil,
    @input : IO = STDIN,
    @output : IO = STDOUT,
    @interactive : Bool = STDIN.tty?
  )
    @fetcher = fetcher || Fetcher.new { self.class.fetch_latest_release }
  end

  # True when the command may go ahead.
  def run(skip : Bool = false) : Bool
    return true if skip || self.class.skipped_by_environment?

    release = begin
      @fetcher.call
    rescue ex
      @output.puts "#{LOG_PREFIX} Could not check for a newer hetzner-k3s version (#{self.class.reason(ex)}), continuing"
      return true
    end

    return true unless self.class.newer?(release.version, @current_version)

    @output.puts "#{LOG_PREFIX} hetzner-k3s #{display(release.version)} is available, you are running #{display(@current_version)}: #{release.url}"

    unless @interactive
      @output.puts "#{LOG_PREFIX} No terminal to confirm, continuing with #{display(@current_version)}. " \
                   "Pass #{SKIP_FLAG} or set #{SKIP_VARIABLE}=true to skip this check."
      return true
    end

    @output.print "Continue anyway with #{display(@current_version)}? [y/N]: "
    @output.flush
    answer = @input.gets.try(&.strip.downcase)
    confirmed = answer == "y" || answer == "yes"

    unless confirmed
      @output.puts "#{LOG_PREFIX} Stopped. Update hetzner-k3s and run the command again, or pass #{SKIP_FLAG} to skip this check."
    end

    confirmed
  end

  # True only when `latest` parses and is strictly newer, so an odd tag never asks anything.
  def self.newer?(latest : String, current : String) : Bool
    latest_version = parse(latest)
    current_version = parse(current)
    return false unless latest_version && current_version

    latest_version > current_version
  end

  def self.skipped_by_environment? : Bool
    value = ENV[SKIP_VARIABLE]?.try(&.strip.downcase)
    {"1", "true", "yes"}.includes?(value)
  end

  def self.fetch_latest_release : Release
    response = GitHubApi.get(LATEST_RELEASE_URL, CONNECT_TIMEOUT, READ_TIMEOUT)
    json = JSON.parse(response.body)
    tag = json["tag_name"].as_s
    url = json["html_url"]?.try(&.as_s?) || RELEASES_PAGE
    Release.new(tag, url)
  end

  def self.reason(ex : Exception) : String
    if rate_limited = GitHubApi.rate_limit_reason(ex)
      return rate_limited
    end

    line = ex.message.to_s.strip.lines.reject(&.blank?).first? || ex.class.name
    line.size > MAX_REASON ? "#{line[0, MAX_REASON]}..." : line
  end

  private def self.parse(value : String) : SemanticVersion?
    SemanticVersion.parse(value.strip.lchop("v"))
  rescue ArgumentError
    nil
  end

  private def display(version : String) : String
    version.strip.lchop("v")
  end
end
