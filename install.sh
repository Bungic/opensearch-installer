#!/usr/bin/env bash
#
# opensearch-installer
#
# Interactive installer for OpenSearch + OpenSearch Dashboards on Ubuntu.
# Asks 4-7 questions and produces a working node: dev single-node, prod
# standalone, or one node of a prod cluster.
#
# Tested on Ubuntu 22.04 LTS and 24.04 LTS.
#
# Run with sudo. The script enforces this.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${SCRIPT_DIR}/lib"
TEMPLATES_DIR="${SCRIPT_DIR}/templates"

# shellcheck source=lib/common.sh
source "${LIB_DIR}/common.sh"
# shellcheck source=lib/prereqs.sh
source "${LIB_DIR}/prereqs.sh"
# shellcheck source=lib/tls.sh
source "${LIB_DIR}/tls.sh"
# shellcheck source=lib/opensearch.sh
source "${LIB_DIR}/opensearch.sh"
# shellcheck source=lib/dashboards.sh
source "${LIB_DIR}/dashboards.sh"


# ---- defaults (override via env before running) -----------------------------
OPENSEARCH_VERSION="${OPENSEARCH_VERSION:-latest}"  # "latest" or pinned e.g. 3.1.0
OPENSEARCH_REPO_CHANNEL="${OPENSEARCH_REPO_CHANNEL:-3.x}"
INSTALL_DASHBOARDS="${INSTALL_DASHBOARDS:-true}"
CONFIG_DIR="/etc/opensearch"
DASHBOARDS_CONFIG_DIR="/etc/opensearch-dashboards"
CERTS_DIR="${CONFIG_DIR}/certs"


# ---- session state ----------------------------------------------------------
# Filled in by the prompts below, then consumed by the install routines.
MODE=""                  # dev | prod
TOPOLOGY=""              # standalone | cluster (prod only)
NODE_ROLE=""             # master | data | both (cluster only)
CLUSTER_NAME=""
NODE_NAME=""
NODE_IP=""
SEED_HOSTS=""            # comma-separated, cluster only
INITIAL_MASTERS=""       # comma-separated node names, cluster only
ALL_NODE_NAMES=""        # comma-separated ALL node names, cluster only (drives nodes_dn)
TLS_MODE=""              # demo | byo | generate
TLS_CERT_PATH=""         # byo only
TLS_KEY_PATH=""          # byo only
TLS_CA_PATH=""           # byo only
JVM_HEAP_MB=""
ADMIN_PASSWORD=""
BIND_ADDR=""


# ---- prompt helpers ---------------------------------------------------------

print_header() {
    echo ""
    echo "  OpenSearch installer"
    echo "  ===================="
    echo ""
}


prompt_mode() {
    local choice
    echo "Setup mode?"
    echo "  [d] Dev  - single node, OpenSearch + Dashboards on this host, demo TLS"
    echo "  [p] Prod - hardened install, single node or HA cluster, generated TLS"
    read -rp "> " choice
    case "${choice,,}" in
        d|dev)   MODE="dev" ;;
        p|prod)  MODE="prod" ;;
        *) die "Choose 'd' or 'p'." ;;
    esac
    log_info "mode=${MODE}"
}


prompt_topology() {
    local choice
    echo ""
    echo "Topology?"
    echo "  [s] Standalone - one hardened node, no clustering"
    echo "  [c] Cluster    - 3+ nodes (run this script on each node)"
    read -rp "> " choice
    case "${choice,,}" in
        s|standalone) TOPOLOGY="standalone" ;;
        c|cluster)    TOPOLOGY="cluster" ;;
        *) die "Choose 's' or 'c'." ;;
    esac
    log_info "topology=${TOPOLOGY}"
}


prompt_node_role() {
    local choice
    echo ""
    echo "This node's role?"
    echo "  [m] master-only - lightweight, dedicated, need >=3 in the cluster"
    echo "  [d] data-only   - stores indices, never elected master"
    echo "  [b] both        - good for small (3-5 node) clusters"
    read -rp "> " choice
    case "${choice,,}" in
        m|master) NODE_ROLE="master" ;;
        d|data)   NODE_ROLE="data" ;;
        b|both)   NODE_ROLE="both" ;;
        *) die "Choose 'm', 'd' or 'b'." ;;
    esac
    log_info "node_role=${NODE_ROLE}"
}


