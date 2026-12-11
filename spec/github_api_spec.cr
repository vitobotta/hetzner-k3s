require "./github_spec_helper"

describe GitHubApi do
  describe ".rate_limit_reason" do
    it "names the anonymous limit, the reset time and GITHUB_TOKEN" do
      GitHubApi.rate_limit_reason(GitHubSpec.refused, Time::Location::UTC).should eq(
        "GitHub's limit of 60 requests an hour without a token is used up for this address until 19:20; " \
        "set GITHUB_TOKEN to lift it, for example GITHUB_TOKEN=$(gh auth token)"
      )
    end

    it "says the token's own limit is used up when a token was sent" do
      GitHubApi.rate_limit_reason(GitHubSpec.refused(limit: "5000"), Time::Location::UTC).should eq(
        "GitHub's rate limit for GITHUB_TOKEN is used up until 19:20"
      )
    end

    it "reads the headers in lowercase too, and a 429 the same as a 403" do
      GitHubApi.rate_limit_reason(GitHubSpec.refused(lowercase: true), Time::Location::UTC).to_s.should contain("until 19:20")
      GitHubApi.rate_limit_reason(GitHubSpec.refused(status: 429), Time::Location::UTC).to_s.should contain("until 19:20")
    end

    it "leaves any other failure to its own message" do
      GitHubApi.rate_limit_reason(GitHubSpec.refused(remaining: "12")).should be_nil
      GitHubApi.rate_limit_reason(GitHubSpec.refused(status: 404)).should be_nil
      GitHubApi.rate_limit_reason(IO::TimeoutError.new("Read timed out")).should be_nil
    end
  end

  describe ".headers" do
    it "sends GITHUB_TOKEN to the GitHub API and nowhere else" do
      GitHubApi.headers("https://api.github.com/repos/gvisor/gvisor/releases", " tok ")["Authorization"]?.should eq("Bearer tok")
      GitHubApi.headers("https://api.github.com/repos/gvisor/gvisor/releases", nil).has_key?("Authorization").should be_false
      GitHubApi.headers("https://example.com/repos/gvisor/gvisor/releases", "tok").has_key?("Authorization").should be_false
    end
  end
end
