require "./github_spec_helper"
require "../src/update_check"

# nil stands for GitHub not answering.
private def fake_release(latest : String?) : Hetzner::K3s::UpdateCheck::Release
  raise IO::TimeoutError.new("Read timed out") if latest.nil?

  Hetzner::K3s::UpdateCheck::Release.new(latest, "https://github.com/vitobotta/hetzner-k3s/releases/tag/#{latest}")
end

private def check(latest : String?, answer : String = "", interactive : Bool = true, current : String = "2.20.0")
  calls = 0
  fetcher = Hetzner::K3s::UpdateCheck::Fetcher.new do
    calls += 1
    fake_release(latest)
  end
  output = IO::Memory.new
  update_check = Hetzner::K3s::UpdateCheck.new(
    current_version: current,
    fetcher: fetcher,
    input: IO::Memory.new("#{answer}\n"),
    output: output,
    interactive: interactive
  )
  {update_check: update_check, output: output, calls: -> { calls }}
end

private def with_skip_variable(value : String?, &)
  name = Hetzner::K3s::UpdateCheck::SKIP_VARIABLE
  previous = ENV[name]?
  value.nil? ? ENV.delete(name) : (ENV[name] = value)
  yield
ensure
  name = Hetzner::K3s::UpdateCheck::SKIP_VARIABLE
  previous.nil? ? ENV.delete(name) : (ENV[name] = previous)
end

describe Hetzner::K3s::UpdateCheck do
  describe ".newer?" do
    it "is true for a newer release, with or without the v prefix" do
      Hetzner::K3s::UpdateCheck.newer?("v2.21.0", "2.20.0").should be_true
      Hetzner::K3s::UpdateCheck.newer?("2.20.1", "v2.20.0").should be_true
    end

    it "compares numerically, not as text" do
      Hetzner::K3s::UpdateCheck.newer?("v2.10.0", "2.9.0").should be_true
      Hetzner::K3s::UpdateCheck.newer?("v2.9.0", "2.10.0").should be_false
    end

    it "is false for the same or an older release" do
      Hetzner::K3s::UpdateCheck.newer?("v2.20.0", "2.20.0").should be_false
      Hetzner::K3s::UpdateCheck.newer?("v2.19.0", "2.20.0").should be_false
    end

    it "is false when either version does not parse" do
      Hetzner::K3s::UpdateCheck.newer?("latest", "2.20.0").should be_false
      Hetzner::K3s::UpdateCheck.newer?("v2.21.0", "dev").should be_false
    end
  end

  describe "#run" do
    it "continues when the user answers yes" do
      with_skip_variable(nil) do
        subject = check("v2.21.0", answer: "y")
        subject[:update_check].run.should be_true
        subject[:output].to_s.should contain("hetzner-k3s 2.21.0 is available, you are running 2.20.0")
        subject[:output].to_s.should contain("https://github.com/vitobotta/hetzner-k3s/releases/tag/v2.21.0")
      end
    end

    it "stops on an empty answer, which is the default" do
      with_skip_variable(nil) do
        subject = check("v2.21.0", answer: "")
        subject[:update_check].run.should be_false
        subject[:output].to_s.should contain("Stopped. Update hetzner-k3s")
      end
    end

    it "stops when the user answers no" do
      with_skip_variable(nil) do
        check("v2.21.0", answer: "n")[:update_check].run.should be_false
      end
    end

    it "warns and continues without a terminal" do
      with_skip_variable(nil) do
        subject = check("v2.21.0", interactive: false)
        subject[:update_check].run.should be_true
        subject[:output].to_s.should contain("No terminal to confirm, continuing with 2.20.0")
        subject[:output].to_s.should contain("--skip-update-check")
        subject[:output].to_s.should_not contain("[y/N]")
      end
    end

    it "says nothing when the running version is the latest" do
      with_skip_variable(nil) do
        subject = check("v2.20.0")
        subject[:update_check].run.should be_true
        subject[:output].to_s.should be_empty
      end
    end

    it "continues with one line when GitHub cannot be reached" do
      with_skip_variable(nil) do
        subject = check(nil)
        subject[:update_check].run.should be_true
        subject[:output].to_s.should contain("Could not check for a newer hetzner-k3s version (Read timed out), continuing")
      end
    end

    it "says the rate limit is used up and names GITHUB_TOKEN, instead of a bare 403" do
      with_skip_variable(nil) do
        output = IO::Memory.new
        fetcher = Hetzner::K3s::UpdateCheck::Fetcher.new { raise GitHubSpec.refused }
        Hetzner::K3s::UpdateCheck.new(current_version: "2.20.0", fetcher: fetcher, output: output, interactive: false).run.should be_true

        output.to_s.should contain("[Update check] Could not check for a newer hetzner-k3s version (GitHub's limit of 60 requests an hour without a token is used up for this address until ")
        output.to_s.should contain("for example GITHUB_TOKEN=$(gh auth token)), continuing")
      end
    end

    it "does not ask GitHub when the flag is passed" do
      with_skip_variable(nil) do
        subject = check("v2.21.0")
        subject[:update_check].run(skip: true).should be_true
        subject[:calls].call.should eq(0)
        subject[:output].to_s.should be_empty
      end
    end

    it "does not ask GitHub when the variable is set" do
      with_skip_variable("true") do
        subject = check("v2.21.0")
        subject[:update_check].run.should be_true
        subject[:calls].call.should eq(0)
      end
    end

    it "ignores a variable that does not say yes" do
      with_skip_variable("false") do
        subject = check("v2.21.0", answer: "")
        subject[:update_check].run.should be_false
        subject[:calls].call.should eq(1)
      end
    end
  end
end
