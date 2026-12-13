#!/bin/bash
set -euo pipefail

trap 'log "ERROR: Command failed at line $LINENO: $BASH_COMMAND"; exit 1' ERR

# =============================================================================
# Unified Firewall Script for hetzner-k3s
# Handles initial setup, ongoing updates, and restoration on boot
# =============================================================================

# No Hetzner token is needed on the node. The masters build the list of node addresses from the
# Hetzner API with the token the cluster already holds (the hcloud Secret) and publish it in the
# ConfigMap below; every node reads it with its own kubelet credential, which RBAC allows for this
# one object only. A file left by an older version that sent a token to an IP query server is
# removed.
readonly LEGACY_TOKEN_FILE="/etc/hetzner-k3s/hetzner-ips-token"
readonly NODE_IPS_CONFIGMAP="hetzner-k3s-node-ips"
readonly NODE_IPS_NAMESPACE="kube-system"
readonly KUBELET_KUBECONFIG="/var/lib/rancher/k3s/agent/kubelet.kubeconfig"
readonly K3S_BIN="/usr/local/bin/k3s"
# Written by hetzner-k3s: the masters, the API load balancer and any extra trusted networks. These
# are always allowed, so the masters can reach each other and a new node can reach the masters
# before any list has been published.
readonly STATIC_NODE_IPS_FILE="/etc/hetzner-k3s/static-node-ips"

# Configuration (injected via Crinja templating)
readonly SSH_PORT="{{ ssh_port }}"
readonly CLUSTER_CIDR="{{ cluster_cidr }}"
readonly SERVICE_CIDR="{{ service_cidr }}"
readonly NODEPORT_RANGE="{{ node_port_range_iptables }}"
readonly NODEPORT_FIREWALL_ENABLED="{{ node_port_firewall_enabled }}"
readonly EXTERNAL_NODE_IPS="{{ external_node_ips }}"

# Constants
readonly IPSET_NODES="nodes"
readonly IPSET_SSH="allowed_networks_ssh"
readonly IPSET_API="allowed_networks_k8s_api"
readonly IPSET_TYPE="hash:net"
readonly IPSET_EXTERNAL_NODES="external_nodes"
readonly FIREWALL_CHAIN="HETZNER-K3S-INPUT"
readonly API_PORT=6443
readonly POLL_INTERVAL=10

readonly SSH_NETWORKS_FILE="/etc/allowed-networks-ssh.conf"
readonly API_NETWORKS_FILE="/etc/allowed-networks-kubernetes-api.conf"
readonly IPTABLES_RULES_FILE="/etc/iptables/rules.v4"
readonly IPSET_RULES_FILE="/etc/iptables/ipsets.v4"

# =============================================================================
# Utility Functions
# =============================================================================

log() {
    echo "$*"
}

{{ node_kubectl }}

remove_legacy_token() {
    rm -f "$LEGACY_TOKEN_FILE" /tmp/last_node_ips.txt
}

validate_ip_network() {
    [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(/[0-9]+)?$ ]]
}

normalise_networks() {
    # Use || true to handle empty input gracefully with pipefail
    { grep -v '^[[:space:]]*$' || true; } | \
    { grep -v '^[[:space:]]*#' || true; } | \
    tr -d '\r' | \
    sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | \
    sed -E 's/^([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)$/\1\/32/' | \
    sort -u || true
}

# =============================================================================
# Package Installation
# =============================================================================

install_packages() {
    local packages_needed=false

    for pkg in jq ipset curl; do
        if ! command -v "$pkg" &>/dev/null; then
            packages_needed=true
            break
        fi
    done

    if ! dpkg -l | grep -q iptables-persistent; then
        packages_needed=true
    fi

    if $packages_needed; then
        log "Installing required packages..."
        export DEBIAN_FRONTEND=noninteractive
        echo iptables-persistent iptables-persistent/autosave_v4 boolean true | debconf-set-selections
        echo iptables-persistent iptables-persistent/autosave_v6 boolean true | debconf-set-selections
        apt-get update -qq
        apt-get install -y -qq jq ipset iptables-persistent curl
        log "Packages installed"
    fi
}

