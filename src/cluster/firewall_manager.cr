require "../hetzner/client"
require "../util"
require "../hetzner/firewall/create"
require "../hetzner/firewall/delete"

class FirewallManager
  include Util

  private getter settings : Configuration::Main
  private getter hetzner_client : Hetzner::Client
  private getter firewall_name : String

  def initialize(@settings, @hetzner_client)
    @firewall_name = settings.cluster_name
  end

  def handle(master_instances)
    warn_about_ignored_local_firewall

    return remove_hetzner_firewall unless settings.networking.public_network.use_hetzner_firewall
    return if settings.networking.local_firewall_in_effect?

    firewall_creator(master_instances).run
  end

  # `use_local_firewall` used to switch the Hetzner firewall off even with a private network,
  # where the local one is never installed: the nodes ended up with no firewall at all.
  private def warn_about_ignored_local_firewall
    networking = settings.networking
    return unless networking.public_network.use_local_firewall && networking.private_network.enabled

    log_line "networking.public_network.use_local_firewall has no effect while the private network is enabled: the local firewall is only installed without one."

    if networking.public_network.use_hetzner_firewall
      log_line "The Hetzner Cloud firewall is used instead."
    else
      log_line "WARNING: use_hetzner_firewall is false as well, so hetzner-k3s puts no firewall in front of these nodes."
    end
  end

  # Deleting instead of only skipping the create keeps a firewall from an earlier run from staying
  # attached, which is what the quota argument for the setting is about.
  private def remove_hetzner_firewall
    log_line "Removing the Hetzner Cloud firewall...", log_prefix: default_log_prefix

    firewall_deleter.run

    log_line "...Hetzner Cloud firewall removed", log_prefix: default_log_prefix
  end

  def firewall_creator(master_instances)
    Hetzner::Firewall::Create.new(
      settings,
      hetzner_client,
      firewall_name,
      master_instances
    )
  end

  def firewall_deleter
    Hetzner::Firewall::Delete.new(
      hetzner_client: hetzner_client,
      firewall_name: firewall_name
    )
  end

  def default_log_prefix
    "Firewall"
  end
end