prompt_cluster_identity() {
    local default_name default_ip
    default_name="opensearch-prod"
    default_ip="$(detect_primary_ip)"

    echo ""
    read -rp "Cluster name? [${default_name}] " CLUSTER_NAME
    CLUSTER_NAME="${CLUSTER_NAME:-${default_name}}"

    read -rp "This node's name? [${HOSTNAME}] " NODE_NAME
    NODE_NAME="${NODE_NAME:-${HOSTNAME}}"

    read -rp "This node's bind IP for cluster comms? [${default_ip}] " NODE_IP
    NODE_IP="${NODE_IP:-${default_ip}}"

    echo ""
    echo "List ALL node names in the cluster (comma-separated), including this"
    echo "one. This drives the transport TLS allowlist (nodes_dn), so it must"
    echo "cover every node: masters AND data nodes. Example: os-a,os-b,os-c"
    read -rp "> " ALL_NODE_NAMES
    [[ -z "${ALL_NODE_NAMES}" ]] && die "Node name list cannot be empty."

    echo ""
    echo "List the initial master-eligible node names (comma-separated)."
    echo "For a small all-roles cluster this is the same list. Example: os-a,os-b,os-c"
    read -rp "> " INITIAL_MASTERS
    [[ -z "${INITIAL_MASTERS}" ]] && die "Initial master list cannot be empty."

    echo ""
    echo "List ALL seed hosts (comma-separated IPs or hostnames),"
    echo "including this one. Example: 10.0.0.5,10.0.0.6,10.0.0.7"
    read -rp "> " SEED_HOSTS
    [[ -z "${SEED_HOSTS}" ]] && die "Seed hosts cannot be empty."

    log_info "cluster=${CLUSTER_NAME} node=${NODE_NAME} ip=${NODE_IP} all_nodes=${ALL_NODE_NAMES}"
}


prompt_tls() {
    local choice
    echo ""
    echo "TLS materials?"
    echo "  [g] Generate self-signed cluster CA + per-node certs in ${CERTS_DIR}"
    echo "      (copy ca.pem and ca.key to other nodes before running there)"
    echo "  [b] Bring your own (paths to .pem files)"
    read -rp "> " choice
    case "${choice,,}" in
        g|gen|generate) TLS_MODE="generate" ;;
        b|byo|bring)    TLS_MODE="byo" ;;
        *) die "Choose 'g' or 'b'." ;;
    esac

    if [[ "${TLS_MODE}" == "byo" ]]; then
        read -rp "Path to CA cert (.pem)? " TLS_CA_PATH
        read -rp "Path to node cert (.pem)? " TLS_CERT_PATH
        read -rp "Path to node key (.pem)? " TLS_KEY_PATH
        for path in "${TLS_CA_PATH}" "${TLS_CERT_PATH}" "${TLS_KEY_PATH}"; do
            [[ -f "${path}" ]] || die "TLS file not found: ${path}"
        done
    fi
    log_info "tls=${TLS_MODE}"
}


prompt_resources() {
    local default_heap default_bind
    default_heap="$(compute_recommended_heap_mb)"
    default_bind="$( [[ "${MODE}" == "dev" ]] && echo "127.0.0.1" || echo "0.0.0.0" )"

    echo ""
    read -rp "JVM heap MB? [auto: ${default_heap}] " JVM_HEAP_MB
    JVM_HEAP_MB="${JVM_HEAP_MB:-${default_heap}}"

    read -rp "Bind address for HTTP/REST? [${default_bind}] " BIND_ADDR
    BIND_ADDR="${BIND_ADDR:-${default_bind}}"

    echo ""
    read -rsp "Admin password? [press enter for random] " ADMIN_PASSWORD
    echo ""
    if [[ -z "${ADMIN_PASSWORD}" ]]; then
        ADMIN_PASSWORD="$(generate_password)"
        log_info "Generated random admin password (will be printed at the end)."
    fi
}


# ---- orchestration ---------------------------------------------------------

run_dev() {
    log_info "Starting dev install..."
    TLS_MODE="demo"
    apply_os_hardening "dev"
    install_opensearch_package
    write_opensearch_config_dev
    setup_jvm_heap
    enable_demo_certificates
    bootstrap_admin_password
    start_and_wait_opensearch green
    if [[ "${INSTALL_DASHBOARDS}" == "true" ]]; then
        install_dashboards_package
        write_dashboards_config_dev
        start_and_wait_dashboards
    fi
    print_dev_credentials
}


run_prod_standalone() {
    log_info "Starting prod standalone install..."
    apply_os_hardening "prod"
    install_opensearch_package
    setup_jvm_heap
    if [[ "${TLS_MODE}" == "generate" ]]; then
        generate_cluster_ca
        generate_node_cert "${NODE_NAME}" "${NODE_IP}"
        generate_admin_cert
    else
        install_byo_certs
    fi
    write_opensearch_config_standalone
    remove_demo_certificates
    bootstrap_admin_password
    start_and_wait_opensearch green
    if [[ "${INSTALL_DASHBOARDS}" == "true" ]]; then
        install_dashboards_package
        write_dashboards_config_prod
        start_and_wait_dashboards
    fi
    print_prod_credentials
}


