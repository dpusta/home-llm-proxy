# home-llm-proxy

Zero-open-ports, end-to-end TLS remote access to a home LLM inference server (Strata, vLLM, llama.cpp, etc.) over an Oracle Cloud Always Free hop, with GitOps `/32` IP allowlisting applied automatically via GitHub Actions and Terraform.

```
laptop (OpenCode)
  │  1. checks current public IPv4 -> PR -> merge -> GHA terraform apply (OCI /32 allowlist)
  │  2. HTTPS :18020 (API key auth)
  ▼
OCI Always Free VM (llm.example.com)
  │  • OCI SecurityList: :18020 allowed only from allowlisted /32s; :22 allowed only from home server
  │  • Never terminates TLS — only forwards encrypted TCP bytes over reverse SSH
  │  • Route 53 DDNS + Let's Encrypt DNS-01 (no inbound 80/443)
  ▼  ssh -R 0.0.0.0:18020:127.0.0.1:18020 (initiated outbound from home)
Home GPU box (behind CGNAT / home router, zero inbound ports)
  │  • Pulls Let's Encrypt cert from OCI hop every 12h
  │  • Local nginx terminates TLS on 127.0.0.1:18020
  ▼  plain HTTP on loopback
Inference engine (127.0.0.1:8080)
```

## Why this layout

- **No open ports on your home router.** The GPU box initiates an outbound `autossh` reverse tunnel to the OCI VM. Works behind CGNAT and dynamic ISP IPs.
- **End-to-end TLS to the home box.** Certbot runs DNS-01 on the OCI VM (so ports 80/443 never open), and the home box pulls the cert over SSH and terminates TLS locally in nginx. Prompts and completions stay encrypted across the cloud hop.
- **Strict `/32` firewall at the cloud edge.** Clients only get TCP `:18020` opened for their current IPv4 — not `:22`. Only the home server gets `:22` for its reverse tunnel and cert sync.
- **Zero-friction roaming clients.** Launching OpenCode through `scripts/opencode-proxy.sh` checks your current public IPv4 against `ips.auto.tfvars` on `origin/main`. If unchanged, OpenCode starts in ~1s. If you moved networks, it commits the new IP on a branch, opens and squash-merges the PR, waits for GitHub Actions to run `terraform apply`, and then launches OpenCode.
- **No third-party tunnel control plane in the data path.** Just SSH, nginx, OCI Always Free, Route 53, and GitHub Actions.

## Prerequisites

