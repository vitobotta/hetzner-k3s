require "./volume/host_path"
require "./volume/config_map"
require "./volume/secret"

class Kubernetes::Resources::Pod
  class Spec
    class Volume
      include YAML::Serializable
      include YAML::Serializable::Unmapped

      property name : String?
      property hostPath : HostPath?
      property configMap : ConfigMap?
      property secret : Secret?

      def initialize(@name : String? = nil, @hostPath : HostPath? = nil, @configMap : ConfigMap? = nil, @secret : Secret? = nil)
      end
    end
  end
end
