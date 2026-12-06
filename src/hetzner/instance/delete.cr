require "../client"
require "./find"
require "../../util"

class Hetzner::Instance::Delete
  include Util

  getter instance_name : String

  private getter hetzner_client : Hetzner::Client
  private getter settings : Configuration::Main
  private getter instance_finder : Hetzner::Instance::Find
  # The server ID Kubernetes has for the node of this name, when the name came from there.
  private getter node_server_id : Int64?

  # Whether a server of this name was found and left running, for not being part of the cluster.
  getter? left_alone : Bool = false

  def initialize(@settings, @hetzner_client, @instance_name, @node_server_id = nil)
    @instance_finder = Hetzner::Instance::Find.new(@settings, @hetzner_client, @instance_name)
  end

  def run
    instance = instance_finder.run

    return handle_missing_instance unless instance
    return handle_foreign_instance unless part_of_cluster?(instance)

    log_line "Deleting instance #{instance_name}..."
    delete_instance(instance.id)
    log_line "...instance #{instance_name} deleted"

    instance_name
  end

  private def handle_missing_instance
    log_line "Instance #{instance_name} does not exist, skipping delete"
    instance_name
  end

  # By its labels, or because the cluster itself says so: a node of this cluster whose provider ID
  # is this very server. The second covers a server the autoscaler created for a pool that has
  # since been removed from the configuration or renamed in it: its only label is a node group
  # this configuration no longer names.
  private def part_of_cluster?(instance : Hetzner::Instance) : Bool
    return true if instance.belongs_to?(settings.cluster_name, settings.autoscaler_node_group_names)

    !node_server_id.nil? && instance.id == node_server_id
  end

  # The name came from the configuration or from a Kubernetes node, and names are not unique to
  # a cluster: this server is somebody else's.
  private def handle_foreign_instance
    @left_alone = true
    log_line "Instance #{instance_name} is not labelled as part of the #{settings.cluster_name} cluster, leaving it alone"
    instance_name
  end

  private def delete_instance(instance_id)
    Retriable.retry(max_attempts: 10, backoff: false, base_interval: 5.seconds) do
      success, response = hetzner_client.delete("/servers", instance_id)

      unless success
        STDERR.puts "[#{default_log_prefix}] Failed to delete instance #{instance_name}: #{response}"
        STDERR.puts "[#{default_log_prefix}] Retrying to delete instance #{instance_name} in 5 seconds..."
        raise "Failed to delete instance"
      end
    end
  end

  private def default_log_prefix
    "Instance #{instance_name}"
  end
end