run_prod_cluster() {
    log_info "Starting prod cluster install for role=${NODE_ROLE}..."
    apply_os_hardening "prod"
    install_opensearch_package
    setup_jvm_heap
    if [[ "${TLS_MODE}" == "generate" ]]; then
        # If ca.key is already in CERTS_DIR we treat this as "subsequent node"
        # and just generate a node cert signed by the existing CA. Otherwise
        # we bootstrap a fresh CA.
        if [[ -f "${CERTS_DIR}/ca.key" ]]; then
            log_info "Existing CA detected at ${CERTS_DIR}/ca.key. Signing node cert against it."
        else
            log_info "No CA present. Bootstrapping a new cluster CA on this node."
            generate_cluster_ca
        fi
        generate_node_cert "${NODE_NAME}" "${NODE_IP}"
        generate_admin_cert
    else
        install_byo_certs
    fi
    write_opensearch_config_cluster
    remove_demo_certificates
    bootstrap_admin_password
    start_and_wait_opensearch forming
    if [[ "${INSTALL_DASHBOARDS}" == "true" ]]; then
        install_dashboards_package
        write_dashboards_config_prod
        start_and_wait_dashboards
    fi
    print_cluster_next_steps
}


# ---- non-interactive mode -------------------------------------------------
# When OS_NONINTERACTIVE=true, every answer comes from OS_* environment
# variables instead of prompts. This is what the Ansible playbook (and CI)
# drive. The variable names mirror the prompts one-for-one.

resolve_noninteractive() {
    MODE="${OS_MODE:?OS_MODE is required (dev|prod)}"
    JVM_HEAP_MB="${OS_JVM_HEAP_MB:-$(compute_recommended_heap_mb)}"
    ADMIN_PASSWORD="${OS_ADMIN_PASSWORD:-$(generate_password)}"

    if [[ "${MODE}" == "dev" ]]; then
        CLUSTER_NAME="opensearch-dev"
        NODE_NAME="${OS_NODE_NAME:-${HOSTNAME}}"
        BIND_ADDR="${OS_BIND_ADDR:-127.0.0.1}"
        return
    fi

    # prod
    BIND_ADDR="${OS_BIND_ADDR:-0.0.0.0}"
    TLS_MODE="${OS_TLS_MODE:?OS_TLS_MODE is required for prod (generate|byo)}"
    if [[ "${TLS_MODE}" == "byo" ]]; then
        TLS_CA_PATH="${OS_TLS_CA_PATH:?OS_TLS_CA_PATH required for byo}"
        TLS_CERT_PATH="${OS_TLS_CERT_PATH:?OS_TLS_CERT_PATH required for byo}"
        TLS_KEY_PATH="${OS_TLS_KEY_PATH:?OS_TLS_KEY_PATH required for byo}"
    fi

    TOPOLOGY="${OS_TOPOLOGY:?OS_TOPOLOGY is required for prod (standalone|cluster)}"
    if [[ "${TOPOLOGY}" == "cluster" ]]; then
        NODE_ROLE="${OS_NODE_ROLE:?OS_NODE_ROLE required for cluster (master|data|both)}"
        CLUSTER_NAME="${OS_CLUSTER_NAME:?OS_CLUSTER_NAME required for cluster}"
        NODE_NAME="${OS_NODE_NAME:-${HOSTNAME}}"
        NODE_IP="${OS_NODE_IP:-$(detect_primary_ip)}"
        ALL_NODE_NAMES="${OS_ALL_NODE_NAMES:?OS_ALL_NODE_NAMES required for cluster}"
        INITIAL_MASTERS="${OS_INITIAL_MASTERS:?OS_INITIAL_MASTERS required for cluster}"
        SEED_HOSTS="${OS_SEED_HOSTS:?OS_SEED_HOSTS required for cluster}"
    else
        CLUSTER_NAME="${OS_CLUSTER_NAME:-opensearch-prod}"
        NODE_NAME="${OS_NODE_NAME:-${HOSTNAME}}"
        NODE_IP="${OS_NODE_IP:-$(detect_primary_ip)}"
    fi
}


dispatch() {
    if [[ "${MODE}" == "dev" ]]; then
        run_dev
    elif [[ "${TOPOLOGY}" == "standalone" ]]; then
        run_prod_standalone
    else
        run_prod_cluster
    fi
}


main() {
    require_root
    require_ubuntu

    if [[ "${OS_NONINTERACTIVE:-false}" == "true" ]]; then
        log_info "Non-interactive mode (driven by OS_* environment variables)."
        resolve_noninteractive
        dispatch
        log_info "Done."
        return
    fi

    print_header
    prompt_mode

    if [[ "${MODE}" == "dev" ]]; then
        CLUSTER_NAME="opensearch-dev"
        NODE_NAME="${HOSTNAME}"
        prompt_resources
    else
        prompt_topology
        if [[ "${TOPOLOGY}" == "cluster" ]]; then
            prompt_node_role
            prompt_cluster_identity
        else
            CLUSTER_NAME="opensearch-prod"
            NODE_NAME="${HOSTNAME}"
            NODE_IP="$(detect_primary_ip)"
        fi
        prompt_tls
        prompt_resources
    fi

    dispatch
    log_info "Done."
}

main "$@"
