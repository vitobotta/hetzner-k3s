require "spec"
require "yaml"
require "../src/configuration/loader"
require "../src/configuration/validators/networking_config/cni_config/cilium"
require "../src/kubernetes/software/cilium"

class Kubernetes::Software::Cilium
  def rendered_helm_values_for_socket_lb_spec
    generate_helm_values
  end

  def custom_values_warning_for_spec(helm_values_path : String)
    warn_if_custom_values_break_gvisor(helm_values_path)
  end
end

# Records the lines the installer logs instead of printing them.
private class LoggingCilium < Kubernetes::Software::Cilium
  getter lines = [] of String

  def log_line(line, log_prefix = "")
    @lines << line.to_s
  end
end

private module CiliumSocketLBSpec
  extend self

  BLOCK = <<-YAML


    # Socket-level load balancing in the host namespace only. Pods whose network stack is not the
    # host kernel's (gVisor) never reach the socket hooks, so their services are translated at the
    # pod's interface instead.
    socketLB:
      hostNamespaceOnly: true
    # The agents read the setting only at start. The annotation changes the agent pod template in the
    # same upgrade, so the DaemonSet rolls whenever the setting is turned on or off.
    podAnnotations:
      hetzner-k3s/socket-lb-host-namespace-only: "true"
    YAML

  def config(gvisor : Bool = false, setting : Bool? = nil, helm_values_path : String? = nil) : String
    cilium = {} of String => String | Bool
    cilium["socket_lb_host_namespace_only"] = setting unless setting.nil?
    cilium["helm_values_path"] = helm_values_path if helm_values_path

    {
      "config_format_version" => 1,
      "hetzner_token"         => "",
      "cluster_name"          => "cilium-socket-lb-test",
      "kubeconfig_path"       => "/nonexistent/kubeconfig",
      "k3s_version"           => "v1.35.0+k3s1",
      "networking"            => {"cni" => {"enabled" => true, "mode" => "cilium", "encryption" => false, "cilium" => cilium}},
      "masters_pool"          => {"instance_type" => "cpx22", "instance_count" => 1, "locations" => ["fsn1"]},
      "addons"                => {"gvisor" => {"enabled" => gvisor}},
    }.to_yaml
  end

  def with_loader(yaml : String, &)
    File.tempfile("cilium-socket-lb-spec", ".yaml") do |file|
      file.print(yaml)
      file.flush
      yield Configuration::Loader.new(file.path)
    end
  end

  def rendered(gvisor : Bool = false, setting : Bool? = nil) : String
    with_loader(config(gvisor, setting)) do |loader|
      return Kubernetes::Software::Cilium.new(loader, loader.settings).rendered_helm_values_for_socket_lb_spec
    end
    raise "unreachable"
  end

  def host_namespace_only(rendered : String) : Bool?
    YAML.parse(rendered)["socketLB"]?.try(&.["hostNamespaceOnly"].as_bool)
  end

  def roll_annotation(rendered : String) : String?
    YAML.parse(rendered)["podAnnotations"]?.try(&.[Kubernetes::Software::Cilium::SOCKET_LB_ROLL_ANNOTATION]?).try(&.as_s)
  end

  def warning(content : String) : String?
    Kubernetes::Software::Cilium.custom_values_gvisor_warning(content, "cilium-values.yaml")
  end

  def validator_errors(setting : Bool?, with_values_file : Bool) : Array(String)
    File.tempfile("cilium-socket-lb-values", ".yaml") do |values|
      values.print("kubeProxyReplacement: true\n")
      values.flush

      settings = Configuration::Main.from_yaml(config(setting: setting, helm_values_path: with_values_file ? values.path : nil))
      errors = [] of String
      Configuration::Validators::NetworkingConfig::CNIConfig::Cilium.new(errors, settings.networking.cni, settings.networking.private_network).validate
      return errors
    end
    raise "unreachable"
  end
end

