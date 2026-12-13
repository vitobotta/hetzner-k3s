# Important Upgrade Notes

## The Local Firewall No Longer Locks Nodes Out - Sunday, December 13, 2026

This applies to clusters with `use_local_firewall: true`, which have no private network.

Until now, the local firewall emptied the `INPUT` chain, set its policy to `DROP` and then added its allow entries back one at a time. On Flannel clusters, k3s's network policy controller rewrites the whole filter table from a copy every few minutes. A copy taken during that setup was written back as an `INPUT` that dropped everything, and the node lost SSH, the Kubernetes API and its kubelet until it rebooted. The firewall service also restored a saved copy of the whole filter table every time it started, which happens on every `create` and every boot. That restore deleted the chains of k3s, so NetworkPolicies stopped being enforced, and kube-proxy lost some of its entries, until k3s wrote them again.

The allow entries now live in a chain of their own, `HETZNER-K3S-INPUT`. `INPUT` holds only a jump to it, after the entries of k3s, and keeps its `DROP` policy. The chain is built in one `iptables-restore --noflush` transaction that touches nothing else, so a copy of the table always holds a complete set. Every 10 seconds the firewall service compares the chain, the jump and the policy with what it applied, and applies them again if something has removed or changed them.

**The next `create` moves the allow entries on every node.** In the same transaction it removes them from `INPUT` and adds the chain, so access never drops. On the nodes nothing restarts apart from the firewall service. On a cluster with autoscaled pools the cluster autoscaler pod also restarts once, because the node setup it hands to new nodes carries the new script. `firewall-status` on a node now reports the jump and the entries in the chain.

## gVisor Upgrades Roll Through the System Upgrade Controller - Saturday, December 12, 2026

Until now, `create` upgraded runsc on the masters and cloud workers all at the same time, and it never upgraded a node set to `latest`. Now `create` gives a `gvisor` plan to the System Upgrade Controller, which moves every node with runsc to the configured release one node at a time: it cordons the node, installs the build, starts one sandbox with it as a check, and uncordons the node. Pods are not evicted. `create` waits for the rollout and lists the gVisor pods that still run the old build.

On a cluster with `addons.gvisor.enabled: true`:

- **`addons.system_upgrade_controller.enabled: false` is now rejected.** The controller is on by default; remove the setting, or set it to `true`, before the next `create`.
- **The first `create` runs the plan on every node**, even if the nodes already run the configured release. Each node is cordoned for about 15 seconds in turn, which only delays new pods on it, and apt finds nothing to install.
- **Point releases of the configured date roll out too.** gVisor replaces a date's build on its channel (`20261207.3`, then `20261207.4`), and `create` reads the newest build every run: once the plan has recorded a build, a newer one of the same date starts a rollout like a new date does. The first `create` records the build without a second rollout.
- **`latest` now follows new releases.** `create` looks up the newest gVisor release on every run and rolls the nodes to it, so the first `create` after this upgrade moves a cluster on `latest` to the newest release, and each later one does the same after a new release. The configuration file keeps `latest`. Set a release date instead to choose when the cluster moves.
- **The cluster autoscaler restarts on the first `create`, and then once per new release**, because the node setup it hands to new nodes changes with this version and names the release.
- **Autoscaled and initialized external nodes are upgraded too**, so the `hetzner-k3s run ... apt-get install --only-upgrade runsc` step is no longer needed.
- **A node where the upgrade fails stays cordoned**, and `create` exits with the job's log. See [gVisor Upgrade Stops on a Node](Troubleshooting.md#gvisor-upgrade-stops-on-a-node).

`hetzner-k3s releases --gvisor --config cluster.yaml` marks the release the cluster is on.

## gVisor Installs Again After a New Release - Friday, December 11, 2026

Up to v2.25.1, `addons.gvisor.version` named an exact runsc build (`20261116.0` by default), but the install looked for it on the gVisor apt repository's `release` channel, which only ever lists the newest release. Once gVisor published 20261207, setup failed with `gVisor (runsc 20261116.0) could not be installed` on every new node, autoscaled ones included. Nodes that already had runsc kept working, because the install check only looked for the command.

`version` now takes a release date or `latest`:

- A release date installs from that release's own apt channel, which keeps serving it after newer releases ship, and every `create` moves the masters and cloud workers to that release's build. A point suffix such as `.0` is accepted and ignored. The default is now `"20261207"`, and later hetzner-k3s releases move it forward as gVisor ships fixes.
- `latest` installs the newest gVisor release on a node that has no runsc and leaves an installed runsc alone.

Any other value is now rejected by `create`.

