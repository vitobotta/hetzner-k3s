#!/bin/bash
set -uo pipefail

# =============================================================================
# Hetzner metadata service guard for hetzner-k3s nodes
#
# The metadata service (169.254.169.254) answers anyone on the server without authentication, and
# its /hetzner/v1/userdata endpoint returns the cloud-init user data the server was created with for
# as long as the server exists. That user data can hold secrets (the k3s join token of autoscaled
# nodes, registry credentials, a Tailscale auth key), so nothing but root on the host and the
# Hetzner CSI driver needs to reach it:
#
#   - processes on the host that do not run as root are rejected (OUTPUT, owner match);
#   - with Flannel, traffic from pods is dropped before routing (raw PREROUTING), except from the
#     hcloud-csi pods on this node, which read the server ID and location from it at start. With
#     Cilium a CiliumClusterwideNetworkPolicy does the same and this part is off.
#
# Turned off with networking.restrict_metadata_service: false, which removes every rule.
# =============================================================================

readonly METADATA_IP="169.254.169.254/32"
readonly CLUSTER_CIDR="{{ cluster_cidr }}"
readonly FILTER_POD_TRAFFIC="{{ filter_pod_traffic }}"

readonly POD_CHAIN="HETZNER-K3S-METADATA"
readonly K3S_BIN="/usr/local/bin/k3s"
readonly KUBELET_KUBECONFIG="/var/lib/rancher/k3s/agent/kubelet.kubeconfig"
readonly CSI_SELECTOR="app.kubernetes.io/name=hcloud-csi"
readonly INTERVAL=5

# k3s ships its own iptables for hosts without one.
export PATH="$PATH:/var/lib/rancher/k3s/data/current/bin:/var/lib/rancher/k3s/data/current/bin/aux"

ALLOWED_POD_IPS=""
NODE_NAME=""

log() {
    echo "$*"
}

ipt() {
    iptables -w "$@"
}

host_rule() {
    echo "-d $METADATA_IP -m owner ! --uid-owner 0 -j REJECT --reject-with icmp-port-unreachable"
}

# Inserted at the top and put back if anything removes it (a flush of OUTPUT, an iptables restore).
# Only its presence is checked: kube-proxy and Cilium add their own jumps to OUTPUT, and none of
# them accepts traffic to this address, so there is nothing to win by fighting them for position.
ensure_host_rule() {
    local rule
    rule=$(host_rule)

    # shellcheck disable=SC2086
    ipt -C OUTPUT $rule 2>/dev/null && return 0
    # shellcheck disable=SC2086
    ipt -I OUTPUT 1 $rule
}

ensure_pod_chain() {
    ipt -t raw -N "$POD_CHAIN" 2>/dev/null || true

    ipt -t raw -C PREROUTING -d "$METADATA_IP" -j "$POD_CHAIN" 2>/dev/null && return 0
    ipt -t raw -I PREROUTING 1 -d "$METADATA_IP" -j "$POD_CHAIN"
}

# The chain is rebuilt only when the allowed addresses change, so it is not flushed every few
# seconds. The final rule drops everything else from the pod network.
fill_pod_chain() {
    local allowed=$1 address

    ipt -t raw -F "$POD_CHAIN"
    while IFS= read -r address; do
        [ -n "$address" ] || continue
        ipt -t raw -A "$POD_CHAIN" -s "$address/32" -j RETURN
    done <<<"$allowed"
    ipt -t raw -A "$POD_CHAIN" -s "$CLUSTER_CIDR" -j DROP
}

node_name() {
    if [ -z "$NODE_NAME" ]; then
        NODE_NAME=$("$K3S_BIN" kubectl --kubeconfig "$KUBELET_KUBECONFIG" --request-timeout=10s \
            auth whoami -o jsonpath='{.status.userInfo.username}' 2>/dev/null | sed 's/^system:node://')
    fi
    echo "$NODE_NAME"
}

# The pod addresses of the hcloud-csi pods scheduled to this node, read with the kubelet's own
# credential, which may only list the pods bound to this node. Fails when they cannot be read.
csi_pod_ips() {
    local node
    [ -x "$K3S_BIN" ] && [ -r "$KUBELET_KUBECONFIG" ] || return 1
    node=$(node_name)
    [ -n "$node" ] || return 1

    "$K3S_BIN" kubectl --kubeconfig "$KUBELET_KUBECONFIG" --request-timeout=10s \
        -n kube-system get pods --field-selector "spec.nodeName=$node" -l "$CSI_SELECTOR" \
        -o jsonpath='{range .items[*]}{.status.podIP}{"\n"}{end}' 2>/dev/null |
        grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | sort -u
    return "${PIPESTATUS[0]}"
}

update_pod_rules() {
    ensure_pod_chain

    local allowed
    if allowed=$(csi_pod_ips); then
        if [ "$allowed" != "$ALLOWED_POD_IPS" ] || ! ipt -t raw -C "$POD_CHAIN" -s "$CLUSTER_CIDR" -j DROP 2>/dev/null; then
            fill_pod_chain "$allowed"
            ALLOWED_POD_IPS=$allowed
            log "Metadata service: pod traffic blocked, allowed for $(echo "$allowed" | grep -c .) hcloud-csi pod(s)"
        fi
    elif ! ipt -t raw -C "$POD_CHAIN" -s "$CLUSTER_CIDR" -j DROP 2>/dev/null; then
        # Not readable yet (k3s starting): block now and let the CSI pods in once they can be listed.
        fill_pod_chain "$ALLOWED_POD_IPS"
    fi
}

remove_rules() {
    local rule
    rule=$(host_rule)
    # shellcheck disable=SC2086
    while ipt -D OUTPUT $rule 2>/dev/null; do :; done
    while ipt -t raw -D PREROUTING -d "$METADATA_IP" -j "$POD_CHAIN" 2>/dev/null; do :; done
    ipt -t raw -F "$POD_CHAIN" 2>/dev/null || true
    ipt -t raw -X "$POD_CHAIN" 2>/dev/null || true
}

run() {
    if ! command -v iptables >/dev/null 2>&1; then
        log "iptables is not installed, the metadata service cannot be restricted on this node"
        exit 0
    fi

    log "Metadata service guard started (pod traffic: ${FILTER_POD_TRAFFIC})"

    while true; do
        ensure_host_rule || log "Could not add the host rule, retrying"

        if [ "$FILTER_POD_TRAFFIC" = "true" ]; then
            update_pod_rules || log "Could not update the pod rules, retrying"
        else
            while ipt -t raw -D PREROUTING -d "$METADATA_IP" -j "$POD_CHAIN" 2>/dev/null; do :; done
        fi

        sleep "$INTERVAL"
    done
}

case "${1:-}" in
    remove) remove_rules ;;
    *) run ;;
esac
