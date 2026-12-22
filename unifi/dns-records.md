# UniFi local DNS records

The `homelab.internal` records on the UniFi gateway (HOMELAB-105, ADR-014). UniFi serves
them to every VLAN on its own gateway address (`.1`), and to tailnet clients through split
DNS (see the README's Tailscale section). They're entered by hand in the Network app under
the DNS records list (Host (A) type, TTL Auto). **This file is the source of truth:** change
it in the same pull request as any record you add, change or delete there.

| Name | Type | Address | Why |
|---|---|---|---|
| `pve-01.homelab.internal` | A | `192.168.40.50` | Proxmox hosts |
| `pve-02.homelab.internal` | A | `192.168.40.55` | |
| `pve-03.homelab.internal` | A | `192.168.40.58` | |
| `pve-04.homelab.internal` | A | `192.168.40.59` | |
| `pve-05.homelab.internal` | A | `192.168.40.64` | |
| `pve-06.homelab.internal` | A | `192.168.40.65` | |
| `pve-07.homelab.internal` | A | `192.168.40.66` | |
| `vault.homelab.internal` | A | `192.168.40.20` | OpenBao cluster name: API, and the AIA/CRL/OCSP URLs in every `pki_int` certificate. Three records; UniFi rotates their order |
| `vault.homelab.internal` | A | `192.168.40.21` | |
| `vault.homelab.internal` | A | `192.168.40.22` | |
| `vault-01.homelab.internal` | A | `192.168.40.20` | OpenBao nodes; listener certificate names |
| `vault-02.homelab.internal` | A | `192.168.40.21` | |
| `vault-03.homelab.internal` | A | `192.168.40.22` | |
| `garage.homelab.internal` | A | `192.168.40.53` | Garage S3 on garage-01 (HOMELAB-128), TLS from Caddy. Also the ACME http-01 name: OpenBao resolves it to fetch the challenge |
| `gpu-01.homelab.internal` | A | `192.168.40.105` | Bare-metal inference server: vLLM's OpenAI-compatible API on 8000 |
| `*.prod.homelab.internal` | A | `192.168.50.240` | homelab-prod apps through the Gateway (2.6). `.240` is held out of the general LB pool for it (homelab-gitops `infrastructure/configs/cilium-lb/`) |

UniFi's wildcard also matches deeper names (`a.b.prod.homelab.internal`), unlike a
standard DNS wildcard. An exact record wins over the wildcard.