# =============================================================================
# UFW Handling
# =============================================================================

disable_ufw() {
    if command -v ufw &>/dev/null; then
        if ufw status 2>/dev/null | grep -q "Status: active"; then
            log "Disabling UFW to prevent conflicts..."
            ufw disable
        fi
    fi
}

# =============================================================================
# IPSet Management
# =============================================================================

# By name: `ipset list -n | grep -q` reports a set as missing when grep exits at the first match
# while ipset is still writing, which happens on hosts with many sets (the network policy
# controller of k3s keeps several per NetworkPolicy) and fails the pipeline under pipefail.
ipset_exists() {
    ipset list -n "$1" >/dev/null 2>&1
}

create_ipset_if_missing() {
    local name=$1
    if ! ipset_exists "$name"; then
        ipset create "$name" "$IPSET_TYPE" hashsize 4096
        log "Created ipset: $name"
    fi
}

update_ipset() {
    local name=$1
    local networks=$2
    local temp_name="${name}_temp"

    local current=""
    if ipset_exists "$name"; then
        current=$(ipset list "$name" 2>/dev/null | sed -n '/^Members:/,$p' | tail -n +2 | normalise_networks || echo "")
    fi

    local new
    new=$(echo "$networks" | normalise_networks || echo "")

    # Check for changes
    if [ "$current" = "$new" ]; then
        return 0
    fi

    # Create temp ipset and populate
    ipset destroy "$temp_name" 2>/dev/null || true
    ipset create "$temp_name" "$IPSET_TYPE" hashsize 4096

    local count=0
    while IFS= read -r network; do
        if [ -n "$network" ] && validate_ip_network "$network"; then
            if ipset add "$temp_name" "$network" 2>/dev/null; then
                count=$((count + 1))
            fi
        fi
    done <<< "$new"

    # Swap or rename
    if ipset_exists "$name"; then
        ipset swap "$temp_name" "$name"
        ipset destroy "$temp_name" 2>/dev/null || true
    else
        ipset rename "$temp_name" "$name"
    fi

    log "Updated ipset '$name': $count entries"
}

# Only the sets this script owns. A full save would also hold the sets of the network policy
# controller, and restoring those with -exist would merge stale pod addresses back into them.
save_ipsets() {
    mkdir -p "$(dirname "$IPSET_RULES_FILE")"
    local name
    for name in "$IPSET_NODES" "$IPSET_SSH" "$IPSET_API" "$IPSET_EXTERNAL_NODES"; do
        ipset save "$name" 2>/dev/null
    done > "$IPSET_RULES_FILE"
}

restore_ipsets() {
    if [ -f "$IPSET_RULES_FILE" ]; then
        # -exist: the sets are created empty before this runs, and without it the first "create"
        # line fails and nothing after it is restored, the saved node list included.
        ipset restore -exist -f "$IPSET_RULES_FILE" 2>/dev/null || true
        log "Restored ipsets from $IPSET_RULES_FILE"
    fi
}

# =============================================================================
# IPTables Configuration
# =============================================================================

# The allow rules live in a chain of their own, and INPUT only holds a jump to it and the DROP
# policy. They are never built one command at a time in INPUT: the network policy controller of k3s
# copies the whole filter table, edits it and writes the copy back (iptables-save, then
# iptables-restore -T filter), so a copy taken while INPUT was flushed and the rules not yet added
# put back an INPUT with the DROP policy and nothing that accepts, and the node lost SSH, the API and
# its kubelet until it was rebooted.

ipt() {
    iptables -w "$@"
}

