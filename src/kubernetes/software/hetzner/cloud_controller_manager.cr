require "../../../util"
require "../../util"

class Kubernetes::Software::Hetzner::CloudControllerManager
  include Util
  include Kubernetes::Util

  private getter configuration : Configuration::Loader
  private getter settings : Configuration::Main { configuration.settings }

  def initialize(@configuration : Configuration::Loader, @settings : Configuration::Main)
  end

  def install : Nil
    log_line "Installing Hetzner Cloud Controller Manager...", log_prefix: default_log_prefix

    manifest_content = build_manifest_content
    apply_manifest_from_yaml(manifest_content, "Failed to install Hetzner Cloud Controller Manager")
    wait_for_rollout_if_needed

    log_line "Hetzner Cloud Controller Manager installed", log_prefix: default_log_prefix
  end

  private def build_manifest_content : String
    patch_manifest(fetch_manifest(resolve_manifest_url))
  end

  def patch_manifest(raw_manifest : String) : String
    manifest = patch_cluster_cidr(raw_manifest)
    manifest = patch_robot_enabled(manifest)
    patch_network_attached_check(manifest)
  end

  private def resolve_manifest_url : String
    base_url = settings.addons.cloud_controller_manager.manifest_url

    if settings.networking.private_network.enabled
      base_url
    else
      base_url.gsub("-networks", "")
    end
  end

  private def patch_cluster_cidr(manifest : String) : String
    cluster_cidr = settings.networking.cluster_cidr
    pattern = /--cluster-cidr=[^"\s]+/

    # Only the manifest for private networks carries the argument. When it is expected and
    # missing, the routes would be allocated from whatever the manifest defaults to.
    if settings.networking.private_network.enabled && !manifest.matches?(pattern)
      log_line "The Cloud Controller Manager manifest has no --cluster-cidr argument to set to #{cluster_cidr}: check addons.cloud_controller_manager.manifest_url", log_prefix: default_log_prefix
    end

    manifest.gsub(pattern, "--cluster-cidr=#{cluster_cidr}")
  end

  private def patch_robot_enabled(manifest : String) : String
    return manifest unless settings.external_robot_node_pools?
    return manifest if manifest.includes?("name: ROBOT_ENABLED")

    patched = insert_env_after(manifest, "ROBOT_USER", "ROBOT_ENABLED", "true")

    unless patched
      log_line "Failed to enable Robot support in the Hetzner Cloud Controller Manager manifest. The manifest must expose ROBOT_USER from the hcloud secret.", log_prefix: default_log_prefix
      exit 1
    end

    patched
  end

  # With a private network the CCM asks the metadata service at start whether its server is
  # attached to that network, and exits when the request fails. It runs on the host network as a
  # non-root user, which the metadata guard rejects, so the check is turned off while the
  # restriction is on. It is a sanity check of the configuration only: the CCM reads nothing else
  # from the metadata service.
  private def patch_network_attached_check(manifest : String) : String
    return manifest unless settings.networking.private_network.enabled && settings.networking.restrict_metadata_service
    return manifest if manifest.includes?("name: HCLOUD_NETWORK_DISABLE_ATTACHED_CHECK")

    # Without HCLOUD_NETWORK the CCM does not make the check at all.
    insert_env_after(manifest, "HCLOUD_NETWORK", "HCLOUD_NETWORK_DISABLE_ATTACHED_CHECK", "true") || manifest
  end

  # Inserts an env item right after the one named `anchor`, at the same indentation. Nil when the
  # manifest has no such item.
  private def insert_env_after(manifest : String, anchor : String, name : String, value : String) : String?
    manifest_lines = manifest.lines(chomp: false)
    anchor_index = manifest_lines.index { |line| line.match(/^[ \t]*-[ \t]+name:[ \t]+#{Regex.escape(anchor)}[ \t]*$/) }
    return nil unless anchor_index

    item_indent = leading_whitespace(manifest_lines[anchor_index])
    insertion_index = env_item_end_index(manifest_lines, anchor_index, item_indent.size)

    manifest_lines.insert(insertion_index, "#{item_indent}- name: #{name}\n")
    manifest_lines.insert(insertion_index + 1, "#{item_indent}  value: \"#{value}\"\n")
    manifest_lines.join
  end

  private def env_item_end_index(lines : Array(String), start_index : Int32, item_indent_size : Int32) : Int32
    index = start_index + 1

    while index < lines.size
      line = lines[index]
      stripped_line = line.strip

      if stripped_line.empty?
        index += 1
        next
      end

      break if leading_whitespace(line).size <= item_indent_size

      index += 1
    end

    index
  end

  private def leading_whitespace(line : String) : String
    line.match(/^[ \t]*/).not_nil![0]
  end

  private def wait_for_rollout_if_needed : Nil
    return unless settings.external_robot_node_pools?

    log_line "Waiting for Hetzner Cloud Controller Manager rollout...", log_prefix: default_log_prefix
    apply_kubectl_command(
      "kubectl -n kube-system rollout status deployment/hcloud-cloud-controller-manager --timeout=180s",
      "Hetzner Cloud Controller Manager did not become ready"
    )
  end

  private def default_log_prefix : String
    "Hetzner Cloud Controller Manager"
  end
end
