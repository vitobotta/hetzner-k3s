require "json"
require "./public_net"
require "./network_interface"

class Hetzner::Instance
  include JSON::Serializable

  property id : Int64
  property name : String
  property status : String
  getter public_net : PublicNet?
  getter private_net : Array(Hetzner::NetworkInterface)?
  getter labels : Hash(String, String) = {} of String => String

  def public_ip_address : String?
    public_net.try(&.ipv4).try(&.ip)
  end

  def public_ipv6_address : String?
    public_net.try(&.ipv6).try(&.address)
  end

  # The /64 the API returns, which is what the TLS SAN has to carry as a network.
  def public_ipv6_network : String?
    public_net.try(&.ipv6).try(&.ip)
  end

  # The address on the private network, nil when the server is not attached to one.
  def private_network_ip : String?
    private_net.try(&.first?).try(&.ip)
  end

  # The address other nodes reach this one on: the private one, or a public one when there is
  # no private network. Not a test for being attached, use `private_network_ip` for that.
  def private_ip_address : String?
    private_network_ip || public_ip_address || public_ipv6_address
  end

  # Whether this tool or the cluster's autoscaler created the server for the given cluster.
  # hetzner-k3s labels its servers `cluster=<name>`, the autoscaler labels its own with the node
  # group only. A name is not proof: any server in the project can share it.
  def belongs_to?(cluster_name : String, autoscaler_node_group_names : Array(String)) : Bool
    return true if labels["cluster"]? == cluster_name

    node_group = labels["hcloud/node-group"]?
    !node_group.nil? && autoscaler_node_group_names.includes?(node_group)
  end

  # Without a preference the public address wins, IPv4 first and IPv6 next, so a cluster whose public
  # IPv4 is disabled stays reachable. The private address is only used when it is preferred or when
  # there is no public address at all.
  def host_ip_address(prefer_private_ip : Bool = false) : String?
    private_ip = private_network_ip
    public_ip = public_ip_address || public_ipv6_address

    prefer_private_ip ? (private_ip || public_ip) : (public_ip || private_ip)
  end

  def master?
    /-master\d+/ =~ name
  end

  def tailscale_host(suffix : String) : String
    "#{name}.#{suffix}"
  end

  def initialize(id : Int, status : String, instance_name : String, internal_ip : String, external_ip : String)
    @id = id.to_i64
    @status = status
    @name = instance_name
    @public_net = PublicNet.new(external_ip) unless external_ip.blank?
    @private_net = [NetworkInterface.new(internal_ip)] unless internal_ip.blank?
  end
end
