#!/bin/bash
# Shared declarative Smooth* product ISO builder.
#
# Eliminates duplicated SmoothKernel artifact picking, Debian-kernel pinning,
# offline pool assembly, nginx HTTPS/TLS wiring, and branding across SmoothNAS,
# SmoothRouter, SmoothLLM, and future Smooth* products.
#
# Usage:
#   ./build-product-iso.sh \
#     --product-dir <repo> \
#     --version <ver> \
#     [--smoothkernel-dir <dir>] \
#     [--debs-dir <dir>] \
#     [--output <out.iso>] \
#     [--arch amd64|arm64]
#
# Reads <product-dir>/iso/product.env (if present) for:
#   PRODUCT_NAME, PRODUCT_ID, PRODUCT_HOSTNAME, DEBIAN_SUITE,
#   PRODUCT_PACKAGES, WEB_UI_ROOT, WEB_API_PORT, WEB_API_PREFIX,
#   ADMIN_EXTRA_GROUPS, GPU_FIRMWARE_PKGS, GPU_FIRMWARE_SUBDIRS,
#   SMOOTHISO_MANAGE_BRANDING (default 1)
set -euo pipefail

SMOOTHISO_DIR="$(cd "$(dirname "$0")" && pwd)"

PRODUCT_DIR=""
VERSION=""
SMOOTHKERNEL_DIR="${SMOOTHKERNEL_DIR:-}"
PRODUCT_DEBS_DIR="${PRODUCT_DEBS_DIR:-}"
OUTPUT_ISO=""
DEB_ARCH="${DEB_ARCH:-amd64}"

while [ $# -gt 0 ]; do
    case "$1" in
        --product-dir)      PRODUCT_DIR="$2"; shift 2 ;;
        --version)          VERSION="$2"; shift 2 ;;
        --smoothkernel-dir) SMOOTHKERNEL_DIR="$2"; shift 2 ;;
        --debs-dir)         PRODUCT_DEBS_DIR="$2"; shift 2 ;;
        --output|-o)        OUTPUT_ISO="$2"; shift 2 ;;
        --arch)             DEB_ARCH="$2"; shift 2 ;;
        *) echo "ERROR: unknown option '$1'" >&2; exit 2 ;;
    esac
done

[ -n "$PRODUCT_DIR" ] || { echo "ERROR: --product-dir is required" >&2; exit 2; }
[ -n "$VERSION" ] || { echo "ERROR: --version is required" >&2; exit 2; }
PRODUCT_DIR="$(cd "$PRODUCT_DIR" && pwd)"

case "$DEB_ARCH" in
    amd64|arm64) ;;
    *) echo "ERROR: unsupported arch '${DEB_ARCH}' (expected amd64 or arm64)" >&2; exit 1 ;;
esac

if [ -f "${PRODUCT_DIR}/iso/product.env" ]; then
    # shellcheck disable=SC1091
    . "${PRODUCT_DIR}/iso/product.env"
fi

PRODUCT_NAME="${PRODUCT_NAME:?PRODUCT_NAME must be set in env or iso/product.env}"
PRODUCT_ID="${PRODUCT_ID:?PRODUCT_ID must be set in env or iso/product.env}"
PRODUCT_HOSTNAME="${PRODUCT_HOSTNAME:-${PRODUCT_ID}}"
DEBIAN_SUITE="${DEBIAN_SUITE:-trixie}"
DEBIAN_MIRROR="${DEBIAN_MIRROR:-http://deb.debian.org/debian}"
HOOKS_DIR="${HOOKS_DIR:-${PRODUCT_DIR}/iso/hooks}"
CACHE_DIR="${CACHE_DIR:-${PRODUCT_DIR}/iso/cache}"
WORK_DIR="${WORK_DIR:-${PRODUCT_DIR}/iso/work}"
OUTPUT_DIR="${PRODUCT_DIR}/iso/output"
ISO_FILE="${OUTPUT_ISO:-${OUTPUT_DIR}/${PRODUCT_ID}-${VERSION}-${DEB_ARCH}.iso}"

mkdir -p "${CACHE_DIR}" "${WORK_DIR}" "$(dirname "${ISO_FILE}")"

if [ -z "${AUTO_INSTALL_PASSWORD:-}" ]; then
    AUTO_INSTALL_PASSWORD=$(openssl rand -hex 24)
fi
export AUTO_INSTALL_PASSWORD

build_tmp="$(mktemp -d)"
trap 'rm -rf "${build_tmp:-}"' EXIT

