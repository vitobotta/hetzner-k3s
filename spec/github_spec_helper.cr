require "spec"
require "file_utils"
require "../src/github_api"

# GitHub answers built without the network, for the specs of everything that reads the GitHub API.
module GitHubSpec
  RESET = Time.utc(2026, 12, 11, 19, 20)

  # The exception Crest raises for a refused request, with the rate limit headers GitHub sends.
  def self.refused(status : Int32 = 403, remaining : String = "0", limit : String = "60", lowercase : Bool = false) : Crest::RequestFailed
    names = {"X-RateLimit-Limit" => limit, "X-RateLimit-Remaining" => remaining, "X-RateLimit-Reset" => RESET.to_unix.to_s}
    headers = HTTP::Headers.new
    names.each { |name, value| headers[lowercase ? name.downcase : name] = value }

    response = Crest::Response.new(
      HTTP::Client::Response.new(status, %({"message":"API rate limit exceeded"}), headers),
      Crest::Request.new(:get, "https://api.github.com/repos/gvisor/gvisor/releases")
    )
    Crest::RequestFailed.subclass_by_status_code(status).new(response)
  end

  # Runs the block with an empty home directory, so the caches are this example's own.
  def self.with_home(&)
    directory = File.tempname("github-spec-home")
    Dir.mkdir(directory)
    home = ENV["HOME"]?

    begin
      ENV["HOME"] = directory
      yield directory
    ensure
      ENV["HOME"] = home
      FileUtils.rm_rf(directory)
    end
  end
end
