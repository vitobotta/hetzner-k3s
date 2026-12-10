#!/bin/bash
set -uo pipefail

# =============================================================================
# Node address publisher for the hetzner-k3s local firewall (masters only)
#
# Builds the list of addresses every node's local firewall allows and stores it in the
# kube-system/hetzner-k3s-node-ips ConfigMap, which each node reads with its own kubelet credential.
# The list covers this cluster only: the servers labelled cluster=<name>, the autoscaled servers of
# its node groups (listed as soon as the autoscaler creates them, before they join, so the masters
# already accept them on 6443), the load balancers that send traffic to any of those servers (the
# API load balancer and the ones the cloud controller manager creates for Services), and the
# addresses of every Ready Node object.
#
# The Hetzner token is read from the hcloud Secret at each run and only ever passed to curl on
# stdin: it is never written to disk, put on a command line or sent anywhere but the Hetzner API.
# Root on a master can already read every Secret, so running here exposes nothing new.
# =============================================================================

readonly CLUSTER_NAME="{{ cluster_name }}"
readonly NODE_GROUPS="{{ node_groups }}"

readonly K3S_BIN="/usr/local/bin/k3s"
readonly ADMIN_KUBECONFIG="/etc/rancher/k3s/k3s.yaml"
readonly KUBELET_KUBECONFIG="/var/lib/rancher/k3s/agent/kubelet.kubeconfig"
readonly NAMESPACE="kube-system"
readonly CONFIGMAP="hetzner-k3s-node-ips"
readonly HCLOUD_SECRET="hcloud"
readonly HETZNER_API="https://api.hetzner.cloud/v1"

# About 300 Hetzner API requests an hour per cluster, out of the 3600 an hour a project is allowed
# and shares with the cloud controller manager, the CSI driver and the autoscaler. A run reads one
# page of 50 servers per list, and the load balancers every other run. A run that needed more pages
# waits as many intervals before the next one (see next_interval), so the rate stays the same at
# any size: with 500 labelled and 300 autoscaled servers a run takes 16 pages and the next comes
# 8 intervals, 4 minutes, later.
readonly INTERVAL=30
readonly LOAD_BALANCER_EVERY=2
readonly API_TIMEOUT=15

# Only the fields this script reads, so a page of 50 servers stays small whatever the API embeds.
readonly SERVER_FIELDS='{id, public_net: {ipv4: {ip: .public_net.ipv4.ip}}}'
readonly LOAD_BALANCER_FIELDS='{public_net: {ipv4: {ip: .public_net.ipv4.ip}}, targets: [.targets[]? | {type, server: {id: .server.id}, label_selector: {selector: .label_selector.selector}}]}'

LOAD_BALANCER_IPS=""
LOAD_BALANCERS_KNOWN=false
RUN=0

# Set by the functions below, which are called directly rather than in $(...), so that the page
# count survives the call.
API_ITEMS="[]"
API_PAGES=0
SERVER_PAGES=0
SERVER_LISTS=0
SERVERS="[]"
FOUND_LOAD_BALANCER_IPS=""

log() {
    echo "$*"
}

kubectl_admin() {
    "$K3S_BIN" kubectl --kubeconfig "$ADMIN_KUBECONFIG" --request-timeout="${API_TIMEOUT}s" "$@"
}

