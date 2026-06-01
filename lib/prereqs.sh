# OS prerequisites: kernel tuning, memory locking, ulimits, JVM heap.

apply_os_hardening() {
    local profile="$1"   # dev or prod
    log_info "Applying OS hardening profile=${profile}..."

    # vm.max_map_count default (65530) is too low; OpenSearch's prod bootstrap
    # check fails without it.
    cat >/etc/sysctl.d/99-opensearch.conf <<'EOF'
vm.max_map_count=262144
vm.swappiness=1
EOF
    # Apply only our file; `sysctl --system` warns on unrelated pre-existing keys.
    sysctl -p /etc/sysctl.d/99-opensearch.conf >/dev/null
    log_info "  sysctl: vm.max_map_count=262144, vm.swappiness=1"

    # Drop-in, not the upstream unit, so a package upgrade can't overwrite it.
    mkdir -p /etc/systemd/system/opensearch.service.d
    cat >/etc/systemd/system/opensearch.service.d/override.conf <<'EOF'
[Service]
LimitMEMLOCK=infinity
LimitNOFILE=65536
LimitNPROC=4096
EOF
    log_info "  systemd: LimitMEMLOCK=infinity, LimitNOFILE=65536"
    systemctl daemon-reload

    if [[ "${profile}" == "prod" ]]; then
        # Session-only; we don't touch /etc/fstab to avoid breaking other mounts.
        if swapon --show | grep -q .; then
            swapoff -a
            log_warn "  Swap is OFF for this session only. Edit /etc/fstab to persist."
        fi
    fi
}


setup_jvm_heap() {
    local heap_mb="${JVM_HEAP_MB}"
    log_info "Configuring JVM heap to ${heap_mb}m..."

    mkdir -p "${CONFIG_DIR}/jvm.options.d"
    cat >"${CONFIG_DIR}/jvm.options.d/heap.options" <<EOF
-Xms${heap_mb}m
-Xmx${heap_mb}m
EOF

    # Our drop-in loads after upstream jvm.options and wins; just warn if
    # upstream also pins a heap so the override isn't a surprise.
    if [[ -f "${CONFIG_DIR}/jvm.options" ]]; then
        local upstream
        upstream="$(grep -E '^-Xmx[0-9]+[gGmM]' "${CONFIG_DIR}/jvm.options" || true)"
        if [[ -n "${upstream}" ]]; then
            log_warn "  Upstream jvm.options sets ${upstream}; drop-in (${heap_mb}m) overrides it."
        fi
    fi
}
