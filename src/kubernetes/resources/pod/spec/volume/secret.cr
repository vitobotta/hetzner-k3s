class Kubernetes::Resources::Pod
  class Spec
    class Volume
      class Secret
        include YAML::Serializable
        include YAML::Serializable::Unmapped

        property secretName : String?

        def initialize(@secretName : String? = nil)
        end
      end
    end
  end
end