pick_artifact() {
    local pattern="$1"
    local exclude="${2:-}"
    local selected=""
    # shellcheck disable=SC2086
    for path in $pattern; do
        [ -f "$path" ] || continue
        [ -n "$exclude" ] && [[ "$path" == *"$exclude"* ]] && continue
        selected="$path"
    done
    [ -n "$selected" ] && { printf '%s\n' "$selected"; return 0; }
    return 1
}

deb_pool_name() {
    local v
    v=$(dpkg-deb -f "$1" Version)
    printf '%s_%s_%s.deb\n' "$(dpkg-deb -f "$1" Package)" "${v#*:}" "$(dpkg-deb -f "$1" Architecture)"
}

EXTRA_DEBS=""
INSTALLED_PRODUCT_PACKAGES="${PRODUCT_PACKAGES:-}"
PRODUCT_DEBS_PACKAGES="${PRODUCT_DEBS_PACKAGES:-}"

# Ensure nginx + openssl are both in the offline pool AND installed on target
# when shared web UI/API proxying is enabled.
if [ -n "${WEB_UI_ROOT:-}" ] || [ -n "${WEB_API_PORT:-}" ]; then
    INSTALLED_PRODUCT_PACKAGES="nginx openssl ${INSTALLED_PRODUCT_PACKAGES}"
fi
EXTRA_PKGS="${INSTALLED_PRODUCT_PACKAGES}"

