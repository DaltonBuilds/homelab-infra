# Homelab Infrastructure

Executable configuration for the homelab. Design docs and decisions stay in [homelab-odyssey](https://github.com/DaltonBuilds/homelab-odyssey). Ticket status is in YouTrack, under [HOMELAB-3](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-3).

Current scope is the Proxmox host baseline ([ADR-013](https://github.com/DaltonBuilds/homelab-odyssey/blob/main/docs/build/01-adrs.md)): inventory, inspect, converge, and verify the seven `homelab-pve` nodes from the administrator workstation. Bootstrap does not depend on OpenBao, VyOS, or Kubernetes.

## Layout

```text
homelab-infra/
├── mise.toml                        # pinned ansible-core, openbao CLI, kubectl, shellcheck, yamllint, pre-commit
├── .yamllint.yaml                   # YAML document-start rule
├── .pre-commit-config.yaml
├── docs/ansible-structure.md        # diagram of how playbooks, roles and inventory connect
├── ansible/
│   ├── ansible.cfg
│   ├── requirements.yml             # pinned collections (vyos.vyos, ansible.netcommon)
│   ├── inventories/homelab/         # hosts, group_vars, host_vars
│   ├── playbooks/                   # pve-*, ts-router*, ts-exit-node*, vyos-router*, vault-*
│   └── roles/
│       ├── pve_baseline/            # fleet APT, time, local storage content, notification checks and verification
│       ├── pve_update/              # gated one-host-at-a-time upgrade and reboot
│       ├── pve_network/             # declared /etc/network/interfaces with automatic rollback
│       ├── pve_gpu/                 # pve-07 GPU inspect, preflight, configure, verify
│       ├── pve_guest_assets/        # cloud image and cloud-init snippets for OpenTofu guests (tofu/guests.yaml)
│       ├── lxc_baseline/            # OpenTofu's LXCs: key-only root SSH, updates, root CA, nftables
│       ├── garage/                  # Garage S3 and Caddy (TLS over ACME) on garage-01, buckets and keys
│       ├── zfs_snapshots/           # scheduled ZFS snapshots of one guest volume on a PVE host
│       ├── ts_router/               # Tailscale subnet router container on pve-03
│       ├── vyos_router/             # VyOS VRRP next hop and BGP on bgp-01/bgp-02
│       ├── vault_vm/                # OpenBao VMs vault-01/02/03: create, check, bootstrap
│       ├── vault_baseline/          # OpenBao VM hardening, firewall, pinned package, openbao.hcl and TLS
│       ├── rke2/                    # homelab-prod: pinned RKE2 server/agents, CIS profile, Cilium values
│       ├── kubeconfig/              # homelab-prod admin kubeconfig from prod-cp-01 into pass
│       ├── snapshots/               # OpenBao Raft and RKE2 etcd snapshots to nfs-01, and their checks
│       ├── gh_runner/               # self-hosted GitHub Actions runners for big-mvp on ci-01/02
│       └── inference_host/          # gpu-01: NVIDIA driver, podman, CDI, firewalld and vLLM (Rocky, bare metal)
├── gcp/vault-kms.sh                 # GCP KMS key + service account for OpenBao auto-unseal
├── pki/root-ca.sh                   # offline root CA ceremony: create, sign the intermediate, safe copy
├── pki/homelab-root-ca.crt          # the root certificate (public)
├── pki/homelab-intermediate-2026.crt # the intermediate certificate (public)
├── pki/openbao-pki.sh               # OpenBao intermediate CA (pki_int), roles, listener certificates, agent cert auth
├── openbao/openbao-auth.sh         # KV v2, AppRole policies and roles for OpenTofu and Ansible, credentials into pass
├── openbao/lib.sh                   # shared helpers: SSH to the active node, root login, AppRole login
├── openbao/with-approle.sh          # runs one command with a short-lived AppRole token (Ansible, scripts)
├── openbao/kv-seed-random.sh        # writes a generated secret into KV once, unseen (RKE2 join token)
├── openbao/kv-put-prompt.sh         # writes pasted secrets (vendor keys) into KV from a hidden prompt
├── openbao/policies/                # the AppRole policies, applied by openbao-auth.sh
├── kube/pass-credential.sh          # kubectl exec credential plugin: the client certificate from pass
├── kube/with-kubeconfig.sh          # runs one command with a cluster's whole kubeconfig from pass
├── tofu/tofu.sh                     # runs OpenTofu with the state passphrase and an AppRole token from pass
├── tofu/proxmox-token.sh            # tofu@pve, pool-scoped roles and ACLs, its API token into OpenBao KV
├── pki/pve-root-ca.crt              # the Proxmox cluster CA (public), trusted by the workstation
├── tofu/environments/               # homelab-prod, storage, scratch; _shared/ holds versions, encryption, providers, guests
├── tofu/guests.yaml                 # every OpenTofu guest: node, ID, MAC, VLAN, address, size (read by tofu and Ansible)
├── tofu/modules/proxmox-vm/         # one guest from the staged cloud image, in pool tofu
├── tofu/modules/proxmox-lxc/        # one unprivileged container from a staged template (kind: lxc)
├── tailscale/policy.hujson          # tailnet policy, applied by GitHub Actions
└── .github/workflows/               # tailscale-policy: test on PR, apply on merge
```

From the repo root, `mise install` installs the pinned Ansible CLI. `mise.toml` points `ANSIBLE_CONFIG` at `ansible/ansible.cfg`. Galaxy collections install under `ansible/collections/`, which Git ignores: run `mise exec -- ansible-galaxy collection install -r ansible/requirements.yml`. Only `vyos_router` (vyos.vyos, netcommon), `vault_baseline` (community.general `ufw` and `timezone`) and OpenBao lookups (community.hashi_vault) use them; the other roles use only `ansible.builtin`. Shared values live in `inventories/homelab/group_vars/pve.yaml`; per-host differences live in `host_vars/`. See [Ansible structure](docs/ansible-structure.md) for a diagram of how the pieces connect.

`mise run lint` checks that every YAML file starts with `---` and runs shellcheck on `gcp/*.sh`, `pki/*.sh`, `openbao/*.sh`, `tofu/*.sh` and `kube/*.sh`, and checks OpenTofu formatting. Install the same check as a Git hook with `mise exec -- pre-commit install`.

Every host must have a verified SSH host key in `~/.ssh/known_hosts`. If a reinstalled host's key changed, compare the fingerprint shown by `ssh-keygen -lf /etc/ssh/ssh_host_ecdsa_key.pub` at its local console before replacing the old entry.

## Fleet baseline

```sh
mise exec -- ansible-playbook ansible/playbooks/pve-inspect.yaml
mise exec -- ansible-playbook ansible/playbooks/pve-verify.yaml
mise exec -- ansible-playbook ansible/playbooks/pve-baseline.yaml --check --diff --limit pve-02
mise exec -- ansible-playbook ansible/playbooks/pve-baseline.yaml --diff --limit pve-02
```

Start with one healthy canary, run it a second time to confirm `changed=0`, then adopt the other hosts. `pve-baseline.yaml` runs one host at a time and stops the whole play at the first failure. Before changing a host it requires the inventory hostname, FQDN, address, gateway and Debian release to match, and the cluster to be quorate with all seven votes. After changing a host it runs the same checks as `pve-verify.yaml`.

A baseline run:

- disables enabled enterprise, Ceph and test APT entries in `.list` or deb822 `.sources` files, keeps Debian and security sources, adds one `pve-no-subscription` entry only if none exists, and runs `apt-get update --error-on=any`. It stops for review if an entry to disable shares a file with other stanzas, more than one no-subscription entry is enabled, a suite is not `trixie`, or signature checking is bypassed;
- removes the post-install helper's `no-nag-script` APT hook and `pve-remove-nag.sh`, which re-patch the UI after every package operation;
- sets the timezone and checks that the notification target exists;
- copies each file to `/root/homelab-baseline-backup/` on the host before its first change.

It never upgrades or reboots a host, changes networking, storage or cluster membership, rewrites root's authorized keys (cluster-shared under `/etc/pve/priv`), or changes SSH daemon or firewall settings. Verification checks APT, identity, quorum, absence of HA resources, cluster services, node-local storage, the management bridge and its physical port, resolver and name resolution, time synchronization, the administrator key fingerprint and pve-07's runtime and persistent ARC cap. It also fails on APT drift: an enabled repository outside the known kinds (allow deliberate ones in `pve_baseline_apt_allowed_other_uris`), or Debian components other than `main contrib non-free-firmware`. It reports firewall status and whether the packaged UI files are still modified. `pve-verify.yaml` also runs the network checks described under [Bridge network](#bridge-network).

Check mode limitations: commands that change state (`apt-get update`, `timedatectl set-timezone`, the test notification) are skipped, backup copies are not simulated, and post-change verification is skipped because predicted changes have not happened. Read-only inspection still runs.

Send a test notification after the target delivers mail. Confirm receipt by hand:

```sh
mise exec -- ansible-playbook ansible/playbooks/pve-baseline.yaml --limit pve-02 -e pve_baseline_notification_test=true
```

### Maintenance procedures

These are deliberately outside a baseline run. Do them one host at a time with local console access, confirm `pvecm status` is quorate with all votes before and after, and stop if a host fails `pve-verify.yaml`.

- **Restore the subscription reminder.** Removing the helper hook stops new patching, but `proxmoxlib.js` stays modified until `proxmox-widget-toolkit` is reinstalled or upgraded. Either upgrade during update maintenance, or reinstall the installed version: `apt-get install --reinstall proxmox-widget-toolkit=$(dpkg-query -W -f='${Version}' proxmox-widget-toolkit)`. Then confirm `dpkg --verify proxmox-widget-toolkit` prints nothing.
- **Updates.** Use `pve-update.yaml`, below. Match a rebuilt node's update level to the surviving members before joining it.
- **Bridge changes.** Change inventory and use `pve-network.yaml`, below. Do not edit networking in the Proxmox UI; `pve-verify.yaml` reports it as drift.
- **Firewall changes.** Keep console access and confirm quorum and `pve-verify.yaml` afterwards.
- **Rollback of a baseline run.** Copy files back from `/root/homelab-baseline-backup/` to their original paths and run `apt-get update`.

### Updates

```sh
mise exec -- ansible-playbook ansible/playbooks/pve-update.yaml --check
mise exec -- ansible-playbook ansible/playbooks/pve-update.yaml -e pve_update_maintenance_confirmed=true
```

`pve-update.yaml` aligns versions by upgrading every host to the latest packages in the same session, one host at a time. For each host it:

1. runs the baseline preflight (identity, quorate cluster with all votes) and requires the maintenance acknowledgement;
2. stops if guests are running, because a reboot shuts them down. Stop or move them, or pass `-e pve_update_allow_running_guests=true` to accept the shutdown. It also stops if a GPU initramfs rebuild is pending;
3. runs `apt-get update --error-on=any` and `apt-get dist-upgrade` without prompts, keeping local configuration files;
4. reboots only if the running kernel is older than the newest installed one or a package requested it, then waits for SSH, `pve-cluster`, `pveproxy` and full quorum;
5. runs `pve-verify.yaml`'s checks, including GPU verification on pve-07, before moving to the next host.

It ends by reporting each host's `pveversion` and whether they all match. Run it across all hosts in one session so they land on the same versions; a `--limit` run updates only those hosts.

Check mode lists the hosts with pending upgrades but decides about rebooting from the kernels installed now; a real run decides after upgrading, so a newly installed kernel also triggers a reboot. A pinned kernel (`proxmox-boot-tool kernel pin`) makes the newest-kernel comparison reboot every run; unpin it or limit those hosts out.

## Bridge network

Inventory declares each host's `/etc/network/interfaces`: `pve_network_*` in `group_vars/pve.yaml` for the fleet, and per host in `host_vars/` the tagged VLANs the switch trunks to it (`pve_network_bridge_vids`) and unused NIC stanzas to keep (`pve_network_manual_nics`). The bridge address is the host's `ansible_host`. Management VLAN 40 stays native/untagged on `vmbr0` ([HOMELAB-40](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-40)).

```sh
mise exec -- ansible-playbook ansible/playbooks/pve-network.yaml --check --diff --limit pve-03
mise exec -- ansible-playbook ansible/playbooks/pve-network.yaml --diff --limit pve-03 -e pve_network_maintenance_confirmed=true
```

Start with a host that has no guests, then the rest, leaving hosts with running guests for last. For each host it:

1. runs the baseline preflight (identity, quorate cluster with all votes), requires the maintenance acknowledgement and refuses to start if an earlier rollback timer is still armed;
2. does nothing else if the file already matches inventory;
3. copies the current file to `/root/homelab-network-backup/`, arms a `homelab-network-rollback` systemd timer (5 minutes), writes the new file and runs `ifreload -a`;
4. waits for SSH and full quorum, checks `ifquery --all --check`, the file, VLAN filtering and the VLANs on the physical port, then disarms the timer;
5. reports guests whose bridge port still carries only untagged traffic.

If a check fails while the host is reachable, the play restores the backup immediately and stops. If the host becomes unreachable, the timer restores the backup and reloads networking on its own. Either way, check the host from its console and confirm quorum before trying again. No host reboot is involved.

Guests that were running when VLAN filtering was turned on keep only VID 1 on their port, because Proxmox assigns VLANs when it plugs a port in. Stop and start each reported guest from Proxmox (`qm shutdown <vmid> && qm start <vmid>`); a reboot from inside the guest keeps the old port. Proxmox gives untagged guest NICs VIDs 2-4094 unless `trunks=` limits them; `pve_network_bridge_vids` only limits what the physical port carries.

To add a VLAN later, for example 70, add it to the host's `pve_network_bridge_vids` after the switch trunks it, then run the playbook for that host.

**NIC offloads ([HOMELAB-120](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-120)).** pve-01 to pve-06 use the onboard Intel I219 (`e1000e`). With TCP and generic segmentation offload (TSO, GSO) on, it hangs under sustained guest traffic. The kernel logs `e1000e … nic0: Detected Hardware Unit Hang` every two seconds, and the host stays off the network until a reboot. On 2026-12-04/06 this took down pve-05, pve-04 and pve-06 in turn, each running a homelab-prod node. `pve_network_bridge_port_offloads_off: [tso, gso]` (group_vars; pve-07's Broadcom `bnxt_en` overrides it with `[]`) puts a `post-up ethtool -K nic0 tso off gso off` on the port's stanza. The play switches the offloads off on the running port after the reload, and verification fails if any of them is still on. To look for hangs: `journalctl -k -b -1 | grep -c 'Hardware Unit Hang'`.

## pve-07 GPU adoption

The hardware IDs and ARC observation in `ansible/inventories/homelab/host_vars/pve-07.yaml` come from HOMELAB-11's verified 2026-09-27 implementation. Inspect the current host before adopting them. The role checks PCI addresses/IDs, IOMMU isolation, ASPEED framebuffer availability and the observed **6647971840-byte ARC cap**; it never changes that cap or kernel arguments. Hardware/console differences stop the play for review.

Read-only inspection includes active drivers, IOMMU group members, VFIO configuration files, boot configuration, loaded modules and ARC state:

```sh
mise exec -- ansible-playbook ansible/playbooks/pve-inspect.yaml --limit pve-07
mise exec -- ansible-playbook ansible/playbooks/pve-verify.yaml --limit pve-07
```

On GPU hosts, `pve-verify.yaml` also checks runtime binding and persistent module/binding/blacklist configuration. Read-only GPU commands run even in check mode. Reports contain host configuration; keep captured output out of Git and review it before sharing.

Review the configuration diff without changing files:

```sh
mise exec -- ansible-playbook ansible/playbooks/pve-gpu-configure.yaml --check --diff
```

After reviewing inspection and diff, save affected files off-host, establish local console access, inspect running guests and confirm cluster quorum/headroom. The dedicated play requires this acknowledgement for an actual change:

```sh
mise exec -- ansible-playbook ansible/playbooks/pve-gpu-configure.yaml --diff -e pve_gpu_maintenance_confirmed=true
```

The play manages the two dedicated `homelab-gpu-vfio.conf` files and preserves unrelated entries in `/etc/initramfs-tools/modules`. An initramfs handler runs only when notified by changes; check mode shows predicted file changes but does not regenerate boot images. Per-file backups are created on change. Inspect other modprobe/modules-load files for conflicting rules during adoption; the role does not erase them.

Reboot separately through one-host maintenance, then rerun verification and check UI/SSH, quorum and ZFS health. A second configuration run should have no changes. If initramfs regeneration fails, do not reboot: fix the error and rerun the play to process the pending marker. The role never unloads/rebinds a live device, reboots, installs NVIDIA drivers or attaches a GPU to a guest. Guest attachment belongs to future OpenTofu provisioning; guest drivers/CUDA validation are separate.

For rollback, restore the current run's backed-up files (or remove dedicated files newly created by that run), restore the complete original initramfs module list, regenerate initramfs successfully and reboot during maintenance. The older HOMELAB-11 rollback script is a point-in-time backup; review intervening changes before using it.

## Remote management (Tailscale)

Managed Tailscale (free Personal plan) gives the administrator TCP 8006 and 22 on the seven PVE management addresses, TCP 22 on the two VyOS routers, and TCP 6443 on the homelab-prod API from outside the LAN ([HOMELAB-39](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-39), [HOMELAB-17](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-17), [HOMELAB-99](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-99)). Placement is decided in [HOMELAB-37](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-37): `ts-router-01`, an unprivileged LXC (guest 110, 1 core, 256 MB, 4 GB) on pve-03 at `192.168.40.13`. Tailscale supplies network access only; Proxmox authentication, Proxmox MFA and SSH keys still apply.

### Policy

`tailscale/policy.hujson` is the entire tailnet policy. It grants the administrator login 8006 and 22 on the seven hosts, 22 on `bgp-01`/`bgp-02` (`.10`/`.11`), 6443 on `prod-api` (`192.168.50.30`, prod-cp-01) 80/443 on `prod-lb` (`192.168.50.240/28`, homelab-prod LoadBalancer IPs) and 53 on `unifi-dns` (`192.168.40.1`, split DNS), auto-approves exactly those eleven `/32` routes and that `/28` from `tag:pve-mgmt-router`, never routes the VRRP VIP `.12`, and has no default allow-all rule, so traffic between other tailnet devices is denied. Its `tests` block checks allowed and denied destinations on every save; a failing test rejects the policy.

The repository is public, so the policy says `ADMIN_LOGIN` where the administrator login belongs. Policy tests need a real login; `autogroup:owner` is rejected in tests.

`.github/workflows/tailscale-policy.yaml` runs `test` on pull requests and `apply` on merge to `main`. It fills in the login from the `TS_ADMIN_LOGIN` repository secret, which GitHub masks in logs, and authenticates with GitHub's OIDC token through a Tailscale federated identity, so no Tailscale credential is stored in GitHub. One-time setup:

1. In the Tailscale admin console, create a federated identity for GitHub Actions with issuer `https://token.actions.githubusercontent.com`, subject `repo:DaltonBuilds@64839972/homelab-infra@1403333457:*` (GitHub subjects include the owner and repository IDs) and only the `policy_file` scope. Set repository variables `TS_FEDERATED_CLIENT_ID` and `TS_FEDERATED_AUDIENCE`, and repository secret `TS_ADMIN_LOGIN`.
2. Paste the policy into the console once with the login filled in (`sed 's|ADMIN_LOGIN|<login>|g' tailscale/policy.hujson | pbcopy`); its tests run there, then let the workflow own it. The action refuses to overwrite console edits made since its last apply; resolve those in Git.

### Router

```sh
mise exec -- ansible-playbook ansible/playbooks/ts-router.yaml --check --diff
TS_AUTHKEY=... mise exec -- ansible-playbook ansible/playbooks/ts-router.yaml --diff   # first run only
mise exec -- ansible-playbook ansible/playbooks/ts-router-verify.yaml
```

The first play runs on pve-03. It refuses a guest ID used by anything else and an address that already answers, downloads the Debian 13 template, creates the container with `/dev/net/tun` passed through and the administrator public key for root, installs Python, and adds the container's host key to `~/.ssh/known_hosts`. That key is read over the verified SSH session to pve-03. On later runs it only checks that the container still matches inventory; it never changes or deletes it. Check mode stops after the first play until the container exists. When OpenTofu provisioning arrives, import guest 110 instead of recreating it; this guest is Tier 0 bootstrap infrastructure and must not depend on OpenBao or OpenTofu.

The second play installs Tailscale from its stable repository (`present`, not `latest`), enables IPv4 forwarding inside the container only, and enrolls the router once with tag `tag:pve-mgmt-router`, the PVE, VyOS, Kubernetes API (`ts_router_k8s_api_hosts`), LoadBalancer (`ts_router_lb_prefixes`) and resolver (`ts_router_dns_prefixes`) routes from inventory, SNAT on, Tailscale DNS, route acceptance and Tailscale SSH off. Later runs correct the advertised routes with `tailscale set` without a key. Verification requires a running tagged router serving exactly the approved routes, forwarding on, 8006/22 reachable on every host, 22 on every VyOS router and 6443 on every routed API from the container. The tag's name predates the API and LoadBalancer routes; it is the one route carrier for the lab. Since HOMELAB-104 it also carries homelab-prod's LoadBalancer block `192.168.50.240/28` (`ts_router_lb_prefixes`), granted for TCP 80 and 443 only.

**Adding a route.** Merge the policy change first so the workflow applies the new auto-approval, then run `ts-router.yaml`. In the other order the router advertises a route the policy does not approve, and verification fails until the policy lands.

**Enrollment key.** Generate it in the admin console just before the first run: single-use, pre-approved, tagged `tag:pve-mgmt-router`, shortest expiry. Pass it as `TS_AUTHKEY` in the environment of that run only; tasks that handle it use `no_log`. Do not reuse it.

**Key expiry.** Tagged nodes have node-key expiry disabled by default, so the router does not drop off unattended. Verification prints the expiry so a re-enabled expiry shows up. Workstation and phone clients keep normal expiry and re-authenticate through the identity provider with MFA.

**Revocation and re-enrollment.** Remove the device in the admin console, which stops access immediately. On the router run `tailscale logout`, then rerun the playbook with a new `TS_AUTHKEY`. Revoke a lost client the same way. Test this with a temporary client before relying on it.

**Network path.** With SNAT on, PVE hosts and the Kubernetes API see connections from `192.168.40.13`, so replies return without any UniFi route and PVE logs show the router address, not the tailnet client. PVE host firewalls (if enabled) must allow 8006/22 from `.13`, and the VyOS routers see SSH from `.13` the same way. UniFi's inter-VLAN policy must let `.13` reach `192.168.50.30:6443` (it did on 2026-12-03); the API's audit log shows `.13` for remote kubectl. UniFi needs no port forward and no inbound rule; the router only makes outbound connections. Clients must accept subnet routes: turn on **Use Tailscale subnets** in the macOS app (it was off on the workstation) or run `tailscale set --accept-routes=true`. While accepted, the client sends PVE traffic through the router even on the LAN, so PVE sees `.13` there too, and with the router down the client may black-hole those nine addresses. For LAN or outage management, turn subnet use off or quit Tailscale first. Host names under `homelab.internal` are UniFi DNS records ([`unifi/dns-records.md`](unifi/dns-records.md)). Remote clients reach them through **split DNS** (HOMELAB-105): the router carries `192.168.40.1/32`, the policy grants port 53 on it only, and the admin console's DNS settings send `homelab.internal` to it (DNS → Nameservers → Add nameserver → Custom `192.168.40.1`, **Restrict to domain** `homelab.internal`; the console setting is not in the policy file). Clients need **Use Tailscale DNS** on. While it's on, `homelab.internal` lookups go through the router even on the LAN, so with the router down they fail; turn Tailscale DNS off, or use addresses, for outage management. Keeping the seven `pve-0N.homelab.internal` names in `/etc/hosts` is still a good fallback.

**Failure and fallback.** If pve-03 or the container is down, remote access is down; vault-03 also lives on pve-03 but OpenBao keeps quorum. Manage from the LAN (VLAN 10 workstation to each host's UI/SSH) or the local console, then start the container with `pct start 110` on pve-03 or recreate it from this playbook. A VPN cannot start a powered-off host or repair a broken host network.

### Exit node

`ts-exit-01` (guest 111 on pve-03, `192.168.40.14`) sends a remote client's internet traffic out through home, so public Wi-Fi sees only an encrypted tunnel (HOMELAB-41). It uses the `ts_router` role with no subnet routes and `ts_router_exit_node: true`.

```sh
mise exec -- ansible-playbook ansible/playbooks/ts-exit-node.yaml --check --diff
read -rs "TS_AUTHKEY?Auth key: " && export TS_AUTHKEY && mise exec -- ansible-playbook ansible/playbooks/ts-exit-node.yaml --diff; unset TS_AUTHKEY   # first run only
mise exec -- ansible-playbook ansible/playbooks/ts-exit-node-verify.yaml
```

The policy does not route to the container, so Ansible reaches it through `ProxyJump` via pve-03, from the LAN or remotely. Generate the enrollment key as for the router, tagged `tag:exit-node`. The policy auto-approves exit routes for that tag only and grants the administrator `autogroup:internet`, which excludes private ranges: using the exit node opens nothing on the LAN. The container enables IPv4 and IPv6 forwarding in its own namespace. Verification requires the exit routes to be approved (`Self.AllowedIPs`) and forwarding on.

**Client.** In the macOS menu, choose **Exit Node → ts-exit-01** and keep **Use Tailscale subnets** on for PVE access. Check with `curl -s ifconfig.me` (the home address) and a DNS leak test. If a captive portal reappears, choose **Exit Node → None**, accept it, then reselect, or enable **Allow Local Network Access**.

**Trade-offs and failure.** Traffic is hidden from the local network, not from the home ISP, and sites see the home address. Throughput is capped by home upload. If home internet, pve-03 or the container is down, the client has no internet while the exit node is selected; choose **None** to fall back to the local network. Keep node-key expiry on for clients, and revoke a lost client in the admin console.

## VyOS routers

`bgp-01` (guest 100 on pve-01, `192.168.40.10`) and `bgp-02` (guest 102 on pve-02, `192.168.40.11`) share the VRRP VIP `192.168.40.12` on VLAN 40 ([HOMELAB-17](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-17), [Phase 0.3](https://github.com/DaltonBuilds/homelab-odyssey/blob/main/docs/build/tier-0-foundation.md)). They run iBGP to each other in AS 65000, with the `homelab-prod` (65001) and `homelab-dev` (65002) peer groups staged, empty. UniFi stays every host's gateway on VLANs 40, 50 and 60; Proxmox hosts never use the VIP.

**Not in the LoadBalancer path (HOMELAB-42, 2026-12-06).** homelab-prod's Cilium peers with the UniFi gateway instead (`unifi/bgp.conf`, homelab-gitops `infrastructure/configs/cilium-lb/`). Peering from VLAN 50 to VyOS on VLAN 40 loops: VyOS reaches the next hop only through UniFi, whose `/28` route pointed back at the VIP. UniFi's three `/28` static routes to the VIP were removed, and the role deletes the matching blackholes (`vyos_router_retired_static_routes`). The routers stay up with VRRP and iBGP; the peer groups are unused until a cluster needs VyOS.

```sh
mise exec -- ansible-playbook ansible/playbooks/vyos-router.yaml --check --diff --limit bgp-02
mise exec -- ansible-playbook ansible/playbooks/vyos-router.yaml --diff --limit bgp-02
mise exec -- ansible-playbook ansible/playbooks/vyos-router.yaml --diff
mise exec -- ansible-playbook ansible/playbooks/vyos-router-verify.yaml
```

Ansible connects with `network_cli` over paramiko as `vyos`, using the workstation's SSH key and `~/.ssh/known_hosts`; no password is stored. That connection ignores `ProxyJump`, and netcommon 8.7.1 drops `ansible_paramiko_proxy_command`, so remote runs need the Tailscale routes above. Start with bgp-02, the backup, then run both. Each router:

1. must run `vyos_router_version` and carry its inventory address on eth0. Upgrade a router with `add system image` and a reboot, one at a time, before running the play;
2. gets only the configuration lines it is missing (hostname, resolver, default route, VRRP group, BGP), committed with a comment and saved. Check mode sets them in a session it then discards, so VyOS still rejects invalid syntax. The only deletions are the static routes in `vyos_router_retired_static_routes`, sent only while a router still has them; remove any other unwanted lines by hand.

Verification checks hostname, VRRP group and priority, the default route via UniFi, that no retired static route remains, and name resolution. When both routers are in the run it also requires bgp-01 as `MASTER` holding the VIP, bgp-02 as `BACKUP` without it, and iBGP `Established` both ways, retrying for up to 30 seconds after a commit.

**Design changes from Phase 0.3.** UniFi owns `.1` on VLANs 50 and 60, so the design's VLAN50/VLAN60 VRRP groups are omitted, along with the routers' VLAN 50/60 sub-interfaces until Tier 2 decides how speakers peer. The design's `neighbor-group` is `peer-group` in VyOS, and neighbors need `address-family ipv4-unicast`. The resolver is new: without it the default NTP servers never resolve. The `/28` blackholes at distance 254 were new too, and are retired now that UniFi no longer routes those blocks to the VIP (see above).

**Failover timing.** With the default 1-second advertisements, the backup takes over about 3.6 seconds after the master goes silent (three intervals plus skew). Preemption returns the VIP to bgp-01 when it comes back.

**Rollback.** Each router has a `fresh-install` Proxmox snapshot, and VyOS keeps 100 commit revisions. `show system commit` lists them and `compare <n>` shows a diff in configuration mode; reverse a change with `set`/`delete`, `commit` and `save`. `rollback <n>` also works but reboots the router. Rolling back the snapshot also restores that snapshot's credentials.

## OpenBao VMs

`vault-01`, `vault-02` and `vault-03` (guests 120/121/122 at `192.168.40.20`/`.21`/`.22`) are the three Raft nodes for OpenBao, one per hypervisor: vault-0N runs on pve-0N ([HOMELAB-21](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-21), [ADR-011](https://github.com/DaltonBuilds/homelab-odyssey/blob/main/docs/build/01-adrs.md)). This is Tier 0 bootstrap: nothing here authenticates to OpenBao, so Ansible creates them. OpenTofu imports them at Tier 1.

```sh
mise exec -- ansible-playbook ansible/playbooks/vault-vm.yaml --check --diff --limit vault-03
mise exec -- ansible-playbook ansible/playbooks/vault-vm.yaml --diff --limit vault-03
mise exec -- ansible-playbook ansible/playbooks/vault-vm.yaml --diff
```

One node at a time; vault-01 last, because pve-01 also runs bgp-01. Each run:

1. checks inventory and the cluster (`checks.yaml`, read-only): one node per host, unique guest IDs, no other guest holding the ID or name, and an existing VM matching inventory (name, cores, memory, disk, agent, onboot, cloud-init snippets). It never changes an existing VM;
2. creates a missing VM (`create.yaml`): refuses if the address answers ping, stages the pinned Ubuntu cloud image under `/var/lib/vz/import/` and verifies its SHA256, runs `qm create`, writes the VM's network and vendor snippets to `/var/lib/vz/snippets/`, attaches them with `cicustom`, grows the disk to 20G and boots it. It then waits for the guest agent and for first-boot cloud-init;
3. bootstraps over SSH as `dalton` (`bootstrap.yaml`): checks the OS, hostname and address, installs and starts `qemu-guest-agent`, checks that the agent answers the PVE node, compares the workstation's trusted host key with the key read through the agent, and requires key-only SSH. Only the run that created the VM upgrades and reboots it; add `-e vault_vm_upgrade=true` to repeat that later.

**Why snippets.** Proxmox's generated network config renames the NIC to `eth0`. On Ubuntu 26.04's first boot the dracut initrd has already brought the NIC up as `ens18`, so the rename fails and the VM stays on DHCP. The network snippet matches the NIC by MAC without renaming it. `pve_baseline` enables `snippets` on the cluster-wide `local` storage for this. The initrd still takes a short DHCP lease on every boot before the static address replaces it.

**Host keys.** A new VM's first SSH connection accepts its unseen key (`StrictHostKeyChecking=accept-new` in `group_vars/vault.yaml`). The bootstrap then reads the key through the guest agent, over the already-verified SSH session to the PVE node, and fails if they differ.

**Access.** The tailnet policy does not route `.20`–`.22`, so these VMs are reachable from the LAN only.

**Rebuild.** For a node that holds no data yet: `qm destroy <id> --purge 1` on its PVE node, `ssh-keygen -R <address>` on the workstation, then run the play. After Phase 0.5 a node holds Raft data; rebuild it only through the OpenBao recovery procedure.

### Hardening and OpenBao package

```sh
mise exec -- ansible-playbook ansible/playbooks/vault-baseline.yaml --check --diff --limit vault-03
mise exec -- ansible-playbook ansible/playbooks/vault-baseline.yaml --diff
mise exec -- ansible-playbook ansible/playbooks/vault-verify.yaml
```

`vault-baseline.yaml` runs one node at a time and stops on the first failure ([HOMELAB-26](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-26), [HOMELAB-27](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-27)). On each node it:

1. keeps swap off, now and in `/etc/fstab`;
2. writes `/etc/ssh/sshd_config.d/10-homelab-hardening.conf` (`PermitRootLogin no`, password and keyboard-interactive logins off), checks it with `sshd -t`, and reloads `ssh`;
3. sets `America/Denver` and keeps chrony running;
4. adds the UFW rules before enabling the firewall, so the play's own SSH session stays allowed. The rules: SSH from VLANs 40 and 10; API 8200 from VLANs 40 and 10, and from 50 and 60 only once that node serves TLS (HOMELAB-31/55; see [TLS listener](#openbao-tls-listener)); Raft 8201 from `.20`, `.21` and `.22` only, one rule each. Inbound default deny, outbound allow;
5. downloads `openbao_<version>_linux_amd64.deb`, checks it against `vault_baseline_openbao_sha256`, installs it, holds it with `dpkg --set-selections`, and keeps `openbao` stopped and disabled;
6. holds `/opt/openbao/data` at `openbao:openbao 0750` and writes the node's `/etc/openbao/openbao.hcl` (`root:openbao 0640`) from `templates/openbao.hcl.j2` ([HOMELAB-30](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-30)), replacing the package default;
7. with `vault_baseline_openbao_enabled: true`, enables and starts `openbao`. A normal run never restarts a running service. If the config changes on a running node, the play reloads it (SIGHUP; no reseal). That applies audit devices and log level live. Listener, storage and seal changes need a restart, and the play prints a reminder. With `-e vault_baseline_openbao_restart=true` it restarts a node whose config differs from what it runs, once. It refuses the active node (step it down first), then waits for the node to auto-unseal and rejoin as a standby before moving on.
8. creates `/opt/openbao/audit` (`openbao:openbao 0750`) and `/etc/logrotate.d/openbao-audit` ([HOMELAB-34](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-34)): daily, 14 kept, `compress` + `delaycompress`, and a `postrotate` that runs `systemctl reload openbao`. The unit's `ExecReload` sends SIGHUP to the main process, which makes the file audit device reopen its log. The file is checked with `logrotate --debug` before it's installed. The device itself is declared in `openbao.hcl` (`audit "file" "file"`). OpenBao rejects `bao audit enable` over the API and applies config-declared devices on the active node at startup or reload.

Then it runs `vault_baseline/tasks/verify.yaml` on that node. That checks: no swap; effective `sshd -T`; timezone and chrony sync with an offset under 300 ms; exactly the expected rules (seven, nine with TLS) and default policies; the held pinned version and the `openbao` user and group; the config's owner, mode and this node's `node_id`, with no `disable_mlock`, the data directory's owner and mode; and the audit directory's owner and mode plus a clean `logrotate --debug` of the rotation file. With TLS on, it also checks the [TLS listener](#openbao-tls-listener). Before Phase 0.5 enables it, the service must be disabled and inactive, with nothing on 8200/8201 and `/opt/openbao/data` empty. After that it must be enabled and active and listening on 8200. A sealed node doesn't listen on 8201, so 8201 isn't checked.

`vault-verify.yaml` changes nothing ([HOMELAB-28](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-28)). It runs the `vault_vm` placement, configuration, agent and host-key checks and the baseline verify on all three nodes. It then requires one OpenBao version and one PVE host per node, and prints a per-node summary.

**Phase 0.5 rollout** ([HOMELAB-30](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-30)). First write the config with the service still off, canary first:

```sh
mise exec -- ansible-playbook ansible/playbooks/vault-baseline.yaml --check --diff --limit vault-03
mise exec -- ansible-playbook ansible/playbooks/vault-baseline.yaml --diff --limit vault-03
mise exec -- ansible-playbook ansible/playbooks/vault-baseline.yaml --diff --limit vault-02
mise exec -- ansible-playbook ansible/playbooks/vault-baseline.yaml --diff --limit vault-01
```

Then set `vault_baseline_openbao_enabled: true` in `group_vars/vault.yaml` and run the play again on all three. Start order doesn't matter: nothing is initialized and `retry_join` waits for a leader. Each node comes up sealed and uninitialized. Init (vault-01 only), unseal and `bao audit enable` are manual steps in the build guide. This repo never handles unseal shares or tokens.

**GCP KMS seal** ([HOMELAB-47](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-47)). `vault_baseline` installs the auto-unseal service-account key as `/etc/openbao/gcp-kms.json` (`openbao:openbao 0400`) on every node. It reads the key from `pass` (`homelab/vault/gcp-kms-sa`) on the workstation only when a node lacks the file, or with `-e vault_baseline_gcp_kms_rotate=true`, so routine runs never touch `pass`. Those tasks run with `no_log`, and verify checks owner and mode, never content. The `pass` lookup needs gpg-agent to have a working pinentry (`pinentry-program /opt/homebrew/bin/pinentry-mac` in `~/.gnupg/gpg-agent.conf`); without one, GPG fails with "No such file or directory".

`vault_baseline_openbao_seal` (default `shamir`) adds the `seal "gcpckms"` block to `openbao.hcl` when set to `gcpckms`. A seal change applies only on restart, which the role never does. The Phase 0.6e migration sets it one node at a time; see the build guide.

`vault-kms-preflight.yaml` proves each node can use the seal before migrating. On each node it runs a **throwaway OpenBao server** as a transient systemd unit (`openbao-preflight`): loopback ports 18200/18201, Raft in a scratch directory under `/var/tmp`, and the gcpckms seal. Initializing it makes KMS encrypt a root key (its recovery key and token go to `/dev/null`); restarting it must auto-unseal, which makes KMS decrypt. Afterwards it stops the unit, deletes the scratch directory, and checks that all three nodes hold the same credential without printing it. The running cluster isn't touched. `bao operator diagnose` can't do this in 2.6.5: its `setSeal()` never assigns `barrierWrapper`, so "Check Autounseal Encryption" panics with a nil pointer for every auto seal.

```sh
mise exec -- ansible-playbook ansible/playbooks/vault-kms-preflight.yaml
```

**Pinning a new OpenBao release.** Stay within 2.6.x until the seal-plugin migration spike clears 2.7 (ADR-006). Verify the release's `checksums.txt` with its Sigstore bundle, then set `vault_baseline_openbao_version` and `vault_baseline_openbao_sha256` in `group_vars/vault.yaml`:

```sh
gh release download v2.6.5 -R openbao/openbao -p checksums.txt -p checksums.txt.sigstore.json
cosign verify-blob --bundle checksums.txt.sigstore.json \
  --certificate-identity-regexp '^https://github\.com/openbao/openbao/\.github/workflows/' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com checksums.txt
grep ' openbao_2.6.5_linux_amd64.deb$' checksums.txt
```

The role releases the hold, installs the new package and holds it again. Upgrading a running cluster is a Phase 0.5+ maintenance procedure, one node at a time; this play does not sequence that.

**What the package does.** Its `postinst` creates the `openbao` system user, a self-signed TLS key and certificate in `/opt/openbao/tls`, and an empty `/opt/openbao/data`. It does not enable or start the service. The certificate is `CN=OpenBao` with no SANs, valid 3 years, so it can't verify the node IPs. The default `openbao.hcl` uses file storage and an HTTPS listener with that certificate; the template replaces it. `postinst` also runs `chown -R openbao:openbao /etc/openbao` on first install, and the role resets the config to `root:openbao 0640`. Checked against the unpacked 2.6.5 `.deb`, 2026-10-29. The unit's capability bounding set is `CAP_SYSLOG` only because OpenBao 2.0 removed mlock (GH-363). 2.6 flags `disable_mlock` as unknown, so the template leaves it out. `MemorySwapMax=0` and the no-swap rule keep secrets off disk. The self-signed pair was never used, and the role removes it (HOMELAB-55): the listener was plain HTTP until Phase 0.7d (HOMELAB-31) and now serves the node's own certificate. Init, unseal and root login run against `127.0.0.1` over SSH, never over the network. `vault_baseline_openbao_enabled` stays false until the Phase 0.5 rollout below; until then a run stops a service started by hand.

**Lifecycle.** At Tier 1 [1.3], import the three VMs into OpenTofu state; never recreate them. Then tag the last commit that contains `create.yaml`, delete that file and its include, and replace this section's create step with a pointer to the tag. Only one tool owns the VMs at any time.

## GCP KMS for OpenBao auto-unseal

`gcp/vault-kms.sh` owns the GCP side of Phase 0.6 ([HOMELAB-45](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-45), [HOMELAB-46](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-46)). It manages the dedicated project `daltonbuilds-homelab-vault` (project IDs are global; `homelab-vault` was taken; the owner created it with billing on 2026-10-30, and `GCP_BILLING_ACCOUNT` is needed only if billing is missing), the `vault-unseal` keyring in `us-central1`, and the symmetric key `vault-unseal-key` (software protection, 90-day rotation). It also creates the service account `vault-unseal-sa` and a custom role `vaultUnseal` with exactly the three permissions the `gcpckms` seal uses (`cryptoKeyVersions.useToEncrypt`, `cryptoKeyVersions.useToDecrypt`, `cryptoKeys.get`), bound on that one key only. The SA has no project-level roles; `apply` fails if it ever does.

```sh
gcp/vault-kms.sh check     # read-only; never prompts or enables APIs
gcp/vault-kms.sh apply     # creates what's missing, then runs check
```

Re-running `apply` changes nothing. It never deletes anything and never touches key versions. **Never disable or destroy a key version:** the version that wrapped OpenBao's root key is the only way to unseal the cluster.

**The service-account key** is the one credential that lives on the vault VMs. `key` writes a new one to stdout and refuses a terminal. Run it from a plain terminal (no session recording, no AI-assisted shell), hold the output in a variable, and store it in `pass` before clearing it:

```sh
KEY=$(gcp/vault-kms.sh key) \
  && printf '%s' "$KEY" | pass insert -m homelab/vault/gcp-kms-sa \
  && pass show homelab/vault/gcp-kms-sa | jq -e '.type == "service_account"' >/dev/null \
  && echo ok && unset KEY
```

No `ok`? Keep the terminal open; `$KEY` still holds the key, so rerun only the `pass insert` line. If a key was created but lost, find it with `check` (it lists user-managed keys) and delete it with `gcloud iam service-accounts keys delete`. `vault_baseline` installs the key from `pass` ([HOMELAB-47](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-47)).

**Rotation:** create a new key with the steps above, redeploy with Ansible, restart the vault nodes one at a time (each auto-unseals once Phase 0.6 is done), then delete the old key.

**Lifecycle.** At Tier 1 [1.3], import the project, keyring, key, role, SA and binding into OpenTofu. Then tag the last commit containing this script's `apply`, delete `apply` and keep `check`, as with `vault_vm`.

## Offline root CA

`pki/root-ca.sh` is the Phase 0.7b root ceremony ([HOMELAB-53](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-53)). The root CA key is ECDSA P-384 and **never enters OpenBao** ([OpenBao PKI considerations](https://openbao.org/docs/secrets/pki/considerations/)). It's created once on the workstation, held in a shell variable, stored straight into `pass` (`homelab/pki/root-ca-key`, GPG-encrypted), and handed to `openssl` through a pipe. It is never written unencrypted to a file. The script needs OpenSSL 3 first on `PATH` (Homebrew's, not macOS's LibreSSL) and no network. Run it from a plain terminal: no session recording, no AI-assisted shell.

```sh
pki/root-ca.sh create                       # key into pass, self-signed root into pki/homelab-root-ca.crt
pki/root-ca.sh backup > /Volumes/<usb>/homelab-root-ca-key.pem   # the safe copy, passphrase-encrypted
pki/root-ca.sh check /Volumes/<usb>/homelab-root-ca-key.pem      # read-only: root, pass entry, safe copy
pki/root-ca.sh sign pki_int.csr > pki_int.crt                    # 0.7c; prompts before signing
```

**The root** is `CN=Homelab Root CA`, valid 10 years, `basicConstraints=critical,CA:TRUE,pathlen:1`, `keyUsage=critical,keyCertSign,cRLSign`, with SKI and AKI. It's self-signed with a random 128-bit serial and has no AIA or CRL distribution point. `create` refuses to run if the certificate or the `pass` entry exists, and it smoke-tests `pass` before generating the key. Commit `pki/homelab-root-ca.crt`; it's public. Record its SHA-256 fingerprint, subject and validity on HOMELAB-53.

**Key custody: two copies.**

1. `pass` → `homelab/pki/root-ca-key`, readable only with the GPG key that opens the rest of the store.
2. The safe: `backup` writes the key as PKCS#8 encrypted with AES-256 (PBKDF2-HMAC-SHA512, 600,000 iterations) under a passphrase you choose. Keep the passphrase apart from the copy. Write the output to an encrypted USB stick, or print it and then delete the file. Prove the copy opens with `check <file>` before it goes in the safe.

Without the root key, the intermediate can't be renewed and nothing new can be chained to this root. Losing both copies means a new root, distributed everywhere.

**Signing the intermediate.** `sign` accepts only a CSR for `CN=Homelab Intermediate CA` with an ECDSA P-256 key and a valid self-signature. It refuses if the root expires within the intermediate's 5-year lifetime and stops if the `pass` key doesn't match the committed root. It prints the CSR's subject and public-key hash, asks for `yes`, and then signs with SHA-384 for 5 years. The extensions come from the script, never from the CSR: `pathlen:0`, `keyCertSign,cRLSign`, SKI/AKI and these name constraints (critical):

| Permitted | Covers |
|---|---|
| `DNS:homelab.internal` | every `*.homelab.internal` name, including `vault.homelab.internal` |
| `DNS:cluster.local` | `svc.cluster.local` and everything under it |
| `DNS:localhost` | the listener certificate's `localhost` SAN (0.7c) |

IP addresses are deliberately unconstrained, so node, pod, loopback and Tailscale IP SANs still validate. Once a DNS constraint exists, a DNS name outside the list fails validation in Go and OpenSSL, even though OpenBao will still issue it: the `pki_int` roles are the first control, and the constraints protect relying parties. Bare Kubernetes names like `foo.ns.svc` or `kubernetes.default` fall outside them, so use the full `*.svc.cluster.local` form. The certificate goes to stdout (it refuses a terminal), and its metadata goes to stderr for the ticket. Nothing hosts a CRL for an offline root, so a compromised intermediate means a new root. Repeat the signing ceremony before the intermediate expires (around 2031).

**Testing.** Point `ROOT_CA_PASS_ENTRY` and `ROOT_CA_CERT` at a throwaway entry and file, and use a scratch `GNUPGHOME` and `PASSWORD_STORE_DIR`. `ROOT_CA_YES=1` skips the signing prompt; never set it for the real ceremony.

### OpenBao intermediate CA

`pki/openbao-pki.sh` builds `pki_int` on the cluster ([HOMELAB-54](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-54)). Run it from the repo root in a plain terminal, on the LAN:

```sh
pki/openbao-pki.sh apply   # set up, then run check
pki/openbao-pki.sh check   # verify and test-issue; changes nothing except a revoked test certificate
pki/openbao-pki.sh cluster # Raft voters, autopilot health, audit devices; fails unless all three are healthy voters
```

It finds the active node through the unauthenticated `sys/leader`, then does everything over SSH (`dalton@`) against that node's localhost. That's `http://127.0.0.1:8200` until the node's listener serves TLS, then `https://127.0.0.1:8200` with `/etc/openbao/ca.pem`. It tests the handshake rather than looking for the certificate file, since `listener` writes the file before the restart. The root token goes from `pass` (`homelab/vault/recovery-keys`) into `bao login -no-print -` on the node, so it's never shown or put in a command line. It's removed from the node when the script exits, even on failure. Only CSRs and certificates reach the workstation.

`apply`:

1. Mounts `pki_int`, with a 5-year max TTL.
2. Generates the intermediate key `homelab-intermediate-2026` (ECDSA P-256) inside OpenBao, where it stays.
3. Signs the CSR with `pki/root-ca.sh sign`, which prompts, and writes `pki/homelab-intermediate-2026.crt`. Commit that file; it's public.
4. Imports the chain.
5. Names the issuers `homelab-intermediate-2026` (the default) and `homelab-root`.
6. Sets templated AIA/CRL/OCSP URLs on `https://vault.homelab.internal:8200/v1/pki_int` and turns on auto-tidy.
7. Writes the roles:

| Role | Issues | TTL | Stored |
|---|---|---|---|
| `internal-services` | `homelab.internal`, `svc.cluster.local` and subdomains; no policy grants it, so only the root token issues | 24h | no (`no_store`) |
| `openbao-listener` | exactly `vault[-0N].homelab.internal`, `localhost`; IPs `127.0.0.1`, `.20`–`.22`; server + client | 30d | yes |
| `homelab-prod-ingress` | subdomains of `prod.homelab.internal`, including `*.prod.homelab.internal`; no IPs; ECDSA P-256 only; server auth only. cert-manager on homelab-prod signs with it ([HOMELAB-111](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-111)) | 7d | no (`no_store`) |

Re-running changes nothing: it reuses the mount, an existing intermediate key (so an aborted run leaves no orphan keys), and a committed certificate whose key matches. If the issuer is already imported, it doesn't sign again.

`check` verifies that:

- the default issuer is the committed intermediate, and that intermediate chains to the root;
- auto-tidy is on, and no `pki_root` mount exists;
- each role issues a P-256 certificate that chains to the root, with the right TTL and SANs;
- `internal-services` stores nothing;
- `openbao-listener` stores its certificates (the test one is revoked straight away) and refuses names and IPs outside its list;
- `homelab-prod-ingress` issues the wildcard, stores nothing, sets server auth only, and refuses `vault.homelab.internal`, `vault-01.homelab.internal`, a vault name as a SAN, `grafana.homelab.internal`, the bare `prod.homelab.internal` and an IP SAN.

It ends by printing the issuer IDs and the intermediate's metadata for the ticket.

### OpenBao TLS listener

Phase 0.7d ([HOMELAB-55](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-55)) moves the API to TLS 1.3 on each node's own certificate from `openbao-listener`.

**The certificate.** `pki/openbao-pki.sh listener [node...]` issues it **on the node**: `bao write pki_int/issue/openbao-listener` runs over SSH against that node's localhost, with the root token piped from `pass` as above. Its JSON response, key included, goes through a pipe from `bao` to `jq` to a root shell on the node. That shell writes leaf, chain and key into a temporary file in `/etc/openbao/tls`, checks that the certificate and key match, and renames it to `/etc/openbao/tls/listener.pem` (`openbao:openbao 0400`). A failed or refused issue leaves the live file as it was. Nothing of the response is printed. The script then reads back only the leaf, checks it against the committed root and intermediate, and prints its subject, serial, expiry, fingerprint and SANs:

| Node | CN | SANs |
|---|---|---|
| `vault-0N` (from `hostname`) | `vault-0N.homelab.internal` | `vault.homelab.internal`, `localhost`, `127.0.0.1`, the node's IP |

It's valid 30 days. Re-running skips a node with more than 10 days left (`LISTENER_MIN_DAYS`; `LISTENER_FORCE=1` reissues). On a node already serving the file it runs `systemctl reload openbao`, so a renewal needs no restart. OpenBao Agent renews it from Phase 0.7e on (see [Listener renewal](#listener-renewal)); the script remains the way to issue the first certificate and to recover an expired one.

**The role** (`vault_baseline_openbao_tls: true`):

- installs `pki/homelab-root-ca.crt` as `/usr/local/share/ca-certificates/homelab-root-ca.crt` and runs `update-ca-certificates`, which links it as `/etc/ssl/certs/homelab-root-ca.pem` (Ubuntu names the link `.pem` whatever the source extension);
- writes the chain (intermediate, then root) to `/etc/openbao/ca.pem` (`root:root 0444`);
- refuses to continue if `listener.pem` is missing or isn't `openbao 0400`;
- renders the listener with `tls_cert_file` and `tls_key_file` both on `listener.pem` and `tls_min_version = "tls13"`, and puts `api_addr` and every `retry_join` on `https://` with `leader_ca_cert_file = "/etc/openbao/ca.pem"`. There's no `tls_auto_reload`: 2.6.5 reports it as unknown and SIGHUP does the job;
- removes the package's unused `/opt/openbao/tls`;
- once the node answers over TLS, opens 8200 to VLANs 50 and 60 and sets `VAULT_ADDR=https://127.0.0.1:8200` and `VAULT_CACERT=/etc/openbao/ca.pem` in `/etc/environment`. pam_env reads that for SSH sessions, interactive or not, and for `sudo`, so `ssh dalton@192.168.40.2X bao status` works with no flags. While the node is still plain HTTP, the rules and the variables are removed.

Verify adds: a TLS 1.3 handshake to the node's IP, checked against `ca.pem` and the IP SAN; TLS 1.2 refused; the leaf's CN and SANs; at least 2 days left (`vault_baseline_listener_min_days`; the agent renews at about 3.3); the served serial equal to the file's; `listener.pem` and its directory owner and mode; the system trust store alone validating `https://localhost:8200`; `ca.pem` and the trust store matching the committed files; `/opt/openbao/tls` gone; and the two variables.

**Rollout.** One restart per node, standbys first. Auto-unseal brings each node back with no one at the keyboard. TLS is set per run with `-e` until all three are done, then in `group_vars`:

```sh
pki/openbao-pki.sh listener                 # all three; plain terminal (root token from pass)

# A function, not a variable: zsh does not word-split unquoted variables.
b() { mise exec -- ansible-playbook ansible/playbooks/vault-baseline.yaml -e vault_baseline_openbao_tls=true "$@"; }
b --check --diff --limit vault-03
b -e vault_baseline_openbao_restart=true --diff --limit vault-03   # standby: restart, rejoin, TLS
b -e vault_baseline_openbao_restart=true --diff --limit vault-02
pki/openbao-pki.sh step-down                # vault-01 hands over to a TLS standby
b -e vault_baseline_openbao_restart=true --diff --limit vault-01
```

Then set `vault_baseline_openbao_tls: true` in `group_vars/vault.yaml`, and check that `vault-baseline.yaml --check` shows `changed=0` and that `vault-verify.yaml` passes.

The play finds out which node is active through `sys/leader` and refuses to restart it, so the order can't be got wrong by accident. Between restarts, mixed HTTP and HTTPS nodes are fine: Raft and request forwarding use port 8201's own TLS, and joined nodes don't use `retry_join`.

The firewall opens per node, after that node's restart and TLS check, not once at the end. It never opens a plain-HTTP listener to VLANs 50/60, which is what "re-open the firewall last" is guarding against.

**Workstation.** `mise.toml` sets `VAULT_CACERT` to `pki/homelab-root-ca.crt`. Each node serves its chain up to the root, so the root alone validates:

```sh
for H in 192.168.40.20 192.168.40.21 192.168.40.22; do
  curl -sS --cacert pki/homelab-root-ca.crt -o /dev/null -w "$H %{http_code}\n" https://$H:8200/v1/sys/health
done   # 200 from the active node, 429 from standbys: both mean TLS validated
```

### Listener renewal

Phase 0.7e ([HOMELAB-56](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-56)) hands renewal to OpenBao Agent on each node. The agent logs in with the node's current listener certificate, so there's no static secret on the node.

**Cert auth.** `pki/openbao-pki.sh agent-auth [node...]` sets it up on the active node with the root token from `pass`, and is safe to re-run:

- `auth/cert` with role `openbao-listener`: trusts the committed intermediate alone, and only the CNs `vault-0[1-3].homelab.internal`. The CN list is what matters: `internal-services` certificates chain to the same intermediate and also carry the client flag;
- tokens get policy `openbao-listener-renew` (`create`, `update` on `pki_int/issue/openbao-listener`, nothing else) plus `default`, which the agent needs to renew and look up its own token; 1h TTL and maximum; bound to `127.0.0.1/32`, since the agent talks to its own node's loopback.

It then proves it: a `test.homelab.internal` certificate from `internal-services` is refused, and each node, standbys included, logs in as `openbao` with `listener.pem` and gets a token that can issue from `openbao-listener` and is denied `internal-services`. Test tokens are revoked on the node; nothing secret is printed.

```sh
pki/openbao-pki.sh agent-auth               # plain terminal (root token from pass)
```

**The agent** (`vault_baseline_openbao_agent: true`, which needs the TLS listener):

- `/etc/openbao/agent.hcl` (`root:openbao 0640`): `exit_after_auth`, cert login with `listener.pem` against `https://127.0.0.1:8200`, and one `pkiCert` template whose destination is `listener.pem`. It asks for the node's CN and SANs and `vault_baseline_listener_ttl` (720h), writes `0400`, and keeps no `.bak` (it would hold the old key). The chain comes from `ca.pem`, so the file keeps the layout `listener` writes and an unchanged render writes nothing;
- `openbao-agent.service`: a oneshot as `openbao`, hardened like the server unit but with `ProtectSystem=strict` and only `/etc/openbao/tls` writable. The server unit's `ProtectSystem=full` would leave `/etc` read-only;
- `openbao-agent.timer`: 5 minutes after boot, then every 6h (`vault_baseline_agent_interval`) with up to 30 minutes' random delay;
- `openbao-tls.path` and `openbao-tls.service` (root): the agent's rename into place triggers `systemctl reload openbao`.

A run that changes the config or units starts the agent once and fails if it can't log in and render.

**Why a timer, not a long-running agent.** OpenBao 2.6.5's `pkiCert` (openbao-template v1.0.1) renews when 1/9 of the certificate's lifetime or less is left, 3.3 days of 30, and that isn't configurable. Between checks a long-running agent sleeps 87–92% of the time remaining, and in about one cycle in three it wakes just above the threshold and next renews with only 8–11 hours left. A oneshot every 6h renews at 3.1–3.3 days left, every cycle.

Verify adds: timer and path unit enabled and active; the last agent run and the last reload succeeded; no `listener.pem.bak`.

**Rollout**, per node, after `agent-auth`:

```sh
b() { mise exec -- ansible-playbook ansible/playbooks/vault-baseline.yaml -e vault_baseline_openbao_agent=true "$@"; }
b --check --diff --limit vault-03
b --diff --limit vault-03
```

Then set `vault_baseline_openbao_agent: true` in `group_vars/vault.yaml`.

**Watching a renewal.** Issue a short certificate, and have the agent ask for short ones and check often. With 10 minutes, renewal comes at about a minute left, so a 20s timer catches it, and the node renews every ~9 minutes:

```sh
LISTENER_TTL=10m LISTENER_FORCE=1 pki/openbao-pki.sh listener 192.168.40.22
b --diff --limit vault-03 -e vault_baseline_listener_ttl=10m -e vault_baseline_listener_min_days=0 \
  -e vault_baseline_agent_interval=20s -e vault_baseline_agent_random_delay=0
ssh dalton@192.168.40.22 'journalctl -f -u openbao-agent -u openbao-tls -u openbao'
```

Restore in this order. A 30-day certificate first: with a 10-minute one still in place, the agent would leave it alone at 6h checks and it would expire.

```sh
LISTENER_FORCE=1 pki/openbao-pki.sh listener 192.168.40.22
b --diff --limit vault-03
```

**Failure modes:**

| What failed | What you see | What to do |
|---|---|---|
| Agent runs fail (timer stopped, unit failing) | verify: timer inactive or `Result` not `success`; the certificate counts down from 3.3 days left | `journalctl -u openbao-agent`, fix, `systemctl start openbao-agent`. Below 2 days, verify fails |
| OpenBao sealed or unreachable | agent run fails after its retries | the next timer run retries; the certificate has days of headroom |
| Certificate expired | the agent can't log in with it | `LISTENER_FORCE=1 pki/openbao-pki.sh listener <node>` (it falls back to the node's loopback without verification) |
| Reload failed | verify: served serial differs from the file's | `systemctl reload openbao`; `journalctl -u openbao-tls` |

## OpenBao AppRole auth

`openbao/openbao-auth.sh` sets up Phase 0.11/0.12 ([HOMELAB-64](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-64)): OpenTofu and Ansible log in with AppRole and read their inputs from KV v2 at `secret/`. Run it from the repo root on the workstation, **on VLAN 10**:

```sh
openbao/openbao-auth.sh apply                        # KV, policies, AppRole mount and roles, canaries (root token)
openbao/openbao-auth.sh credentials terraform ansible # secret_ids into pass (root token)
openbao/openbao-auth.sh check                        # AppRole logins and scope; no root token
```

If your password store is a git repository, `pass git push` afterwards. Either way, make sure `~/.password-store` is backed up: the AppRole credentials can be reissued with `credentials`, but the store also holds the root token and the root CA key.

`apply` and `credentials` use the root token in the same way as `pki/openbao-pki.sh`: over SSH to the active node's localhost, token piped from `pass` and removed on exit. Run them from a plain terminal. `check` uses only the AppRole credentials.

**Off the LAN**, the root-token scripts that source `openbao/lib.sh` (`openbao-auth.sh apply`/`credentials`, `k8s-auth.sh`, `kv-seed-random.sh`, `eso-check.sh`) reach the nodes through a jump host: `export OPENBAO_SSH_JUMP=root@192.168.40.58` (pve-03, which Tailscale routes to). The vault VMs accept SSH from VLAN 40. `check` and `with-approle.sh` still need VLAN 10, because AppRole logins only work from there. `pki/openbao-pki.sh` has its own SSH settings and doesn't read this variable.

| AppRole | Policy (`openbao/policies/`) | Reads | Token | Logs in from |
|---|---|---|---|---|
| `terraform` | `terraform-provisioner` | `secret/terraform/*` | 1h, 4h max | `192.168.10.0/24` |
| `ansible` | `ansible-orchestrator` | `secret/ansible/*` | 1h, 4h max | `192.168.10.0/24` |

- **Where logins work.** Both the secret_id and its tokens are bound to VLAN 10 (`APPROLE_CIDRS`). VLAN 40 hosts can't use leaked credentials, and neither can the tailnet: `tailscale/policy.hujson` denies 8200, and ts-router-01 SNATs subnet traffic to its own address. To widen this, change `APPROLE_CIDRS` in the script, rerun `apply`, and say why on the ticket.
- **Where the credentials live.** In `pass`: `homelab/vault/{terraform,ansible}-role-id` and `-secret-id`. They never touch a file, a command line or the terminal. Both IDs are treated as secret. The secret_id doesn't expire. `credentials` keeps exactly one live per role: it stores the new one, checks `pass` holds it, and only then destroys every older one by accessor. To rotate, run it again. If storing fails, the new secret_id is destroyed and the old one keeps working.
- **What `check` proves.** For each role it logs in from the workstation and checks the token: policies exactly `default` + its own, TTL ≤ 1h, bound to `APPROLE_CIDRS`. The token reads its own canary (`secret/<role>/canary`, not a secret). Reading the other role's canary and `sys/policies` is denied. It then revokes the token. Finally it sends the same credentials over SSH stdin to a node and logs in from the node's loopback, which must be refused as outside the CIDRs.
- **KV conventions.** `secret/terraform/*` holds OpenTofu inputs (Proxmox API token, cloud-init). `secret/ansible/*` holds Ansible inputs (for example `rke2/homelab-prod`). `secret/k8s/<cluster>/*` is for ESO (see [OpenBao Kubernetes auth](#openbao-kubernetes-auth)). Seed values with the root token on a node's localhost, never from a file in this repo. Generated values go in with `kv-seed-random.sh` (`hex`, `base64url`, or `base64`: standard and padded, as Go's `base64.StdEncoding` reads it). Values copied from a vendor's dashboard go in with `kv-put-prompt.sh PATH FIELD...`, which asks for each value with echo off. `--patch` adds fields to an existing entry later.
- **Left out on purpose.** The guide also grants `ssh/creds/otp-baremetal` (Phase 0.9 is deferred) and gives Ansible `pki_int/issue/internal-services` (no fast-path play issues certificates). Add them back when something needs them.

### Ansible and OpenBao

Ansible reads OpenBao KV with `community.hashi_vault` ([HOMELAB-80](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-80)). Lookups run on the controller, the workstation, so they need VLAN 10. Run the playbook through the login helper:

```sh
openbao/with-approle.sh ansible -- mise exec -- ansible-playbook ansible/playbooks/openbao-canary.yaml
```

`openbao/with-approle.sh ROLE -- COMMAND` logs in as the AppRole with credentials from `pass`. It gives the token, address and CA to that one command, both as `VAULT_*` and as `ANSIBLE_HASHI_VAULT_*`, and revokes the token when the command exits. It also sets `no_proxy='*'`, because on macOS `hvac` reading the system proxy settings kills forked Ansible workers ("A worker was found in a dead state").

`openbao-canary.yaml` changes nothing. It reads `secret/ansible/canary` with `no_log` and checks its content without printing it. It then requires that `secret/terraform/canary` is refused with a permission error; a network error doesn't count.

`hvac` comes with `ansible-core` through `uvx_args` in `mise.toml`. mise doesn't rebuild an installed tool when only its arguments change, so after pulling this change run `mise install -f ansible-core`, and install the collections again (`ansible-galaxy collection install -r ansible/requirements.yml`).

**pass or OpenBao?** New roles read their secrets from OpenBao KV under `secret/ansible/*` (for example the RKE2 join token at `secret/ansible/rke2/homelab-prod`), seeded with the root token. Secrets that OpenBao itself depends on stay in `pass`: the GCP unseal key and the root token. So do bootstrap secrets used before OpenBao exists, such as Tailscale enrollment keys, which are supplied per run. Existing `pass` lookups aren't converted.

## OpenBao Kubernetes auth

`openbao/k8s-auth.sh` sets up Phase 2.2 ([HOMELAB-107](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-107)): workloads on homelab-prod log in to `auth/k8s-homelab-prod` with a ServiceAccount token, so no OpenBao token is stored in the cluster. homelab-dev and mgmt get their own backends later.

```sh
openbao/k8s-auth.sh apply   # backend, policies, roles, canary (root token; LAN, plain terminal)
openbao/k8s-auth.sh check   # test pods log in; kubectl only, works over Tailscale too
```

`apply` first needs the TokenReview account from homelab-gitops (`infrastructure/configs/openbao-tokenreview`): ServiceAccount `kube-system/openbao-tokenreview`, bound to `system:auth-delegator`, and a `kubernetes.io/service-account-token` Secret, which the cluster fills in. `apply` confirms that account may create TokenReviews and that every vault node reaches `https://192.168.50.30:6443` with a certificate that validates against the cluster CA. It then pipes the Secret's token and CA through `jq` into the backend config on the active node's stdin. The token never appears on a command line or the terminal. To rotate it, delete the Secret (Flux recreates it) and rerun `apply`.

We chose a dedicated reviewer over the client's-own-JWT mode. In that mode, the eso and cert-manager ServiceAccounts would themselves need `system:auth-delegator`.

| Role | ServiceAccount | Audience | Policy (`openbao/policies/`) | Grants |
|---|---|---|---|---|
| `eso` | `external-secrets/external-secrets` | `openbao` | `eso-homelab-prod` | read `secret/data/k8s/homelab-prod/*`, read/list its metadata |
| `cert-manager` | `cert-manager/cert-manager` | `vault://openbao-internal` | `cert-manager-homelab-prod` | `pki_int/sign/homelab-prod-ingress` only |

- **Bindings.** Each role takes exactly one ServiceAccount name, one namespace and one audience. Tokens last 1h (no renewal past that) and work only from `192.168.50.0/24` (`K8S_CIDRS`), because Cilium masquerades pod traffic to OpenBao to the node's address.
- **What consumers must set.** ESO's ClusterSecretStore (2.3) uses `serviceAccountRef` with `audiences: [openbao]`. cert-manager's ClusterIssuer (2.4) must be named `openbao-internal`, because cert-manager mints `vault://<issuer>` tokens for a ClusterIssuer. The PKI role `homelab-prod-ingress` comes from `pki/openbao-pki.sh apply` (HOMELAB-111).
- **Backend config.** `kubernetes_host` is the control-plane IP, which the API certificate carries. `disable_local_ca_jwt=true`, because OpenBao runs outside the cluster. The issuer isn't set: the TokenReview already proves a JWT came from this cluster. The RKE2 issuer is `https://kubernetes.default.svc.cluster.local`.
- **What `check` proves.** It runs five restricted pods (image `quay.io/openbao/openbao:2.6.5`, pinned by digest) that log in through `https://vault.homelab.internal:8200`.
  - The right ServiceAccount, namespace and audience get a token whose policies are exactly `default` plus the role's own. Its TTL is at most 1h and its capabilities are as in the table above.
  - eso reads `secret/k8s/homelab-prod/canary`; cert-manager can't.
  - These are refused: the default ServiceAccount in the right namespace; the right ServiceAccount name in another namespace; the API-audience token; and each role's ServiceAccount trying the other role.
  - A missing backend also answers `403`, so the refusals count only because the two positive logins succeed in the same run.
  - The pods print only outcomes, never tokens. Each pod revokes its token.
  - `check` deletes the pods. It also deletes any namespaces and ServiceAccounts it created, but leaves ones that already existed (ESO's and cert-manager's, once installed).

### External Secrets Operator check

ESO itself, its `ClusterSecretStore/openbao` and the KV path convention live in homelab-gitops (`infrastructure/*/external-secrets`, README "Secrets"; [HOMELAB-109](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-109)). `openbao/eso-check.sh` tests the whole path (root token; LAN, plain terminal):

- ESO's HelmRelease and the store are Ready, and the store's CA ConfigMap is `pki/homelab-root-ca.crt`.
- A random value written to `secret/k8s/homelab-prod/smoke` syncs into a Secret in a scratch namespace `eso-check`. That Secret has exactly the key `value`, and its hash matches.
- A second random value reaches the Secret within the 15s refresh interval plus 15s slack (`REFRESH`, `SLACK`). The script reports how long it took.
- An `ExternalSecret` for `secret/terraform/canary` goes `Ready=False` (`SecretSyncedError`) and creates no Secret. ESO's controller log must show OpenBao's `403 permission denied` for it. ESO 2.x keeps provider errors out of the status and Events, which say only "could not get secret data from provider", so when an app's secret won't sync, read the log: `kubectl -n external-secrets logs deploy/external-secrets | grep <name>`.
- Values are compared as SHA-256 hashes and never printed. The script deletes the namespace and the smoke path at the end.

### cert-manager check

cert-manager and `ClusterIssuer/openbao-internal` live in homelab-gitops (`infrastructure/*/cert-manager`, README "Certificates"; [HOMELAB-111](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-111)). The issuer signs with `pki_int/sign/homelab-prod-ingress`, so `pki/openbao-pki.sh apply` must have written that role first. `openbao/cert-manager-check.sh` tests the whole path. It needs only kubectl, so it works over Tailscale too:

- cert-manager's HelmRelease and the issuer are Ready, and the issuer's `caBundle` is `pki/homelab-root-ca.crt`.
- In a scratch namespace `cert-manager-check`, a Certificate for `check.prod.homelab.internal` and `*.prod.homelab.internal` (ECDSA P-256, `duration: 1h`, `renewBefore: 58m`) is issued. Its leaf chains to the committed root through the committed intermediate, `tls.crt` carries the intermediate, and the SANs and lifetime are right.
- cert-manager renews it on its own about two minutes later (`RENEW_TIMEOUT`, default 300s). The new revision has a new serial and a new key and chains to the root.
- Certificates for `vault.homelab.internal`, for `grafana.homelab.internal` and with an RSA key all fail at the CertificateRequest with OpenBao's reason, and no Secret is written.
- Only `tls.crt` is read, never a key. The script deletes the namespace at the end.

## OpenTofu

OpenTofu provisions guests only, never hypervisors or cluster membership (Phase 1.1, [HOMELAB-76](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-76)). Each environment in `tofu/environments/` is a root module with its own local state. `versions.tf`, `encryption.tf`, `providers.tf` and `guests.tf` are symlinks to `_shared/`, so one edit covers every environment. Each environment commits its `.terraform.lock.hcl`.

Always run it through the wrapper, from the repo root:

```sh
tofu/tofu.sh passphrase-init                 # once: state passphrase into pass
tofu/tofu.sh homelab-prod init
tofu/tofu.sh homelab-prod plan               # on VLAN 10: logs in with the terraform AppRole
mise run tofu-validate                       # init -backend=false + validate in every environment
```

- **State encryption.** State and saved plans are encrypted with AES-GCM (OpenTofu's native encryption, `enforced`, so it never writes plain text). The key is derived with PBKDF2 from `pass` `homelab/tofu/state-passphrase`, which the wrapper passes as `TF_VAR_state_passphrase`. `passphrase-init` refuses to replace an existing passphrase: that would make the state unreadable.
- **Where state lives.** It stays local: `tofu/environments/<env>/terraform.tfstate`, ignored by Git. This repo is public, so state isn't committed, even encrypted. It's backed up with the workstation, together with the password store; both are needed to read it. It moves to a Garage S3 backend when Garage lands (deferred). If state is lost, the guests keep running and can be imported again.
- **OpenBao.** `plan`, `apply`, `destroy`, `import`, `refresh` and `console` log in with the terraform AppRole: credentials piped from `pass`, the token exported to `tofu` only and revoked when it exits. Logins work from VLAN 10 only (see [OpenBao AppRole auth](#openbao-approle-auth)). The provider doesn't create child tokens (`skip_child_token`).
- **Proxmox.** The endpoint and API token are read from KV `secret/terraform/proxmox` as an **ephemeral** resource, so they're never written to state or plans. See [Proxmox API token](#proxmox-api-token).
- **Guest IDs.** Don't manage or reuse 110/111 (Tailscale) or 120–122 (OpenBao) until they're imported ([HOMELAB-86](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-86)).

### Guests

Every guest OpenTofu creates is listed once, in `tofu/guests.yaml` ([HOMELAB-82](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-82)): node, guest ID, MAC, VLAN, address and size. Both tools read it:

1. **Ansible** (`pve-guest-assets.yaml`, role `pve_guest_assets`) stages what each node's guests need under `/var/lib/vz`. That's the pinned Ubuntu cloud image (`local:import/`, checksum verified), the shared `guest-agent-vendor.yaml`, which installs the guest agent on first boot, and one `<name>-network.yaml` per guest. The network snippet matches the NIC by its MAC and doesn't rename it. Proxmox's own `ipconfig` can't be used: it renames the NIC to `eth0`, which fails on Ubuntu 26.04's first boot and leaves the guest on DHCP (HOMELAB-25). The play also checks that guest IDs, MACs and addresses are unique and that no reserved ID is used. It adds files only.
2. **OpenTofu** (`tofu/environments/<env>/guests.tf`, a link to `_shared/guests.tf`) creates the guests whose `environment` matches the directory name, using `tofu/modules/proxmox-vm`:
   - in pool `tofu`, with the fixed MAC and the VLAN tag (none for VLAN 40);
   - the disk imported from the staged image and grown to size, on `local-lvm`;
   - fixed memory, a serial console, the guest agent enabled;
   - Proxmox-generated user data with your user and key and no password.

   It needs no SSH and no rights beyond the pool-scoped token. Guests get **no tags**: Proxmox checks tag permission on `/vms/<id>` before it adds a new guest to its pool, so a pool-scoped token can't tag at create. Pool `tofu` and the description (which names the environment) mark them instead.

```sh
mise exec -- ansible-playbook ansible/playbooks/pve-guest-assets.yaml --limit pve-04 --diff
tofu/tofu.sh scratch init
tofu/tofu.sh scratch plan
tofu/tofu.sh scratch apply
```

**Containers** (`kind: lxc`, [HOMELAB-128](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-128)) use `tofu/modules/proxmox-lxc` instead: unprivileged, `nesting` only, Proxmox's Ubuntu 26.04 template (staged as `local:vztmpl/`, sha512 pinned in `defaults.lxc_template`), the static address and gateway set by Proxmox, and the admin key for root, the template's only user. A `mount_points` entry is a dataset of its own on the datastore. The memory limit is a ceiling, not a reservation. The module has `prevent_destroy`: recreating a container destroys its mount points.

Guest IDs: 130–139 storage, 140–149 agents, 201–209 homelab-prod, 900–999 scratch. The module refuses 100, 102, 110, 111 and 120–122. MACs are `BC:24:11:F0:` followed by the guest ID's four hex digits. The `scratch` environment is for throwaway guests: destroy them when you're done. A guest that reused a planned address leaves a stale host key, so run `ssh-keygen -R <address>` afterwards.

### Proxmox API token

`tofu/proxmox-token.sh` manages the identity OpenTofu uses on the cluster ([HOMELAB-78](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-78)):

```sh
tofu/proxmox-token.sh status    # read-only: pool, roles, user, ACLs, token
tofu/proxmox-token.sh apply     # plain terminal: root on pve-01 + OpenBao root token
tofu/proxmox-token.sh check     # on VLAN 10: as the terraform AppRole; no root
tofu/proxmox-token.sh rotate    # new token value into KV; the old one stops working
```

**Least privilege by pool.** `tofu@pve` has no password; only its token `tofu@pve!provisioner` (`privsep 0`, so the token has exactly the user's rights) is used. Its rights:

| Path | Role | Privileges |
|---|---|---|
| `/pool/tofu` | `TofuVM` | `VM.Allocate`, `VM.Audit`, `VM.Clone`, `VM.Config.*` (CDROM, CPU, Cloudinit, Disk, HWType, Memory, Network, Options), `VM.GuestAgent.Audit`, `VM.PowerMgmt`, `Pool.Audit` |
| `/storage/local-lvm` | `PVEDatastoreUser` | `Datastore.AllocateSpace`, `Datastore.Audit` |
| `/storage/local` | `TofuRead` | `Datastore.Audit`, `Sys.Audit`; enough to `import-from` the staged cloud image in `local:import/` |
| `/nodes` | `TofuRead` | `Datastore.Audit`, `Sys.Audit` |
| `/sdn/zones/localnetwork/vmbr0` | `PVESDNUser` | `SDN.Audit`, `SDN.Use` (bridge and VLAN tags) |

OpenTofu creates every guest in pool `tofu`. Guests outside it (bgp-01/02, ts-router-01, ts-exit-01, vault-01..03) are invisible to the token, so a bad plan can't touch them. There's no `Sys.Modify`, no download-url and no SSH. Anything that needs more (staging images, snippets) is done by Ansible on the host, as `vault_vm` does.

`apply` is idempotent: it creates what's missing, resets the two custom roles' privileges, and removes any other ACL for `tofu@pve`. It issues the token only if it doesn't exist. The token value goes from `pveum` on pve-01 straight into `bao kv put` on the active OpenBao node over SSH stdin. It stores `endpoint`, `token_id` and `api_token`, and is never shown. If the token exists but KV lost it, `apply` stops and asks for `rotate`, because Proxmox can't show a token's value again.

`check` reads the entry as the terraform AppRole, then calls the API with the token (header on curl's stdin). It requires `/access/permissions` to equal the table above, sees only pool members in `/cluster/resources`, and gets 403 for vault-01's config.

**TLS.** The cluster's own CA is committed as `pki/pve-root-ca.crt` (public, from `/etc/pve/pve-root-ca.pem`; SHA-256 `57:07:08:6D:…:AC:28`). The bpg provider has no CA-file option and uses macOS's trust store, so trust the CA once in the login keychain (it prompts for your password):

```sh
security add-trusted-cert -r trustRoot -p ssl -k ~/Library/Keychains/login.keychain-db pki/pve-root-ca.crt
```

The node certificates carry their IPs as SANs and are valid two years, within macOS's 825-day limit. Don't set `insecure = true`.

## homelab-prod (RKE2)

`playbooks/rke2.yaml` (role `rke2`, Phase 1.8, [HOMELAB-92](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-92)) installs RKE2 on the four homelab-prod VMs: the server on prod-cp-01, then the agents one at a time, then the checks in `rke2-verify.yaml`. Run `vm-baseline.yaml` first. Seed the join token once, then run the play on VLAN 10:

```sh
openbao/kv-seed-random.sh ansible/rke2/homelab-prod token    # plain terminal: root token; never overwrites
openbao/with-approle.sh ansible -- mise exec -- ansible-playbook ansible/playbooks/rke2.yaml
mise exec -- ansible-playbook ansible/playbooks/rke2-verify.yaml   # read-only; no OpenBao
```

- **Version.** `rke2_version` pins the release (v1.36.6+rke2r2, the stable channel; Cilium 1.20.4). The installer comes from the same tag, pinned by checksum, and checks the release tarball itself. A node on another version stops the play: upgrading is maintenance, one node at a time, server first, with `-e rke2_allow_upgrade=true` after an etcd snapshot. Ubuntu 26.04 isn't on RKE2's support matrix yet.
- **Token.** Read from KV `secret/ansible/rke2/homelab-prod` (`token`) with `no_log`, and written only to `/etc/rancher/rke2/config.yaml` (0600, never diffed). It also encrypts the cluster's bootstrap data, so restoring an etcd snapshot needs it: never rotate it in place.
- **CIS profile, on.** Pod Security `restricted` everywhere except `kube-system`, and RKE2's default NetworkPolicies in `kube-system`, `kube-public` and `default`. A namespace that needs more gets a `pod-security.kubernetes.io/enforce` label through GitOps. The role adds the kernel parameters kubelet requires and, on the server, the `etcd` user. Secrets are encrypted in etcd. The audit log is `/var/log/rke2/audit.log`, Metadata level; only RBAC changes log full bodies, never Secrets or ConfigMaps.
- **Cilium.** Installed by RKE2 (`cni: cilium`) with values from `rke2-cilium-config.yaml`, written before the first start. kube-proxy replacement (the API at `192.168.50.30:6443` directly), native routing on VLAN 50, WireGuard between pods on different nodes, Hubble with relay and UI. BGP control plane, with peering and LB pools in homelab-gitops (2.1). No ingress controller: Gateway API instead (below). A values change on a running cluster is a Helm upgrade by helm-controller; `rollOutCiliumPods` and `operator.rollOutPods` then restart the agents one node at a time (`maxUnavailable: 1`), and the role waits for the new release and the rollout before going on.
- **Gateway API ([HOMELAB-113](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-113)).** `rke2_cilium_gateway_api` turns on Cilium's Gateway API support (`gatewayAPI.enabled`); Cilium creates GatewayClass `cilium`. It needs the Gateway API CRDs that Cilium is built against (v1.6.3 for Cilium 1.20), which Flux installs from homelab-gitops `infrastructure/controllers/gateway-api`. On a running cluster the role refuses to turn it on until the seven CRDs Cilium requires exist. On a new cluster Cilium starts before Flux, so the operator starts without them: once Flux's `gateway-api-crds` is Ready, run `kubectl -n kube-system rollout restart deployment/cilium-operator`. Upgrading Cilium means checking the Gateway API version it expects and moving the CRD pin with it. The Gateway itself and its routes live in homelab-gitops.
- **Control plane.** One server, tainted `CriticalAddonsOnly`; workloads run on the three workers. Losing prod-cp-01 stops the API until it's rebuilt from an etcd snapshot. HA control plane isn't in the design. Each node carries `topology.kubernetes.io/zone=<pve host>`, so spreading by zone spreads across hypervisors.
- **Dedicated worker ([HOMELAB-123](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-123)).** prod-w-03 runs only big-mvp (big-mvp ADR 0027 §5). `rke2_dedicated_workload: bigmvp` in its host_vars labels it `workload=bigmvp` and taints it `workload=bigmvp:NoSchedule`. A big-mvp pod needs both the toleration and `nodeSelector: {workload: bigmvp}`. RKE2 applies `node-taint` only when a node registers, so the role writes both into `config.yaml` (for a rebuild) and sets them on the live Node from the server. It then evicts pods on that node that don't tolerate the `workload` taint by name; a blanket `operator: Exists` toleration doesn't count. DaemonSets stay. cilium-operator tolerates every taint, so its values add a node affinity, `workload` DoesNotExist. Removing a dedication is maintenance: delete the label and taint by hand. `rke2-verify.yaml` checks the label and taint and that no other pod runs there. It also checks that a pod which selects the node runs only when it tolerates the taint. Everything else shares prod-w-01 and prod-w-02: about 1.4 CPU and 2 GiB requested across the three workers on 2026-12-18, against 4 CPU and 12 GiB per worker.
- **etcd snapshots.** RKE2's default, set explicitly: `0 */12 * * *`, five kept, in `/var/lib/rancher/rke2/server/db/snapshots`. Copied to nfs-01 hourly: see [Snapshots to nfs-01](#snapshots-to-nfs-01).
- **The API by name.** `prod-cp-01.homelab.internal` has no DNS record yet; agents and Cilium use the IP. The names in `rke2_tls_san` are already on the certificate.

## Workstation access to homelab-prod

`playbooks/kubeconfig.yaml` (role `kubeconfig`, Phase 1.12, [HOMELAB-99](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-99)) reads RKE2's admin kubeconfig from prod-cp-01 and stores it in `pass` as `homelab/kubeconfig/homelab-prod` (JSON), without showing it. It also writes `~/.kube/homelab-prod.yaml`, which holds no secret: the server, the cluster CA certificate, and a user whose credential comes from `kube/pass-credential.sh`. Then it reads the nodes both through that file and through the wrapper, and requires all four, Ready. Needs no OpenBao token; run it on the LAN or over Tailscale.

```sh
mise exec -- ansible-playbook ansible/playbooks/kubeconfig.yaml
export KUBECONFIG=~/.kube/homelab-prod.yaml    # or let Kubie find it: kubie ctx homelab-prod
kubectl get nodes
```

- **Everyday use.** `~/.kube/homelab-prod.yaml` is an ordinary kubeconfig, so `kubectl`, `k9s` and Kubie (which reads `~/.kube/*.yaml`) work as usual. Its user is an [exec credential plugin](https://kubernetes.io/docs/reference/access-authn-authz/authentication/#client-go-credential-plugins): each `kubectl` run calls `kube/pass-credential.sh homelab-prod`, which pipes the client certificate and key from `pass` through `jq` to kubectl. They're never written to disk. gpg-agent caches the passphrase, so the pinentry prompt appears only when the cache is cold. The script refuses to write to a terminal.
- **The plugin's path** is absolute, inside this checkout. After moving the repo, run the play again.
- **The wrapper.** `kube/with-kubeconfig.sh CLUSTER -- COMMAND` puts the whole kubeconfig from `pass` in a 0600 file in a fresh 0700 temporary directory, sets `KUBECONFIG` for that command only, and deletes it on exit. It's for tools that don't run exec plugins.
- **The stored file.** One cluster, context and user, renamed from RKE2's `default` to `homelab-prod` (user `homelab-prod-admin`), with the server rewritten from `127.0.0.1` to `https://192.168.50.30:6443`. That address is on the API certificate. The play writes `pass` only when the entry differs, so reruns change nothing.
- **The credential.** It is the cluster-admin client certificate (`client-admin.crt`, `system:masters`), valid one year. The play prints its expiry and fails within 30 days of it. RKE2 renews it when `rke2-server` restarts within 120 days of expiry; run the play again afterwards. Revoking it means rotating the cluster's client CA; until SSO arrives (Tier 3), treat a leaked copy that way.
- **Remotely.** Turn on **Use Tailscale subnets** and use the same commands: the tailnet routes `192.168.50.30/32` through ts-router-01 and allows only TCP 6443 there. See [Remote management](#remote-management-tailscale).

## Garage (S3 for backups)

`garage-01` is Garage on an unprivileged LXC on pve-07 ([HOMELAB-128](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-128), Phase 1.7b, [ADR-015](https://github.com/DaltonBuilds/homelab-odyssey/blob/main/docs/build/01-adrs.md)). It is the backup target for homelab-prod: CNPG's WAL and base backups (HOMELAB-129) and VolSync's restic repositories (HOMELAB-131). It sits on pve-07, so losing pve-01 (nfs-01) can't take the backups with the data. It's a single node, and pve-07's NVMe mirror is its only redundancy until the off-site copy (1.11c/d).

- **Endpoint:** `https://garage.homelab.internal`, region `garage`, path-style addressing. Caddy terminates TLS with a certificate it gets and renews itself over ACME from `pki_int` (role `garage`, 7 days, http-01 on port 80). Garage's S3, RPC and admin APIs listen on localhost only.
- **Firewall** (nftables in the container): 443 from VLAN 50 (homelab-prod; pods leave through their node's address) and VLAN 10, 80 from the three OpenBao nodes (ACME), SSH from VLANs 10 and 40.
- **Storage:** `/var/lib/garage` is a 500G `local-zfs` mount point, Garage's capacity is 450G. The metadata is sqlite, fsynced and snapshotted by Garage every 6 hours. On pve-07, `homelab-zfs-snapshot-garage.timer` snapshots the dataset every 6 hours and keeps 14 days, so backups deleted through S3 can still be recovered there.
- **Buckets and keys:** one of each per consumer (`garage_buckets` in the role), with read and write on that bucket only. Key IDs are in Git; each secret is at `secret/k8s/homelab-prod/garage/<consumer>` (field `secret_access_key`), where ESO hands it to the cluster and the role reads it to import the key. A key in Garage whose secret differs from OpenBao stops the role. The role never deletes buckets or keys.

Bring-up, once, in this order:

```sh
mise exec -- ansible-playbook ansible/playbooks/pve-guest-assets.yaml --limit pve-07 --diff  # the LXC template
tofu/tofu.sh storage init                                      # the storage environment's new container module
tofu/tofu.sh storage plan && tofu/tofu.sh storage apply        # VLAN 10: creates garage-01 only
# UniFi: add garage.homelab.internal -> 192.168.40.53 (unifi/dns-records.md)
pki/openbao-pki.sh apply                                       # plain terminal, root token: role garage, ACME
openbao/openbao-auth.sh apply                                  # plain terminal, root token: Ansible may read garage keys
openbao/kv-seed-random.sh ansible/garage/rpc rpc_secret        # plain terminal, root token (once each)
openbao/kv-seed-random.sh ansible/garage/admin admin_token
openbao/kv-seed-random.sh k8s/homelab-prod/garage/cnpg secret_access_key
openbao/kv-seed-random.sh k8s/homelab-prod/garage/volsync secret_access_key
openbao/with-approle.sh ansible -- mise exec -- ansible-playbook ansible/playbooks/garage.yaml   # trusts garage-01's host key via pve-07 first
mise exec -- ansible-playbook ansible/playbooks/garage-verify.yaml   # any time; no token
```

`garage-verify.yaml` checks the services, cluster health, each bucket's key and the certificate (Homelab Intermediate, the right name). It then makes an S3 round trip through Caddy: a temporary key puts, gets and deletes an object on bucket `garage-check`, and the key is deleted.

## Snapshots to nfs-01

`playbooks/snapshots.yaml` (role `snapshots`, Phase 1.11 fast-path slice, [HOMELAB-95](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-95)) puts OpenBao Raft snapshots and homelab-prod's etcd snapshots on nfs-01, off their own VMs. Restore runbooks: [OpenBao](https://github.com/DaltonBuilds/homelab-odyssey/blob/main/docs/build/openbao-raft-restore.md), [etcd](https://github.com/DaltonBuilds/homelab-odyssey/blob/main/docs/build/rke2-etcd-restore.md). Garage and the off-site AWS copy are deferred. nfs-01 runs on pve-01, so this covers losing a VM or a disk, not losing pve-01.

```sh
mise exec -- ansible-playbook ansible/playbooks/nfs-server.yaml               # datasets and exports
mise exec -- ansible-playbook ansible/playbooks/vm-baseline.yaml --limit nfs  # 2049/tcp from the vault nodes
openbao/openbao-auth.sh apply                    # plain terminal, root token: snapshot-agent policy and role
openbao/openbao-auth.sh snapshot-credentials     # plain terminal, root token: one secret_id per vault node
mise exec -- ansible-playbook ansible/playbooks/snapshots.yaml                # jobs, a first run, checks
mise exec -- ansible-playbook ansible/playbooks/snapshots-verify.yaml         # read-only, any time
```

- **OpenBao ([HOMELAB-96](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-96)).** `openbao-raft-snapshot.timer` on all three nodes at 02/08/14/20; only the active node acts. It logs in as AppRole `snapshot-agent` (policy: read `sys/storage/raft/snapshot` only; 15-minute tokens), saves the snapshot straight onto nfs-01, and checks the archive against its own `SHA256SUMS` before renaming it to `*.snap`. `bao` 2.6 has no `snapshot inspect`; this is the check it makes. Nothing is written to the node's disk.
- **Credentials.** Each node has its own secret_id in `/etc/openbao/snapshot-approle.json` (root, 0400), bound to that node's address. The job logs in to the node's own address so that binding holds; a login from 127.0.0.1 is refused, and `snapshot-credentials` proves both. They aren't kept in `pass`: rerunning `snapshot-credentials` replaces them and destroys the old ones.
- **etcd ([HOMELAB-97](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-97)).** `rke2-etcd-snapshot-copy.timer` on prod-cp-01 every hour at :20 copies each RKE2 snapshot that nfs-01 lacks and checks the copy. Ages and retention count from the Unix time in the snapshot's name, because over NFSv4.2 nfs-01 drops a client-set mtime (`touch -d` and `cp -p` succeed but don't stick; NFSv4.1 keeps them).
- **On nfs-01.** `/tank/openbao-raft` (from the three vault nodes) and `/tank/etcd-homelab-prod` (from prod-cp-01 only), each with a `.sha256` beside every file. Every client user, root included, is squashed to one numeric owner (64096, 64097) that owns the directory, mode 0700. A snapshot holds every secret: OpenBao's encrypted under the KMS-wrapped root key, Kubernetes' under the key the join token unlocks. Kept 30 days, never fewer than the newest 20 (OpenBao) or 10 (etcd). The pool's ZFS snapshots keep pruned files for another 28 days.
- **Jobs.** Each job mounts its export only while it runs, in the unit's own mount namespace. A failure retries twice, 5 minutes apart, then stays failed in `systemctl status` and the journal. `snapshots-verify.yaml` fails when a timer is off, a last run failed, the newest snapshot is too old (7 h OpenBao, 13 h etcd), or it doesn't match its `.sha256`. On the vault nodes, `rpcbind` (an `nfs-common` dependency NFSv4 doesn't use) is masked.

## GitHub Actions runners

`playbooks/gh-runners.yaml` (role `gh_runner`, [HOMELAB-121](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-121)) runs self-hosted runners for the private `big-mvp` repo on `ci-01` (guest 141, pve-02, VLAN 60, 192.168.60.41, 2 slots) and `ci-02` (guest 142, pve-07, VLAN 60, 192.168.60.42, 3 slots). Public repos keep GitHub's hosted runners: those are free, and a self-hosted runner on a public repo would run fork pull requests on homelab hardware.

```sh
mise exec -- ansible-playbook ansible/playbooks/pve-guest-assets.yaml --limit pve-02 --diff
tofu/tofu.sh agents plan                                                     # adds ci-01 only
tofu/tofu.sh agents apply
mise exec -- ansible-playbook ansible/playbooks/vm-baseline.yaml --limit ci-01 --diff
mise exec -- ansible-playbook ansible/playbooks/gh-runners.yaml --check --diff
mise exec -- ansible-playbook ansible/playbooks/gh-runners.yaml --diff       # installs, registers, verifies
gh variable set CI_RUNNER --body big-mvp -R DaltonBuilds/big-mvp             # big-mvp jobs move to ci-01
```

Adding `ci-02` (pve-07 already has the guest assets and VLAN 60, from agents-01):

```sh
tofu/tofu.sh agents plan                                                     # adds ci-02 only
tofu/tofu.sh agents apply
mise exec -- ansible-playbook ansible/playbooks/vm-baseline.yaml --limit ci-02 --diff
mise exec -- ansible-playbook ansible/playbooks/gh-runners.yaml --check --diff
mise exec -- ansible-playbook ansible/playbooks/gh-runners.yaml --diff       # registers ci-02-1..3
mise exec -- ansible-playbook ansible/playbooks/inference.yaml --check --diff  # gpu-01 allows ci-02's API calls
mise exec -- ansible-playbook ansible/playbooks/inference.yaml --diff
```

Then take ci-01 from 3 slots to 2 (`host_vars/ci-01.yaml`). The play never removes a runner, so by hand, once `ci-01-3` is idle:

```sh
ssh dalton@192.168.60.41 'sudo systemctl disable --now gh-runner@ci-01-3'
gh api -X DELETE repos/DaltonBuilds/big-mvp/actions/runners/$(gh api repos/DaltonBuilds/big-mvp/actions/runners --jq '.runners[] | select(.name=="ci-01-3") | .id')
ssh dalton@192.168.60.41 'sudo rm -rf /opt/actions-runner/ci-01-3'
```

- **Why VMs of their own.** big-mvp's jobs start Postgres as a `services:` container, so each runner needs the Docker socket, and with it root on its host. A ci host holds nothing but the runners' own credentials. They're on VLAN 60 with agents-01, because they run agent-written code, but not on agents-01, which holds the harness's GitHub App and OpenRouter keys. ARC on homelab-prod would need privileged pods under the CIS profile's Pod Security on the prod VLAN.
- **Runners.** `gh_runner_count` services `gh-runner@<host>-N` (3 by default, 2 on ci-01), user `ghrunner` (in the `docker` group), each in `/opt/actions-runner/<host>-N` with the label `big-mvp`. GitHub sends a job to any idle runner with the label, on either host.
- **Sizing.** A slot runs one job, but the jobs are CPU-bound: when three slots shared ci-01's 4 cores, big-mvp's verify took 6 min alone, 10 min beside one other heavy job and 16 min beside two. Add cores, not slots on the same cores. ci-02 is on pve-07 for its faster, free cores; it has 12 GiB so prod-gpu-01 keeps ~22 GiB of pve-07 (see agents-01 in `tofu/guests.yaml`). They're persistent: the tool cache and pulled images stay between jobs, and `actions/checkout` cleans the workspace. The installer is the pinned `gh_runner_version` (SHA256 checked); after that each runner updates itself, as GitHub requires.
- **Registration.** Only a runner without a `.runner` file is registered, with a one-hour token the play mints through the workstation's `gh` (signed in as a big-mvp admin). The token isn't written to the VM or the log. To re-register a runner, remove it under the repo's Settings → Actions → Runners, delete its directory on its host and run the play again. The play never deregisters or deletes a runner, so lowering `gh_runner_count` leaves the extra ones to remove by hand.
- **Disk.** `gh-runner-prune.timer` removes Docker images and build cache unused for 7 days, weekly.
- **Ports.** A service container's published port (Postgres on 5432) bypasses UFW and is reachable from VLAN 60 while a job runs. It holds synthetic test data only.
- **Checks.** After every run the play checks that Docker, `gh` and the prune timer are in place, each runner's service is active, and GitHub lists every runner online with the label.
- **Jobs still on hosted runners.** big-mvp jobs whose `runs-on` is `ubuntu-latest` rather than `${{ vars.CI_RUNNER || 'ubuntu-latest' }}` still use GitHub's minutes.

## Inference server

`playbooks/inference.yaml` (role `inference_host`) runs vLLM's OpenAI-compatible API on `gpu-01` (192.168.40.105, VLAN 40): a bare-metal Supermicro H13SSL-NT with an EPYC 9124, 64 GB of RAM, a 2 TB NVMe and one RTX Pro 6000 Max-Q (96 GB). It is not a Proxmox host and OpenTofu doesn't create it.

**Rebuild.** By hand: Rocky Linux 10 from USB with no disk encryption (an encrypted root waits at the console for its passphrase after every reboot), LVM on xfs with a large `/srv`, static 192.168.40.105, and the admin user `dousley` in `wheel` with the workstation's SSH key (`ssh-copy-id`). Everything after that is the play: run it once, reboot when it stops and asks, run it again.

```sh
mise exec -- ansible-playbook ansible/playbooks/inference-inspect.yaml -K     # read-only; -K: sudo asks for a password
INFERENCE_API_KEY=... mise exec -- ansible-playbook ansible/playbooks/inference.yaml -K --check --diff
INFERENCE_API_KEY=... mise exec -- ansible-playbook ansible/playbooks/inference.yaml -K --diff    # fresh host: stops for a reboot
ssh dousley@192.168.40.105 sudo systemctl reboot
INFERENCE_API_KEY=... mise exec -- ansible-playbook ansible/playbooks/inference.yaml -K --diff
INFERENCE_API_KEY=... mise exec -- ansible-playbook ansible/playbooks/inference.yaml -K -e inference_host_enabled=true
```

- **Serving.** A Quadlet unit (`/etc/containers/systemd/vllm.container` → `vllm.service`) runs the pinned `inference_host_vllm_image` with the GPU through CDI (`nvidia.com/gpu=all`). `nvidia-cdi-refresh` rewrites the spec at boot and after a driver change. SELinux stays enforcing; `container_use_devices` lets the container open the GPU. Weights live in `/srv/models/huggingface`. The model, context length and tool-call parser are role defaults. The first start downloads the weights, so verify waits up to 30 minutes for `/health`.
- **Driver.** NVIDIA's EL10 steps: CRB and EPEL, `kernel-devel` for the running kernel (not `kernel-devel-matched`, which installs a newer kernel without its modules) and `kernel-headers`, the `cuda-rhel10-x86_64` repository, then `nvidia-driver-cuda` and `kmod-nvidia-open-dkms` at `inference_host_driver_version` (compute only, open kernel modules, built by DKMS). nouveau is blacklisted and the initramfs rebuilt. A fresh install stops the play for a reboot; a loaded driver other than the pinned one fails it.
- **Driver lock.** The CUDA repository stays enabled, so the role holds `inference_host_driver_packages` at their installed version with `dnf versionlock`. To upgrade the driver: `dnf versionlock delete` them, upgrade, reboot, rerun the play.
- **Stopped until asked.** Without `-e inference_host_enabled=true` the play installs everything and leaves `vllm` stopped.
- **API key.** `INFERENCE_API_KEY` from the workstation's environment, written to `/etc/vllm/vllm.env` (0600) as `VLLM_API_KEY`. Keep it in OpenBao; empty keeps the key already on the host.
- **Firewall.** firewalld, public zone: SSH from VLAN 40 and VLAN 10 only (Rocky's open `ssh` and `cockpit` services are removed after the narrow rules are in), port 8000 from `inference_host_api_sources`. The container uses host networking, because a published port is DNATed by netavark and could skip the zone's source limits. Clients on another VLAN also need UniFi's inter-VLAN policy to allow them. It isn't routed over Tailscale.
- **Checks.** After every run: `nvidia-persistenced` active, the CDI device listed, the SELinux boolean on, no open `ssh`/`cockpit`, and `nvidia-smi` working inside the vLLM image. With the server enabled, `/health` answers and `/v1/models` lists the served name.
- **The 100 GbE NIC** is installed but not cabled; it's for a future storage server.

## Design references

- [Proxmox baseline](https://github.com/DaltonBuilds/homelab-odyssey/blob/main/docs/build/proxmox-baseline.md)
- [ADR-013](https://github.com/DaltonBuilds/homelab-odyssey/blob/main/docs/build/01-adrs.md)

## Secrets

Credentials stay outside Git. See `.gitignore`. Secrets are supplied at run time, from `pass` on the workstation or from OpenBao.

### Credentials in pass

Phase 0.12 ([HOMELAB-67](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-67)). Only entry names are listed here. Never print an entry's contents.

| Entry | Holds | Read by | Rotate |
|---|---|---|---|
| `homelab/vault/recovery-keys` | JSON: OpenBao root token and the Shamir recovery keys (paper copy in the safe) | `pki/openbao-pki.sh`, `openbao/openbao-auth.sh apply`/`credentials` (`.root_token` only) | Not routinely. A new root token comes from `bao operator generate-root` with the recovery keys; see `openbao-unseal-recovery.md` in homelab-odyssey |
| `homelab/vault/gcp-kms-sa` | GCP service-account key for auto-unseal | `vault_baseline` (only when a node lacks the file) | `gcp/vault-kms.sh`, then `-e vault_baseline_gcp_kms_rotate=true` |
| `homelab/pki/root-ca-key` | Offline root CA private key (encrypted copy in the safe) | `pki/root-ca.sh` | Never. A new root means a new ceremony |
| `homelab/vault/terraform-role-id`, `terraform-secret-id` | AppRole for OpenTofu | OpenTofu runs (Phase 1.1) | `openbao/openbao-auth.sh credentials terraform` |
| `homelab/vault/ansible-role-id`, `ansible-secret-id` | AppRole for Ansible | Ansible runs (Phase 1.2) | `openbao/openbao-auth.sh credentials ansible` |
| `homelab/kubeconfig/homelab-prod` | Admin kubeconfig for homelab-prod, as JSON (Phase 1.12) | `kube/pass-credential.sh` (from `~/.kube/homelab-prod.yaml`), `kube/with-kubeconfig.sh` | `ansible/playbooks/kubeconfig.yaml` re-fetches it from prod-cp-01 |

Tailscale enrollment keys aren't stored. They're single-use and passed as `TS_AUTHKEY` for one run.

**Back up the store.** `~/.password-store` holds the root token and the root CA key as well as the reissuable AppRole credentials. It must be covered by an off-workstation backup. It isn't a git repository, so no `pass git push`; `pass git init` with a private remote is an option, but a remote shows entry names, though never contents. The GPG private key is needed to read any of it, so back that up separately and keep it offline.
