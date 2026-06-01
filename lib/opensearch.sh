# OpenSearch package install, config rendering, service start.

_prevent_service_autostart() {
    # A non-zero policy-rc.d makes dpkg skip service start in post-install, so
    # OpenSearch doesn't come up on the demo config before we write ours.
    cat >/usr/sbin/policy-rc.d <<'EOF'
#!/bin/sh
exit 101
EOF
    chmod +x /usr/sbin/policy-rc.d
}

_restore_service_autostart() {
    rm -f /usr/sbin/policy-rc.d
}


install_opensearch_package() {
    if dpkg -s opensearch >/dev/null 2>&1; then
        log_info "OpenSearch package already installed; skipping apt install."
        return 0
    fi

    log_info "Installing OpenSearch ${OPENSEARCH_VERSION} from the ${OPENSEARCH_REPO_CHANNEL} channel..."

    export DEBIAN_FRONTEND=noninteractive
    export NEEDRESTART_MODE=a

    apt-get update -qq
    apt-get install -y -qq \
        curl gnupg2 ca-certificates lsb-release \
        apt-transport-https openssl gettext-base >/dev/null

    # opensearch.pgp signs the 1.x/2.x repos, opensearch-release.pgp signs 3.x.
    # Import both into one keyring so any channel verifies.
    install -d -m 0755 /etc/apt/keyrings
    local key_old key_new
    key_old="$(mktemp)"
    key_new="$(mktemp)"
    curl -fsSL https://artifacts.opensearch.org/publickeys/opensearch.pgp \
        | gpg --dearmor > "${key_old}"
    curl -fsSL https://artifacts.opensearch.org/publickeys/opensearch-release.pgp \
        | gpg --dearmor > "${key_new}"
    cat "${key_old}" "${key_new}" > /etc/apt/keyrings/opensearch.gpg
    rm -f "${key_old}" "${key_new}"
    chmod 644 /etc/apt/keyrings/opensearch.gpg

    cat >/etc/apt/sources.list.d/opensearch-${OPENSEARCH_REPO_CHANNEL}.list <<EOF
deb [signed-by=/etc/apt/keyrings/opensearch.gpg] https://artifacts.opensearch.org/releases/bundle/opensearch/${OPENSEARCH_REPO_CHANNEL}/apt stable main
EOF

    apt-get update -qq

    _prevent_service_autostart
    trap _restore_service_autostart EXIT

    # OPENSEARCH_INITIAL_ADMIN_PASSWORD is consumed by the package's
    # install_demo_configuration.sh in post-install.
    if [[ "${OPENSEARCH_VERSION}" == "latest" ]]; then
        OPENSEARCH_INITIAL_ADMIN_PASSWORD="${ADMIN_PASSWORD}" \
            apt-get install -y -qq opensearch >/dev/null
    else
        OPENSEARCH_INITIAL_ADMIN_PASSWORD="${ADMIN_PASSWORD}" \
            apt-get install -y -qq "opensearch=${OPENSEARCH_VERSION}" >/dev/null
    fi

    _restore_service_autostart
    trap - EXIT

    local installed
    installed="$(dpkg-query -W -f='${Version}' opensearch)"
    log_info "  installed opensearch ${installed}"
}


_write_config_common() {
    export CLUSTER_NAME NODE_NAME NODE_IP BIND_ADDR CERTS_DIR ADMIN_CN
}


_render_opensearch_config() {
    local template="$1"
    cp -f "${CONFIG_DIR}/opensearch.yml" "${CONFIG_DIR}/opensearch.yml.dist" 2>/dev/null || true
    render_template "${TEMPLATES_DIR}/${template}" "${CONFIG_DIR}/opensearch.yml"
    chown root:opensearch "${CONFIG_DIR}/opensearch.yml"
    chmod 640 "${CONFIG_DIR}/opensearch.yml"
}


write_opensearch_config_dev() {
    _write_config_common
    log_info "Writing dev opensearch.yml..."
    _render_opensearch_config "opensearch-dev.yml.tmpl"
}


write_opensearch_config_standalone() {
    _write_config_common
    log_info "Writing standalone opensearch.yml..."
    _render_opensearch_config "opensearch-standalone.yml.tmpl"
}


_build_nodes_dn_yaml() {
    # CN-only DN per node: matches the RFC2253 rendering of our single-RDN
    # certs exactly. Every node must appear or transport TLS rejects it.
    local names="$1"
    local out="" name
    local IFS=','
    for name in ${names}; do
        name="$(echo "${name}" | xargs)"
        [[ -z "${name}" ]] && continue
        out+="  - \"CN=${name}\"\n"
    done
    printf '%b' "${out}"
}


