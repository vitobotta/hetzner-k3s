require "../client"
require "../network"
require "../networks_list"

class Hetzner::Network::Find
  private getter hetzner_client : Hetzner::Client
  private getter network_name : String

  def initialize(@hetzner_client, @network_name)
  end

  # Asked for by name: the unfiltered list is paginated, so a resource past its first page
  # looked absent, and was then created a second time or reported as already deleted.
  def run
    fetch_networks.find { |network| network.name == network_name }
  end

  private def fetch_networks
    Retriable.retry(max_attempts: 10, backoff: false, base_interval: 5.seconds) do
      success, response = hetzner_client.get("/networks", {:name => network_name})

      if success
        NetworksList.from_json(response).networks
      else
        STDERR.puts "[#{default_log_prefix}] Failed to fetch networks: #{response}"
        STDERR.puts "[#{default_log_prefix}] Retrying to fetch networks in 5 seconds..."
        raise "Failed to fetch networks"
      end
    end
  end

  private def default_log_prefix
    "Private network"
  end
end
