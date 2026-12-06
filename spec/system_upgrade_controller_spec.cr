require "./routing_spec_helper"
require "../src/kubernetes/software/system_upgrade_controller"

# `upgrade` has to reach every node. The plans select all of them and their jobs tolerate every
# taint (see kubernetes_setup_spec), but the jobs are created by the controller, which runs on a
# master: if it cannot be scheduled there, nothing is upgraded.
module SystemUpgradeControllerSpec
  MANIFEST = <<-YAML
    apiVersion: v1
    kind: ServiceAccount
    metadata:
      name: system-upgrade
    ---
    apiVersion: apps/v1
    kind: Deployment
    metadata:
      name: system-upgrade-controller
      namespace: system-upgrade
    spec:
      selector:
        matchLabels:
          app: system-upgrade-controller
      template:
        metadata:
          labels:
            app: system-upgrade-controller
        spec:
          containers:
          - name: system-upgrade-controller
            image: rancher/system-upgrade-controller:v0.21.1
          tolerations:
          - key: CriticalAddonsOnly
            operator: Exists
    ---
    YAML

  class Controller < Kubernetes::Software::SystemUpgradeController
    def tolerations : Array(Hash(String, String))
      deployment = YAML.parse_all(patch_deployment_manifest(MANIFEST)).find! { |resource| resource.raw.is_a?(Hash) && resource["kind"]?.try(&.as_s?) == "Deployment" }

      deployment["spec"]["template"]["spec"]["tolerations"].as_a.map(&.as_h.transform_keys(&.as_s).transform_values(&.as_s))
    end
  end

  def self.tolerations(config : String) : Array(Hash(String, String))
    result = [] of Hash(String, String)
    RoutingSpec.with_loader(config) { |loader| result = Controller.new(loader, loader.settings).tolerations }
    result
  end
end

describe Kubernetes::Software::SystemUpgradeController do
  it "tolerates the taints of the masters pool, so that it can run where its manifest puts it" do
    config = RoutingSpec.config.sub("  instance_count: 3", "  instance_count: 3\n  taints:\n  - key: dedicated\n    value: control-plane:NoExecute\n  - key: tier\n    value: system")

    tolerations = SystemUpgradeControllerSpec.tolerations(config)

    tolerations.should contain({"key" => "dedicated", "value" => "control-plane", "effect" => "NoExecute"})
    tolerations.should contain({"key" => "tier", "value" => "system", "effect" => "NoSchedule"})
  end

  it "keeps the tolerations of the manifest and the one for the default master taint" do
    tolerations = SystemUpgradeControllerSpec.tolerations(RoutingSpec.config)

    tolerations.should eq([
      {"key" => "CriticalAddonsOnly", "operator" => "Exists"},
      {"key" => "CriticalAddonsOnly", "value" => "true", "effect" => "NoExecute"},
    ])
  end
end
