#!/bin/bash
# smoothiso Generic First Boot Setup
# Runs once on the first boot after install.
#
# Reads product config from /usr/local/lib/smoothiso/config.sh if present.
# Product-specific steps are in /usr/local/lib/smoothiso/firstboot-ext.sh
# (installed by the project's configure hook).
set -euo pipefail

# Capture caller/systemd-unit overrides before sourcing config.sh so the
# marker path can never drift from ConditionPathExists in the unit file.
_ENV_PRODUCT_ID="${PRODUCT_ID:-}"
_ENV_DATA_DIR="${DATA_DIR:-}"
_ENV_MARKER="${SMOOTHISO_FIRSTBOOT_MARKER:-}"
_ROOT="${SMOOTHISO_ROOT:-}"
_CONFIG_FILE="${SMOOTHISO_CONFIG:-${_ROOT}/usr/local/lib/smoothiso/config.sh}"
_EXT_FILE="${SMOOTHISO_FIRSTBOOT_EXT:-${_ROOT}/usr/local/lib/smoothiso/firstboot-ext.sh}"
_LEGACY_MARKER="${SMOOTHISO_LEGACY_MARKER:-${_ROOT}/var/lib/linux/.firstboot-done}"

PRODUCT_ID=""
DATA_DIR=""
if [ -f "$_CONFIG_FILE" ]; then
    # shellcheck disable=SC1090
    . "$_CONFIG_FILE"
fi

PRODUCT_ID="${PRODUCT_ID:-${_ENV_PRODUCT_ID:-linux}}"
DATA_DIR="${DATA_DIR:-${_ENV_DATA_DIR:-${_ROOT}/var/lib/${PRODUCT_ID}}}"
MARKER="${_ENV_MARKER:-${DATA_DIR}/.firstboot-done}"
STEP_DIR="${DATA_DIR}/.firstboot-steps"

_sync_path() {
    sync "$@" 2>/dev/null || sync 2>/dev/null || true
}

_finish_firstboot() {
    local marker_dir
    marker_dir="$(dirname "$MARKER")"
    mkdir -p "$marker_dir"
    : > "$MARKER"
    _sync_path "$MARKER" "$marker_dir"
    if [ -n "${PRODUCT_ID:-}" ] && command -v systemctl >/dev/null 2>&1; then
        systemctl disable "${PRODUCT_ID}-firstboot.service" 2>/dev/null || true
        if [ -d "${_ROOT}/etc/systemd/system" ]; then
            _sync_path "${_ROOT}/etc/systemd/system" "${_ROOT}/etc/systemd/system/multi-user.target.wants"
        fi
    fi
}

# Run a named step at most once across crashes, force reboots, or retries.
# Flushes data before committing the step marker so one-shot actions (such as
# credential provisioning) cannot replay if a later step fails or the host is
# hard-rebooted before firstboot finishes.
smoothiso_once() {
    local step="$1"
    shift
    local stamp="${STEP_DIR}/${step}.done"
    if [ -f "$stamp" ]; then
        return 0
    fi
    "$@"
    sync 2>/dev/null || true
    mkdir -p "$STEP_DIR"
    : > "$stamp"
    _sync_path "$stamp" "$STEP_DIR"
}

if [ -f "$MARKER" ]; then
    echo "First boot already completed."
    exit 0
fi

# Heal systems installed by older smoothiso builds without config.sh, which
# wrote /var/lib/linux/.firstboot-done while the systemd unit checked
# ConditionPathExists=!${DATA_DIR}/.firstboot-done.
if [ "$MARKER" != "$_LEGACY_MARKER" ] && [ -f "$_LEGACY_MARKER" ]; then
    echo "First boot already completed (migrating legacy marker)."
    _finish_firstboot
    exit 0
fi

echo "============================================="
echo "  First Boot Setup"
echo "============================================="

# --- Reconfigure packages deferred from install ---
echo "Completing package configuration..."
DEBIAN_FRONTEND=noninteractive dpkg --configure --pending 2>/dev/null || true
update-ca-certificates --fresh 2>/dev/null || true
echo "Package configuration complete."

# --- Configure and enable SSH ---
if [ ! -f "${_ROOT}/etc/ssh/sshd_config" ]; then
    mkdir -p "${_ROOT}/etc/ssh"
    cat > "${_ROOT}/etc/ssh/sshd_config" << 'SSHD'
Include /etc/ssh/sshd_config.d/*.conf
PermitRootLogin yes
PasswordAuthentication yes
SSHD
    echo "Created sshd_config."
fi
ssh-keygen -A 2>/dev/null || true
mkdir -p "${_ROOT}/run/sshd" 2>/dev/null || true
systemctl enable ssh.service 2>/dev/null || true
systemctl start ssh.service 2>/dev/null || true
echo "SSH configured and started."

# --- Shared self-signed TLS + nginx startup (when web UI/API configured) ---
if [ -n "${WEB_UI_ROOT:-}" ] || [ -n "${WEB_API_PORT:-}" ]; then
    _tls_dir="${TLS_DIR:-${_ROOT}/etc/${PRODUCT_ID}/tls}"
    mkdir -p "$_tls_dir"
    if [ ! -f "$_tls_dir/cert.pem" ] && command -v openssl >/dev/null 2>&1; then
        _host=$(hostname 2>/dev/null || echo "${PRODUCT_ID}")
        openssl req -x509 -nodes \
            -days 3650 \
            -newkey rsa:2048 \
            -keyout "$_tls_dir/key.pem" \
            -out "$_tls_dir/cert.pem" \
            -subj "/CN=${_host}/O=${PRODUCT_NAME:-SmoothOS}" \
            -addext "subjectAltName=DNS:${_host},DNS:localhost,IP:127.0.0.1" \
            2>/dev/null || true
        chmod 600 "$_tls_dir/key.pem" 2>/dev/null || true
        chmod 644 "$_tls_dir/cert.pem" 2>/dev/null || true
    fi
    systemctl enable nginx.service 2>/dev/null || true
    systemctl --no-block restart nginx.service 2>/dev/null || true
fi

# --- Product-specific first boot steps ---
if [ -f "$_EXT_FILE" ]; then
    echo "Running product first boot extension..."
    # shellcheck disable=SC1090
    . "$_EXT_FILE"
fi

# --- Mark first boot as done ---
_finish_firstboot
echo "First boot setup complete."
