# Self-signed cluster CA, node certificates, and an admin certificate.
#
# This follows the OpenSearch security plugin's certificate requirements
# (see docs.opensearch.org "Generating self-signed certificates"):
#
#   - Keys must be PKCS#8 ("BEGIN PRIVATE KEY"). OpenSearch cannot read the
#     PKCS#1 ("BEGIN RSA PRIVATE KEY") format that `openssl genrsa` emits, so
#     every key we hand to OpenSearch is converted with `openssl pkcs8`.
#   - DNs are compared in RFC2253 form. To keep nodes_dn / admin_dn matching
#     unambiguous we use single-RDN subjects (CN only). "/CN=os-a" renders as
#     exactly "CN=os-a" under RFC2253, with no field-ordering surprises.
#   - Node certs carry SAN entries (hostname + IP). Admin certs do not, because
#     the admin cert isn't tied to a host.
#   - The CA cert carries the mandatory v3 extensions (CA:TRUE, keyCertSign).
#
# On the first node of a cluster the CA is created fresh. For later nodes the
# operator scp's ca.pem + ca.key into ${CERTS_DIR} first; we detect that and
# sign node/admin certs against the existing CA instead of making a new one.

readonly TLS_CA_DAYS=3650
readonly TLS_LEAF_DAYS=730
readonly TLS_KEY_BITS=4096

# Single-RDN admin DN. Same on every node so admin_dn matches cluster-wide.
readonly ADMIN_CN="admin"


_ensure_certs_dir() {
    mkdir -p "${CERTS_DIR}"
    chmod 750 "${CERTS_DIR}"
}


_chown_certs() {
    if id -u opensearch >/dev/null 2>&1; then
        chown -R opensearch:opensearch "${CERTS_DIR}"
    fi
    chmod 640 "${CERTS_DIR}"/*.pem "${CERTS_DIR}"/*.key 2>/dev/null || true
}


# Convert a PKCS#1 RSA key to unencrypted PKCS#8 in place.
_to_pkcs8() {
    local key="$1" tmp
    tmp="$(mktemp)"
    openssl pkcs8 -topk8 -inform PEM -outform PEM -nocrypt -in "${key}" -out "${tmp}" 2>/dev/null
    mv "${tmp}" "${key}"
}


generate_cluster_ca() {
    _ensure_certs_dir
    log_info "Generating cluster CA at ${CERTS_DIR}/ca.{pem,key}..."

    openssl genrsa -out "${CERTS_DIR}/ca.key" "${TLS_KEY_BITS}" 2>/dev/null
    openssl req -x509 -new -nodes -key "${CERTS_DIR}/ca.key" \
        -sha256 -days "${TLS_CA_DAYS}" -out "${CERTS_DIR}/ca.pem" \
        -subj "/CN=opensearch-cluster-ca" \
        -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" \
        -addext "subjectKeyIdentifier=hash" \
        2>/dev/null

    chmod 600 "${CERTS_DIR}/ca.key"
    chmod 644 "${CERTS_DIR}/ca.pem"
    _chown_certs
    log_info "  CA SHA256: $(openssl x509 -in "${CERTS_DIR}/ca.pem" -noout -fingerprint -sha256 | cut -d= -f2)"
}


_require_ca() {
    [[ -f "${CERTS_DIR}/ca.pem" && -f "${CERTS_DIR}/ca.key" ]] \
        || die "CA materials missing. Put ca.pem + ca.key under ${CERTS_DIR}, or pick 'generate' on the first node."
}


generate_node_cert() {
    local node_name="$1" node_ip="$2"
    local key="${CERTS_DIR}/node.key"
    local csr="${CERTS_DIR}/node.csr"
    local crt="${CERTS_DIR}/node.pem"
    local ext
    ext="$(mktemp)"

    _require_ca
    log_info "Issuing node cert for ${node_name} (${node_ip})..."

    cat >"${ext}" <<EOF
basicConstraints=CA:FALSE
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth,clientAuth
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid,issuer
subjectAltName=@san

[san]
DNS.1 = ${node_name}
DNS.2 = localhost
IP.1 = ${node_ip}
IP.2 = 127.0.0.1
EOF

    openssl genrsa -out "${key}" "${TLS_KEY_BITS}" 2>/dev/null
    _to_pkcs8 "${key}"
    openssl req -new -key "${key}" -out "${csr}" -subj "/CN=${node_name}" 2>/dev/null
    openssl x509 -req -in "${csr}" \
        -CA "${CERTS_DIR}/ca.pem" -CAkey "${CERTS_DIR}/ca.key" -CAcreateserial \
        -out "${crt}" -days "${TLS_LEAF_DAYS}" -sha256 -extfile "${ext}" \
        2>/dev/null

    rm -f "${csr}" "${ext}"
    chmod 600 "${key}"; chmod 644 "${crt}"
    _chown_certs

    log_info "  node DN (RFC2253): $(openssl x509 -in "${crt}" -noout -subject -nameopt RFC2253 | sed 's/^subject= *//')"
    log_info "  node SAN: DNS:${node_name},DNS:localhost,IP:${node_ip},IP:127.0.0.1"
}