**The next `create` upgrades runsc.** 20261116.0, the build every node got until now, lacks three systrap fixes that gVisor shipped in [20261130.0](https://github.com/gvisor/gvisor/releases/tag/release-20261130.0): [#18072](https://github.com/gvisor/gvisor/pull/18072), [#18073](https://github.com/gvisor/gvisor/pull/18073) and [#18074](https://github.com/gvisor/gvisor/pull/18074). Each credits an external security researcher, and gVisor has published no advisory for them, so the release notes are the only description. On a cluster with `addons.gvisor.enabled: true`:

- Without `version` in the config, `create` upgrades runsc on the masters and cloud workers to 20261207, on all of them at the same time. Nothing restarts: k3s keeps running, and gVisor pods keep running on the build they started with. Restart the gVisor workloads afterwards with `kubectl rollout restart` so they move to the new build. New nodes get 20261207 too, autoscaled ones once `create` has refreshed the autoscaler's node configuration.
- With `version: "20261116.0"` or `"20261116"`, the masters and cloud workers switch their apt source to the `20261116` channel and nothing is upgraded. Remove the line, or set a current date, to get the fixes.
- With `version: latest`, nodes that already have runsc are left as they are.
- The containerd template does not change, so k3s does not restart on any node.

`create` does not reach existing autoscaled nodes (unless `synchronise_autoscaled_nodes` is true) or initialized external nodes, and it does not upgrade nodes set to `latest`. Upgrade those with:

```bash
hetzner-k3s run --config cluster.yaml --command "sudo apt-get update && sudo apt-get install -y --only-upgrade runsc"
```

To try the new build on one node first, run that command with `--instance <node name>`, start a gVisor pod on that node, and only then run `create`.

To follow later releases, `hetzner-k3s releases --gvisor` lists the gVisor release dates, and `create` now prints one line when gVisor is enabled and releases newer than `version` exist.

## Node Services Connect to the API Servers Directly - Thursday, December 10, 2026

v2.25.0 made two node services read from the Kubernetes API with the kubelet credential: the local firewall reads the node address ConfigMap every 10 seconds, and on Flannel clusters the metadata guard lists the node's hcloud-csi pods every 5 seconds. On a worker that kubeconfig points at the k3s agent load balancer on `127.0.0.1:6444`, which does not pass a client's close on to the server ([k3s-io/k3s#14900](https://github.com/k3s-io/k3s/issues/14900): every release since v1.32.0, v1.31.4, v1.30.8 and v1.29.12, and still in v1.35.11, v1.36.7 and v1.37.3). Each of those short-lived requests therefore left a connection open on a master. With a few dozen workers, k3s on the masters gains tens of thousands of goroutines and open files an hour and grows until the server runs out of memory and restarts, usually one master after the other, which shows up as etcd member alerts. A master's own services were never affected, since its kubeconfig points at its local API server.

Both services now connect straight to one of the API servers the agent load balancer knows, read from `/var/lib/rancher/k3s/agent/etc/k3s-agent-load-balancer.json`, in random order, and try the next one if a server does not answer. They never fall back to the load balancer: a node that knows no server keeps the firewall addresses and the metadata guard's pod list it already has until the next attempt. The firewall also reads the ConfigMap with one request instead of three.

Affected: clusters created or upgraded with v2.25.0 that have workers and use the local firewall, or Flannel with `restrict_metadata_service` left on.

What the next `create` does:

- The firewall script reaches every node, autoscaled and external ones included, and the firewall service restarts once, as on every `create`.
- The metadata guard reaches the masters and cloud workers through the install scripts and restarts there. Existing autoscaled nodes get it only with `synchronise_autoscaled_nodes: true`, or as the autoscaler replaces them, so on a Flannel cluster turn that setting on for this run. External nodes that are already initialized do not get it: copy `/usr/local/bin/hetzner-k3s-metadata-guard` from a cloud worker (the script is the same on every node of a cluster) and run `systemctl restart hetzner-k3s-metadata-guard`.

Connections that already leaked stay open until k3s restarts on the master that holds them. After `create`, restart k3s on the masters one at a time with `systemctl restart k3s`, and wait for the node to be Ready and for etcd to have a leader before moving to the next one. The open file count of the k3s process (`ls /proc/$(systemctl show -p MainPID --value k3s)/fd | wc -l`) should then stay flat. A master close to running out of memory before the upgrade can be restarted the same way to buy time.

## No Hetzner Token on the Nodes, and Pods Kept Away from the Metadata Service - Thursday, December 10, 2026

This release fixes a security problem on clusters that use the local firewall (`private_network.enabled: false` with `use_local_firewall: true`). Up to v2.24.0 hetzner-k3s wrote a Hetzner API token to every node of such a cluster, so the firewall could ask the IP query server for the node addresses: `hetzner_ips_token` if set, otherwise the main read-write `hetzner_token`. The token sat in the cloud-init user data of each server, and any pod could read that user data from the Hetzner metadata service at `169.254.169.254` without a credential. A read-write token gives control of every server, volume and snapshot in the project. Clusters with a private network never had the token on their nodes, but on every cluster the same user data holds the k3s join token of autoscaled nodes and any private registry credentials.

What changes:

- The local firewall needs neither a token nor the IP query server. The masters publish the node addresses in the `kube-system/hetzner-k3s-node-ips` ConfigMap, using the `hcloud` Secret the cluster already has, and each node reads it with its own kubelet credential. See [Large Cluster Architecture](Recommendations.md#large-cluster-architecture).
- The firewall trusts this cluster's servers, the load balancers in front of them and its nodes, and no longer every server in the Hetzner project. Add anything else that has to reach the nodes to `networking.public_network.additional_trusted_networks` before you run `create`.
- Pods can no longer reach the metadata service, unless you set `networking.restrict_metadata_service: false`. See [The Hetzner metadata service](Creating_a_cluster.md#the-hetzner-metadata-service).
- The autoscaler's node configuration, the cloud-init of new nodes, moves from the `cluster-autoscaler-config` ConfigMap to a Secret of the same name, because a ConfigMap is readable with the plain `view` role. The ConfigMap is deleted once the autoscaler runs with the Secret.
- Commands sent over SSH, the install scripts with the k3s token among them, travel on stdin instead of the command line, where any user of either machine could read them with `ps`.
- `hetzner_ips_query_server_url` and `hetzner_ips_token` are still accepted and ignored. `create` prints a line for each one that is set.

What the next `create` does to a running cluster with the local firewall:

1. On each master it writes the new firewall script and the list of masters, removes `/etc/hetzner-k3s/hetzner-ips-token` and the unit files of earlier firewall versions (`firewall_updater.service`, which holds the token, `iptables_restore.service` and `ipset_restore.service`), and starts the publisher. The firewall service restarts once, as on every `create`, and keeps the node addresses it already has until it can read the published list, so no node loses access in between.
2. It lets the nodes read the ConfigMap.
3. Every other node gets the same firewall files, autoscaled nodes included, through the step that already reaches them on every `create`, and keeps its addresses in the same way.
4. It installs the addons. The autoscaler restarts once, because its configuration changed.
5. It waits up to three minutes for the first list, and goes on with a message naming the publisher's journal if none appears.

The metadata guard (the node service that does the Flannel part, and the non-root rule on every CNI) comes with the install scripts on every cluster: the masters and cloud workers get it on the next `create`, autoscaled nodes as they are replaced or with `synchronise_autoscaled_nodes: true`, and external nodes that are already initialized do not get it. With Cilium the policies apply to every pod at once.

Before upgrading:

- List the servers in the project that are not part of the cluster but must reach its nodes (a database or a bastion host outside the cluster, another cluster) and add their addresses to `additional_trusted_networks`.
- With Cilium, check that `networking.cni.cilium.chart_version` is 1.16 or newer.
- Check whether any of your workloads reads the metadata service.
- On a cluster with a private network, check where the cloud controller manager comes from. It asks the metadata service at start whether its server is attached to the network, runs on the host network as a non-root user, and exits when the request is rejected. hetzner-k3s sets `HCLOUD_NETWORK_DISABLE_ATTACHED_CHECK: "true"` on the one it installs, which skips that check and nothing else. A cloud controller manager you install yourself (`addons.cloud_controller_manager.enabled: false`, the Helm chart) needs the same variable before the next `create`, or `restrict_metadata_service: false`.

After upgrading, replace the token. A server keeps its user data, and so the token, for as long as it exists, and no release can remove it from there. In the Hetzner Console create a new read-write token, set it as `hetzner_token` (or `HCLOUD_TOKEN`), and run `create` again, so the `hcloud` Secret and the components that use it switch to the new token. Then delete the old token, and any read-only token made for `hetzner_ips_token`. `create` removes the files earlier releases wrote, but not copies made by hand: a backup of `/usr/local/bin/firewall.sh` or of a firewall unit holds the token as well, so look for one on each node and delete it. Do this only once every node has the new firewall: `create` gives each autoscaled node 30 seconds and skips the ones it cannot reach, a node that is down included. If it printed that some autoscaled nodes could not be reached, instead of `...firewall deployed to all autoscaled nodes`, run `create` again first. A node still on the old firewall script keeps asking the IP query server with the old token, stops learning about new nodes once the token or the server is gone, and after a reboot ends up with an empty `nodes` set, which cuts it off from the rest of the cluster. Retire the IP query server once no cluster uses it. Until then, deploy the updated `ip-query-server/Caddyfile`, which keeps the token out of Caddy's access log and out of its error log, then delete the access log and the container logs (`docker logs` keeps Caddy's error output), because both hold every token the nodes have sent so far. Treat the old token as possibly copied: it was in the `cluster-autoscaler-config` ConfigMap, and therefore in every etcd snapshot taken until now, S3 uploads included, and in the requests the IP query server received.

## The Local Firewall Token Can Come from HETZNER_IPS_TOKEN - Wednesday, December 9, 2026

`networking.public_network.hetzner_ips_token`, the read-only token the local firewall uses to list the cluster's server addresses, now resolves like the other secrets: the value in the configuration file, then the `HETZNER_IPS_TOKEN` environment variable, then the `.env` file next to the configuration file. With none of them set, `hetzner_token` is still the fallback, so a configuration that sets the key, or leaves it out with no `HETZNER_IPS_TOKEN` exported and no such key in `.env`, writes the same token to the nodes as before.

An explicit empty key (`hetzner_ips_token: ""`) used to fail validation. It now falls through to the variable and to `.env`, and still fails if neither has a value.

With the local firewall in effect and the token taken from the variable, `create` prints `[Configuration] The local firewall uses the read-only token from the HETZNER_IPS_TOKEN environment variable`, never the value. hetzner-k3s does not call the API with this token itself, so a variable still exported for another project would otherwise reach every node unnoticed, and the firewall would then use that project's addresses. Check the project before exporting it.

No configuration change is required.

## gVisor Pods Reach Services on Cilium Clusters - Tuesday, December 8, 2026

With Cilium, pods running under gVisor could not reach ClusterIP services, CoreDNS included, because Cilium translates service addresses in kernel socket hooks that gVisor's network stack never calls. With `addons.gvisor.enabled` set to true, hetzner-k3s now sets Cilium's `socketLB.hostNamespaceOnly`, which translates services at each pod's interface instead.

The next `create` on a cluster with both Cilium and gVisor changes the Cilium configuration and adds an annotation to the agent pods, so the `cilium` DaemonSet does one rolling restart, two agents at a time (the Cilium chart's default `maxUnavailable: 2`). Established connections keep flowing while an agent restarts. Clusters without gVisor, and clusters on Flannel, render the same Cilium values as before and restart nothing.

A cluster that uses `networking.cni.cilium.helm_values_path` gets a warning instead, because hetzner-k3s does not edit that file. Add `socketLB.hostNamespaceOnly: true` and the pod annotation `hetzner-k3s/socket-lb-host-namespace-only: "true"` under `podAnnotations` (see [Cilium and gVisor](Creating_a_cluster.md#cilium-and-gvisor)), and the next `create` rolls the agents in the same way. To keep the previous behaviour with gVisor enabled, set `networking.cni.cilium.socket_lb_host_namespace_only: false`.

No configuration change is required.

## Failures Are Reported, and a Review of the Whole Tool - Sunday, December 6, 2026

This release changes no configuration format. It changes how the commands end, and a few things they do on a cluster that already exists.

Exit status. `create` used to wait forever if a server did not come up or a node failed its setup; it now names the node and exits with status 1. A request that Hetzner refuses for the moment, such as a server type that is sold out or a project limit, is still retried without end, with one line per attempt. `run` used to exit with 0 whatever the nodes answered; a command that fails on any node now makes it exit with 1. `delete` exits with 1 if a server could not be deleted, and also if there is no terminal to type the cluster name on and `--force` was not passed. A pipeline that ignored these failures now sees them.

Servers are deleted, and adopted by `create`, only when their labels say they belong to the cluster. `create` has set the `cluster` label on every server since version 1.0, so this changes nothing for the servers the tool created. Servers the autoscaler created carry the label of their node group instead. `delete` recognises them by the autoscaled pools of the configuration, and by asking Kubernetes which server each node runs on, so the servers of a pool you removed from the file are deleted too as long as the API answers. A server that is left alone is named again at the end of `delete`. A server created by hand and given the name of a node is no longer treated as that node: `create` stops and says so.

The firewall. With a private network, `use_local_firewall: true` used to switch the Hetzner firewall off while the local firewall is never installed in that setup, which left the nodes with no firewall. The next `create` on such a cluster creates the Hetzner firewall and says why. It allows SSH and the API from `allowed_networks`, ICMP, the node ports if those are enabled, and the private network, so add anything else you serve on a public address to `custom_firewall_rules` before that `create`. Autoscaled nodes that exist already are not covered by it, and new ones only once the autoscaler pod has restarted (`kubectl -n kube-system rollout restart deployment cluster-autoscaler`), because the autoscaler looks the firewall up when it starts. If a Hetzner firewall is not what you want, set `use_hetzner_firewall: false` explicitly. Without a private network, the Hetzner firewall rule for WireGuard now opens the UDP port; it used to open the TCP port, which WireGuard does not use.

Things the next `create` or `upgrade` changes on an existing cluster:

- A cluster whose `datastore.etcd` block does not set `snapshot_schedule_cron` got the value `0.hourly`, which is not a schedule, so no snapshot was ever taken. It now gets `0 * * * *`. The k3s arguments of the masters change with it, so the next `create` restarts k3s on every master, as it does after any change to its arguments: the first master alone, then the others together. On a cluster with three masters the API does not answer for a moment while etcd gets its quorum back; workloads keep running. Set `snapshot_schedule_cron` yourself to choose another schedule.
- An S3 endpoint written as a URL with a port (`https://minio.example.com:9000`) lost the port. It is kept now, which changes the arguments and restarts k3s on the masters in the same way.
- A command in `additional_pre_k3s_commands` or `additional_post_k3s_commands` that has ` #` in it reaches the node whole. YAML used to cut it off there as a comment. The cloud-init of autoscaled nodes changes with it, so the autoscaler pod restarts once.
- The upgrade plans tolerate every taint, so `upgrade` also reaches pools with a `NoExecute` taint and masters with a taint of their own. The System Upgrade Controller, which creates the upgrade job of each node and runs on a master, now tolerates the taints of `masters_pool.taints` too. With such a taint it could not be scheduled, and `upgrade` then upgraded no node at all without reporting an error. The next `create` applies this.
- `reconcile_node_pools` never removes a master, even one the configuration no longer renders. Lowering `masters_pool.instance_count` reports the extra masters and leaves them alone: taking a master out of etcd is not something a drain and a delete do safely.

A key in the configuration file that hetzner-k3s does not know is now reported as a warning with its path. Nothing stops, but the warning is worth reading: until now such a key was ignored in silence, and the setting it was meant to change kept its default.

The list of k3s releases comes from the GitHub API, which allows 60 anonymous requests an hour per address. A failed refresh now falls back to the list fetched before, and `GITHUB_TOKEN` in the environment, when set, is used for the request.

`DEBUG=true` no longer prints the kubeconfig and the k3s token. The kubeconfig copies written next to `kubeconfig_path` during `create` are private to your user and removed at the end; an older version left `<kubeconfig_path>-<cluster name>` behind, readable by other users of the machine, when the API load balancer was enabled. Delete that file if you have one.

## Update Check, Secrets in `.env` and CSI Driver v2.25.0 - Saturday, December 5, 2026

`create`, `delete`, `upgrade` and `run` now ask GitHub for the latest hetzner-k3s release before they read the configuration. In a terminal, an older version gets a `[y/N]` question, and pressing Enter stops the command before anything has changed. Without a terminal, for example in CI, the command prints the notice and continues, so pipelines need no change. If GitHub does not answer within a few seconds, the command prints one line and continues. Pass `--skip-update-check`, or set `HETZNER_K3S_SKIP_UPDATE_CHECK=true`, to skip the request entirely. `--force` does not skip it.

Secrets can now also come from a `.env` file in the same directory as the configuration file, read after the configuration file and the environment variables. A configuration without a `.env` next to it resolves every secret to the same value as before, with one difference: an explicit blank key in the file (`robot_user: ""`, `robot_password: ""`, `tailscale.auth_key: ""`) used to win over `ROBOT_USER`, `ROBOT_PASSWORD` and `TAILSCALE_AUTH_KEY` and then fail validation, and now falls through to the variable. `HCLOUD_TOKEN` keeps its order: the variable, then `hetzner_token`, then `.env`. Any key read from `.env` that one of the other sources overrides gets one line naming the source in use.

The default CSI driver manifest moves from `v2.24.3` to `v2.25.0`, which differs only in the image. The next `create` rolls the CSI controller pod and restarts the `hcloud-csi-node` DaemonSet one node at a time. The one new feature, disabling the dm-crypt workqueues for encrypted volumes, is opt-in through two new keys in the encryption secret, so existing encrypted volumes are opened exactly as before.

No configuration change is required.

## The Cluster Records the hetzner-k3s Version - Friday, December 4, 2026

`create` and `upgrade` now write the running hetzner-k3s version to a `hetzner-k3s` ConfigMap in `kube-system`, and stop when it records a newer version than the one running. Existing clusters have no ConfigMap, so the first `create` or `upgrade` with this release creates it and nothing is blocked. Releases from before this change do not read it.

If the cluster cannot be reached, `create` and `upgrade` now ask before continuing, and stop when there is no terminal to ask on. That includes a pipeline that runs `create` against an existing cluster without keeping the kubeconfig between runs. Pass `--skip-version-check-if-unreachable` to continue without asking. `--force` does the same, but on `create` it also applies node pool reconciliation without asking when `reconcile_node_pools` is enabled, so prefer the dedicated flag where removals should stay behind a human.

`upgrade` used to rewrite every line containing `k3s_version: `, comments included. It now rewrites only the top-level `k3s_version` key.

## Hetzner CCM and CSI Driver Move to Kubernetes 1.34 and Later - Friday, December 4, 2026

The default manifests for the Hetzner Cloud Controller Manager (`v1.33.0` to `v1.39.3`) and the CSI driver (`v2.21.2` to `v2.24.3`) are new. Upstream dropped Kubernetes 1.33 support in the Cloud Controller Manager v1.38.0 and in the CSI driver v2.24.0, so a cluster on 1.33 or older should either pin the previous URLs (`addons.cloud_controller_manager.manifest_url` to the `v1.33.0` `ccm-networks.yaml`, `addons.csi_driver.manifest_url` to `v2.21.2`) or upgrade k3s first. The samples in the docs now use `v1.34.13+k3s1`, which is the release the Cluster Autoscaler default is built against.

`create` re-applies both manifests on every run, so the next `create` against an existing cluster upgrades them: the Cloud Controller Manager Deployment rolls its single pod, the CSI controller Deployment rolls its single pod, and the `hcloud-csi-node` DaemonSet restarts one worker at a time. Volumes that are already mounted keep working through the node plugin restart, because the kernel holds the mount; an attach or a mount in progress at that moment waits for the new pod.

Two behaviour changes come with these versions. From Cloud Controller Manager v1.39.1, a Service with `load-balancer.hetzner.cloud/use-private-ip: "true"` no longer keeps the leftover ExternalIP targets of Robot servers: they are removed on the first reconciliation, so a private network that cannot carry the traffic now shows up as missing targets instead of staying hidden behind the public addresses. Check that the InternalIP targets of those Robot servers are healthy in the load balancer's targets in the Hetzner Cloud console before running `create`; if they are not, the nodes stop receiving traffic through the load balancer. Clusters without Robot credentials are unaffected. From CSI driver v2.24.0, the node driver resolves the `/dev/disk/by-id` symlink and compares the device serial with the volume ID before publishing, so a stale symlink now fails the mount after retries instead of mounting, or formatting, another volume. Re-attaching the volume clears it.

The Cluster Autoscaler default moves from `v1.34.3` to `v1.34.6` within the same minor, and the System Upgrade Controller from `v0.19.2` to `v0.21.1`; neither changes its configuration.

## `kube_proxy_args` Reaches Worker Nodes - Friday, November 27, 2026

`kube_proxy_args` reached the masters only. It now also reaches the k3s agent on the worker nodes, where kube-proxy runs for the pods scheduled there. A cluster that does not set the key renders the same worker script as before, so the cluster autoscaler's config checksum does not change and nothing restarts.

With the key set, the next `create` re-deploys the worker script on every existing cloud worker. The unit changes, so the k3s installer restarts `k3s-agent`, and the workers are set up ten at a time, so up to ten agents restart together. Running pods keep running, but service traffic on a worker is reprogrammed by kube-proxy as its agent comes back, and a change of `proxy-mode` on a running cluster takes effect only on the nodes that restarted. Plan the run for a quiet period.

External nodes are not re-provisioned: hetzner-k3s skips the setup script on a node that is already initialized (`/etc/initialized` is `true` and `k3s-agent` is active), so such a node keeps the k3s defaults. Re-initialize the node, or add the flags by hand to the `ExecStart` of `/etc/systemd/system/k3s-agent.service`, then run `systemctl daemon-reload` and restart the unit. Autoscaled nodes get the flag when the autoscaler launches them; existing ones only with `synchronise_autoscaled_nodes: true`, five at a time.

## Placement Groups Are Opt-in and No Longer Created by Default - Saturday, November 21, 2026

Placement groups were created unconditionally until now. Hetzner rejects `POST /servers` with `invalid_input` for server types and locations that do not support them, for example `cpx31` in `ash` and `hil`, so `create` now leaves them off unless `placement_groups_enabled: true` is set.

That changes existing clusters as well. Their configuration has no key, so the next `create` stops creating groups for the nodes it adds: a new worker pool, or extra instances in an existing pool. Nodes that already exist keep the group they were created in, and `delete` still removes every group labelled with the cluster name, including the ones an older version created.

Set `placement_groups_enabled: true` to keep the previous spreading behaviour. It is the right choice for EU clusters on server types that support placement groups; leave it off for US locations.

## `create` Stops Early on a Private Network in the Wrong Zone - Saturday, November 21, 2026

The private network is looked up by name, so a network left behind by an earlier attempt in another region used to be reused silently, and Hetzner then rejected every server in the new location. `create` now compares the network's subnet zone with the zone of the masters' location and stops with a `hcloud network delete` instruction before anything else is created.

This only fires for a cluster whose configured location moved to another zone, or whose `existing_network_name` points at a network in a different zone. Such a network has no servers of its own left on it, so deleting it is safe, and the message prints the exact command. A project with a manually added subnet of an unusual type no longer breaks the network listing either.

## Cilium Clusters Run a Network Check on the Next `create` - Saturday, November 21, 2026

With `networking.cni.mode: cilium`, `create` now ends with a cross-node pod network check: two short-lived pods in `kube-system` on two Ready nodes, a small ping and a ping as large as the pod MTU with the don't-fragment bit set. It needs at least two Ready nodes and pulls `nicolaka/netshoot:v0.16` from Docker Hub on each of them.

`create` re-runs the whole installation for existing clusters, so the next `create` against a cilium cluster created with an older version runs the check too, and stops with `Failed Cilium network validation` if pods cannot carry packets of their full MTU. That is the failure the check exists to find, but it is a new failure mode for a command that used to succeed.

Air-gapped clusters and clusters that pull only through a registry mirror should point `networking.cni.cilium.connectivity_check.image` at a reachable copy, or set `connectivity_check.enabled: false` to skip the check. Clusters with a single node skip it and print a warning.

The check compares the MTU pods actually use with the size the configuration implies and stops when the two differ. Cilium's Helm chart does not restart its agents when the MTU changes, so on a cluster whose `mtu` was set or changed, run `kubectl -n kube-system rollout restart ds cilium` before `create`. Otherwise the pods still carry the previous MTU, which is a different size from the one the configuration asks for, and `create` stops with `Failed Cilium network validation`.

## gVisor Restarts k3s When It Is Enabled - Friday, November 20, 2026

`addons.gvisor` is off by default, so existing clusters are unaffected until they set it.

The runtime is installed by the node setup scripts, and the containerd template they write is read only when k3s starts. On a new cluster the installer starts k3s after the template is in place, so nothing extra happens. On a cluster that already exists, the next `create` restarts `k3s-agent` on each cloud worker whose template changed, and restarts `k3s` on a master only when `schedule_workloads_on_masters` is true, since a tainted master never runs these pods. Masters that cannot schedule workloads keep the new template for their next restart. Autoscaled nodes pick the runtime up when they launch; existing ones only with `synchronise_autoscaled_nodes`.

External nodes are not re-provisioned: hetzner-k3s skips the setup script on a node that is already initialized and prints a warning. Install runsc there by hand and restart `k3s-agent`, or re-initialize the node.

Two more things to know before turning it on: the apt install requires a Debian or Ubuntu image and stops with an error on any other image, and `version` chooses the runsc build (see [gVisor Installs Again After a New Release](#gvisor-installs-again-after-a-new-release-friday-december-11-2026)).

## Private API Load Balancer Restarts k3s Once - Wednesday, November 18, 2026

`disable_public_interface_for_the_kubernetes_api_load_balancer` is off by default, so existing clusters are unaffected until they set it.

Turning it on for an existing cluster switches the load balancer address in the masters' `--tls-san` from its public IP to its private IP, and workers join through that private IP. The next `create` therefore restarts k3s on the masters, the first master alone and then the others together, which on three masters is one short API outage, and restarts the k3s agent on every static worker once. Turning the setting off again (after re-enabling the public interface in the Hetzner console) restarts them the same way.

Existing autoscaled nodes are not re-rendered by `create` unless `synchronise_autoscaled_nodes` is on, so they keep joining through the load balancer's public IP, which stops answering once the setting disables it. Such a node keeps serving until its agent restarts, and then cannot rejoin. Enable `synchronise_autoscaled_nodes` so that the same `create` updates them too, or let the autoscaler replace them; nodes it launches after the change use the private IP.

With `join_via_api_server_hostname: true`, workers join through the name rather than the load balancer address, so their join address does not change and they do not restart. If the record points at the load balancer's public IP, change it to the private IP (or to the masters' private IPs) before turning the setting on, or workers cannot join.

Before turning it on, make sure the machine that runs `hetzner-k3s` can reach the private network, for example through a VPN or a bastion host: with the setting on, `create` talks to the API through the load balancer's private IP as soon as the first master is up, and so does every later command. If the existing load balancer is not attached to the cluster's private network, has no targets, or has a target that uses a public IP, `create` stops before changing anything; delete the load balancer in the Hetzner console and run `create` again to have it recreated.

## Private-only clusters require use_private_ip - Monday, November 16, 2026

A cluster with both `public_network.ipv4` and `public_network.ipv6` disabled must set `networking.ssh.use_private_ip: true`. The 2.12.0 validator already enforced this, but the private-cluster guide did not show the key. The guide now does. If an older configuration relies on the private-address fallback, add the key before running `create`; this release only makes the guide consistent with the validator, the requirement itself is unchanged.

## IPv6 Clusters Restart Their Masters Once - Sunday, November 15, 2026

A cluster with `public_network.ipv4: false` now gets a `--tls-san` for each master's IPv6 address, so the API certificate can actually be served on the address the cluster is reached at. The flag changes the `k3s server` command line, the installer writes a new unit and restarts k3s: the first master alone and then the others together, as `create` always does. On three masters that is one short API outage.

Dual-stack clusters are unaffected. Their IPv6 SAN is not rendered, so their command line stays byte for byte the same and no master restarts.

## HCLOUD_TOKEN Takes Precedence - Sunday, November 15, 2026

`HCLOUD_TOKEN` now wins over `hetzner_token` in the configuration file. Before this version the file won, so someone who exported the variable for another project and also keeps a token in this config ran against the project in the config. After upgrading, the same setup runs against the project the variable points at.

No configuration change is needed. If both are set and they differ, the tool prints one line before it does anything: `HCLOUD_TOKEN is set and differs from hetzner_token in the configuration file, using the one from HCLOUD_TOKEN`. The values themselves are never printed. An empty or whitespace-only variable still counts as unset and the file is used.

## OpenSSH Upgrade Notice - Friday, August 1, 2025

### Critical Information

Due to a recent OpenSSH upgrade made available for Ubuntu, there is a significant risk that cluster nodes created with a version of hetzner-k3s prior to 2.3.4 might become unreachable via SSH once OpenSSH gets upgraded and the nodes are rebooted.

### The Problem

The OpenSSH upgrade changes systemd socket configuration behavior, which can cause SSH connectivity issues if the socket configuration file `/etc/systemd/system/ssh.socket.d/listen.conf` is not properly configured to handle IPv6 binding.

### Solution for Reachable Nodes

If the nodes in your cluster are still reachable via SSH, you can fix this issue by running the following command:

```bash
hetzner-k3s run --config <your-config-file> --script fix-ssh.sh
```

This command will automatically fix the contents of `/etc/systemd/system/ssh.socket.d/listen.conf` to ensure SSH connectivity continues working after the OpenSSH server upgrade.

The script is available at the root of this project's repository and will:
- Create a backup of the original configuration file with a timestamp
- Properly configure the socket file to handle both IPv4 and IPv6 connections
- Preserve all existing `ListenStream` configurations
- Restart the SSH socket to apply changes

### Workaround for Unreachable Nodes

If your nodes are no longer reachable via SSH due to OpenSSH already having been upgraded, there is a manual workaround available:

1. Open a root shell on the node through `kubectl`, which starts a temporary privileged pod on it:
   ```bash
   kubectl debug node/<node-name> -it --image=ubuntu -- chroot /host bash
   ```
2. Within this session, manually modify `/etc/systemd/system/ssh.socket.d/listen.conf` to append the line:
   ```
   BindIPv6Only=default
   ```

**Important:** This manual method must be performed for each node individually Exercise caution when modifying system configuration files.

### Affected Versions

- **Fixed in**: hetzner-k3s 2.3.5 and later
- **Affected**: All versions prior to 2.3.5

### Recommendation

We strongly recommend upgrading to hetzner-k3s 2.3.5 or later and running the fix script proactively before any OpenSSH upgrades occur to prevent any connectivity issues.

### Additional Resources

For more information about SSH configuration and troubleshooting, please refer to the [Troubleshooting](Troubleshooting.md) documentation.
