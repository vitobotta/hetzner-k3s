require "./kubeconfig_path"
require "./new_k3s_version"
require "./kubectl_presence"

class Configuration::Validators::UpgradeSettings
  getter errors : Array(String) = [] of String
  getter settings : Configuration::Main
  getter kubeconfig_path : String
  getter new_k3s_version : String?

  def initialize(@errors, @settings, @kubeconfig_path, @new_k3s_version)
  end

  def validate
    Configuration::Validators::KubeconfigPath.new(errors, kubeconfig_path, file_must_exist: true).validate

    Configuration::Validators::NewK3sVersion.new(errors, settings.k3s_version, new_k3s_version).validate

    Configuration::Validators::KubectlPresence.new(errors).validate

    # Rendered into the upgrade plan for the workers, where zero or less upgrades nothing.
    if settings.k3s_upgrade_concurrency < 1
      errors << "k3s_upgrade_concurrency must be at least 1 (given #{settings.k3s_upgrade_concurrency})"
    end
  end
end