- An OCI Always Free account with a VCN, public subnet, and an Object Storage bucket for Terraform state.
- A domain hosted in AWS Route 53 (used for DDNS and Let's Encrypt DNS-01).
- A **private** fork/clone of this repository (recommended, because `ips.auto.tfvars` and PR history record your public IPs).
- `git`, `gh` (authenticated via `gh auth login`), and `python3` on clients and the home server; `autossh` and `nginx` on the home server.

## 1. GitHub repository secrets and variables

In your private fork, configure **Secrets** (`Settings → Secrets and variables → Actions → Secrets`):

| Secret | Purpose |
|---|---|
| `OCI_USER_OCID` | OCI API user OCID |
| `OCI_TENANCY_OCID` | OCI tenancy OCID |
| `OCI_FINGERPRINT` | OCI API key fingerprint |
| `OCI_API_KEY` | OCI API private key (PEM) |
| `OCI_INSTANCE_PRIV_KEY` | SSH private key for the proxy VM (OpenSSH or PKCS#8) |
| `OCI_INSTANCE_PUB_KEY` | Matching SSH public key injected via cloud-init |
| `AWS_ACCESS_KEY_ID` | Scoped IAM key for Route 53 DDNS + ACME DNS-01 |
| `AWS_SECRET_ACCESS_KEY` | Matching IAM secret |

Configure **Variables** (`Settings → Secrets and variables → Actions → Variables`):

| Variable | Example |
|---|---|
| `OCI_REGION` | `eu-frankfurt-1` |
| `OCI_COMPARTMENT_OCID` | Optional; defaults to `OCI_TENANCY_OCID` |
| `OCI_VCN_OCID` | `ocid1.vcn.oc1...` |
| `OCI_SUBNET_OCID` | `ocid1.subnet.oc1...` |
| `OCI_SECURITY_LIST_OCID` | Optional; defaults to the Terraform-managed security list output |
| `OCI_STATE_NAMESPACE` | Your OCI Object Storage namespace |
| `OCI_STATE_BUCKET` | Bucket holding `home-llm-proxy/terraform.tfstate` |
| `PROXY_HOST` | `llm.example.com` |
| `HOSTED_ZONE_NAME` | `example.com` |
| `CERTBOT_EMAIL` | Optional Let's Encrypt contact email |

Minimal IAM policy for the Route 53 user (replace `<ZONE_ID>` with your hosted zone ID):

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": "route53:ListHostedZonesByName",
      "Resource": "*"
    },
    {
      "Effect": "Allow",
      "Action": [
        "route53:ChangeResourceRecordSets",
        "route53:ListResourceRecordSets"
      ],
      "Resource": "arn:aws:route53:::hostedzone/<ZONE_ID>"
    }
  ]
}
```

Push to `main` (or trigger `terraform.yml` via `workflow_dispatch`) to provision the OCI VM, push Route 53 creds over a temporary runner-only `/32` SSH rule (removed on `EXIT`), start the DDNS timer, and issue the first Let's Encrypt cert.

> **Adopting an existing VCN security list:** If your subnet already uses the VCN's default security list, import it once with `terraform import oci_core_security_list.public <security_list_ocid>` and push state via `./scripts/state-push.sh`. Otherwise, attach the newly created `home-llm-proxy-public` security list to your public subnet.

## 2. Home inference server setup

Keep your inference engine bound to loopback (`127.0.0.1:8080`) with an API key enabled. Clone your private repo on the GPU box, place the instance SSH private key on disk (chmod `600`), and install the systemd units:

```bash
sudo apt-get install -y autossh nginx   # or pacman -S autossh nginx
sudo ./scripts/install-server.sh
sudo $EDITOR /etc/home-llm-proxy/server.env   # set PROXY_HOST and SSH_IDENTITY
sudo systemctl restart home-llm-proxy.service home-llm-pull-cert.service home-llm-tls.service
```

What runs on the home box:
- `home-llm-proxy.service` (`scripts/server-agent.sh`): resolves `PROXY_HOST` via DoH, maintains the `autossh` reverse tunnel (`-R 0.0.0.0:18020:127.0.0.1:18020`), and every 5 minutes checks the home box's public IPv4 against `server` in `origin/main:ips.auto.tfvars`. If your ISP rotates your IP, it automatically opens/merges an allowlist PR and resets the tunnel.
- `home-llm-pull-cert.timer` (`scripts/pull-cert.sh`): pulls `/home/ubuntu/.home-llm-tls/{fullchain,privkey}.pem` from the OCI hop every 12 hours and sends `SIGHUP` to nginx on renewal.
- `home-llm-tls.service` (`nginx/home-llm-tls.conf`): terminates TLS on `127.0.0.1:18020` and proxies SSE-friendly HTTP to `127.0.0.1:8080`.

## 3. Client setup (auto-allowlist on OpenCode launch)

Clone your private repo on your laptop (with `gh auth login` configured) and point OpenCode at `https://llm.example.com:18020/v1` (see [`examples/opencode.json`](examples/opencode.json)).

Add a shell alias so running OpenCode automatically syncs your current IPv4:

```bash
alias oc='HOME_LLM_CLIENT=laptop /path/to/home-llm-proxy/scripts/opencode-proxy.sh'
```

Or manage entries manually:

```bash
./scripts/update-ip.sh server                # home inference host (:22 + :18020)
./scripts/update-ip.sh laptop                # remote client (:18020 only)
./scripts/update-ip.sh laptop 203.0.113.10   # explicit IPv4
./scripts/opencode-proxy.sh --check-only     # sync + wait for GHA apply without launching
```

`update-ip.sh` works inside a throwaway git worktree so it never touches your active checkout, and exits `2` immediately when `origin/main` already holds your current IP.

## Security notes

- **Keep your working fork private.** `ips.auto.tfvars` and PR titles record your real client and home IPv4 addresses.
- **Always enable API-key auth on your inference engine.** The `/32` security list stops drive-by scanners and credential stuffing, especially useful on shared NAT networks (cafes, mobile hotspots), while your API key protects against neighbors behind the same NAT IP.
- **This secures ingress to your GPU, not egress from your agent.** If you run agentic models locally, combine this with outbound egress controls around the agent itself — client-side URL deny rules (like the starter block in `examples/opencode.json`) catch direct `webfetch` calls, but an agent with shell or code-execution tools needs OS/network-level egress filtering to be genuinely contained.

## License

MIT
