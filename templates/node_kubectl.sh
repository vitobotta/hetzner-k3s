# API access with the kubelet credential, shared by the node scripts of hetzner-k3s.
#
# On an agent the kubelet kubeconfig points at the k3s agent load balancer (127.0.0.1:6444), which
# does not pass a client's close on to the server (k3s-io/k3s#14900): every short-lived kubectl
# through it leaves a connection open on the server, with its goroutines and memory, until k3s
# restarts there. Polled every few seconds from every node, that runs the masters out of memory
# within hours. So these scripts never use it: on an agent they connect straight to one of the API
# servers the load balancer knows, from its state file, and a client that closes its connection
# closes it on the server too. A master's kubeconfig points at its own API server and is used as
# it is.
readonly AGENT_LB_STATE="/var/lib/rancher/k3s/agent/etc/k3s-agent-load-balancer.json"
readonly NODE_API_TIMEOUT=10

behind_agent_load_balancer() {
    local server
    server=$(sed -n 's/^[[:space:]]*server:[[:space:]]*//p' "$KUBELET_KUBECONFIG" 2>/dev/null | head -n 1)
    case "$server" in
        https://127.0.0.1:6443 | "https://[::1]:6443") return 1 ;;
        https://127.0.0.1:* | "https://[::1]:"* | https://localhost:*) return 0 ;;
        *) return 1 ;;
    esac
}

# The servers the agent load balancer keeps in sync with the API server endpoints, in random order
# so that the nodes spread over them, then the address the node joined with. One host:port per
# line, IPv6 hosts bracketed.
agent_api_servers() {
    [ -r "$AGENT_LB_STATE" ] || return 1
    {
        sed -n '/"ServerAddresses"/,$p' "$AGENT_LB_STATE" | grep -o '"[^" ]*:[0-9][0-9]*"' | tr -d '"' |
            { shuf 2>/dev/null || cat; } || true
        sed -n 's|.*"ServerURL":[[:space:]]*"https://\([^" ]*\)".*|\1|p' "$AGENT_LB_STATE" || true
    } | awk 'NF && !seen[$0]++'
}

# k3s kubectl with the kubelet credential. On an agent each known server is tried in turn, and
# when none is known the call fails rather than going through the load balancer: callers keep
# what they have until the next attempt.
node_kubectl() {
    local servers server
    if ! behind_agent_load_balancer; then
        "$K3S_BIN" kubectl --kubeconfig "$KUBELET_KUBECONFIG" --request-timeout="${NODE_API_TIMEOUT}s" "$@"
        return
    fi
    servers=$(agent_api_servers) || return 1
    # Read line by line, not word-split: a bracketed IPv6 host is also a glob pattern.
    while IFS= read -r -u 3 server; do
        [ -n "$server" ] || continue
        if "$K3S_BIN" kubectl --kubeconfig "$KUBELET_KUBECONFIG" --server "https://${server}" \
            --request-timeout="${NODE_API_TIMEOUT}s" "$@"; then
            return 0
        fi
    done 3<<<"$servers"
    return 1
}
