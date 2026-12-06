require "./routing_spec_helper"

# Without a private network a master gets its provider ID from the Hetzner metadata service. A
# request that failed used to drop the argument, and an error page was taken for the ID.
module MasterProviderIdSpec
  def self.curl(metadata_branch : String) : String
    <<-BASH
    curl() {
      case "$*" in
        *169.254.169.254*) #{metadata_branch} ;;
        *get.k3s.io*)
          while [ $# -gt 0 ]; do
            [ "$1" = "-o" ] && printf '%s\\n' '# inert installer' > "$2"
            shift
          done ;;
        *) echo '# inert installer' ;;
      esac
    }
    BASH
  end

  def self.install(metadata_branch : String)
    RoutingSpec.with_loader(RoutingSpec.config(false)) do |loader|
      return RoutingSpec.install(RoutingSpec.master_script(loader), allow_sleep: true, extra_stubs: curl(metadata_branch))
    end

    raise "unreachable"
  end
end

describe "the provider ID of a master without a private network" do
  it "is the instance ID the metadata service returns" do
    result = MasterProviderIdSpec.install("echo 4242")

    result[:success].should be_true
    result[:args].join(" ").should contain("--kubelet-arg=provider-id=hcloud://4242")
  end

  it "survives requests that fail before one answers" do
    counter = File.tempname("metadata-attempts")
    File.write(counter, "")

    begin
      result = MasterProviderIdSpec.install(%(echo x >> "#{counter}"; if [ "$(wc -l < "#{counter}")" -lt 3 ]; then return 28; fi; echo 4242))

      result[:args].join(" ").should contain("--kubelet-arg=provider-id=hcloud://4242")
      File.read_lines(counter).size.should eq(3)
    ensure
      File.delete(counter) if File.exists?(counter)
    end
  end

  it "never takes an error page for the ID" do
    result = MasterProviderIdSpec.install("echo '<html>503 Service Unavailable</html>'")

    result[:args].join(" ").should_not contain("provider-id")
    result[:output].should contain("WARNING: Could not retrieve instance ID")
  end
end
