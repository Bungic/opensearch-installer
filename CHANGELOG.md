# Changelog

## 1.0.0 - 2026-05-31

Initial release. Interactive bash installer for OpenSearch + Dashboards on Ubuntu, plus an Ansible playbook that runs the same installer across many nodes.

Tested end-to-end on real Ubuntu 22.04 hosts with OpenSearch 3.6.0: a dev node, a standalone prod node, and a 3-node cluster (formed green, index replication verified across all nodes, a node removed and cleanly rejoined). The 2.x channel was also exercised to a green cluster.

What's in:

- Three install modes: dev (single-node, demo TLS), standalone (single-node, hardened, generated TLS), cluster (run per-node, shared CA).
- Defaults to the latest OpenSearch 3.x. `OPENSEARCH_VERSION` pins an exact version; `OPENSEARCH_REPO_CHANNEL` switches between `3.x` and `2.x`.
- The APT repo GPG key is imported for both the 2021 key (signs 1.x/2.x) and the 2025 key (signs 3.x), so any channel verifies.
- Self-signed cluster CA + per-node certs + an admin cert, all PKCS#8 with proper SAN entries. DNs are CN-only so `nodes_dn` / `admin_dn` match the RFC2253 rendering exactly.
- Bring-your-own TLS path with chain verification (and PKCS#1 to PKCS#8 conversion if needed).
- OS hardening: `vm.max_map_count=262144`, `vm.swappiness=1`, `LimitMEMLOCK=infinity`, `LimitNOFILE=65536`, written as drop-ins that survive package upgrades. `bootstrap.memory_lock: true` in prod.
- JVM heap auto-sized to `min(RAM/2, 31 GB)`.
- Random admin password generation that is guaranteed to meet OpenSearch's complexity rules (upper, lower, digit, special).
- Dashboards co-located on each node, connecting to the local OpenSearch over TLS with the generated CA.
- Non-interactive mode (`OS_NONINTERACTIVE=true` + `OS_*` variables) for unattended installs and CI.
- Ansible playbook (`ansible/`) that ships the installer to every node and, for clusters, generates the CA once and distributes it automatically, so the cluster forms with no manual steps.

Reliability details worked out against real hosts:

- A lone cluster node can't elect a cluster-manager or initialize the security index until its peers join, so the installer waits only for the process to serve TLS (not for HTTP 200) in cluster mode, and explains that the cluster finishes forming as nodes come online.
- The OpenSearch package's demo certificates are removed in prod so the security plugin's "demo certificates found" guard doesn't block startup; dev keeps them and sets `allow_unsafe_democertificates`.
- Dashboards connects to `https://localhost:9200` (in the node cert's SAN), not the bind address, and reads the CA from its own readable copy under `/etc/opensearch-dashboards/`.
- Service start uses `systemctl restart` (not `enable --now`) because the package post-install already started the service with demo config.
- Package installs run with autostart suppressed (`policy-rc.d`) so services don't come up on the demo config before our config and certs are in place.

Permissions / requirements:

- Root (the script enforces this).
- Ubuntu 22.04 or 24.04 (warns on other versions).
- Outbound HTTPS to `artifacts.opensearch.org`.

Not included (documented in the README):

- RHEL / Amazon Linux support.
- Lets Encrypt / reverse proxy for the Dashboards UI.
- S3 snapshot repository wiring.
- Major-version upgrade flow.
