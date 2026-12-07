require "spec"
require "yaml"
require "../src/configuration/loader"
require "../src/configuration/validators/networking_config/cni_config/cilium"
require "../src/kubernetes/software/cilium"

class Kubernetes::Software::Cilium
  def rendered_helm_values_for_socket_lb_spec
    generate_helm_values
  end
end

# Answers the ConfigMap reads with a queue of results and records every command, so the install
# flow runs end to end without a cluster.
private class RecordingCilium < Kubernetes::Software::Cilium
  getter commands = [] of String
  property config_map_reads = [] of Util::Shell::CommandResult

  def run_shell_command(command : String, kubeconfig_path : String, hetzner_token : String, error_message : String = "", abort_on_error : Bool = true, log_prefix : String = "", print_output : Bool = true) : Util::Shell::CommandResult
    @commands << command

    if command.includes?("get --raw #{CILIUM_CONFIG_RAW_PATH}")
      config_map_reads.shift? || Util::Shell::CommandResult.new("", 1)
    else
      Util::Shell::CommandResult.new("ok", 0)
    end
  end

  def restarts
    commands.count(&.includes?("rollout restart ds cilium"))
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

  def config_map(value : String?) : Util::Shell::CommandResult
    data = value ? {Kubernetes::Software::Cilium::SOCKET_LB_HOSTNS_ONLY_KEY => value} : {"kube-proxy-replacement" => "true"}
    Util::Shell::CommandResult.new({"kind" => "ConfigMap", "data" => data}.to_json, 0)
  end

  def install(reads : Array(Util::Shell::CommandResult)) : RecordingCilium
    with_loader(config(gvisor: true)) do |loader|
      cilium = RecordingCilium.new(loader, loader.settings)
      cilium.config_map_reads = reads
      cilium.install
      return cilium
    end
    raise "unreachable"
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

  it "reads the setting from a custom Helm values file" do
    Kubernetes::Software::Cilium.socket_lb_host_namespace_only_in_values?("socketLB:\n  hostNamespaceOnly: true\n").should be_true
    Kubernetes::Software::Cilium.socket_lb_host_namespace_only_in_values?("socketLB:\n  hostNamespaceOnly: false\n").should be_false
    Kubernetes::Software::Cilium.socket_lb_host_namespace_only_in_values?("socketLB:\n  enabled: true\n").should be_false
    Kubernetes::Software::Cilium.socket_lb_host_namespace_only_in_values?("kubeProxyReplacement: true\n").should be_false
    Kubernetes::Software::Cilium.socket_lb_host_namespace_only_in_values?("").should be_false
    Kubernetes::Software::Cilium.socket_lb_host_namespace_only_in_values?("socketLB: true\n").should be_false
    Kubernetes::Software::Cilium.socket_lb_host_namespace_only_in_values?("- socketLB\n").should be_false
    Kubernetes::Software::Cilium.socket_lb_host_namespace_only_in_values?("socketLB: [").should be_false
  end

  it "reads the live value from the cilium-config ConfigMap, a missing key being false" do
    Kubernetes::Software::Cilium.socket_lb_host_namespace_only_in_config_map?(CiliumSocketLBSpec.config_map("true").output).should be_true
    Kubernetes::Software::Cilium.socket_lb_host_namespace_only_in_config_map?(CiliumSocketLBSpec.config_map("false").output).should be_false
    Kubernetes::Software::Cilium.socket_lb_host_namespace_only_in_config_map?(CiliumSocketLBSpec.config_map(nil).output).should be_false
    Kubernetes::Software::Cilium.socket_lb_host_namespace_only_in_config_map?(%({"kind": "ConfigMap"})).should be_false
    Kubernetes::Software::Cilium.socket_lb_host_namespace_only_in_config_map?("not json").should be_nil
    Kubernetes::Software::Cilium.socket_lb_host_namespace_only_in_config_map?("[]").should be_nil
  end

  it "restarts the agents once when the running value changes" do
    cilium = CiliumSocketLBSpec.install([CiliumSocketLBSpec.config_map(nil), CiliumSocketLBSpec.config_map("true")])

    cilium.restarts.should eq(1)
    restart = cilium.commands.index!(&.includes?("rollout restart ds cilium"))
    helm = cilium.commands.index!(&.includes?("helm upgrade --install"))
    wait = cilium.commands.rindex!(&.includes?("rollout status ds cilium"))
    (helm < restart).should be_true
    (restart < wait).should be_true
  end

  it "restarts nothing when the running value is already in sync" do
    CiliumSocketLBSpec.install([CiliumSocketLBSpec.config_map("true"), CiliumSocketLBSpec.config_map("true")]).restarts.should eq(0)
  end

  it "restarts nothing on a new cluster, where Cilium is not installed yet" do
    CiliumSocketLBSpec.install([Util::Shell::CommandResult.new("Error from server (NotFound)", 1), CiliumSocketLBSpec.config_map("true")]).restarts.should eq(0)
  end

  it "restarts nothing when the ConfigMap cannot be read after the upgrade" do
    CiliumSocketLBSpec.install([CiliumSocketLBSpec.config_map(nil), Util::Shell::CommandResult.new("timeout", 1)]).restarts.should eq(0)
  end
end