describe "Cilium socketLB.hostNamespaceOnly" do
  it "is left out of the values without gVisor, so the render does not change" do
    without = CiliumSocketLBSpec.rendered
    CiliumSocketLBSpec.host_namespace_only(without).should be_nil

    with_gvisor = CiliumSocketLBSpec.rendered(gvisor: true)
    with_gvisor.sub(CiliumSocketLBSpec::BLOCK, "").should eq(without)
  end

  it "is set when gVisor is enabled" do
    CiliumSocketLBSpec.host_namespace_only(CiliumSocketLBSpec.rendered(gvisor: true)).should be_true
  end

  it "lets an explicit false win over gVisor" do
    CiliumSocketLBSpec.host_namespace_only(CiliumSocketLBSpec.rendered(gvisor: true, setting: false)).should be_nil
  end

  it "can be set without gVisor" do
    CiliumSocketLBSpec.host_namespace_only(CiliumSocketLBSpec.rendered(setting: true)).should be_true
  end

  it "rejects the setting next to helm_values_path" do
    CiliumSocketLBSpec.validator_errors(setting: true, with_values_file: true).should contain(
      "Cilium socket_lb_host_namespace_only is ignored when helm_values_path is set; configure socketLB.hostNamespaceOnly in the Helm values file instead"
    )
    CiliumSocketLBSpec.validator_errors(setting: false, with_values_file: true).size.should eq(1)
    CiliumSocketLBSpec.validator_errors(setting: nil, with_values_file: true).should be_empty
    CiliumSocketLBSpec.validator_errors(setting: true, with_values_file: false).should be_empty
  end

  it "renders the agent roll annotation together with the setting, and only then" do
    CiliumSocketLBSpec.roll_annotation(CiliumSocketLBSpec.rendered(gvisor: true)).should eq("true")
    CiliumSocketLBSpec.roll_annotation(CiliumSocketLBSpec.rendered(setting: true)).should eq("true")
    CiliumSocketLBSpec.roll_annotation(CiliumSocketLBSpec.rendered(gvisor: true, setting: false)).should be_nil
    CiliumSocketLBSpec.roll_annotation(CiliumSocketLBSpec.rendered).should be_nil
  end

  it "warns about a custom values file that does not set the option" do
    ["kubeProxyReplacement: true\n", "socketLB:\n  hostNamespaceOnly: false\n", "socketLB:\n  enabled: true\n",
     "socketLB: true\n", "- socketLB\n", "", "socketLB: ["].each do |content|
      warning = CiliumSocketLBSpec.warning(content).should_not be_nil
      warning.should contain("does not set socketLB.hostNamespaceOnly: true")
      warning.should contain("podAnnotations.hetzner-k3s/socket-lb-host-namespace-only")
    end
  end

  it "warns about a custom values file that sets the option without the roll annotation" do
    warning = CiliumSocketLBSpec.warning("socketLB:\n  hostNamespaceOnly: true\n").should_not be_nil
    warning.should contain("nothing in it makes the Helm upgrade restart them")
    warning.should contain("kubectl -n kube-system rollout restart ds cilium")

    CiliumSocketLBSpec.warning("socketLB:\n  hostNamespaceOnly: true\npodAnnotations:\n  other: x\n").should_not be_nil
  end

  it "checks a custom values file only while gVisor is enabled" do
    File.tempfile("cilium-socket-lb-values", ".yaml") do |values|
      values.print("kubeProxyReplacement: true\n")
      values.flush

      [true, false].each do |gvisor|
        CiliumSocketLBSpec.with_loader(CiliumSocketLBSpec.config(gvisor: gvisor, helm_values_path: values.path)) do |loader|
          cilium = LoggingCilium.new(loader, loader.settings)
          cilium.custom_values_warning_for_spec(values.path)
          cilium.lines.size.should eq(gvisor ? 1 : 0)
        end
      end
    end
  end

  it "says nothing about a custom values file with the option and the roll annotation" do
    CiliumSocketLBSpec.warning(<<-YAML).should be_nil
      socketLB:
        hostNamespaceOnly: true
      podAnnotations:
        hetzner-k3s/socket-lb-host-namespace-only: "true"
      YAML
  end
end
