# Installing with Ansible

Same installer, driven across many nodes from your laptop. Ansible handles the
parts that are tedious by hand: copying the installer to each node and, for
clusters, generating the CA once and distributing it before the nodes start.

Under the hood it runs the exact same `install.sh` in non-interactive mode, so
the result is identical to the manual path.

## Requirements

- Ansible on your machine (`pipx install ansible` or `apt install ansible`).
- SSH access to each target node as a user with `sudo`.
- Targets running Ubuntu 22.04 or 24.04.

## Three steps

```bash
cd ansible

# 1. Tell it WHERE
cp inventory.example.ini inventory.ini
$EDITOR inventory.ini          # list your nodes + their IPs

# 2. Tell it WHAT
cp group_vars/all.yml.example group_vars/all.yml
$EDITOR group_vars/all.yml     # mode, cluster name, version, admin password

# 3. Go
ansible-playbook -i inventory.ini site.yml
```

That's it. For a cluster, the first node bootstraps the CA, Ansible copies it to
the others, and every node comes up with the full `nodes_dn` allowlist so the
cluster forms on its own.

## Examples

**Single dev node.** Inventory with one host, and in `group_vars/all.yml`:

```yaml
os_mode: dev
```

**One hardened production node.**

```yaml
os_mode: prod
os_topology: standalone
os_tls_mode: generate
os_admin_password: "S3cure!Pass2026"
```

**Three-node cluster on the latest 3.x.** List three hosts in the inventory,
and:

```yaml
os_mode: prod
os_topology: cluster
os_node_role: both
os_cluster_name: mycluster
os_tls_mode: generate
os_admin_password: "S3cure!Pass2026"
opensearch_version: latest
opensearch_repo_channel: "3.x"
```

## Pinning a version

`opensearch_version: latest` follows the newest release in the channel. For a
reproducible install, pin it:

```yaml
opensearch_version: "3.4.0"
opensearch_repo_channel: "3.x"
```

To install the previous major instead:

```yaml
opensearch_repo_channel: "2.x"
opensearch_version: "2.19.5"
```

## Protect the admin password

Don't leave `os_admin_password` in plaintext for anything real. Encrypt it:

```bash
ansible-vault encrypt_string 'S3cure!Pass2026' --name os_admin_password
```

Paste the output into `group_vars/all.yml` and run the playbook with
`--ask-vault-pass`.

## After it runs

Check cluster health from any node:

```bash
ssh ubuntu@<node> "curl -k -u admin:'<password>' https://localhost:9200/_cluster/health?pretty"
```

You want `"status": "green"` and `number_of_nodes` equal to your node count.

## What it does NOT do

The same limitations as the bash installer apply: Ubuntu only, no S3 snapshot
wiring, no Lets Encrypt for Dashboards, no major-version upgrade path. See the
top-level README for the full list. The CA private key is briefly copied to the
controller under `/tmp/opensearch-ca` during a cluster run and removed at the
end; run from a trusted machine.