generate_admin_cert() {
    local key="${CERTS_DIR}/admin.key"
    local csr="${CERTS_DIR}/admin.csr"
    local crt="${CERTS_DIR}/admin.pem"

    _require_ca
    log_info "Issuing admin cert (CN=${ADMIN_CN})..."

    openssl genrsa -out "${key}" "${TLS_KEY_BITS}" 2>/dev/null
    _to_pkcs8 "${key}"
    openssl req -new -key "${key}" -out "${csr}" -subj "/CN=${ADMIN_CN}" 2>/dev/null
    # Admin cert: no SAN (not bound to a host), but needs clientAuth EKU so it
    # can authenticate to the transport layer as the super-admin.
    openssl x509 -req -in "${csr}" \
        -CA "${CERTS_DIR}/ca.pem" -CAkey "${CERTS_DIR}/ca.key" -CAcreateserial \
        -out "${crt}" -days "${TLS_LEAF_DAYS}" -sha256 \
        -extfile <(printf 'basicConstraints=CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=clientAuth\n') \
        2>/dev/null

    rm -f "${csr}"
    chmod 600 "${key}"; chmod 644 "${crt}"
    _chown_certs

    log_info "  admin DN (RFC2253): $(openssl x509 -in "${crt}" -noout -subject -nameopt RFC2253 | sed 's/^subject= *//')"
}


install_byo_certs() {
    _ensure_certs_dir
    log_info "Installing user-provided TLS materials..."
    cp -f "${TLS_CA_PATH}"   "${CERTS_DIR}/ca.pem"
    cp -f "${TLS_CERT_PATH}" "${CERTS_DIR}/node.pem"
    cp -f "${TLS_KEY_PATH}"  "${CERTS_DIR}/node.key"
    chmod 644 "${CERTS_DIR}/ca.pem" "${CERTS_DIR}/node.pem"
    chmod 600 "${CERTS_DIR}/node.key"
    _chown_certs

    if ! openssl verify -CAfile "${CERTS_DIR}/ca.pem" "${CERTS_DIR}/node.pem" >/dev/null 2>&1; then
        die "node.pem does not verify against ca.pem. Check your inputs."
    fi

    # Warn if the key isn't PKCS#8 (OpenSearch will reject PKCS#1).
    if head -1 "${CERTS_DIR}/node.key" | grep -q "BEGIN RSA PRIVATE KEY"; then
        log_warn "node.key looks like PKCS#1. OpenSearch needs PKCS#8. Converting..."
        _to_pkcs8 "${CERTS_DIR}/node.key"
        _chown_certs
    fi
    log_info "  Cert chain verified."
}
