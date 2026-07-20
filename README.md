# opensearch-installer

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE) ![Bash](https://img.shields.io/badge/Bash-4EAA25?logo=gnubash&logoColor=white) ![OpenSearch](https://img.shields.io/badge/OpenSearch-005EB8?logo=opensearch&logoColor=white)

Install OpenSearch + OpenSearch Dashboards on Ubuntu by answering a few
questions. One script, three modes:

- **dev**: single node on your laptop or a test box. Up in a couple of minutes.
- **standalone**: one hardened production node with real TLS.
- **cluster**: a real multi-node cluster with shared TLS, run the script on each node.

Defaults to the latest OpenSearch 3.x. Tested end-to-end on Ubuntu 22.04 with
OpenSearch 3.6.0 (dev, standalone, and a 3-node cluster).

Prefer Ansible? See [`ansible/`](ansible/). It drives this same script across
all your nodes from one command.

## Quick start

```bash
git clone https://github.com/Bungic/opensearch-installer
cd opensearch-installer
sudo ./install.sh
```

Answer the prompts. At the end it prints the URL, the username (`admin`), and
the password. Done.

For a dev box that's the whole story: pick `d`, press enter through the rest,
and you have OpenSearch on `https://localhost:9200` and Dashboards on
`http://localhost:5601`.

## What it asks

The first question is always dev or prod. After that it depends:

```
Setup mode?  d (dev) / p (prod)

  dev  ->  JVM heap? (enter = auto)
           bind address? (enter = 127.0.0.1)
           admin password? (enter = random, printed at the end)

  prod ->  standalone or cluster?
           (cluster) this node's role: master / data / both
           (cluster) cluster name, this node's name + IP,
                     the full node list, the seed hosts
           TLS: generate (self-signed, made for you) or bring-your-own
           JVM heap / bind address / admin password (same as dev)
```

Press enter on anything to take the sensible default. The script refuses to
start if a required answer is missing, so you can't half-configure a node.

## Choosing the version

By default you get the newest OpenSearch 3.x. To change that, set an environment
variable before running:

```bash
# Pin an exact version (reproducible installs)
sudo OPENSEARCH_VERSION=3.4.0 ./install.sh

# Install the previous major series instead
sudo OPENSEARCH_REPO_CHANNEL=2.x ./install.sh

# Pin an exact 2.x version
sudo OPENSEARCH_REPO_CHANNEL=2.x OPENSEARCH_VERSION=2.19.5 ./install.sh
```

`latest` (the default) tracks the newest release in the channel. Pin a version
for production so re-running months later installs the same thing.

## Building a cluster, step by step

Run the script on each node. The first node creates the cluster's certificate
authority (CA); you copy that CA to the other nodes before running there, so
they all trust each other.

Say you have three nodes at `10.0.0.5`, `10.0.0.6`, `10.0.0.7`:

**Node 1 (10.0.0.5):**

```bash
sudo ./install.sh
# prod -> cluster -> both
# cluster name : mycluster
# node name    : os-1
# node IP      : 10.0.0.5
# all nodes    : os-1,os-2,os-3
# masters      : os-1,os-2,os-3
# seed hosts   : 10.0.0.5,10.0.0.6,10.0.0.7
# TLS          : generate
```

When it finishes it tells you the node is up and waiting for its peers. That's
expected. Now copy the CA to node 2:

```bash
sudo scp /etc/opensearch/certs/ca.pem /etc/opensearch/certs/ca.key \
    ubuntu@10.0.0.6:/tmp/
```

**Node 2 (10.0.0.6)**, put the CA in place first, then install:

```bash
sudo mkdir -p /etc/opensearch/certs
sudo mv /tmp/ca.pem /tmp/ca.key /etc/opensearch/certs/
sudo ./install.sh
# same answers, but:
#   node name : os-2
#   node IP   : 10.0.0.6
#   (all nodes / masters / seed hosts: the SAME lists as node 1)
#   TLS       : generate  (it sees the CA you copied and reuses it)
```

**Node 3 (10.0.0.7):** same as node 2 with `os-3` / `10.0.0.7`.

Once all three are up, check from any node:

```bash
curl -k -u admin:'<password>' https://localhost:9200/_cluster/health?pretty
```

You want `"status": "green"` and `"number_of_nodes": 3`.

> The two manual steps on each extra node (copying the CA, and `mkdir` before
> install) are exactly what the Ansible playbook automates. If you have more
> than a couple of nodes, use [`ansible/`](ansible/).

## Environment variables

Set any of these before running to override a prompt or a default.

| Variable | Default | Notes |
|---|---|---|
| `OPENSEARCH_VERSION` | `latest` | Pin a version, e.g. `3.4.0`. |
| `OPENSEARCH_REPO_CHANNEL` | `3.x` | `3.x` (current) or `2.x` (previous major). |
| `INSTALL_DASHBOARDS` | `true` | `false` to skip Dashboards on this node. |

For unattended installs (this is what Ansible uses), set `OS_NONINTERACTIVE=true`
and provide every answer via `OS_*` variables. See the table in
[`ansible/site.yml`](ansible/site.yml) for the full list.

## What you get on each node

- OpenSearch with the security plugin on: TLS everywhere, `admin` user, auth required.
- Generated TLS in prod: a CA, a node certificate with the right SAN entries, and an admin certificate for `securityadmin`, all in `/etc/opensearch/certs/`.
- OpenSearch Dashboards, talking to the local node over TLS.
- OS tuning the bootstrap checks demand: `vm.max_map_count=262144`, locked memory, raised file-descriptor limits.
- JVM heap auto-sized to half your RAM (capped at 31 GB), in a systemd drop-in that survives package upgrades.

## Good to know

- **Cost of clustering by hand:** the CA's private key (`ca.key`) gets copied between nodes. That's normal for a self-signed cluster, but treat it like a secret. The Ansible path copies it through your controller and deletes it afterward.
- **Cluster bootstrap looks like it's "waiting":** the first node can't form a cluster alone, so it sits there until the others join. The script tells you this; it isn't an error.
- **Dashboards on first boot** takes a minute or two to optimize its bundles before it answers on `:5601`.

## What it does not do (yet)

- Ubuntu only. RHEL / Amazon Linux would need a separate package path.
- No automatic Lets Encrypt / reverse proxy for the Dashboards UI. Put Caddy or Traefik in front of `:5601` for public TLS.
- No S3 snapshot repository wiring.
- No major-version upgrade flow. This installs; it doesn't roll 2.x → 3.x.
- The default Dashboards service account keeps its demo password. Rotate it for a serious deployment.

## How it's built

`install.sh` is the entry point and asks the questions. The work is split into
small, testable pieces:

```
install.sh              the prompts + orchestration
lib/common.sh           logging, OS detection, helpers
lib/prereqs.sh          sysctl, ulimits, systemd drop-in, JVM heap
lib/tls.sh              the CA + per-node + admin certificate generator
lib/opensearch.sh       apt install, config rendering, service start
lib/dashboards.sh       same for Dashboards
templates/              the opensearch.yml / dashboards.yml templates
ansible/                run all of the above across N nodes from one command
```

## License

MIT. See [LICENSE](LICENSE).

---

Part of my cloud-engineering portfolio → **[frkangungor.com](https://frkangungor.com)**
