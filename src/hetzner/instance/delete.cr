require "../client"
require "./find"
require "../../util"

class Hetzner::Instance::Delete
  include Util

  getter instance_name : String

  private getter hetzner_client : Hetzner::Client
  private getter settings : Configuration::Main
  private getter instance_finder : Hetzner::Instance::Find

  def initialize(@settings, @hetzner_client, @instance_name)
    @instance_finder = Hetzner::Instance::Find.new(@settings, @hetzner_client, @instance_name)
  end

  def run
    instance = instance_finder.run

    return handle_missing_instance unless instance
    return handle_foreign_instance unless instance.belongs_to?(settings.cluster_name, settings.autoscaler_node_group_names)

    log_line "Deleting instance #{instance_name}..."
    delete_instance(instance.id)
    log_line "...instance #{instance_name} deleted"

    instance_name
  end

  private def handle_missing_instance
    log_line "Instance #{instance_name} does not exist, skipping delete"
    instance_name
  end

  # The name came from the configuration or from a Kubernetes node, and names are not unique to
  # a cluster: this server is somebody else's.
  private def handle_foreign_instance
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