# The allow rules, written the way `iptables -S` prints them. Each one accepts; anything none of
# them accepts falls through to the INPUT policy. Pass INPUT to get the rules as versions before
# this one appended them to INPUT.
firewall_rules() {
    local chain=$1 cidr

    echo "-A $chain -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"
    echo "-A $chain -i lo -j ACCEPT"
    echo "-A $chain -p icmp -j ACCEPT"

    if [ "$NODEPORT_FIREWALL_ENABLED" = "true" ]; then
        echo "-A $chain -p tcp -m multiport --dports $NODEPORT_RANGE -j ACCEPT"
        echo "-A $chain -p udp -m multiport --dports $NODEPORT_RANGE -j ACCEPT"
    fi

    # Pod and service networks. A dual-stack value is two networks separated by a comma, and this
    # is the IPv4 table.
    for cidr in ${CLUSTER_CIDR//,/ } ${SERVICE_CIDR//,/ }; do
        case "$cidr" in
            *:*) continue ;;
        esac
        echo "-A $chain -s $cidr -j ACCEPT"
    done

    echo "-A $chain -m set --match-set $IPSET_NODES src -j ACCEPT"
    echo "-A $chain -m set --match-set $IPSET_EXTERNAL_NODES src -j ACCEPT"
    echo "-A $chain -p tcp -m tcp --dport $API_PORT -m set --match-set $IPSET_API src -j ACCEPT"
    echo "-A $chain -p tcp -m tcp --dport $SSH_PORT -m set --match-set $IPSET_SSH src -j ACCEPT"
}

# The rules versions before this one kept in INPUT itself, read from `iptables -S INPUT` ($1). The
# ipset and NodePort rules match on any port, so an SSH port or a NodePort setting changed since then
# is cleaned up too: without the flush older versions did, a NodePort range left behind here would
# stay open.
legacy_input_rules() {
    local input=$1
    {
        grep -xF -f <(firewall_rules INPUT) <<<"$input" || true
        grep -xE -- "-A INPUT (-p tcp -m tcp --dport [0-9]+ )?-m set --match-set ($IPSET_NODES|$IPSET_EXTERNAL_NODES|$IPSET_API|$IPSET_SSH) src -j ACCEPT" <<<"$input" || true
        grep -xE -- "-A INPUT -p (tcp|udp) -m multiport --dports [0-9:,]+ -j ACCEPT" <<<"$input" || true
    } | awk '!seen[$0]++'
}

# The chain as written by the last apply_rules, to notice anything that rewrites it later.
APPLIED_RULES=""

# One transaction. With --noflush, ":HETZNER-K3S-INPUT" creates or empties that chain only,
# ":INPUT DROP" sets the policy without touching the rules in INPUT, and the jump, the new rules and
# the removal of the rules older versions kept in INPUT take effect together. Nothing else in the
# filter table changes, the chains of k3s included, and a copy of the table taken at any moment holds
# either the old rules or the new ones, never a half-built set.
rules_transaction() {
    local input=$1 jumps
    jumps=$(grep -cxF -- "-A INPUT -j $FIREWALL_CHAIN" <<<"$input" || true)

    echo "*filter"
    echo ":INPUT DROP [0:0]"
    echo ":OUTPUT ACCEPT [0:0]"
    echo ":$FIREWALL_CHAIN - [0:0]"
    firewall_rules "$FIREWALL_CHAIN"
    legacy_input_rules "$input" | sed 's/^-A INPUT /-D INPUT /'
    # Exactly one jump: two runs at the same moment (create's setup and the daemon) can each add one.
    if [ "$jumps" -eq 0 ]; then
        echo "-A INPUT -j $FIREWALL_CHAIN"
    fi
    while [ "$jumps" -gt 1 ]; do
        echo "-D INPUT -j $FIREWALL_CHAIN"
        jumps=$((jumps - 1))
    done
    echo "COMMIT"
}