write_opensearch_config_cluster() {
    _write_config_common
    export SEED_HOSTS INITIAL_MASTERS NODE_ROLE
    case "${NODE_ROLE}" in
        master) export NODE_ROLES_YAML='[ cluster_manager ]' ;;
        data)   export NODE_ROLES_YAML='[ data, ingest ]' ;;
        both)   export NODE_ROLES_YAML='[ cluster_manager, data, ingest ]' ;;
        *)      die "Unknown NODE_ROLE=${NODE_ROLE}" ;;
    esac
    NODES_DN_YAML="$(_build_nodes_dn_yaml "${ALL_NODE_NAMES}")"
    export NODES_DN_YAML
    log_info "Writing cluster opensearch.yml (roles=${NODE_ROLES_YAML})..."
    _render_opensearch_config "opensearch-cluster.yml.tmpl"
}


enable_demo_certificates() {
    if [[ ! -f "${CONFIG_DIR}/esnode.pem" ]]; then
        log_warn "Demo certs missing at ${CONFIG_DIR}/esnode.pem. If startup fails, re-run"
        log_warn "/usr/share/opensearch/plugins/opensearch-security/tools/install_demo_configuration.sh"
    else
        log_info "Demo TLS certs in place (dev only, do NOT use in production)."
    fi
}


remove_demo_certificates() {
    # The security plugin refuses to start if it finds the known demo cert PEMs
    # ("Demo certificates found"); prod uses our generated certs, so delete them.
    # The demo security-config YAML (internal_users.yml etc.) is left intact.
    log_info "Removing demo certificate PEMs (prod uses generated certs)..."
    local f
    for f in esnode.pem esnode-key.pem root-ca.pem root-ca-key.pem \
             root-ca.key kirk.pem kirk-key.pem; do
        rm -f "${CONFIG_DIR}/${f}"
    done
}


bootstrap_admin_password() {
    log_info "Admin password stored (will be printed at the end)."
}


start_and_wait_opensearch() {
    # expect="green": single node, security index forms at once, wait for 200.
    # expect="forming": cluster node, can't init security until peers join
    # (https returns 503 by design), so only wait for the process to serve TLS.
    local expect="${1:-green}"

    # Restart, not enable --now: post-install already started it on demo config;
    # we've since rewritten opensearch.yml and dropped in our certs.
    log_info "Restarting opensearch.service with the rendered config..."
    systemctl daemon-reload
    systemctl enable opensearch.service >/dev/null
    systemctl restart opensearch.service

    # Probe loopback: 0.0.0.0 is a bind address, not a connect address.
    log_info "Waiting for OpenSearch to serve TLS on https://localhost:9200..."
    wait_for_https_any "https://localhost:9200" 180

    if [[ "${expect}" == "forming" ]]; then
        log_info "  OpenSearch process is up and listening."
        log_info "  This node is waiting for its peers. The cluster forms and the"
        log_info "  security index initializes once a quorum of initial managers is online."
    else
        log_info "  Waiting for the security index (authenticated HTTP 200)..."
        wait_for_https "https://localhost:9200" 120 "admin:${ADMIN_PASSWORD}"
        log_info "  OpenSearch is up."
    fi
}


print_dev_credentials() {
    cat <<EOF


  ----------------------------------------------------------------
  OpenSearch (dev) is ready.

  REST endpoint : https://localhost:9200
  Dashboards    : http://localhost:5601
  Username      : admin
  Password      : ${ADMIN_PASSWORD}

  Smoke test:
    curl -k -u admin:'${ADMIN_PASSWORD}' https://localhost:9200

  TLS: demo certs (browser warning expected). Fine for local dev.
  ----------------------------------------------------------------
EOF
}


print_prod_credentials() {
    cat <<EOF


  ----------------------------------------------------------------
  OpenSearch (prod standalone) is ready.

  REST endpoint : https://${NODE_IP}:9200   (or https://localhost:9200 on this host)
  Dashboards    : http://${NODE_IP}:5601
  Username      : admin
  Password      : ${ADMIN_PASSWORD}
  Cluster CA    : ${CERTS_DIR}/ca.pem
  Node cert     : ${CERTS_DIR}/node.pem

  Smoke test (on this host):
    curl -k -u admin:'${ADMIN_PASSWORD}' https://localhost:9200
  ----------------------------------------------------------------
EOF
}


print_cluster_next_steps() {
    cat <<EOF


  ----------------------------------------------------------------
  OpenSearch cluster node '${NODE_NAME}' (${NODE_IP}) is ready.

  Cluster       : ${CLUSTER_NAME}
  Node role     : ${NODE_ROLE}
  Username      : admin
  Password      : ${ADMIN_PASSWORD}

  Next steps for the OTHER cluster nodes:
    1. scp ${CERTS_DIR}/ca.pem ${CERTS_DIR}/ca.key to <next-node>:${CERTS_DIR}/
    2. ssh into <next-node>
    3. sudo ./install.sh
    4. Pick prod -> cluster, same cluster name, this node's name, this node's IP.
    5. Use the SAME initial-masters and seed-hosts lists.

  After all nodes are up, check cluster health (from any node):
    curl -k -u admin:'${ADMIN_PASSWORD}' https://localhost:9200/_cluster/health?pretty
  ----------------------------------------------------------------
EOF
}
