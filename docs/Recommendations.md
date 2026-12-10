# Recommendations

This page provides best practices and recommendations for different cluster sizes and use cases with hetzner-k3s.

## Small to Medium Clusters (1-50 nodes)

The default configuration works well for small to medium-sized clusters, providing a simple, reliable setup with minimal configuration required.

### Key Considerations
- **Private Network**: Enabled by default for better security
- **CNI**: Flannel for simplicity or Cilium for advanced features
- **Storage**: `hcloud-volumes` for persistence
- **Load Balancers**: Hetzner Load Balancers for production workloads
- **High Availability**: 3 master nodes for production clusters

### Recommended Configuration

```yaml
hetzner_token: <your token>
cluster_name: my-cluster
kubeconfig_path: "./kubeconfig"
k3s_version: v1.34.13+k3s1
config_format_version: 1

networking:
  ssh:
    port: 22
    use_agent: false
    public_key_path: "~/.ssh/id_ed25519.pub"
    private_key_path: "~/.ssh/id_ed25519"
  allowed_networks:
    ssh:
      - 0.0.0.0/0
    api:
      - 10.0.0.0/16  # Restrict to private network. Run hetzner-k3s from inside it, or pass --skip-current-ip-validation
  public_network:
    ipv4: true
    ipv6: true
  private_network:
    enabled: true
    subnet: 10.0.0.0/16
  cni:
    enabled: true
    encryption: false
    mode: flannel

masters_pool:
  instance_type: cpx22
  instance_count: 3  # For HA
  locations: # One per master
    - nbg1
    - nbg1
    - nbg1

worker_node_pools:
- name: workers
  instance_type: cpx32
  instance_count: 3
  location: nbg1
  autoscaling:
    enabled: true
    min_instances: 1
    max_instances: 5

protect_against_deletion: true
create_load_balancer_for_the_kubernetes_api: true
```

## Large Clusters (50+ nodes)

For larger clusters, the default setup has some limitations that need to be addressed.

### Limitations of Default Setup

Hetzner's private networks, used in hetzner-k3s' default configuration, only support up to 100 nodes. If your cluster is going to grow beyond that, you need to disable the private network in your configuration, to use the public network instead (no worries, all traffic between nodes is automatically encrypted with Wireguard).

### Large Cluster Architecture

Large clusters run on the public network with the local firewall (`use_local_firewall: true`) instead of Hetzner's firewall, which is slow to update and capped per project. Each node runs an iptables and ipset script that allows all traffic from the other nodes of the cluster, and only SSH and the Kubernetes API from `allowed_networks`.

The list of node addresses comes from inside the cluster. A small service on the masters reads the cluster's servers, the servers of its autoscaled node groups and the load balancers in front of them from the Hetzner API, with the token the cluster already holds in the `hcloud` Secret, and stores the addresses in the `kube-system/hetzner-k3s-node-ips` ConfigMap. Every node reads that ConfigMap every 10 seconds with its own kubelet credential, which RBAC allows for that one object only. A worker connects straight to one of the API servers for it, not through the k3s agent load balancer, which keeps every short-lived connection open on the server ([k3s-io/k3s#14900](https://github.com/k3s-io/k3s/issues/14900)). The autoscaler's new servers are listed as soon as they exist, so the masters accept them before they join.

The publisher reads the servers every 30 seconds while each list fits in one page of 50, which comes to about 300 API requests an hour, out of the 3600 a project is allowed and shares with the cloud controller manager, the CSI driver and the autoscaler. A run that needs more pages waits as many intervals before the next one, so the rate stays the same on a large cluster and the list is refreshed less often: with 500 labelled servers and 300 autoscaled ones a run reads 16 pages and the next follows 4 minutes later. A new autoscaled server can wait that long before the other nodes accept it, while its k3s agent keeps retrying, and that time counts toward the autoscaler's node provisioning timeout (`--max-node-provision-time`, 15 minutes by default).

No Hetzner token is written to the nodes, and no outside service is involved. Versions up to v2.24.0 used an IP query server for this, with a Hetzner token on every node: see [Important upgrade notes](Important_upgrade_notes.md) for moving a cluster off it.

The firewall of every node trusts:

- the servers labelled `cluster=<cluster name>`, and the autoscaled servers of the cluster's node groups (label `hcloud/node-group`);
- the load balancers that target any of those servers, such as the API load balancer and the ones the cloud controller manager creates for Services;
- the addresses of the Ready nodes, external nodes included;
- the masters, always, even before a list has been published;
- the addresses and networks in `networking.public_network.additional_trusted_networks`.

