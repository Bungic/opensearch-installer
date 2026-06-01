# OpenSearch Dashboards install + config, co-located with OpenSearch.
# In clusters this runs on every node by default; disable per node with
# INSTALL_DASHBOARDS=false.

install_dashboards_package() {
    if dpkg -s opensearch-dashboards >/dev/null 2>&1; then
        log_info "OpenSearch Dashboards already installed; skipping apt install."
        return 0
    fi

    log_info "Installing OpenSearch Dashboards from the ${OPENSEARCH_REPO_CHANNEL} channel..."

    export DEBIAN_FRONTEND=noninteractive
    export NEEDRESTART_MODE=a

    # Separate repo entry from OpenSearch, but shares the GPG key.
    cat >/etc/apt/sources.list.d/opensearch-dashboards-${OPENSEARCH_REPO_CHANNEL}.list <<EOF
deb [signed-by=/etc/apt/keyrings/opensearch.gpg] https://artifacts.opensearch.org/releases/bundle/opensearch-dashboards/${OPENSEARCH_REPO_CHANNEL}/apt stable main
EOF

    apt-get update -qq

    _prevent_service_autostart
    trap _restore_service_autostart EXIT

    if [[ "${OPENSEARCH_VERSION}" == "latest" ]]; then
        apt-get install -y -qq opensearch-dashboards >/dev/null
    else
        # The exact pinned Dashboards tag can lag OpenSearch's; fall back to latest.
        if ! apt-get install -y -qq "opensearch-dashboards=${OPENSEARCH_VERSION}" >/dev/null 2>&1; then
            log_warn "Pinned dashboards=${OPENSEARCH_VERSION} not found; installing latest in channel."
            apt-get install -y -qq opensearch-dashboards >/dev/null
        fi
    fi

    _restore_service_autostart
    trap - EXIT

    local installed
    installed="$(dpkg-query -W -f='${Version}' opensearch-dashboards)"
    log_info "  installed opensearch-dashboards ${installed}"
}


_write_dashboards_config_common() {
    export BIND_ADDR CERTS_DIR
    # Dashboards connects as the built-in `kibanaserver` user (not `admin`);
    # the demo internal_users.yml hardcodes its password. Rotate post-install
    # for production.
    export DASHBOARDS_USERNAME="kibanaserver"
    export DASHBOARDS_PASSWORD="kibanaserver"

    case "${TLS_MODE}" in
        demo)
            export DASHBOARDS_VERIFY="none"
            export DASHBOARDS_CA_LINE="# (demo certs, verification disabled)"
            ;;
        generate|byo)
            export DASHBOARDS_VERIFY="full"
            # The opensearch-dashboards user can't read ${CERTS_DIR} (opensearch
            # owns it, mode 750, holds private keys), so give it its own readable
            # copy of just the public CA.
            local dash_ca="${DASHBOARDS_CONFIG_DIR}/ca.pem"
            install -m 0644 "${CERTS_DIR}/ca.pem" "${dash_ca}"
            if id -u opensearch-dashboards >/dev/null 2>&1; then
                chown opensearch-dashboards:opensearch-dashboards "${dash_ca}"
            fi
            export DASHBOARDS_CA_LINE="opensearch.ssl.certificateAuthorities: [ \"${dash_ca}\" ]"
            ;;
    esac
}


_render_dashboards_config() {
    _write_dashboards_config_common
    cp -f "${DASHBOARDS_CONFIG_DIR}/opensearch_dashboards.yml" \
          "${DASHBOARDS_CONFIG_DIR}/opensearch_dashboards.yml.dist" 2>/dev/null || true
    render_template "${TEMPLATES_DIR}/dashboards.yml.tmpl" \
                    "${DASHBOARDS_CONFIG_DIR}/opensearch_dashboards.yml"
    chown root:opensearch-dashboards "${DASHBOARDS_CONFIG_DIR}/opensearch_dashboards.yml"
    chmod 640 "${DASHBOARDS_CONFIG_DIR}/opensearch_dashboards.yml"
}

# dev and prod share one template; the difference is the env vars above.
write_dashboards_config_dev() {
    log_info "Writing dev opensearch_dashboards.yml..."
    _render_dashboards_config
}

write_dashboards_config_prod() {
    log_info "Writing prod opensearch_dashboards.yml..."
    _render_dashboards_config
}


start_and_wait_dashboards() {
    # Restart, not enable --now: the package post-install may have started it
    # with default config before we rendered ours.
    log_info "Restarting opensearch-dashboards.service with the rendered config..."
    systemctl daemon-reload
    systemctl enable opensearch-dashboards.service >/dev/null
    systemctl restart opensearch-dashboards.service

    log_info "Waiting for Dashboards on http://${BIND_ADDR}:5601..."
    # 200/302/401 all mean it's serving (security plugin returns 401 to an
    # unauthenticated probe). A timeout is non-fatal: first-boot bundle
    # optimization can take a couple of minutes, and we don't want to lose the
    # printed credentials over an impatient probe.
    local start now code
    start="$(date +%s)"
    while true; do
        now="$(date +%s)"
        if (( now - start > 240 )); then
            log_warn "Dashboards didn't answer within 240s; may still be optimizing."
            log_warn "Check: systemctl status opensearch-dashboards"
            return 0
        fi
        code="$(curl -sS --connect-timeout 3 -o /dev/null -w '%{http_code}' \
                "http://${BIND_ADDR}:5601/api/status" 2>/dev/null || echo 000)"
        if [[ "${code}" =~ ^(200|302|401)$ ]]; then
            log_info "  Dashboards is up (HTTP ${code})."
            return 0
        fi
        sleep 3
    done
}