is_ipv4() {
    [[ $1 =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]
}

only_ipv4() {
    local address
    while IFS= read -r address; do
        address="${address//[[:space:]]/}"
        if [ -n "$address" ] && is_ipv4 "$address"; then
            echo "$address"
        fi
    done
}

uri_encode() {
    jq -rn --arg value "$1" '$value | @uri'
}

# The Node name this master registered with, from the kubelet's own credential (system:node:<name>).
this_node() {
    local user
    user=$("$K3S_BIN" kubectl --kubeconfig "$KUBELET_KUBECONFIG" --request-timeout="${API_TIMEOUT}s" \
        auth whoami -o jsonpath='{.status.userInfo.username}' 2>/dev/null)

    if [ -z "$user" ] && command -v openssl >/dev/null 2>&1; then
        user=$(openssl x509 -noout -subject -nameopt multiline \
            -in /var/lib/rancher/k3s/agent/client-kubelet.crt 2>/dev/null | awk -F' = ' '/commonName/ {print $2}')
    fi

    echo "${user#system:node:}"
}

# One master publishes at a time: the Ready one that comes first by name. When it goes down, the
# next one takes over as soon as the API server marks it NotReady. Two masters publishing at once
# (a partition) only means a few more requests, both write the same list.
is_leader() {
    local me leader
    me=$(this_node)
    [ -n "$me" ] || return 1

    leader=$(kubectl_admin get nodes -l node-role.kubernetes.io/control-plane=true \
        -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null |
        awk '$2 == "True" {print $1}' | sort | head -n1)

    [ "$me" = "$leader" ]
}

read_token() {
    kubectl_admin -n "$NAMESPACE" get secret "$HCLOUD_SECRET" -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null
}

# GET with every page collected into API_ITEMS, a JSON array of the given key, each item reduced to
# the given projection. The token goes to curl as a header on stdin, so it never shows in `ps`, and
# through printf rather than a here-string, which bash before 5.1 writes to a temporary file. Every
# JSON payload goes through stdin as well: a single command line argument is limited to 128 KiB.
# Fails as a whole when any page fails.
hetzner_get_all() {
    local token=$1 path=$2 query=$3 key=$4 projection=${5:-.}
    local page=1 items="" response page_items next

    API_ITEMS="[]"
    while :; do
        response=$(printf 'Authorization: Bearer %s\n' "$token" |
            curl -sS -f --max-time "$API_TIMEOUT" -H @- \
                "${HETZNER_API}/${path}?per_page=50&page=${page}${query}") || return 1
        API_PAGES=$((API_PAGES + 1))

        page_items=$(jq -c --arg key "$key" "(.[\$key] // [])[] | ${projection}" <<<"$response") || return 1
        next=$(jq -r '.meta.pagination.next_page // empty' <<<"$response") || return 1

        [ -z "$page_items" ] || items+="${page_items}"$'\n'
        [ -n "$next" ] || break
        page=$next
    done

    API_ITEMS=$(jq -c -s '.' <<<"$items") || return 1
}

# Sets SERVERS, and counts the pages and lists it took in SERVER_PAGES and SERVER_LISTS.
cluster_servers() {
    local token=$1 servers groups_selector

    API_PAGES=0
    SERVER_LISTS=1
    hetzner_get_all "$token" servers "&label_selector=$(uri_encode "cluster=${CLUSTER_NAME}")" servers "$SERVER_FIELDS" || return 1
    servers=$API_ITEMS

    if [ -n "$NODE_GROUPS" ]; then
        SERVER_LISTS=2
        groups_selector="hcloud/node-group in ($(echo "$NODE_GROUPS" | tr ' ' ','))"
        hetzner_get_all "$token" servers "&label_selector=$(uri_encode "$groups_selector")" servers "$SERVER_FIELDS" || return 1
        servers=$(printf '%s\n%s\n' "$servers" "$API_ITEMS" | jq -c -s 'add | unique_by(.id)') || return 1
    fi

    SERVER_PAGES=$API_PAGES
    SERVERS=$servers
}

# Sets FOUND_LOAD_BALANCER_IPS to the load balancers that send traffic to this cluster's servers:
# the API load balancer hetzner-k3s creates (label selector cluster=<name>,role=master), and those
# the cloud controller manager creates for Services, which target the servers one by one. Their
# health checks and forwarded connections come from the load balancer's own address.
cluster_load_balancer_ips() {
    local token=$1 servers=$2

    hetzner_get_all "$token" load_balancers "" load_balancers "$LOAD_BALANCER_FIELDS" || return 1

    FOUND_LOAD_BALANCER_IPS=$(printf '%s\n%s\n' "$servers" "$API_ITEMS" | jq -r -s --arg cluster "cluster=${CLUSTER_NAME}" '
        ([.[0][] | .id]) as $ids
        | .[1][]
        | select(any(.targets[]?;
            (.type == "server" and ((.server.id // -1) as $id | $ids | any(.[]; . == $id)))
            or (.type == "label_selector"
                and ((.label_selector.selector // "") | gsub(" "; "") | split(",") | any(.[]; . == $cluster)))))
        | .public_net.ipv4.ip // empty') || return 1
}

# Ready nodes only: a Node object left behind by a deleted server keeps its address, which Hetzner
# can hand to somebody else's server.
node_object_ips() {
    local nodes
    nodes=$(kubectl_admin get nodes -o json) || return 1

    jq -r '.items[]
        | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))
        | .status.addresses[]?
        | select(.type == "ExternalIP" or .type == "InternalIP")
        | .address' <<<"$nodes"
}

publish() {
    local ips=$1 current

    current=$(kubectl_admin -n "$NAMESPACE" get configmap "$CONFIGMAP" -o jsonpath='{.data.ips}' 2>/dev/null || true)
    [ "$current" = "$ips" ] && return 0

    printf '%s' "$ips" |
        kubectl_admin -n "$NAMESPACE" create configmap "$CONFIGMAP" --from-file=ips=/dev/stdin \
            --dry-run=client -o yaml |
        kubectl_admin apply -f - >/dev/null || return 1

    log "Published $(echo "$ips" | grep -c .) node addresses"
}

run_once() {
    local token server_ips node_ips ips carried=""

    token=$(read_token)
    if [ -z "$token" ]; then
        log "The ${NAMESPACE}/${HCLOUD_SECRET} Secret is not readable yet, keeping the current list"
        return 1
    fi

    if ! cluster_servers "$token"; then
        log "Could not list the cluster's servers from the Hetzner API, keeping the current list"
        return 1
    fi

    if [ $((RUN % LOAD_BALANCER_EVERY)) -eq 0 ] || [ "$LOAD_BALANCERS_KNOWN" != "true" ]; then
        if cluster_load_balancer_ips "$token" "$SERVERS"; then
            LOAD_BALANCER_IPS=$FOUND_LOAD_BALANCER_IPS
            LOAD_BALANCERS_KNOWN=true
        elif [ "$LOAD_BALANCERS_KNOWN" = "true" ]; then
            log "Could not list the load balancers, reusing the last known addresses"
        else
            # Nothing to reuse right after a start. The published addresses are carried over for
            # this run: the load balancers among them stay, and new servers are still added. The
            # first listing that succeeds drops whatever is stale.
            log "Could not list the load balancers and none are known yet, carrying over the published addresses"
            carried=$(kubectl_admin -n "$NAMESPACE" get configmap "$CONFIGMAP" -o jsonpath='{.data.ips}' 2>/dev/null || true)
        fi
    fi
    unset token

    server_ips=$(jq -r '.[] | .public_net.ipv4.ip // empty' <<<"$SERVERS")

    if ! node_ips=$(node_object_ips); then
        log "Could not list the Node objects, keeping the current list"
        return 1
    fi

    ips=$(printf '%s\n%s\n%s\n%s\n' "$server_ips" "$LOAD_BALANCER_IPS" "$node_ips" "$carried" | only_ipv4 | sort -u)

    # A list without a single node would cut every node off the others. It cannot be right, so it
    # is never published.
    if [ -z "$ips" ]; then
        log "The computed list is empty, keeping the current one"
        return 1
    fi

    publish "$ips"
}

# How many intervals to wait after a run: one per page the server lists needed beyond one page per
# list, so a run over 16 pages of two lists waits 8 intervals and the request rate does not grow
# with the cluster.
next_interval() {
    local lists=$SERVER_LISTS factor
    [ "$lists" -ge 1 ] || lists=1
    factor=$(((SERVER_PAGES + lists - 1) / lists))
    [ "$factor" -ge 1 ] || factor=1
    echo $((INTERVAL * factor))
}

main() {
    log "Node address publisher started for cluster ${CLUSTER_NAME} (interval: ${INTERVAL}s)"

    while true; do
        SERVER_PAGES=0
        SERVER_LISTS=0
        # firewall.sh installs jq on its first start; until then there is nothing to do.
        if ! command -v jq >/dev/null 2>&1; then
            log "jq is not installed yet, waiting for the firewall service to install it"
        elif is_leader; then
            run_once || true
            RUN=$((RUN + 1))
        fi
        sleep "$(next_interval)"
    done
}

if [ "${1:-}" = "once" ]; then
    run_once
else
    main
fi
