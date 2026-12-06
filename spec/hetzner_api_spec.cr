require "./routing_spec_helper"
require "../src/cluster/delete"
require "../src/cluster/node_detection"
require "../src/cluster/placement_group_manager"
require "../src/hetzner/instance/delete"
require "../src/hetzner/firewall/create"
require "../src/hetzner/firewall/delete"
require "../src/hetzner/firewall/find"
require "../src/hetzner/network/find"
require "../src/hetzner/load_balancer/find"
require "../src/hetzner/load_balancer/delete"
require "../src/hetzner/placement_group/find"
require "../src/cluster/instance_builder"

# The Hetzner API as the code sees it: lists come 25 to a page unless asked otherwise, names are
# not unique to a cluster, and a request can fail.
module HetznerApiSpec
  class Client < Hetzner::Client
    getter requests = [] of Tuple(String, Hash(String, String))
    getter deleted = [] of String
    getter posts = [] of String
    property servers = [] of NamedTuple(name: String, labels: Hash(String, String))
    property per_page_limit = 2
    property failing_page : Int32? = nil
    property endless = false
    property post_fails = false
    # Requests that fail before the API answers again.
    property failures_left = 0

    def initialize
      super("fake-token")
    end

    protected def page_retry_pause : Time::Span
      0.seconds
    end

    def get(path, params : Hash = {} of Symbol => String | Bool | Nil)
      query = params.transform_keys(&.to_s).transform_values(&.to_s)
      @requests << {path, query}

      page = (query["page"]? || "1").to_i
      return {false, %({"error": {"code": "server_error"}})} if failing_page == page

      if failures_left > 0
        @failures_left -= 1
        return {false, "Bad Gateway"}
      end

      key = path.lchop("/")
      return {true, %({"#{key}": [{"id": #{page}, "name": "item#{page}"}], "meta": {"pagination": {"next_page": #{page + 1}}}})} if endless

      matches = servers.select { |server| matches?(server, query) }
      slice = matches.each_slice(per_page_limit).to_a[page - 1]? || [] of NamedTuple(name: String, labels: Hash(String, String))
      next_page = matches.size > page * per_page_limit ? (page + 1).to_s : "null"
      items = slice.map_with_index do |server, index|
        {id: 5_000_000_000_i64 + index, name: server[:name], status: "running", labels: server[:labels], type: "spread", private_net: [] of String}.to_json
      end

      {true, %({"#{key}": [#{items.join(", ")}], "meta": {"pagination": {"next_page": #{next_page}}}})}
    end

    def post(path, params = {} of KeyType => ValueType)
      @posts << path
      post_fails ? {false, %({"error": {"code": "invalid_input"}})} : {true, "{}"}
    end

    def delete(path, id)
      @deleted << "#{path}/#{id}"
      {true, ""}
    end

    private def matches?(server, query) : Bool
      if name = query["name"]?
        return false unless server[:name] == name
      end

      if selector = query["label_selector"]?
        key, value = selector.split("=", 2)
        return false unless server[:labels][key]? == value
      end

      true
    end
  end

  class Detection
    include Cluster::NodeDetection
    include Util::Shell

    getter settings : Configuration::Main
    getter hetzner_client : Hetzner::Client
    getter configuration : Configuration::Loader

    def initialize(@configuration, @hetzner_client)
      @settings = configuration.settings
    end

    def names : Array(String)
      detect_instances_with_hetzner_api_node_names_only
    end

    def default_log_prefix
      "Spec"
    end
  end

  def self.server(name : String, labels = {"cluster" => "routing-test"})
    {name: name, labels: labels}
  end

  def self.autoscaling_config : String
    RoutingSpec.config + <<-YAML
    - name: auto
      instance_type: cpx22
      location: nbg1
      autoscaling:
        enabled: true
        min_instances: 0
        max_instances: 3
    YAML
  end

  class FirewallCreate < Hetzner::Firewall::Create
    def rules
      firewall_config[:rules]
    end
  end
end

describe Hetzner::Client do
  it "reads every page of a listing" do
    client = HetznerApiSpec::Client.new
    client.servers = (1..5).map { |index| HetznerApiSpec.server("node#{index}") }

    names = client.get_all("/servers", "servers", {:label_selector => "cluster=routing-test"}).map(&.["name"].as_s)

    names.should eq(["node1", "node2", "node3", "node4", "node5"])
    client.requests.map(&.[1]["page"]).should eq(["1", "2", "3"])
    client.requests.first[1]["per_page"].should eq("50")
  end

  it "raises when a page cannot be fetched, instead of returning the pages before it" do
    client = HetznerApiSpec::Client.new
    client.servers = (1..5).map { |index| HetznerApiSpec.server("node#{index}") }
    client.failing_page = 2

    expect_raises(Hetzner::Client::Error, "Failed to list /servers") do
      client.get_all("/servers", "servers")
    end

    client.requests.map(&.[1]["page"]).should eq(["1", "2", "2", "2"])
  end

  it "asks again for a page that failed, and returns the whole listing when the API recovers" do
    client = HetznerApiSpec::Client.new
    client.servers = (1..3).map { |index| HetznerApiSpec.server("node#{index}") }
    client.failures_left = 2

    client.get_all("/servers", "servers").size.should eq(3)
  end

  it "keeps the later of two times to wait for, so fibres refused together wait together" do
    now = Time.utc(2026, 1, 1)

    Hetzner::Client.later_of(nil, now).should eq(now)
    Hetzner::Client.later_of(now + 30.seconds, now).should eq(now + 30.seconds)
    Hetzner::Client.later_of(now, now + 30.seconds).should eq(now + 30.seconds)
  end

  it "stops on a listing whose pagination never ends" do
    client = HetznerApiSpec::Client.new
    client.endless = true

    expect_raises(Hetzner::Client::Error, "did not end after 200 pages") do
      client.get_all("/servers", "servers")
    end
  end

  it "waits for the rate limit reset, within bounds" do
    now = Time.unix(1_800_000_000)

    Hetzner::Client.rate_limit_wait("1800000020", now).should eq(20.seconds)
    Hetzner::Client.rate_limit_wait(" 1800000020 ", now).should eq(20.seconds)
    Hetzner::Client.rate_limit_wait("1800003600", now).should eq(60.seconds)
    Hetzner::Client.rate_limit_wait("1799999000", now).should eq(1.second)
    Hetzner::Client.rate_limit_wait("1800000000", now).should eq(1.second)
    Hetzner::Client.rate_limit_wait(nil, now).should eq(60.seconds)
    Hetzner::Client.rate_limit_wait("soon", now).should eq(60.seconds)
  end
end

describe "finding a resource by name" do
  it "asks the API for the name instead of reading the first page of everything" do
    client = HetznerApiSpec::Client.new

    Hetzner::Firewall::Find.new(client, "routing-test").run
    Hetzner::Network::Find.new(client, "routing-test").run
    Hetzner::LoadBalancer::Find.new(client, "routing-test-api").run
    Hetzner::PlacementGroup::Find.new(client, "routing-test-masters").run

    client.requests.should eq([
      {"/firewalls", {"name" => "routing-test"}},
      {"/networks", {"name" => "routing-test"}},
      {"/load_balancers", {"name" => "routing-test-api"}},
      {"/placement_groups", {"name" => "routing-test-masters"}},
    ])
  end
end

describe Cluster::NodeDetection do
  it "lists the servers of the cluster and of its autoscaled pools, past the first page" do
    RoutingSpec.with_loader(HetznerApiSpec.autoscaling_config) do |loader|
      client = HetznerApiSpec::Client.new
      client.servers = (1..3).map { |index| HetznerApiSpec.server("routing-test-worker#{index}") }
      client.servers += (1..3).map { |index| HetznerApiSpec.server("routing-test-auto-#{index}", {"hcloud/node-group" => "routing-test-auto"}) }
      client.servers << HetznerApiSpec.server("other-cluster-node", {"cluster" => "other"})

      names = HetznerApiSpec::Detection.new(loader, client).names

      names.should eq(["routing-test-worker1", "routing-test-worker2", "routing-test-worker3", "routing-test-auto-1", "routing-test-auto-2", "routing-test-auto-3"])
    end
  end

  it "raises when the listing fails: no answer is not the same as no servers" do
    RoutingSpec.with_loader do |loader|
      client = HetznerApiSpec::Client.new
      client.failing_page = 1

      expect_raises(Hetzner::Client::Error, "Failed to list /servers") do
        HetznerApiSpec::Detection.new(loader, client).names
      end
    end
  end
end

describe Hetzner::Instance::Delete do
  it "deletes a server labelled as part of the cluster, with an id past 32 bits" do
    RoutingSpec.with_loader do |loader|
      client = HetznerApiSpec::Client.new
      client.servers = [HetznerApiSpec.server("routing-test-worker1")]

      Hetzner::Instance::Delete.new(loader.settings, client, instance_name: "routing-test-worker1").run

      client.deleted.should eq(["/servers/5000000000"])
    end
  end

  it "deletes a server the autoscaler created for one of the pools" do
    RoutingSpec.with_loader(HetznerApiSpec.autoscaling_config) do |loader|
      client = HetznerApiSpec::Client.new
      client.servers = [HetznerApiSpec.server("routing-test-auto-1", {"hcloud/node-group" => "routing-test-auto"})]

      Hetzner::Instance::Delete.new(loader.settings, client, instance_name: "routing-test-auto-1").run

      client.deleted.size.should eq(1)
    end
  end

  it "leaves alone a server that only shares the name, and says so" do
    RoutingSpec.with_loader(HetznerApiSpec.autoscaling_config) do |loader|
      [{} of String => String, {"cluster" => "other"}, {"hcloud/node-group" => "other-auto"}].each do |labels|
        client = HetznerApiSpec::Client.new
        client.servers = [HetznerApiSpec.server("routing-test-worker1", labels)]

        deletion = Hetzner::Instance::Delete.new(loader.settings, client, instance_name: "routing-test-worker1")
        deletion.run

        client.deleted.should be_empty
        deletion.left_alone?.should be_true
      end
    end
  end

  # Its only label is a node group the configuration no longer names. Kubernetes still knows
  # which server the node runs on, and that is the cluster's own word for it.
  it "deletes the server of an autoscaled pool that was removed from the configuration" do
    RoutingSpec.with_loader do |loader|
      client = HetznerApiSpec::Client.new
      client.servers = [HetznerApiSpec.server("routing-test-gone-1", {"hcloud/node-group" => "routing-test-gone"})]

      deletion = Hetzner::Instance::Delete.new(loader.settings, client, instance_name: "routing-test-gone-1", node_server_id: 5_000_000_000_i64)
      deletion.run

      client.deleted.should eq(["/servers/5000000000"])
      deletion.left_alone?.should be_false
    end
  end

  it "leaves that server alone when the node of this name runs on another server" do
    RoutingSpec.with_loader do |loader|
      client = HetznerApiSpec::Client.new
      client.servers = [HetznerApiSpec.server("routing-test-gone-1", {"hcloud/node-group" => "routing-test-gone"})]

      Hetzner::Instance::Delete.new(loader.settings, client, instance_name: "routing-test-gone-1", node_server_id: 42_i64).run

      client.deleted.should be_empty
    end
  end
end

describe Cluster::Delete do
  it "reads the server of each node from its provider ID" do
    output = <<-TEXT
    routing-test-master1   hcloud://5000000000
    routing-test-auto-1    hcloud://77
    robot-node             hrobot://123
    joining-node           <none>

    TEXT

    Cluster::Delete.server_ids_by_node(output).should eq({
      "routing-test-master1" => 5_000_000_000_i64,
      "routing-test-auto-1"  => 77_i64,
      "robot-node"           => nil,
      "joining-node"         => nil,
    })
    Cluster::Delete.server_ids_by_node("").should be_empty
  end

  it "says what is left when the servers could not all be deleted" do
    Cluster::Delete.kept_after_failed_instances(false).should_not contain("load balancer")
    Cluster::Delete.kept_after_failed_instances(true).should contain("The load balancer of the API is gone already")
  end
end

describe Cluster::PlacementGroupManager do
  it "deletes the groups of the cluster past the first page" do
    RoutingSpec.with_loader do |loader|
      client = HetznerApiSpec::Client.new
      client.servers = (1..5).map { |index| HetznerApiSpec.server("routing-test-masters-#{index}") }

      Cluster::PlacementGroupManager.new(loader.settings, client).delete

      client.deleted.size.should eq(5)
    end
  end
end

describe Hetzner::LoadBalancer::Delete do
  it "still deletes the load balancer when its target is already gone" do
    client = HetznerApiSpec::Client.new
    client.servers = [HetznerApiSpec.server("routing-test-api")]
    client.post_fails = true

    Hetzner::LoadBalancer::Delete.new(client, "routing-test", false).run

    client.deleted.should eq(["/load_balancers/5000000000"])
  end
end

describe Hetzner::Firewall::Delete do
  it "tells a firewall that is already detached from a real failure" do
    Hetzner::Firewall::Delete.already_removed?(%({"error": {"code": "firewall_already_removed"}})).should be_true
    Hetzner::Firewall::Delete.already_removed?(%({"error": {"code": "firewall_resource_not_found"}})).should be_true
    Hetzner::Firewall::Delete.already_removed?(%({"error": {"code": "rate_limit_exceeded"}})).should be_false
    Hetzner::Firewall::Delete.already_removed?("Bad Gateway").should be_false
    Hetzner::Firewall::Delete.already_removed?("[]").should be_false
  end
end

describe Hetzner::Firewall::Create do
  it "opens the WireGuard port for UDP, the only protocol WireGuard uses" do
    yaml = RoutingSpec.config(false).sub("encryption: false", "encryption: true")

    RoutingSpec.with_loader(yaml) do |loader|
      masters = [Hetzner::Instance.new(1, "running", "routing-test-master1", "", "192.0.2.5")]
      rules = HetznerApiSpec::FirewallCreate.new(loader.settings, HetznerApiSpec::Client.new, "routing-test", masters).rules

      wireguard = rules.as(Array(Hash(Symbol, Array(String) | String))).select { |rule| rule[:description].to_s.includes?("WireGuard") }
      wireguard.map { |rule| {rule[:protocol], rule[:port]} }.should eq([{"udp", "51871"}])
    end
  end
end

describe "the role label of a server" do
  it "comes from the pool, not from the word master in a name" do
    yaml = RoutingSpec.config.sub("cluster_name: routing-test", "cluster_name: taskmaster") + <<-YAML
    - name: static
      instance_type: cpx22
      instance_count: 2
      location: nbg1
    YAML

    RoutingSpec.with_loader(yaml) do |loader|
      ssh_key = Hetzner::SSHKey.from_json(%({"id": 1, "name": "key", "fingerprint": "fingerprint"}))
      builder = Cluster::InstanceBuilder.new(loader.settings, HetznerApiSpec::Client.new, Mutex.new, ssh_key, nil, Cluster::PlacementGroupManager::PlacementGroups.new)

      builder.initialize_master_instances(["nbg1", "nbg1", "nbg1"]).map(&.role).uniq.should eq(["master"])
      builder.initialize_worker_instances.map(&.role).uniq.should eq(["worker"])
    end
  end
end
