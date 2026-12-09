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

### Large Cluster Architecture (Since v2.2.8)

Support for large clusters has significantly improved since version 2.2.8. The main changes include:

1. **Custom Firewall**: Instead of using Hetzner's firewall (which is slow to update), a custom firewall solution was implemented
2. **IP Query Server**: A simple container that checks the Hetzner API every 30 seconds to get the list of all node IPs
3. **Automatic Updates**: Firewall rules are automatically updated without manual intervention

### Setting Up Large Clusters

#### Step 1: Set Up IP Query Server

The IP query server runs as a simple container. You can easily set it up on any Docker-enabled server using the `docker-compose.yml` file in the `ip-query-server` folder of this repository.

```yaml
# docker-compose.yml
version: '3.8'
services:
  ip-query-server:
    build: ./ip-query-server
    ports:
      - "8080:80"
    environment:
      - HETZNER_TOKEN=your_token_here
  caddy:
    image: caddy:2
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile
    depends_on:
      - ip-query-server
```

Replace `example.com` in the Caddyfile with your actual domain name and `mail@example.com` with your email address for Let's Encrypt certificates.

#### Step 2: Update Cluster Configuration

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
    # Use custom IP query server for large clusters
    hetzner_ips_query_server_url: https://ip-query.example.com
    use_local_firewall: true  # Enable custom firewall
    # hetzner_ips_token: "<read-only token>"  # keep the read/write token off the nodes, see below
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

#### Keeping the Hetzner Token Off the Nodes

The local firewall needs a Hetzner token for a single read-only call: it lists the cluster's own server addresses so the node set can be kept current. Nothing else on a node uses that token, so you can supply a dedicated one that cannot create, resize or delete anything:

1. In the Hetzner Console open the project, go to Security, API tokens, and generate a token restricted to read access.
2. Set it as `networking.public_network.hetzner_ips_token` in the cluster config, or set `HETZNER_IPS_TOKEN` in the environment or in the `.env` file next to the config, so the token stays out of a committed file. A token from the variable is named in the `create` output (`The local firewall uses the read-only token from the HETZNER_IPS_TOKEN environment variable`), never its value.

The token has to belong to the cluster's own project. A token for another project does not fail: the lookup succeeds, and the firewall replaces its node set with that project's addresses, which drops the traffic between the cluster's own nodes. That is not the "keeps using the last known addresses" case described below, so check the project before exporting the variable, especially in a shell you also use for other clusters.

Switching an existing cluster to a dedicated token takes effect on the next `create`, which overwrites the token file on every node and restarts the firewall there: the masters, the cloud workers and the external nodes, and also the autoscaled nodes that already exist, through the firewall step that `create` runs on all nodes whatever `synchronise_autoscaled_nodes` says. That step gives each node 30 seconds; a node it cannot reach keeps the old file, and `create` names it and asks for another run. Autoscaled nodes created later get the new token from the autoscaler's updated cloud-init. The read-write token has been on every node until then, and it stays in the user data of the servers created with it, so rotate it in the Hetzner Console afterwards.

hetzner-k3s no longer embeds the token in `/usr/local/bin/firewall.sh`, which is world readable. It writes it to `/etc/hetzner-k3s/hetzner-ips-token` with mode `0600` instead, before the script, in both the cloud-init and the SSH deploy paths.

When the setting is absent the main `hetzner_token` is written to that file, so existing clusters need no change. Clusters that never had a token file because their nodes are older pick it up on the next `create`, which re-deploys the firewall files before restarting the service.

If the token file is missing or empty the firewall skips the lookup and keeps using the last known addresses, so a half-applied deploy does not open or close anything by itself.

#### High Availability Setup
For production large clusters, consider:

1. **Multiple IP Query Servers**: Set up 2-3 instances behind a load balancer for better availability
2. **External Datastore**: Use PostgreSQL instead of etcd for better scalability
3. **Distributed Master Nodes**: Place masters in different locations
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
- Custom firewall and IP query server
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