apply_rules() {
    local attempt input

    # A rule deleted by someone else between reading INPUT and the transaction fails the whole
    # transaction, which then changes nothing, so it is built again from a fresh read.
    for attempt in 1 2 3; do
        input=$(ipt -S INPUT 2>/dev/null || true)
        if rules_transaction "$input" | iptables-restore -w --noflush; then
            APPLIED_RULES=$(ipt -S "$FIREWALL_CHAIN" 2>/dev/null | grep '^-A' || true)
            write_rules_file
            log "Firewall rules applied"
            return 0
        fi
        log "Applying the firewall rules failed (attempt $attempt of 3)"
        sleep 1
    done
    return 1
}

# The rules as iptables-persistent saves them. Only this script's rules: the chains of k3s, the CNI
# and the metadata guard belong to them, and a restored copy would bring back stale addresses. The
# restore iptables-persistent attempts at boot fails, because the ipsets these rules reference do not
# exist yet at that point, so a node accepts everything until firewall.service starts and applies
# them; nothing in this script depends on that restore.
write_rules_file() {
    mkdir -p "$(dirname "$IPTABLES_RULES_FILE")"
    {
        echo "*filter"
        echo ":INPUT DROP [0:0]"
        echo ":FORWARD ACCEPT [0:0]"
        echo ":OUTPUT ACCEPT [0:0]"
        echo ":$FIREWALL_CHAIN - [0:0]"
        echo "-A INPUT -j $FIREWALL_CHAIN"
        firewall_rules "$FIREWALL_CHAIN"
        echo "COMMIT"
    } > "$IPTABLES_RULES_FILE"
}

# True while INPUT drops by default, jumps to the chain, holds none of the old rules, and the chain
# is as apply_rules left it. Compared with the live tables on every pass, because the table is
# rewritten from copies by other components.
rules_in_place() {
    local input
    input=$(ipt -S INPUT 2>/dev/null) || return 1

    grep -qxF -- "-P INPUT DROP" <<<"$input" || return 1
    [ "$(grep -cxF -- "-A INPUT -j $FIREWALL_CHAIN" <<<"$input" || true)" -eq 1 ] || return 1
    [ -z "$(legacy_input_rules "$input")" ] || return 1
    [ -n "$APPLIED_RULES" ] || return 1
    [ "$(ipt -S "$FIREWALL_CHAIN" 2>/dev/null | grep '^-A' || true)" = "$APPLIED_RULES" ]
}

ensure_rules() {
    rules_in_place && return 0
    log "The firewall rules are missing or were changed, applying them again"
    apply_rules
}

# =============================================================================
# Node addresses
# =============================================================================

# The published list, one address per line, or nothing at all when it cannot be read: before k3s
# runs on this node, while the API server is unreachable, or before the first list is published.
# Only the kubelet's own credential is used, and its client key never leaves the node. The object is
# read by its path: `kubectl get configmap` first asks the API server for its discovery documents,
# which is two more requests on every pass.
fetch_published_node_ips() {
    [ -x "$K3S_BIN" ] || return 1
    [ -r "$KUBELET_KUBECONFIG" ] || return 1

    node_kubectl get --raw "/api/v1/namespaces/${NODE_IPS_NAMESPACE}/configmaps/${NODE_IPS_CONFIGMAP}" 2>/dev/null |
        jq -r '.data.ips // empty'
}

read_static_node_ips() {
    if [ -f "$STATIC_NODE_IPS_FILE" ]; then
        normalise_networks < "$STATIC_NODE_IPS_FILE"
    fi
}

current_ipset_members() {
    local name=$1
    if ipset_exists "$name"; then
        ipset list "$name" 2>/dev/null | sed -n '/^Members:/,$p' | tail -n +2 | normalise_networks || true
    fi
}