Other servers in the same Hetzner project are not trusted. Add their addresses to `additional_trusted_networks` if they need to reach the nodes on ports other than SSH and the API. An autoscaled pool with `include_cluster_name_as_prefix: false` is looked up by its bare name, so a pool with the same name in another cluster of the project is trusted too.

A list that cannot be read (the API server is down, or the publisher has not run yet) changes nothing: each node keeps the addresses it already has, and a list is never applied empty.

### Setting Up Large Clusters

```yaml
hetzner_token: <your token>
cluster_name: large-cluster
kubeconfig_path: "./kubeconfig"
k3s_version: v1.34.13+k3s1
config_format_version: 1

networking:
  ssh:
    port: 22
    use_agent: true  # Recommended for large clusters
    public_key_path: "~/.ssh/id_ed25519.pub"
    private_key_path: "~/.ssh/id_ed25519"
  allowed_networks:
    ssh:
      - 0.0.0.0/0  # Required for public network access
    api:
      - 0.0.0.0/0  # Required when private network is disabled
  public_network:
    ipv4: true
    ipv6: true
    use_local_firewall: true  # Enable custom firewall
    # additional_trusted_networks: []  # servers outside the cluster that the nodes should trust
    # use_hetzner_firewall: false  # skip Hetzner's own firewall as well for very large clusters
  private_network:
    enabled: false  # Disable private network for >100 nodes
  cni:
    enabled: true
    encryption: true  # Enable encryption for public network
    mode: cilium  # Better for large scale deployments
  # Larger cluster CIDR ranges. These belong under `networking`: at the top level they are ignored.
  cluster_cidr: 10.244.0.0/15  # Larger range for more pods
  service_cidr: 10.96.0.0/16   # Larger range for more services
  cluster_dns: 10.96.0.10

datastore:
  mode: etcd  # or external for very large clusters
  # external_datastore_endpoint: postgres://...

masters_pool:
  instance_type: cpx32
  instance_count: 3
  locations:
    - nbg1
    - hel1
    - fsn1

worker_node_pools:
- name: compute
  instance_type: cpx42
  location: nbg1
  autoscaling:
    enabled: true
    min_instances: 5
    max_instances: 50
- name: storage
  instance_type: cpx52
  location: hel1
  autoscaling:
    enabled: true
    min_instances: 3
    max_instances: 20

addons:
  embedded_registry_mirror:
    enabled: true  # Recommended for large clusters

protect_against_deletion: true
create_load_balancer_for_the_kubernetes_api: true
k3s_upgrade_concurrency: 2  # Can upgrade more nodes simultaneously
```

### Additional Large Cluster Considerations

#### Network Configuration
- **CIDR Sizing**: Use larger cluster and service CIDR ranges to accommodate more pods and services
- **Encryption**: Enable CNI encryption when using public networks
- **Firewall**: The custom firewall automatically manages allowed IPs without opening ports to the public
- **Metadata service**: Pods cannot reach the Hetzner metadata service, which serves each server's cloud-init user data; see [The Hetzner metadata service](Creating_a_cluster.md#the-hetzner-metadata-service)

#### No Hetzner Token on the Nodes

The local firewall needs no Hetzner token on the nodes: the publisher on the masters uses the `hcloud` Secret, which the cloud controller manager, the CSI driver and the autoscaler already use. `hetzner_ips_token` and `HETZNER_IPS_TOKEN` are still accepted and ignored, and `create` says that the token can be revoked. A node upgraded from an older version has its `/etc/hetzner-k3s/hetzner-ips-token` file removed on the next `create`, but its cloud-init user data still holds the token it was created with, so revoke that token in the Hetzner Console after the upgrade.

#### High Availability Setup
For production large clusters, consider:

1. **External Datastore**: Use PostgreSQL instead of etcd for better scalability
2. **Distributed Master Nodes**: Place masters in different locations
4. **Multiple Node Pools**: Different instance types for different workloads

## Cluster Sizing Guidelines

### Development/Tiny Clusters (< 5 nodes)
```yaml
masters_pool:
  instance_type: cpx11
  instance_count: 1  # Single master for testing
worker_node_pools:
- name: workers
  instance_type: cpx11
  instance_count: 1
```