# Collect optional product .deb packages.
if [ -n "${PRODUCT_DEBS_DIR}" ] && [ -d "${PRODUCT_DEBS_DIR}" ]; then
    for deb in "${PRODUCT_DEBS_DIR}"/*.deb; do
        [ -f "$deb" ] || continue
        EXTRA_DEBS="${EXTRA_DEBS:+${EXTRA_DEBS} }${deb}"
        pkg_name="$(dpkg-deb -f "$deb" Package)"
        PRODUCT_DEBS_PACKAGES="${PRODUCT_DEBS_PACKAGES:+${PRODUCT_DEBS_PACKAGES} }${pkg_name}"
    done
fi

# Locate pinned SmoothKernel artifacts (never unpinned metapackages).
MANAGE_SK=0
SK_IMG_PKG=""
SK_HDR_PKG=""
SK_LIBC_PKG=""
SK_IMG_FILE=""
SK_HDR_FILE=""
SK_LIBC_FILE=""
INSTALLER_KERNEL_DEB=""
INSTALLER_KERNEL_PACKAGES="${INSTALLER_KERNEL_PACKAGES-linux-image-${DEB_ARCH} linux-headers-${DEB_ARCH}}"
OFFLINE_PREFS="${OFFLINE_APT_PREFERENCES:-}"

if [ -n "${SMOOTHKERNEL_DIR}" ] && [ -d "${SMOOTHKERNEL_DIR}" ]; then
    KERNEL_IMAGE_DEB=$(pick_artifact "${SMOOTHKERNEL_DIR}/linux-image-[0-9]*_*_${DEB_ARCH}.deb" "-dbg_") || {
        echo "ERROR: pinned SmoothKernel image .deb not found under ${SMOOTHKERNEL_DIR}" >&2
        exit 1
    }
    KERNEL_HEADERS_DEB=$(pick_artifact "${SMOOTHKERNEL_DIR}/linux-headers-[0-9]*_*_${DEB_ARCH}.deb") || {
        echo "ERROR: pinned SmoothKernel headers .deb not found under ${SMOOTHKERNEL_DIR}" >&2
        exit 1
    }
    KERNEL_LIBC_DEB=$(pick_artifact "${SMOOTHKERNEL_DIR}/linux-libc-dev_*_${DEB_ARCH}.deb") || {
        echo "ERROR: SmoothKernel linux-libc-dev .deb not found under ${SMOOTHKERNEL_DIR}" >&2
        exit 1
    }

    MANAGE_SK=1
    SK_IMG_PKG=$(dpkg-deb -f "$KERNEL_IMAGE_DEB" Package)
    SK_HDR_PKG=$(dpkg-deb -f "$KERNEL_HEADERS_DEB" Package)
    SK_LIBC_PKG=$(dpkg-deb -f "$KERNEL_LIBC_DEB" Package)
    SK_IMG_FILE=$(deb_pool_name "$KERNEL_IMAGE_DEB")
    SK_HDR_FILE=$(deb_pool_name "$KERNEL_HEADERS_DEB")
    SK_LIBC_FILE=$(deb_pool_name "$KERNEL_LIBC_DEB")

    INSTALLER_KERNEL_DEB="$KERNEL_IMAGE_DEB"
    INSTALLER_KERNEL_PACKAGES=""
    EXTRA_DEBS="${KERNEL_IMAGE_DEB} ${KERNEL_HEADERS_DEB} ${KERNEL_LIBC_DEB}${EXTRA_DEBS:+ ${EXTRA_DEBS}}"
    EXTRA_PKGS="zstd xz-utils apt-utils dpkg-dev ${EXTRA_PKGS}"

    if [ -z "$OFFLINE_PREFS" ]; then
        OFFLINE_PREFS="${build_tmp}/offline-preferences"
        cat > "$OFFLINE_PREFS" <<'PREF'
Package: linux-image-* linux-headers-*
Pin: release o=Debian
Pin-Priority: -1
PREF
    fi
fi

echo "=== ${PRODUCT_NAME} ISO Builder ${VERSION} (${DEB_ARCH}) via smoothiso ==="
echo "    Output: ${ISO_FILE}"

cd "$SMOOTHISO_DIR"
SMOOTHISO_OFFLINE="${SMOOTHISO_OFFLINE:-1}" \
SMOOTHISO_MANAGE_SMOOTHKERNEL="$MANAGE_SK" \
SMOOTHKERNEL_IMAGE_PACKAGE="$SK_IMG_PKG" \
SMOOTHKERNEL_HEADERS_PACKAGE="$SK_HDR_PKG" \
SMOOTHKERNEL_LIBC_PACKAGE="$SK_LIBC_PKG" \
SMOOTHKERNEL_IMAGE_FILENAME="$SK_IMG_FILE" \
SMOOTHKERNEL_HEADERS_FILENAME="$SK_HDR_FILE" \
SMOOTHKERNEL_LIBC_FILENAME="$SK_LIBC_FILE" \
PRODUCT_PACKAGES="$INSTALLED_PRODUCT_PACKAGES" \
PRODUCT_DEBS_PACKAGES="$PRODUCT_DEBS_PACKAGES" \
WEB_UI_ROOT="${WEB_UI_ROOT:-}" \
WEB_API_PORT="${WEB_API_PORT:-}" \
WEB_API_PREFIX="${WEB_API_PREFIX:-/api/}" \
ADMIN_EXTRA_GROUPS="${ADMIN_EXTRA_GROUPS:-}" \
SMOOTHISO_MANAGE_BRANDING="${SMOOTHISO_MANAGE_BRANDING:-1}" \
OFFLINE_EXTRA_PACKAGES="$EXTRA_PKGS" \
OFFLINE_EXTRA_DEBS="$EXTRA_DEBS" \
OFFLINE_APT_PREFERENCES="$OFFLINE_PREFS" \
INSTALLER_OPTIONAL_FILESYSTEM_PACKAGES="${INSTALLER_OPTIONAL_FILESYSTEM_PACKAGES-}" \
INSTALLER_KERNEL_PACKAGES="$INSTALLER_KERNEL_PACKAGES" \
INSTALLER_KERNEL_DEB="$INSTALLER_KERNEL_DEB" \
INSTALLER_BROWSER_DEFERRED="${INSTALLER_BROWSER_DEFERRED:-1}" \
INSTALLER_GPU_FIRMWARE_PKGS="${GPU_FIRMWARE_PKGS:-}" \
INSTALLER_GPU_FIRMWARE_SUBDIRS="${GPU_FIRMWARE_SUBDIRS:-}" \
ARCH="$DEB_ARCH" \
PRODUCT_NAME="$PRODUCT_NAME" \
PRODUCT_ID="$PRODUCT_ID" \
PRODUCT_HOSTNAME="$PRODUCT_HOSTNAME" \
DATA_DIR="${DATA_DIR:-/var/lib/${PRODUCT_ID}}" \
TLS_DIR="${TLS_DIR:-/etc/${PRODUCT_ID}/tls}" \
HOOKS_DIR="$HOOKS_DIR" \
CACHE_DIR="$CACHE_DIR" \
WORK_DIR="$WORK_DIR" \
ISO_OUTPUT_FILE="$ISO_FILE" \
VERSION="$VERSION" \
DEBIAN_MIRROR="$DEBIAN_MIRROR" \
DEBIAN_SUITE="$DEBIAN_SUITE" \
BOOT_MENU_TITLE="${BOOT_MENU_TITLE:-${PRODUCT_NAME} Install}" \
ISO_LABEL="${ISO_LABEL:-$(printf '%s' "$PRODUCT_ID" | tr '[:lower:]' '[:upper:]')}" \
./build-iso.sh
