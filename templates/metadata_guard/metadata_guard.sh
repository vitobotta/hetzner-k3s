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
readonly KUBELET_CLIENT_CERT="/var/lib/rancher/k3s/agent/client-kubelet.crt"
# app.kubernetes.io/name=hcloud-csi, as a query string value.
readonly CSI_SELECTOR_QUERY="app.kubernetes.io%2Fname%3Dhcloud-csi"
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

# The jump is added after the chain is filled, so it never leads to an empty chain.
ensure_pod_jump() {
    ipt -t raw -C PREROUTING -d "$METADATA_IP" -j "$POD_CHAIN" 2>/dev/null && return 0
    ipt -t raw -I PREROUTING 1 -d "$METADATA_IP" -j "$POD_CHAIN"
}

# One DROP per IPv4 network of the pod CIDR. A dual-stack cluster_cidr is two networks separated by
# a comma, which iptables does not take as one source, and the metadata service is IPv4 only.
pod_drops() {
    local cidr
    while IFS= read -r cidr; do
        case "$cidr" in
            "" | *:*) continue ;;
        esac
        echo "-A $POD_CHAIN -s $cidr -j DROP"
    done <<<"${CLUSTER_CIDR//,/$'\n'}"
}

# The chain as it should be: a RETURN for each allowed address, then the DROPs.
expected_pod_chain() {
    local allowed=$1 address
    while IFS= read -r address; do
        [ -n "$address" ] || continue
        echo "-A $POD_CHAIN -s $address/32 -j RETURN"
    done <<<"$allowed"
    pod_drops
}

# Compared with the live chain, not with a copy kept in memory: anything else that rewrites the
# raw table (an iptables restore, a flush) is noticed on the next pass.
pod_chain_current() {
    [ "$(ipt -t raw -S "$POD_CHAIN" 2>/dev/null | grep '^-A')" = "$(expected_pod_chain "$1")" ]
}

# One transaction: with --noflush the ":chain" line creates or empties this chain only, and the new
# entries replace the old ones at once, so there is no moment without the DROP.
fill_pod_chain() {
    {
        echo "*raw"
        echo ":$POD_CHAIN - [0:0]"
        expected_pod_chain "$1"
        echo "COMMIT"
    } | iptables-restore -w --noflush
}

# Sets NODE_NAME once. Called directly, not in $(...): a command substitution runs in a subshell
# and the value would be asked for again on every pass. `kubectl auth whoami` needs Kubernetes
# 1.28, so the kubelet's client certificate is the fallback.
resolve_node_name() {
    [ -z "$NODE_NAME" ] || return 0
    NODE_NAME=$("$K3S_BIN" kubectl --kubeconfig "$KUBELET_KUBECONFIG" --request-timeout=10s \
        auth whoami -o jsonpath='{.status.userInfo.username}' 2>/dev/null)
    if [ -z "$NODE_NAME" ] && command -v openssl >/dev/null 2>&1; then
        NODE_NAME=$(openssl x509 -noout -subject -nameopt multiline \
            -in "$KUBELET_CLIENT_CERT" 2>/dev/null | awk -F' = ' '/commonName/ {print $2}')
    fi
    NODE_NAME=${NODE_NAME#system:node:}
    [ -n "$NODE_NAME" ]
}

# The pod addresses of the hcloud-csi pods scheduled to this node, read with the kubelet's own
# credential, which may only list the pods bound to this node. Fails when they cannot be read.
csi_pod_ips() {
    [ -n "$NODE_NAME" ] || return 1

    # resourceVersion=0 is answered from the API server's cache on every version. A plain
    # `kubectl get pods` is a consistent read, which Kubernetes before 1.31 serves from the
    # datastore: every pod of kube-system, for every node, on every pass. A list a moment old is
    # fine here, because the loop asks again 5 seconds later.
    "$K3S_BIN" kubectl --kubeconfig "$KUBELET_KUBECONFIG" --request-timeout=10s get --raw \
        "/api/v1/namespaces/kube-system/pods?resourceVersion=0&fieldSelector=spec.nodeName%3D${NODE_NAME}&labelSelector=${CSI_SELECTOR_QUERY}" 2>/dev/null |
        grep -o '"podIP":"[0-9.]*"' | cut -d'"' -f4 | sort -u
    return "${PIPESTATUS[0]}"
}

update_pod_rules() {
    local allowed
    if [ -x "$K3S_BIN" ] && [ -r "$KUBELET_KUBECONFIG" ] && resolve_node_name && allowed=$(csi_pod_ips); then
        if ! pod_chain_current "$allowed"; then
            fill_pod_chain "$allowed" || return 1
            log "Metadata service: pod traffic blocked, allowed for $(echo "$allowed" | grep -c .) hcloud-csi pod(s)"
        fi
        ALLOWED_POD_IPS=$allowed
    elif ! pod_chain_current "$ALLOWED_POD_IPS"; then
        # Not readable yet (k3s starting): block now and let the CSI pods in once they can be listed.
        fill_pod_chain "$ALLOWED_POD_IPS" || return 1
    fi

    ensure_pod_jump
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
    if ! command -v iptables >/dev/null 2>&1 || ! command -v iptables-restore >/dev/null 2>&1; then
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