### Small Production Clusters (5-20 nodes)
```yaml
masters_pool:
  instance_type: cpx22
  instance_count: 3  # HA masters
  locations:
    - fsn1
    - hel1
    - nbg1
worker_node_pools:
- name: workers
  instance_type: cpx32
  instance_count: 3
  autoscaling:
    enabled: true
    min_instances: 1
    max_instances: 5
```

### Medium Production Clusters (20-50 nodes)
```yaml
masters_pool:
  instance_type: cpx32
  instance_count: 3
  locations:
    - fsn1
    - hel1
    - nbg1
worker_node_pools:
- name: web
  instance_type: cpx32
  location: nbg1
  autoscaling:
    enabled: true
    min_instances: 3
    max_instances: 10
- name: backend
  instance_type: cpx42
  location: hel1
  autoscaling:
    enabled: true
    min_instances: 2
    max_instances: 8
```

### Large Production Clusters (50-200+ nodes)
Use the large cluster configuration shown above with:
- Multiple node pools for different workloads
- The local firewall (`use_local_firewall: true`)
- Larger instance types for masters
- External datastore if needed

## Performance Optimization

### Embedded Registry Mirror

In v2.0.0, there's a new option to enable the `embedded registry mirror` in k3s. You can find more details [here](https://docs.k3s.io/installation/registry-mirror). This feature uses [Spegel](https://github.com/spegel-org/spegel) to enable peer-to-peer distribution of container images across cluster nodes.

**Benefits:**
- Faster pod startup times
- Reduced external registry calls
- Better reliability when external registries are inaccessible
- Cost savings on egress bandwidth

**Configuration:**
```yaml
addons:
  embedded_registry_mirror:
    enabled: true
```

> **Note**: This is the default. Set it to `false` if your k3s version does not support the feature.

### Storage Selection

#### Use `hcloud-volumes` for:
- Production databases where the app does not take care of replication already
- Persistent application data
- Content that must survive pod restarts
- Applications requiring high availability

#### Use `local-path` for:
- High-performance caching (Redis, Memcached)
- High-performance databases (Postgres, MySQL) where the app takes care of replication already
- Temporary file storage
- Applications that can tolerate data loss
- Maximum IOPS performance

### CNI Selection

#### Flannel
- **Pros**: Simple, lightweight, good for small clusters
- **Cons**: Limited features, doesn't scale well to very large clusters
- **Best for**: Small to medium clusters, simplicity

#### Cilium
- **Pros**: Advanced features, better performance scales well
- **Cons**: More complex setup, higher resource usage
- **Best for**: Medium to large clusters, advanced networking needs

## Security Recommendations

### Network Security
1. **Restrict SSH and API Access**: Use CIDR restrictions in `allowed_networks.api` and `allowed_networks.ssh`
2. **Use Private Networks**: When possible, use private networks for cluster communication
3. **Monitor Network Traffic**: Implement network policies and monitoring

### SSH Security
1. **Use SSH Keys**: hetzner-k3s configures nodes with SSH keys by default
2. **SSH Agent**: Enable `use_agent: true` for passphrase-protected keys
3. **Key Rotation**: Regularly rotate SSH keys if needed
4. **Access Logs**: Monitor SSH access logs

### Cluster Security
1. **RBAC**: Implement proper role-based access control
2. **Network Policies**: Use Kubernetes network policies
3. **Pod Security**: Implement pod security standards
4. **Regular Updates**: Keep k3s and components updated

## Cost Optimization

### Instance Selection
- **Right-size Instances**: Start smaller and scale up as needed
- **Use Autoscaling**: Only pay for what you use

### Storage Optimization
- **Clean Up Volumes**: Regularly delete unused volumes
- **Use Local Storage**: For temporary data where appropriate
- **Monitor Usage**: Set up monitoring to identify unused storage

### Network Optimization
- **Use Private Networks**: Reduce egress costs
- **Optimize Images**: Use smaller container images
- **Registry Mirror**: Reduce registry egress costs

## Monitoring and Observability

### Essential Monitoring
1. **Node Resources**: CPU, memory, disk usage
2. **Cluster Health**: Node readiness, pod status
3. **Network Traffic**: Bandwidth usage, connection counts
4. **Storage Performance**: I/O operations, latency

### Recommended Tools
- **Prometheus + Grafana**: For metrics and dashboards
- **Loki**: For log aggregation
- **Alertmanager**: For alerting
- **Node Exporter**: For node metrics