# What the nodes ipset should hold. With a published list it is that list plus the static
# addresses. Without one, the current members are kept and the static addresses added: a list that
# cannot be read must never remove a node, and an empty set would cut this node off the cluster.
desired_node_ips() {
    local published
    published=$(fetch_published_node_ips | normalise_networks || true)

    local static
    static=$(read_static_node_ips)

    if [ -n "$published" ]; then
        printf '%s\n%s\n' "$published" "$static" | normalise_networks
    else
        printf '%s\n%s\n' "$(current_ipset_members "$IPSET_NODES")" "$static" | normalise_networks
    fi
}

# =============================================================================
# Network File Reading
# =============================================================================

read_networks_file() {
    local file=$1
    if [ -f "$file" ]; then
        cat "$file" | normalise_networks
    fi
}

# =============================================================================
# Update Loop
# =============================================================================

populate_ssh_ipset() {
    local ssh_networks
    ssh_networks=$(read_networks_file "$SSH_NETWORKS_FILE")
    if [ -n "$ssh_networks" ]; then
        update_ipset "$IPSET_SSH" "$ssh_networks"
        log "Populated SSH ipset from $SSH_NETWORKS_FILE"
    fi
}

update_ipsets() {
    local node_ips
    node_ips=$(desired_node_ips)

    # Read allowed networks from config files
    local ssh_networks
    ssh_networks=$(read_networks_file "$SSH_NETWORKS_FILE")
    local api_networks
    api_networks=$(read_networks_file "$API_NETWORKS_FILE")

    # Belt and braces: desired_node_ips never shrinks to nothing, and neither does this.
    if [ -n "$node_ips" ]; then
        update_ipset "$IPSET_NODES" "$node_ips"
    fi
    update_ipset "$IPSET_SSH" "$ssh_networks"
    update_ipset "$IPSET_API" "$api_networks"

    # Update external node IPs from static list (always call — empty list clears stale entries)
    update_ipset "$IPSET_EXTERNAL_NODES" "$EXTERNAL_NODE_IPS"

    # Save for persistence
    save_ipsets
}

# Every pass also checks the rules themselves: something that writes back an old copy of the filter
# table can remove them at any time, and a node without them is unreachable until it reboots.
run_update_loop() {
    log "Firewall daemon started (poll interval: ${POLL_INTERVAL}s)"
    while true; do
        update_ipsets || log "Warning: update_ipsets failed, will retry"
        ensure_rules || log "Warning: applying the firewall rules failed, will retry"
        sleep $POLL_INTERVAL
    done
}

# =============================================================================
# Initial Setup
# =============================================================================

# The rules reference these sets, so they exist before any rule is applied.
create_ipsets() {
    create_ipset_if_missing "$IPSET_NODES"
    create_ipset_if_missing "$IPSET_SSH"
    create_ipset_if_missing "$IPSET_API"
    create_ipset_if_missing "$IPSET_EXTERNAL_NODES"
}

initial_setup() {
    log "Starting firewall setup..."

    install_packages
    disable_ufw

    create_ipsets
    update_ipsets
    apply_rules

    log "Firewall setup complete"
}

# The saved sets first, and the SSH networks before the rules, so SSH works as soon as they apply.
# The rules are built from this script, not restored from a saved copy of the table: a restore
# without --noflush replaces the whole filter table and deletes the chains of k3s with it.
start_from_saved_state() {
    create_ipsets
    populate_ssh_ipset
    restore_ipsets
    apply_rules
    update_ipsets
}

# =============================================================================
# Main Entry Point
# =============================================================================

main() {
    remove_legacy_token

    case "${1:-}" in
        setup)
            initial_setup
            ;;
        restore)
            start_from_saved_state
            ;;
        update)
            update_ipsets
            ;;
        daemon)
            log "Starting firewall daemon..."
            start_from_saved_state
            run_update_loop
            ;;
        *)
            if [ ! -f "$IPTABLES_RULES_FILE" ]; then
                initial_setup
            else
                start_from_saved_state
            fi
            run_update_loop
            ;;
    esac
}

main "$@"
