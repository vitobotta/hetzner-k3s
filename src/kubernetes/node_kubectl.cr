# The shell functions the node scripts (the local firewall and the metadata service guard) use to
# talk to the API server with the kubelet credential. They connect to the API servers directly
# instead of through the k3s agent load balancer, which leaks every short-lived connection on the
# server side (k3s-io/k3s#14900). See templates/node_kubectl.sh.
module Kubernetes::NodeKubectl
  FUNCTIONS = {{ read_file("#{__DIR__}/../../templates/node_kubectl.sh") }}
end
