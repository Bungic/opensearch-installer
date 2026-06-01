# Shared helpers. Sourced by install.sh.

# ---- logging ---------------------------------------------------------------

_log() {
    local level="$1"; shift
    printf '[%s] %s - %s\n' "${level}" "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

log_info() { _log INFO  "$*"; }
log_warn() { _log WARN  "$*"; }
log_err()  { _log ERROR "$*" >&2; }

die() {
    log_err "$*"
    exit 1
}


# ---- preflight -------------------------------------------------------------

require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        die "This script must run as root. Re-run with: sudo $0"
    fi
}

require_ubuntu() {
    if [[ ! -f /etc/os-release ]]; then
        die "Cannot detect OS (no /etc/os-release). This installer targets Ubuntu."
    fi
    . /etc/os-release
    if [[ "${ID}" != "ubuntu" ]]; then
        die "This installer targets Ubuntu only. Detected: ${ID}."
    fi
    case "${VERSION_ID}" in
        22.04|24.04) ;;
        *) log_warn "Untested Ubuntu version ${VERSION_ID}. Tested: 22.04, 24.04." ;;
    esac
}


# ---- system info -----------------------------------------------------------

detect_primary_ip() {
    # The IP that egress to the internet would use. Falls back to first
    # non-loopback IPv4 if there's no default route (air-gapped lab).
    local ip
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '/src/ {for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -n1 || true)"
    if [[ -z "${ip}" ]]; then
        ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
    fi
    echo "${ip:-127.0.0.1}"
}


total_ram_mb() {
    awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo
}


compute_recommended_heap_mb() {
    # min(RAM/2, 31GB). The cap is the JVM compressed-oops boundary; past 32GB
    # pointers get fatter and waste memory.
    local total half cap
    total="$(total_ram_mb)"
    half=$(( total / 2 ))
    cap=31000
    if (( half > cap )); then
        echo "${cap}"
    elif (( half < 512 )); then
        echo "512"
    else
        echo "${half}"
    fi
}


# ---- helpers ---------------------------------------------------------------

_rand_chars() {
    # Slice via parameter expansion, not `tr | head`, which would SIGPIPE tr
    # under `set -o pipefail`.
    local class="$1" n="$2" raw
    raw="$(LC_ALL=C tr -dc "${class}" < <(head -c 4096 /dev/urandom))"
    printf '%s' "${raw:0:${n}}"
}

generate_password() {
    # Seed one char from each class so the result always meets OpenSearch's
    # rule (upper+lower+digit+special); a purely random draw can miss a class.
    # Special set kept YAML/shell-safe.
    local upper lower digit special filler
    upper="$(_rand_chars 'A-Z' 1)"
    lower="$(_rand_chars 'a-z' 1)"
    digit="$(_rand_chars '0-9' 1)"
    special="$(_rand_chars '@%_+=.-' 1)"
    filler="$(_rand_chars 'A-Za-z0-9@%_+=.-' 20)"
    printf '%s' "${upper}${lower}${digit}${special}${filler}"
}


# Render a template with envsubst, preserving variables that aren't in the
# environment so users can post-edit the result without losing markers.
render_template() {
    local src="$1" dst="$2"
    if [[ ! -f "${src}" ]]; then
        die "Template not found: ${src}"
    fi
    envsubst < "${src}" > "${dst}"
}


# Block until an HTTPS endpoint answers with ANY HTTP status (i.e. the server
# is listening and completing the TLS handshake), with a hard timeout. Used to
# detect "the process is up" without caring whether it's 200/401/503 yet.
wait_for_https_any() {
    local url="$1" timeout="${2:-180}"
    local start now code
    start="$(date +%s)"
    while true; do
        now="$(date +%s)"
        if (( now - start > timeout )); then
            die "Timed out after ${timeout}s waiting for ${url} to serve TLS"
        fi
        code="$(curl -ksS --connect-timeout 3 "${url}" \
            -o /dev/null -w '%{http_code}' 2>/dev/null || echo 000)"
        if [[ "${code}" != "000" ]]; then
            return 0
        fi
        sleep 3
    done
}

# Block until an HTTPS endpoint returns 200, with a hard timeout.
wait_for_https() {
    local url="$1" timeout="${2:-180}" auth="${3:-}"
    local start now
    start="$(date +%s)"
    while true; do
        now="$(date +%s)"
        if (( now - start > timeout )); then
            die "Timed out after ${timeout}s waiting for ${url}"
        fi
        if curl -ksS --connect-timeout 3 ${auth:+-u "${auth}"} "${url}" \
            -o /dev/null -w '%{http_code}' 2>/dev/null | grep -q '^200$'; then
            return 0
        fi
        sleep 3
    done
}
