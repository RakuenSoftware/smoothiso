#!/bin/bash
# smoothiso — Generic Debian-based installer ISO builder.
#
# Consumed by project wrappers that export the required variables and then
# exec this script. Never called directly.
#
# Required env vars (set by the project wrapper):
#   PRODUCT_NAME        Display name, e.g. "SmoothNAS"
#   PRODUCT_ID          Slug (no spaces), e.g. "smoothnas"
#   VERSION             ISO version string
#   HOOKS_DIR           Absolute path to the project's hooks/ directory
#   CACHE_DIR           Directory for cached upstream ISOs
#   WORK_DIR            Scratch directory for ISO assembly
#   ISO_OUTPUT_FILE     Full path to write the output .iso
#
# Optional env vars (have defaults):
#   DEBIAN_SUITE        Debian suite, default "trixie"
#   ARCH                Architecture, default "amd64"
#   DEBIAN_MIRROR       Debian mirror, default "http://deb.debian.org/debian"
#   BOOT_MENU_TITLE     Boot menu label, default "${PRODUCT_NAME} Install"
#   ISO_LABEL           ISO volume label, default upper-cased PRODUCT_ID
#   AUTO_INSTALL_DISK       Disk for the unattended boot entry, default /dev/sda
#   AUTO_INSTALL_PASSWORD   Admin password for the unattended entry, default "changeme"
#   SMOOTHGUI_FRONTEND_DIR      Installer frontend bundle directory
#   SMOOTHGUI_FRONTEND_REQUIRED  Set to 1 to require SmoothGUI at runtime (default: 1)
#   SMOOTHGUI_FRONTEND_PORT      Frontend bind port (default: 8080)
#   SMOOTHGUI_FRONTEND_BIND      Frontend bind address (default: 0.0.0.0)
#   INSTALLER_BROWSER_DEFERRED  Set to 1 to skip embedding browser packages in
#       the initrd and download them from apt at installer startup instead.
#       Requires internet access at install time; eliminates ~300 MB of
#       browser+X11 packages from the initrd so GRUB can load it cleanly.
#       INSTALLER_BROWSER_PKG and INSTALLER_BROWSER_AUX_PKGS control what is
#       downloaded (same variables used for the embedded path).
#   INSTALLER_KERNEL_PACKAGES   Kernel packages installed by install_packages.
#       Default "linux-image-amd64 linux-headers-amd64". Set to "" if the
#       project ships its own kernel and installs it from packages.sh.
#   INSTALLER_FILESYSTEM_PACKAGES  Filesystem tooling installed on the target.
#       Default "btrfs-progs".
#   INSTALLER_OPTIONAL_FILESYSTEM_PACKAGES  Filesystem tools attempted on the
#       target without failing the install if unavailable. Default
#       "bcachefs-tools".
#   BCACHEFS_APT_CODENAME / BCACHEFS_APT_SUITE  Optional bcachefs APT repo
#       selectors. Defaults to DEBIAN_SUITE / "bcachefs-tools-release".
#   INSTALLER_KERNEL_DEB        Optional path to a linux-image .deb whose
#       vmlinuz replaces the Debian netinst installer kernel. The deb's
#       /lib/modules tree is also staged in the initrd so the running kernel
#       can find its own modules (GPU drivers, etc.).
#   INSTALLER_KERNEL_MODULES_FILTER  Space-separated list of module
#       subdirectory paths (relative to lib/modules/<kver>/) to stage
#       from INSTALLER_KERNEL_DEB instead of the full module tree. Keeps the
#       initrd small when only a subset of modules is needed (e.g. GPU drivers).
#       Always stages modules.* metadata files regardless of the filter.
#       Default: empty (stage all modules).
#       Example: "kernel/drivers/gpu kernel/drivers/video kernel/drivers/iommu"
#   INSTALLER_GPU_FIRMWARE_PKGS  Space-separated list of Debian package names
#       whose /lib/firmware/ contents are staged into the initrd. Uses
#       apt-get download on the build host; requires the relevant repos to be
#       configured. Useful for staging GPU firmware without linux-firmware.
#       Example: "firmware-amd-graphics"
#   INSTALLER_GPU_FIRMWARE_SUBDIRS  Optional space-separated list of subdirs
#       under /lib/firmware to stage from INSTALLER_GPU_FIRMWARE_PKGS instead
#       of the whole package tree. Keeps the initrd small when a package
#       bundles far more firmware than the GPU needs (e.g. staging only "i915"
#       from firmware-intel-graphics, which also ships intel/ and xe/ blobs).
#       Example: "i915"
#   INSTALLER_GPU_KERNEL_MODULES  Space-separated list of installer-kernel GPU
#       module names to stage from the full linux-image package matching the
#       Debian installer kernel. Dependencies and modules.* metadata are
#       included automatically. Example: "amdgpu radeon"
#   INSTALLER_FIRMWARE_PACKAGES  Firmware packages installed on the target.
#       Default "firmware-linux firmware-amd-graphics firmware-intel-graphics".
#   INSTALLER_NETWORK  Set to 0 for an installer that never touches the
#       network: no DHCP probing, no clock sync, no deferred browser download.
#       Requires SMOOTHISO_OFFLINE=1 so every package comes from the ISO.
#       Default 1.
#   INSTALLER_SELECT_LAN_NIC  Set to 1 to ask the operator which NIC is the
#       LAN port and what address it should have (default address
#       INSTALLER_LAN_DEFAULT_ADDR, "192.168.1.1/24"). The answers are exported
#       to hooks as SELECTED_LAN_NIC / SELECTED_LAN_MAC / SELECTED_LAN_ADDR.
#       Unattended installs take them from smoothiso.lan=<name|mac> and
#       smoothiso.lanaddr=<cidr> on the kernel command line.
#   SMOOTHISO_OFFLINE  Set to 1 to put a complete package repository on the
#       ISO so the install needs no network: the Debian base system, every
#       package installer.sh installs, plus the extras below. The build fails
#       if the repository cannot be assembled.
#   OFFLINE_EXTRA_PACKAGES  Additional package names (with dependencies) for
#       the offline repository, e.g. what the project's packages.sh installs.
#   OFFLINE_EXTRA_DEBS  Space-separated paths of local .deb files to add to
#       the offline repository (e.g. a project-built kernel).
#   OFFLINE_APT_SOURCES  Optional file of extra apt source lines used when
#       resolving OFFLINE_EXTRA_PACKAGES. Any signed-by= keyring it names must
#       exist on the build host.
#   OFFLINE_APT_PREFERENCES  Optional apt preferences file applied when
#       resolving the offline package set, e.g. to pin a package out so it
#       never enters the repository.
#   OFFLINE_DEBIAN_KEYRING  Keyring used to verify the Debian mirror while
#       assembling the offline repository. Default
#       /usr/share/keyrings/debian-archive-keyring.gpg.
#
# Hook interface (all optional — absence is not an error):
#   $HOOKS_DIR/embed.sh
#       Called after standard files are staged into the initrd temp dir.
#       Env: INITRD_TMP (path to temp dir being merged into initrd),
#            HOOKS_DIR, and all config vars above.
#       Use this to embed product binaries / assets into the initrd.
#
# Prerequisites: xorriso, isolinux, cpio, gzip, file, curl, dpkg-deb, gcc
set -euo pipefail

SMOOTHISO_DIR="$(cd "$(dirname "$0")" && pwd)"

: "${PRODUCT_NAME:?PRODUCT_NAME must be set by the project wrapper}"
: "${PRODUCT_ID:?PRODUCT_ID must be set by the project wrapper}"
: "${VERSION:?VERSION must be set by the project wrapper}"
: "${HOOKS_DIR:?HOOKS_DIR must be set by the project wrapper}"
: "${CACHE_DIR:?CACHE_DIR must be set by the project wrapper}"
: "${WORK_DIR:?WORK_DIR must be set by the project wrapper}"
: "${ISO_OUTPUT_FILE:?ISO_OUTPUT_FILE must be set by the project wrapper}"

DEBIAN_SUITE="${DEBIAN_SUITE:-trixie}"
ARCH="${ARCH:-amd64}"
DEBIAN_MIRROR="${DEBIAN_MIRROR:-http://deb.debian.org/debian}"
BOOT_MENU_TITLE="${BOOT_MENU_TITLE:-${PRODUCT_NAME} Install}"
ISO_LABEL="${ISO_LABEL:-$(echo "$PRODUCT_ID" | tr '[:lower:]' '[:upper:]')}"
# Defaults for the unattended "Automated Install" boot entry. installer.sh
# parses these from the kernel cmdline (smoothiso.disks / smoothiso.password)
# and feeds them to its existing SELECTED_DISKS / ADMIN_PASSWORD bypass. The
# entry is never the default boot target, so interactive install is unaffected.
AUTO_INSTALL_DISK="${AUTO_INSTALL_DISK:-/dev/sda}"
AUTO_INSTALL_PASSWORD="${AUTO_INSTALL_PASSWORD:-changeme}"
INSTALLER_KERNEL_DEB="${INSTALLER_KERNEL_DEB:-}"
SMOOTHGUI_FRONTEND_DIR="${SMOOTHGUI_FRONTEND_DIR:-}"
SMOOTHGUI_FRONTEND_REQUIRED="${SMOOTHGUI_FRONTEND_REQUIRED:-1}"
SMOOTHGUI_FRONTEND_PORT="${SMOOTHGUI_FRONTEND_PORT:-8080}"
SMOOTHGUI_FRONTEND_BIND="${SMOOTHGUI_FRONTEND_BIND:-0.0.0.0}"
INSTALLER_NETWORK="${INSTALLER_NETWORK:-1}"
SMOOTHISO_OFFLINE="${SMOOTHISO_OFFLINE:-0}"
if [ "$INSTALLER_NETWORK" = "0" ] && [ "$SMOOTHISO_OFFLINE" != "1" ]; then
    echo "ERROR: INSTALLER_NETWORK=0 requires SMOOTHISO_OFFLINE=1 (nothing to install from otherwise)." >&2
    exit 1
fi
_INSTALLER_KERNEL_KVER=""
_INSTALLER_KERNEL_MODULES_STAGE=""

# Per-arch knobs. amd64 boots BIOS+UEFI via isolinux + EFI El Torito;
# arm64 has no BIOS so the source ISO ships no /isolinux tree and the
# repacked ISO carries only the EFI El Torito record. MULTIARCH_TRIPLET
# is the lib path used when staging library files into the initrd.
case "$ARCH" in
    amd64)
        MULTIARCH_TRIPLET="x86_64-linux-gnu"
        BIOS_BOOT=1
        ;;
    arm64)
        MULTIARCH_TRIPLET="aarch64-linux-gnu"
        BIOS_BOOT=0
        ;;
    *)
        echo "ERROR: unsupported ARCH '${ARCH}' (expected amd64 or arm64)" >&2
        exit 1
        ;;
esac

# Target package sets for the offline repository (build_offline_pool). The
# bootloader and core lists must match install_packages in installer.sh; the
# rest are written into the installer's config.sh so both sides share them.
case "$ARCH" in
    amd64) INSTALLER_BOOTLOADER_PACKAGES="grub-efi-amd64 grub-pc-bin efibootmgr" ;;
    arm64) INSTALLER_BOOTLOADER_PACKAGES="grub-efi-arm64 efibootmgr" ;;
esac
INSTALLER_CORE_PACKAGES="lvm2 mdadm openssh-server sudo curl wget ca-certificates systemd-timesyncd systemd-resolved"
INSTALLER_FIRMWARE_PACKAGES="${INSTALLER_FIRMWARE_PACKAGES-firmware-linux firmware-amd-graphics firmware-intel-graphics}"
INSTALLER_KERNEL_PACKAGES="${INSTALLER_KERNEL_PACKAGES-linux-image-${ARCH} linux-headers-${ARCH}}"
INSTALLER_FILESYSTEM_PACKAGES="${INSTALLER_FILESYSTEM_PACKAGES-btrfs-progs}"
INSTALLER_OPTIONAL_FILESYSTEM_PACKAGES="${INSTALLER_OPTIONAL_FILESYSTEM_PACKAGES-bcachefs-tools}"

DEBIAN_ISO_URL="https://cdimage.debian.org/debian-cd/current/${ARCH}/iso-cd/"

# --- Preflight ---

check_prereqs() {
    local missing=()
    for cmd in xorriso cpio gzip file curl dpkg-deb gcc; do
        if ! command -v "$cmd" &>/dev/null; then
            missing+=("$cmd")
        fi
    done
    if [ ${#missing[@]} -gt 0 ]; then
        echo "ERROR: Missing tools: ${missing[*]}"
        exit 1
    fi
    if [ "$BIOS_BOOT" = "1" ] && [ ! -f /usr/lib/ISOLINUX/isohdpfx.bin ]; then
        echo "ERROR: /usr/lib/ISOLINUX/isohdpfx.bin not found. Install isolinux."
        exit 1
    fi
}

collect_apt_deps() {
    local root_pkg="$1"
    local out_file="$2"
    local -A seen
    local -a queue
    local pkg
    local dep_expr
    local dep

    : > "$out_file"
    queue=("$root_pkg")

    while [ ${#queue[@]} -gt 0 ]; do
        pkg="${queue[0]}"
        queue=("${queue[@]:1}")

        [ -n "${seen["$pkg"]+x}" ] && continue
        seen["$pkg"]=1
        printf '%s\n' "$pkg" >> "$out_file"

    while IFS= read -r dep_expr; do
            dep="${dep_expr%%|*}"
            dep="$(printf '%s\n' "$dep" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
            [ -z "$dep" ] && continue
            case "$dep" in
                "<"*">") continue ;;
            esac
            [ -n "${seen["$dep"]+x}" ] || queue+=("$dep")
        done < <(apt-cache depends "$pkg" 2>/dev/null | \
            awk -F': ' '/^  (Depends|Pre-Depends): / {print $2}')
    done

    sort -u "$out_file" -o "$out_file"
}

install_installer_browser() {
    local initrd_tmp="$1"
    local browser_pkg="${INSTALLER_BROWSER_PKG:-firefox-esr}"
    local aux_pkgs="${INSTALLER_BROWSER_AUX_PKGS:-xvfb xinit x11-utils x11-xserver-utils xserver-xorg-core xserver-xorg-input-libinput xserver-xorg-input-evdev xserver-xorg-video-fbdev xserver-xorg-video-vesa xserver-xorg-video-qxl xserver-xorg-video-all xserver-xorg-input-all xfonts-base xfonts-100dpi xfonts-75dpi libegl1 dbus dbus-x11 firmware-linux-free}"

    if [ "${INSTALLER_BROWSER_DEFERRED:-0}" = "1" ]; then
        echo "  INSTALLER_BROWSER_DEFERRED=1: skipping browser embedding; will download at install time."
        return 0
    fi
    local pkg_cache="${CACHE_DIR}/browser-packages"
    local dep_file="${pkg_cache}/deps.txt"
    local selected_file="${pkg_cache}/selected.txt"
    local root_pkgs="${browser_pkg} ${aux_pkgs}"
    local root_pkg

    command -v apt-cache >/dev/null 2>&1 || return 0
    command -v apt-get >/dev/null 2>&1 || return 0

    mkdir -p "$pkg_cache"
    : > "$dep_file"
    for root_pkg in $root_pkgs; do
        local root_dep_file="${pkg_cache}/deps-${root_pkg}.txt"
        if ! collect_apt_deps "$root_pkg" "$root_dep_file"; then
            echo "  WARNING: failed to resolve browser dependency list for ${browser_pkg}; continuing without browser."
            continue
        fi
        cat "$root_dep_file" >> "$dep_file"
    done
    rm -f "${pkg_cache}/deps-"*.txt 2>/dev/null || true
    sort -u "$dep_file" -o "$dep_file"

    : > "$selected_file"
    local -A selected
    local package

    # Try once to download a package; remember failures so we don't retry
    # the same failing download on every iteration of the outer loops. A
    # missing package on the build host (e.g. firmware-linux-free is not
    # in Ubuntu) used to be retried hundreds of times, adding ~30 min to
    # builds.
    _try_download_pkg() {
        local target="$1"
        shopt -s nullglob
        local matches=(
            ${pkg_cache}/${target}_*.deb
            ${pkg_cache}/${target}-*.deb
        )
        shopt -u nullglob
        if [ "${#matches[@]}" -gt 0 ]; then
            return 0
        fi
        if [ -f "${pkg_cache}/.failed-${target}" ]; then
            return 1
        fi
        if (cd "$pkg_cache" && apt-get download --quiet "$target"); then
            return 0
        fi
        : > "${pkg_cache}/.failed-${target}"
        echo "  WARNING: unable to download ${target}; installer browser may be incomplete."
        return 1
    }

    _record_matches() {
        local target="$1"
        shopt -s nullglob
        local matches=(
            ${pkg_cache}/${target}_*.deb
            ${pkg_cache}/${target}-*.deb
        )
        shopt -u nullglob
        for package_file in "${matches[@]}"; do
            selected["$package_file"]=1
        done
    }

    while IFS= read -r package; do
        [ -z "$package" ] && continue
        _try_download_pkg "$package" || true
        _record_matches "$package"
    done < "$dep_file"

    if [ -n "$aux_pkgs" ]; then
        local aux
        for aux in $aux_pkgs; do
            [ -z "$aux" ] && continue
            _try_download_pkg "$aux" || true
            _record_matches "$aux"
        done
    fi
    : > "$selected_file"
    for package_file in "${!selected[@]}"; do
        echo "$package_file" >> "$selected_file"
    done

    if [ ! -s "$selected_file" ]; then
        echo "  WARNING: installer browser dependency cache is empty; installer GUI may not launch."
        return 0
    fi

    # base-files ships only the usr-merge transitional symlinks (./lib ->
    # usr/lib, ./bin -> usr/bin, etc.) and a handful of /etc placeholders.
    # We do not want any of that in the d-i initramfs: the installer needs
    # /lib to remain a real directory so the kernel-module udebs land
    # alongside d-i's existing /lib/modules tree, and the cpio merge step
    # removes-then-replaces directories that disagree with the staging
    # tree (which would also wipe d-i's /lib/modules content). Any other
    # package emitting a ./lib -> usr/lib symlink would have the same
    # effect; tar refuses to write the symlink over an existing real dir
    # and the build aborts. Skip such packages — they exist solely to
    # mark a usr-merged installation.
    shopt -s nullglob
    while IFS= read -r package_file; do
        case "$(basename "$package_file")" in
            base-files_*) continue ;;
        esac
        dpkg-deb -x "$package_file" "$initrd_tmp"
    done < "$selected_file"
    shopt -u nullglob

    if [ -x "${initrd_tmp}/usr/bin/${browser_pkg}" ] || \
       [ -x "${initrd_tmp}/usr/bin/firefox" ]; then
        echo "  Installed installer browser package(s) from ${browser_pkg}."
    else
        echo "  WARNING: installer browser package ${browser_pkg} not available after embedding; installer GUI may not launch."
    fi

    # Firefox enterprise policy: suppress first-run / telemetry / data
    # collection prompts so the kiosk loads straight to the installer URL
    # without a modal overlay. Firefox-ESR reads /etc/firefox/policies/.
    local policies_dir="${initrd_tmp}/etc/firefox/policies"
    mkdir -p "$policies_dir"
    cat > "${policies_dir}/policies.json" << 'POLICIES'
{
  "policies": {
    "DisableAppUpdate": true,
    "DisableFirefoxStudies": true,
    "DisableTelemetry": true,
    "DisableFeedbackCommands": true,
    "DisableProfileImport": true,
    "DisableFirefoxAccounts": true,
    "DisablePocket": true,
    "DontCheckDefaultBrowser": true,
    "OverrideFirstRunPage": "",
    "OverridePostUpdatePage": "",
    "PasswordManagerEnabled": false,
    "PromptForDownloadLocation": false,
    "NetworkPrediction": false,
    "OfferToSaveLogins": false,
    "DNSOverHTTPS": { "Enabled": false }
  }
}
POLICIES
}

install_gpu_firmware() {
    local initrd_tmp="$1"
    [ -z "${INSTALLER_GPU_FIRMWARE_PKGS:-}" ] && return 0

    local fw_cache="${CACHE_DIR}/gpu-firmware"
    mkdir -p "$fw_cache"

    # Source-package pool paths for packages not in standard apt sources
    # (e.g. non-free-firmware on Ubuntu CI runners).
    # Keyed by binary package name, value is pool/component/src-prefix.
    local _amd_pool="non-free-firmware/f/firmware-nonfree"
    # Intel GPU firmware (firmware-intel-graphics: i915 DMC/GuC/HuC) is built
    # from src:firmware-nonfree — NOT intel-microcode (that is CPU microcode
    # and contains no i915/ blobs).
    local _intel_pool="non-free-firmware/f/firmware-nonfree"
    local _realtek_pool="non-free-firmware/f/firmware-nonfree"

    _fw_pool_path() {
        case "$1" in
            firmware-amd-graphics)  echo "$_amd_pool" ;;
            firmware-intel-graphics) echo "$_intel_pool" ;;
            firmware-realtek)       echo "$_realtek_pool" ;;
            *) echo "" ;;
        esac
    }

    local pkg
    for pkg in $INSTALLER_GPU_FIRMWARE_PKGS; do
        echo "  Staging GPU firmware from ${pkg}..."

        shopt -s nullglob
        local -a matches=("${fw_cache}/${pkg}_"*.deb "${fw_cache}/${pkg}-"*.deb)
        shopt -u nullglob

        if [ "${#matches[@]}" -eq 0 ]; then
            # Try apt-get download first (works on Debian build hosts).
            if command -v apt-get >/dev/null 2>&1; then
                (cd "$fw_cache" && apt-get download --quiet "$pkg" 2>&1) || true
            fi
            shopt -s nullglob
            matches=("${fw_cache}/${pkg}_"*.deb "${fw_cache}/${pkg}-"*.deb)
            shopt -u nullglob
        fi

        if [ "${#matches[@]}" -eq 0 ]; then
            # Fall back to direct Debian mirror fetch (works on Ubuntu CI runners).
            local pool_path
            pool_path=$(_fw_pool_path "$pkg")
            if [ -n "$pool_path" ]; then
                local pool_url="${DEBIAN_MIRROR:-http://deb.debian.org/debian}/pool/${pool_path}/"
                local deb_name
                deb_name=$(curl -sL --retry 5 --retry-all-errors --retry-delay 5 "$pool_url" \
                    | grep -oP "href=\"${pkg}_[^\"]*_all\\.deb\"" \
                    | tail -1 | tr -d '"' | sed 's/href=//')
                if [ -n "$deb_name" ]; then
                    echo "    Fetching ${deb_name} from Debian mirror..."
                    curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 -o "${fw_cache}/${deb_name}" "${pool_url}${deb_name}" || true
                fi
                shopt -s nullglob
                matches=("${fw_cache}/${pkg}_"*.deb "${fw_cache}/${pkg}-"*.deb)
                shopt -u nullglob
            fi
        fi

        if [ "${#matches[@]}" -eq 0 ]; then
            echo "  WARNING: ${pkg} not found; GPU firmware absent (installer may fail on some hardware)."
            continue
        fi

        local deb
        for deb in "${matches[@]}"; do
            local fw_tmp
            local staged=0
            fw_tmp=$(mktemp -d)
            dpkg-deb -x "$deb" "$fw_tmp"
            for firmware_dir in "$fw_tmp/lib/firmware" "$fw_tmp/usr/lib/firmware"; do
                [ -d "$firmware_dir" ] || continue
                mkdir -p "${initrd_tmp}/lib/firmware"
                if [ -n "${INSTALLER_GPU_FIRMWARE_SUBDIRS:-}" ]; then
                    # Stage only the requested subdirs (e.g. "i915") so a broad
                    # package does not bloat the initrd.
                    local _sd
                    for _sd in $INSTALLER_GPU_FIRMWARE_SUBDIRS; do
                        [ -e "$firmware_dir/$_sd" ] || continue
                        mkdir -p "${initrd_tmp}/lib/firmware/$(dirname "$_sd")"
                        cp -a --no-clobber "$firmware_dir/$_sd" "${initrd_tmp}/lib/firmware/$_sd"
                        staged=1
                    done
                else
                    cp -a --no-clobber "$firmware_dir/." "${initrd_tmp}/lib/firmware/"
                    staged=1
                fi
            done
            if [ "$staged" = "1" ]; then
                echo "    Staged firmware from $(basename "$deb")."
            else
                echo "    WARNING: $(basename "$deb") did not contain lib/firmware or usr/lib/firmware."
            fi
            rm -rf "$fw_tmp"
        done
    done
}

install_full_busybox() {
    local initrd_tmp="$1"
    local cache_dir="${CACHE_DIR}/busybox-packages"
    local busybox_pkg=""
    local busybox_deb=""

    if ! command -v apt >/dev/null 2>&1; then
        return 0
    fi

    mkdir -p "$cache_dir"

    for busybox_pkg in busybox-static busybox; do
        local extracted busybox_tmp
        local -a candidates=()

        shopt -s nullglob
        candidates=(
            ${cache_dir}/${busybox_pkg}_*${ARCH}.deb
            ${cache_dir}/${busybox_pkg}_*.deb
            ${cache_dir}/${busybox_pkg}-*.deb
        )
        shopt -u nullglob

        if [ "${#candidates[@]}" -eq 0 ]; then
            (cd "$cache_dir" && apt download "$busybox_pkg" >/dev/null 2>&1) || {
                continue
            }
            shopt -s nullglob
            candidates=(
                ${cache_dir}/${busybox_pkg}_*${ARCH}.deb
                ${cache_dir}/${busybox_pkg}_*.deb
                ${cache_dir}/${busybox_pkg}-*.deb
            )
            shopt -u nullglob
            [ "${#candidates[@]}" -eq 0 ] && continue
        fi

        busybox_deb="${candidates[0]}"
        extracted="$(mktemp -d)"
        dpkg-deb -x "$busybox_deb" "$extracted/pkg"
        if [ -x "$extracted/pkg/usr/bin/busybox" ] && \
            "$extracted/pkg/usr/bin/busybox" --list 2>/dev/null | grep -q '^httpd$'; then
            mkdir -p "${initrd_tmp}/usr/bin"
            cp "$extracted/pkg/usr/bin/busybox" "${initrd_tmp}/usr/bin/busybox"
            chmod +x "${initrd_tmp}/usr/bin/busybox"
            rm -rf "$extracted"
            echo "  Installed BusyBox ${busybox_pkg} (httpd enabled)."
            return 0
        fi
        rm -rf "$extracted"
    done

    echo "  WARNING: unable to embed a BusyBox build with httpd support."
    return 0
}

# --- Download ---

download_iso() {
    mkdir -p "$CACHE_DIR"
    local cached="${CACHE_DIR}/debian-netinst.iso"
    if [ -f "$cached" ]; then
        echo "Using cached: $cached" >&2
        echo "$cached"; return
    fi
    echo "Finding latest Debian ${DEBIAN_SUITE} netinst (${ARCH})..." >&2
    local name listing attempt tmp
    tmp="${cached}.tmp"
    for attempt in 1 2 3; do
        listing="$(curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 "$DEBIAN_ISO_URL" || true)"
        name="$(printf '%s\n' "$listing" \
            | sed -n "s/.*href=\"\\(debian-[^\"]*-${ARCH}-netinst\\.iso\\)\".*/\\1/p" \
            | awk '!/^debian-(edu|mac)-/ { print; exit }')"
        if [ -n "$name" ]; then
            echo "Downloading $name..." >&2
            rm -f "$tmp"
            if curl -fSL --retry 5 --retry-all-errors --retry-delay 5 -o "$tmp" "${DEBIAN_ISO_URL}${name}"; then
                mv "$tmp" "$cached"
                echo "$cached"
                return
            fi
        fi
        [ "$attempt" -lt 3 ] && sleep "$((attempt * 10))"
    done
    rm -f "$tmp"
    echo "ERROR: Cannot find netinst ISO" >&2
    exit 1
}

# --- Extract only what we need from the ISO ---

extract_iso() {
    local src="$1"
    echo "Extracting boot files from ISO..."
    rm -rf "$WORK_DIR"
    mkdir -p "$WORK_DIR"

    local install_dir=""
    local candidate
    local listing
    listing=$(xorriso -indev "$src" -ls / 2>/dev/null | sed "s/^[[:space:]]*'\\([^']*\\)'.*$/\\1/")
    # Debian historically uses a short-name install dir per arch:
    #   amd64 -> /install.amd, arm64 -> /install.a64.
    local arch_short
    case "$ARCH" in
        amd64) arch_short="amd" ;;
        arm64) arch_short="a64" ;;
        *)     arch_short="$ARCH" ;;
    esac
    for candidate in "/install.${ARCH}" "/install.${arch_short}" "/install"; do
        if echo "$listing" | grep -Eq "^${candidate#/}$"; then
            install_dir="$candidate"
            break
        fi
    done
    if [ -z "$install_dir" ]; then
        echo "ERROR: Cannot find installer directory on source ISO."
        exit 1
    fi

    local tmp_pool
    tmp_pool=$(mktemp -d)

    local -a extract_args=(
        -osirrox on -indev "$src"
        -extract "$install_dir" "$WORK_DIR/install.${ARCH}"
        -extract /boot          "$WORK_DIR/boot"
        -extract /EFI           "$WORK_DIR/EFI"
        -extract /.disk         "$WORK_DIR/.disk"
        -extract /pool          "$tmp_pool/pool"
    )
    # /isolinux only exists on the BIOS-bootable amd64 netinst.
    if [ "$BIOS_BOOT" = "1" ]; then
        extract_args+=(-extract /isolinux "$WORK_DIR/isolinux")
    fi
    xorriso "${extract_args[@]}" 2>&1

    chmod -R u+w "$WORK_DIR"
    chmod -R u+w "$tmp_pool"

    POOL_DIR="$tmp_pool/pool"
}

# --- Optionally replace installer kernel with a project-supplied .deb ---

replace_installer_kernel() {
    [ -z "$INSTALLER_KERNEL_DEB" ] && return 0
    echo "Replacing installer kernel with $(basename "$INSTALLER_KERNEL_DEB")..."
    local kextract
    kextract=$(mktemp -d)
    dpkg-deb -x "$INSTALLER_KERNEL_DEB" "$kextract"

    local vmlinuz
    vmlinuz=$(find "$kextract/boot" -name "vmlinuz-*" -type f | head -1)
    if [ -z "$vmlinuz" ]; then
        echo "ERROR: No vmlinuz found in $(basename "$INSTALLER_KERNEL_DEB")" >&2
        rm -rf "$kextract"
        exit 1
    fi
    _INSTALLER_KERNEL_KVER=$(basename "$vmlinuz" | sed 's/^vmlinuz-//')
    local kmod_src="$kextract/lib/modules/$_INSTALLER_KERNEL_KVER"
    if [ ! -d "$kmod_src" ]; then
        echo "ERROR: No modules directory for $_INSTALLER_KERNEL_KVER in $(basename "$INSTALLER_KERNEL_DEB")" >&2
        rm -rf "$kextract"
        exit 1
    fi

    cp "$vmlinuz" "$WORK_DIR/install.${ARCH}/vmlinuz"
    echo "  Installer vmlinuz: $_INSTALLER_KERNEL_KVER"

    _INSTALLER_KERNEL_MODULES_STAGE=$(mktemp -d)
    if [ -n "${INSTALLER_KERNEL_MODULES_FILTER:-}" ]; then
        # Selective staging: only copy the listed subdirectories.
        # Always copy modules.* metadata so modprobe and Xorg autoloading
        # can resolve aliases and dependencies for the staged modules.
        local _filter_path
        for _filter_path in $INSTALLER_KERNEL_MODULES_FILTER; do
            if [ -d "${kmod_src}/${_filter_path}" ]; then
                mkdir -p "${_INSTALLER_KERNEL_MODULES_STAGE}/${_filter_path}"
                cp -a "${kmod_src}/${_filter_path}/." \
                    "${_INSTALLER_KERNEL_MODULES_STAGE}/${_filter_path}/"
            fi
        done
        local _meta
        for _meta in "${kmod_src}"/modules.*; do
            [ -f "$_meta" ] && cp "$_meta" "$_INSTALLER_KERNEL_MODULES_STAGE/"
        done
    else
        cp -a "$kmod_src/." "$_INSTALLER_KERNEL_MODULES_STAGE/"
    fi
    rm -rf "$kextract"
    echo "  Staged $(find "$_INSTALLER_KERNEL_MODULES_STAGE" -name '*.ko*' | wc -l) kernel modules."
}

find_installer_linux_image_deb() {
    local kver="$1"
    local pkg="linux-image-${kver}"
    local kernel_cache="${CACHE_DIR}/kernel-packages"
    local deb=""

    deb=$(find "${POOL_DIR}" -type f \( \
        -name "${pkg}_*_${ARCH}.deb" -o \
        -name "${pkg}-unsigned_*_${ARCH}.deb" \
    \) -print -quit)
    if [ -n "$deb" ]; then
        printf '%s\n' "$deb"
        return 0
    fi

    mkdir -p "$kernel_cache"
    shopt -s nullglob
    local -a matches=(
        "${kernel_cache}/${pkg}_"*"_${ARCH}.deb"
        "${kernel_cache}/${pkg}-unsigned_"*"_${ARCH}.deb"
    )
    shopt -u nullglob
    if [ "${#matches[@]}" -gt 0 ]; then
        printf '%s\n' "${matches[0]}"
        return 0
    fi

    if command -v apt-get >/dev/null 2>&1; then
        (cd "$kernel_cache" && apt-get download --quiet "$pkg" >/dev/null 2>&1) || true
        shopt -s nullglob
        matches=(
            "${kernel_cache}/${pkg}_"*"_${ARCH}.deb"
            "${kernel_cache}/${pkg}-unsigned_"*"_${ARCH}.deb"
        )
        shopt -u nullglob
        if [ "${#matches[@]}" -gt 0 ]; then
            printf '%s\n' "${matches[0]}"
            return 0
        fi
    fi

    local packages_url="${DEBIAN_MIRROR%/}/dists/${DEBIAN_SUITE}/main/binary-${ARCH}/Packages.gz"
    local filename=""
    filename=$(curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 "$packages_url" | gzip -dc | awk -v pkg="$pkg" '
        BEGIN { RS = ""; FS = "\n" }
        {
            if (printed) {
                next
            }
            found = 0
            file = ""
            for (i = 1; i <= NF; i++) {
                if ($i == "Package: " pkg) found = 1
                if ($i ~ /^Filename: /) file = substr($i, 11)
            }
            if (found && file != "") {
                print file
                printed = 1
            }
        }
    ') || true
    if [ -n "$filename" ]; then
        deb="${kernel_cache}/$(basename "$filename")"
        if [ ! -f "$deb" ]; then
            curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 -o "$deb" "${DEBIAN_MIRROR%/}/${filename}" || true
        fi
        if [ -f "$deb" ]; then
            printf '%s\n' "$deb"
            return 0
        fi
    fi

    return 1
}

stage_installer_gpu_kernel_modules() {
    local initrd_tmp="$1"
    local requested="${INSTALLER_GPU_KERNEL_MODULES:-}"
    [ -z "$requested" ] && return 0

    if [ -n "${_INSTALLER_KERNEL_KVER:-}" ]; then
        echo "  INSTALLER_GPU_KERNEL_MODULES is ignored with INSTALLER_KERNEL_DEB; use INSTALLER_KERNEL_MODULES_FILTER instead."
        return 0
    fi

    local kver=""
    if [ -d "${initrd_tmp}/lib/modules" ]; then
        kver=$(find "${initrd_tmp}/lib/modules" -maxdepth 1 -mindepth 1 -type d \
            -printf '%f\n' -quit 2>/dev/null)
    fi
    if [ -z "$kver" ]; then
        echo "  WARNING: cannot stage GPU modules; installer kernel version not found."
        return 0
    fi

    local kernel_deb=""
    if ! kernel_deb=$(find_installer_linux_image_deb "$kver"); then
        echo "  WARNING: linux-image-${kver} not found; GPU kernel modules were not staged."
        return 0
    fi

    echo "  Staging GPU kernel modules (${requested}) from $(basename "$kernel_deb")..."
    local kernel_tmp
    kernel_tmp=$(mktemp -d)
    dpkg-deb -x "$kernel_deb" "$kernel_tmp"

    local module_root=""
    if [ -d "$kernel_tmp/lib/modules/$kver" ]; then
        module_root="$kernel_tmp/lib/modules/$kver"
    elif [ -d "$kernel_tmp/usr/lib/modules/$kver" ]; then
        module_root="$kernel_tmp/usr/lib/modules/$kver"
    fi
    if [ -z "$module_root" ]; then
        echo "  WARNING: linux-image package did not contain modules for ${kver}."
        rm -rf "$kernel_tmp"
        return 0
    fi
    if [ ! -e "$kernel_tmp/lib" ] && [ -d "$kernel_tmp/usr/lib" ]; then
        ln -s usr/lib "$kernel_tmp/lib"
    fi
    if { [ ! -f "$module_root/modules.dep" ] || [ ! -f "$module_root/modules.alias" ]; } && \
        command -v depmod >/dev/null 2>&1; then
        depmod -b "$kernel_tmp" "$kver" >/dev/null 2>&1 || \
            echo "  WARNING: depmod failed for linux-image-${kver}; GPU module dependencies may be incomplete."
    fi

    mkdir -p "${initrd_tmp}/lib/modules/${kver}"
    local meta
    for meta in "$module_root"/modules.*; do
        [ -f "$meta" ] && cp -a "$meta" "${initrd_tmp}/lib/modules/${kver}/"
    done

    local dep_file="${module_root}/modules.dep"
    local softdep_file="${module_root}/modules.softdep"
    declare -A seen_rel=()
    local -a ordered_rels=()

    _module_rel_for_name() {
        local name="$1"
        local candidate
        for candidate in "$name" "${name//-/_}" "${name//_/-}"; do
            local rel
            rel=$(find "$module_root" -type f \( -name "${candidate}.ko" -o -name "${candidate}.ko.*" \) \
                -printf '%P\n' -quit 2>/dev/null)
            if [ -n "$rel" ]; then
                printf '%s\n' "$rel"
                return 0
            fi
        done
    }

    _module_info_strings() {
        local rel="$1"
        case "$rel" in
            *.ko.xz)
                command -v xzcat >/dev/null 2>&1 && xzcat "${module_root}/${rel}"
                ;;
            *.ko.zst)
                command -v zstdcat >/dev/null 2>&1 && zstdcat "${module_root}/${rel}"
                ;;
            *.ko.gz)
                gzip -dc "${module_root}/${rel}"
                ;;
            *)
                cat "${module_root}/${rel}"
                ;;
        esac 2>/dev/null | strings 2>/dev/null || true
    }

    _module_dependency_rels() {
        local rel="$1"
        local dep dep_line dep_module
        if [ -f "$dep_file" ]; then
            dep_line=$(awk -F: -v rel="$rel" '$1 == rel { print $2; exit }' "$dep_file")
            for dep in $dep_line; do
                printf '%s\n' "$dep"
            done
            [ -n "$dep_line" ] && return 0
        fi

        dep_line=$(_module_info_strings "$rel" | awk '
            !printed && /^depends=/ {
                print substr($0, 9)
                printed = 1
            }
        ' | tr ',' ' ')
        for dep_module in $dep_line; do
            dep=$(_module_rel_for_name "$dep_module")
            if [ -n "$dep" ]; then
                printf '%s\n' "$dep"
            else
                echo "    WARNING: dependency module ${dep_module} not found in linux-image-${kver}." >&2
            fi
        done
    }

    _stage_module_rel() {
        local rel="$1"
        local dep
        [ -n "${seen_rel["$rel"]+x}" ] && return 0
        seen_rel["$rel"]=1

        while IFS= read -r dep; do
            [ -n "$dep" ] && _stage_module_rel "$dep"
        done < <(_module_dependency_rels "$rel")

        if [ -f "${module_root}/${rel}" ]; then
            mkdir -p "${initrd_tmp}/lib/modules/${kver}/$(dirname "$rel")"
            cp -a --no-clobber "${module_root}/${rel}" \
                "${initrd_tmp}/lib/modules/${kver}/${rel}"
            ordered_rels+=("$rel")
        else
            echo "    WARNING: dependency ${rel} not found in linux-image-${kver}."
        fi

        if [ -f "$softdep_file" ]; then
            local module_file module_name dep_module dep_rel
            module_file=$(basename "$rel")
            module_name="${module_file%%.ko*}"
            while IFS= read -r dep_module; do
                [ -z "$dep_module" ] && continue
                dep_rel=$(_module_rel_for_name "$dep_module")
                if [ -n "$dep_rel" ]; then
                    _stage_module_rel "$dep_rel"
                else
                    echo "    WARNING: soft dependency module ${dep_module} not found in linux-image-${kver}."
                fi
            done < <(awk -v module="$module_name" '
                $1 == "softdep" && $2 == module {
                    for (i = 3; i <= NF; i++) {
                        if ($i != "pre:" && $i != "post:") print $i
                    }
                }
            ' "$softdep_file")
        fi
    }

    local module rel
    for module in $requested; do
        rel=$(_module_rel_for_name "$module")
        if [ -n "$rel" ]; then
            _stage_module_rel "$rel"
        else
            echo "    WARNING: module ${module} not found in linux-image-${kver}."
        fi
    done

    if [ "${#ordered_rels[@]}" -gt 0 ]; then
        printf '%s\n' "${ordered_rels[@]}" > "${initrd_tmp}/smoothiso-gpu-modules.list"
    fi

    echo "    Staged ${#seen_rel[@]} GPU module file(s)."
    rm -rf "$kernel_tmp"
}

# --- Stage installer files and kernel modules into initrd ---

setup_initrd() {
    echo "Injecting modules + installer + hooks into initrd..."
    local tmp
    tmp=$(mktemp -d)

    # Mirror the d-i initramfs layout: trixie's d-i is usr-merged,
    # so /lib, /bin, /sbin are symlinks to usr/{lib,bin,sbin}. Create
    # the same symlinks in our staging tree before anything else
    # writes to /lib — otherwise mkdir / cp would create /lib as a
    # real directory and the cpio merge step would later try to copy
    # that directory onto the d-i symlink and abort.
    mkdir -p "${tmp}/usr/lib" "${tmp}/usr/bin" "${tmp}/usr/sbin"
    ln -sf usr/lib "${tmp}/lib"
    ln -sf usr/bin "${tmp}/bin"
    ln -sf usr/sbin "${tmp}/sbin"

    # Extract hardware modules from udebs.
    local udeb_patterns=(
        "scsi-core-modules-*-${ARCH}-di_*.udeb"
        "scsi-modules-*-${ARCH}-di_*.udeb"
        "sata-modules-*-${ARCH}-di_*.udeb"
        "nic-modules-*-${ARCH}-di_*.udeb"
        "nic-shared-modules-*-${ARCH}-di_*.udeb"
        "pata-modules-*-${ARCH}-di_*.udeb"
        "md-modules-*-${ARCH}-di_*.udeb"
        "multipath-modules-*-${ARCH}-di_*.udeb"
        "ext4-modules-*-${ARCH}-di_*.udeb"
        "dm-modules-*-${ARCH}-di_*.udeb"
        "usb-storage-modules-*-${ARCH}-di_*.udeb"
    )

    for pattern in "${udeb_patterns[@]}"; do
        local udeb
        udeb=$(find "${POOL_DIR}" -name "$pattern" | head -1)
        if [ -n "$udeb" ]; then
            echo "  Extracting modules from $(basename "$udeb")..."
            local udeb_tmp
            udeb_tmp=$(mktemp -d)
            dpkg-deb -x "$udeb" "$udeb_tmp"

            local kver
            kver=$(find "$udeb_tmp/lib/modules" -maxdepth 1 -mindepth 1 -type d \
                -printf '%f\n' 2>/dev/null | head -1)
            if [ -n "$kver" ]; then
                # Stage at /lib/modules (modprobe's only search path).
                # The browser packages already laid down a usr-merged
                # `lib -> usr/lib` symlink earlier, so we cannot extract
                # the udeb directly with dpkg-deb (tar refuses to write
                # through the directory symlink). cp follows the symlink,
                # so files land at the resolved /usr/lib/modules path
                # while the /lib/modules symlink keeps modprobe happy.
                mkdir -p "${tmp}/lib/modules/${kver}"
                cp -a --no-clobber -r "$udeb_tmp/lib/modules/${kver}/." \
                    "${tmp}/lib/modules/${kver}/" 2>/dev/null || true
            fi

            rm -rf "$udeb_tmp"
        fi
    done

    if [ -n "$_INSTALLER_KERNEL_KVER" ] && [ -d "$_INSTALLER_KERNEL_MODULES_STAGE" ]; then
        echo "  Staging custom installer kernel modules ($_INSTALLER_KERNEL_KVER)..."
        mkdir -p "${tmp}/lib/modules/$_INSTALLER_KERNEL_KVER"
        cp -a "$_INSTALLER_KERNEL_MODULES_STAGE/." "${tmp}/lib/modules/$_INSTALLER_KERNEL_KVER/"
    fi

    stage_installer_gpu_kernel_modules "$tmp"

    # Partitioning and filesystem tools.
    echo "  Extracting partitioning tools from pool..."
    local pkg_tmp
    pkg_tmp=$(mktemp -d)

    # Helper: extract a deb/udeb into pkg_tmp, copy binaries/libs to $tmp.
    extract_bins() {
        local deb="$1"; shift
        dpkg-deb -x "$deb" "$pkg_tmp/pkg"
        for bin in "$@"; do
            local src
            src=$(find "$pkg_tmp/pkg" -name "$bin" -type f | head -1)
            if [ -n "$src" ]; then
                mkdir -p "${tmp}/usr/sbin"
                cp "$src" "${tmp}/usr/sbin/${bin}"
                chmod +x "${tmp}/usr/sbin/${bin}"
            fi
        done
        find "$pkg_tmp/pkg" -name '*.so*' -type f | while read -r lib; do
            mkdir -p "${tmp}/usr/lib/${MULTIARCH_TRIPLET}"
            cp "$lib" "${tmp}/usr/lib/${MULTIARCH_TRIPLET}/"
        done
        if [ -d "$pkg_tmp/pkg/usr/sbin" ]; then
            find "$pkg_tmp/pkg/usr/sbin" -type l | while read -r link; do
                local name target
                name=$(basename "$link")
                target=$(readlink "$link")
                mkdir -p "${tmp}/usr/sbin"
                ln -sf "$target" "${tmp}/usr/sbin/${name}"
            done || true
        fi
        find "$pkg_tmp/pkg" -path '*/lib/*' -type l 2>/dev/null | while read -r link; do
            local name target
            name=$(basename "$link")
            target=$(readlink "$link")
            mkdir -p "${tmp}/usr/lib/${MULTIARCH_TRIPLET}"
            ln -sf "$target" "${tmp}/usr/lib/${MULTIARCH_TRIPLET}/${name}"
        done || true
        rm -rf "$pkg_tmp/pkg"
    }

    local lvm_udeb; lvm_udeb=$(find "${POOL_DIR}" -name 'lvm2-udeb_*.udeb' | head -1)
    [ -n "$lvm_udeb" ] && extract_bins "$lvm_udeb" lvm

    local libaio_udeb; libaio_udeb=$(find "${POOL_DIR}" -name 'libaio1-udeb_*.udeb' | head -1)
    [ -n "$libaio_udeb" ] && extract_bins "$libaio_udeb"

    local dm_udeb; dm_udeb=$(find "${POOL_DIR}" -name 'libdevmapper*-udeb_*.udeb' | head -1)
    [ -n "$dm_udeb" ] && extract_bins "$dm_udeb"

    # dmsetup is required so partition_single can rebuild /dev/mapper/* and
    # /dev/${VG}/${LV} when the d-i initrd ships without LVM udev rules.
    local dmsetup_udeb; dmsetup_udeb=$(find "${POOL_DIR}" -name 'dmsetup-udeb_*.udeb' | head -1)
    [ -n "$dmsetup_udeb" ] && extract_bins "$dmsetup_udeb" dmsetup

    local mdadm_udeb; mdadm_udeb=$(find "${POOL_DIR}" -name 'mdadm-udeb_*.udeb' | head -1)
    [ -n "$mdadm_udeb" ] && extract_bins "$mdadm_udeb" mdadm

    local e2fs_udeb; e2fs_udeb=$(find "${POOL_DIR}" -name 'e2fsprogs-udeb_*.udeb' | head -1)
    [ -n "$e2fs_udeb" ] && extract_bins "$e2fs_udeb" mke2fs

    local libext2_deb; libext2_deb=$(find "${POOL_DIR}" -name 'libext2fs2t64_*.deb' | head -1)
    [ -n "$libext2_deb" ] && extract_bins "$libext2_deb"

    local libcomerr_deb; libcomerr_deb=$(find "${POOL_DIR}" -name 'libcom-err2_*.deb' | head -1)
    [ -n "$libcomerr_deb" ] && extract_bins "$libcomerr_deb"

    local fat_udeb; fat_udeb=$(find "${POOL_DIR}" -name 'dosfstools-udeb_*.udeb' | head -1)
    [ -n "$fat_udeb" ] && extract_bins "$fat_udeb" mkfs.fat
    mkdir -p "${tmp}/usr/sbin"
    ln -sf mkfs.fat "${tmp}/usr/sbin/mkfs.vfat"

    local utillinux_deb; utillinux_deb=$(find "${POOL_DIR}" -name 'util-linux_*.deb' | head -1)
    if [ -n "$utillinux_deb" ]; then
        dpkg-deb -x "$utillinux_deb" "$pkg_tmp/pkg"
        [ -f "$pkg_tmp/pkg/usr/sbin/wipefs" ] && \
            cp "$pkg_tmp/pkg/usr/sbin/wipefs" "${tmp}/usr/sbin/" && \
            chmod +x "${tmp}/usr/sbin/wipefs"
        rm -rf "$pkg_tmp/pkg"
    fi

    local libstdcpp_deb; libstdcpp_deb=$(find "${POOL_DIR}" -name 'libstdc++6_*.deb' | head -1)
    [ -n "$libstdcpp_deb" ] && extract_bins "$libstdcpp_deb"

    local gdisk_deb="${CACHE_DIR}/gdisk.deb"
    if [ ! -f "$gdisk_deb" ]; then
        echo "  Downloading gdisk..."
        local gdisk_url="http://deb.debian.org/debian/pool/main/g/gdisk/"
        local gdisk_name
        gdisk_name=$(curl -sL --retry 5 --retry-all-errors --retry-delay 5 "$gdisk_url" \
            | grep -oP "href=\"gdisk_[^\"]*_${ARCH}\\.deb\"" \
            | tail -1 | tr -d '"' | sed 's/href=//')
        if [ -n "$gdisk_name" ]; then
            curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 -o "$gdisk_deb" "${gdisk_url}${gdisk_name}"
        fi
    fi
    [ -f "$gdisk_deb" ] && extract_bins "$gdisk_deb" sgdisk || \
        echo "  WARNING: gdisk not found, sgdisk will not be available"

    local whiptail_deb; whiptail_deb=$(find "${POOL_DIR}" -name 'whiptail_*.deb' | head -1)
    if [ -n "$whiptail_deb" ]; then
        dpkg-deb -x "$whiptail_deb" "$pkg_tmp/pkg"
        mkdir -p "${tmp}/usr/bin"
        cp "$pkg_tmp/pkg/usr/bin/whiptail" "${tmp}/usr/bin/"
        chmod +x "${tmp}/usr/bin/whiptail"
        rm -rf "$pkg_tmp/pkg"
    else
        echo "  WARNING: whiptail not found, falling back to text prompts"
    fi

    local popt_udeb; popt_udeb=$(find "${POOL_DIR}" \
        -name 'libpopt0-udeb_*.udeb' -o -name 'libpopt0_*.deb' | head -1)
    [ -n "$popt_udeb" ] && extract_bins "$popt_udeb"

    install_full_busybox "$tmp"
    install_installer_browser "$tmp"
    install_gpu_firmware "$tmp"

    rm -rf "$pkg_tmp"

    # Bundle debootstrap.
    local dbs_udeb
    dbs_udeb=$(find "${POOL_DIR}" -name 'debootstrap-udeb_*_all.udeb' | head -1)
    if [ -n "$dbs_udeb" ]; then
        echo "  Bundling debootstrap from $(basename "$dbs_udeb")..."
        dpkg-deb -x "$dbs_udeb" "$tmp"
    fi

    # Compile pkgdetails (required by debootstrap).
    echo "  Building pkgdetails..."
    local pkgdetails_src="/tmp/pkgdetails.c"
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 \
        "https://salsa.debian.org/installer-team/base-installer/-/raw/master/pkgdetails.c" \
        -o "$pkgdetails_src"
    mkdir -p "${tmp}/usr/lib/debootstrap"
    if gcc -static -o "${tmp}/usr/lib/debootstrap/pkgdetails" "$pkgdetails_src"; then
        echo "  pkgdetails compiled successfully"
    else
        echo "  WARNING: pkgdetails compile failed -- debootstrap will need perl"
    fi
    rm -f "$pkgdetails_src"

    # Generic installer and firstboot scripts.
    cp "${SMOOTHISO_DIR}/installer.sh" "${tmp}/smoothiso-installer"
    chmod +x "${tmp}/smoothiso-installer"
    cp "${SMOOTHISO_DIR}/firstboot.sh" "${tmp}/smoothiso-firstboot"
    chmod +x "${tmp}/smoothiso-firstboot"

    # Embed preseed that hands off to the generic installer.
    # Mirror installer output to /dev/ttyS0 so that operators can debug a
    # frozen install via the serial console — /dev/console resolves to
    # /dev/tty0 (last `console=` on the kernel cmdline) which is hidden under
    # Xorg/Firefox once the SmoothGUI kiosk launches, leaving the visible
    # screen useless for diagnostics. Tee handles the case where ttyS0
    # doesn't exist (no serial port) by failing silently to /dev/null.
    cat > "${tmp}/preseed.cfg" << 'PRESEED'
d-i preseed/early_command string sh -c 'exec /smoothiso-installer < /dev/console 2>&1 | tee /dev/ttyS0 > /dev/console'
PRESEED

    # Write the product config file read by the installer at runtime.
    mkdir -p "${tmp}/smoothiso-hooks"
    # Quote INSTALLER_KERNEL_PACKAGES carefully — the project wrapper
    # may set it to the empty string to opt out of Debian's kernel,
    # and we need to preserve that distinction (set-but-empty vs unset)
    # so installer.sh's `${VAR-default}` expansion respects it.
    # Determine the in-initrd frontend dir only when assets will be bundled.
    local _initrd_frontend_dir=""
    if [ -n "${SMOOTHGUI_FRONTEND_DIR}" ] && [ -d "${SMOOTHGUI_FRONTEND_DIR}" ]; then
        _initrd_frontend_dir="/smoothiso-ui"
    elif [ -d "${HOOKS_DIR}/ui" ]; then
        _initrd_frontend_dir="/smoothiso-ui"
    fi

    cat > "${tmp}/smoothiso-hooks/config.sh" << CONF
PRODUCT_NAME="${PRODUCT_NAME}"
PRODUCT_ID="${PRODUCT_ID}"
PRODUCT_HOSTNAME="${PRODUCT_HOSTNAME:-${PRODUCT_ID}}"
VERSION="${VERSION}"
VG_NAME="${VG_NAME:-${PRODUCT_ID}-vg}"
ARCH="${ARCH}"
DEBIAN_SUITE="${DEBIAN_SUITE}"
DEBIAN_MIRROR="${DEBIAN_MIRROR}"
DATA_DIR="${DATA_DIR:-/var/lib/${PRODUCT_ID}}"
TLS_DIR="${TLS_DIR:-/etc/${PRODUCT_ID}/tls}"
SMOOTHGUI_FRONTEND_DIR="${_initrd_frontend_dir}"
SMOOTHGUI_FRONTEND_REQUIRED="${SMOOTHGUI_FRONTEND_REQUIRED:-1}"
SMOOTHGUI_FRONTEND_PORT="${SMOOTHGUI_FRONTEND_PORT:-8080}"
SMOOTHGUI_FRONTEND_BIND="${SMOOTHGUI_FRONTEND_BIND:-0.0.0.0}"
INSTALLER_FIRMWARE_PACKAGES="${INSTALLER_FIRMWARE_PACKAGES}"
INSTALLER_KERNEL_PACKAGES="${INSTALLER_KERNEL_PACKAGES}"
INSTALLER_FILESYSTEM_PACKAGES="${INSTALLER_FILESYSTEM_PACKAGES}"
INSTALLER_OPTIONAL_FILESYSTEM_PACKAGES="${INSTALLER_OPTIONAL_FILESYSTEM_PACKAGES}"
INSTALLER_NETWORK="${INSTALLER_NETWORK}"
INSTALLER_SELECT_LAN_NIC="${INSTALLER_SELECT_LAN_NIC:-0}"
INSTALLER_LAN_DEFAULT_ADDR="${INSTALLER_LAN_DEFAULT_ADDR:-192.168.1.1/24}"
SMOOTHISO_OFFLINE="${SMOOTHISO_OFFLINE}"
BCACHEFS_APT_CODENAME="${BCACHEFS_APT_CODENAME:-}"
BCACHEFS_APT_SUITE="${BCACHEFS_APT_SUITE:-bcachefs-tools-release}"
INSTALLER_BROWSER_DEFERRED="${INSTALLER_BROWSER_DEFERRED:-0}"
INSTALLER_BROWSER_PKG="${INSTALLER_BROWSER_PKG:-firefox-esr}"
INSTALLER_BROWSER_AUX_PKGS="${INSTALLER_BROWSER_AUX_PKGS:-xvfb xinit x11-utils x11-xserver-utils xserver-xorg-core xserver-xorg-input-libinput xserver-xorg-input-evdev xserver-xorg-video-fbdev xserver-xorg-video-vesa xserver-xorg-video-qxl xserver-xorg-video-all xserver-xorg-input-all xfonts-base xfonts-100dpi xfonts-75dpi libegl1 dbus dbus-x11 firmware-linux-free}"
INSTALLER_KERNEL_MODULES_FILTER="${INSTALLER_KERNEL_MODULES_FILTER:-}"
INSTALLER_GPU_FIRMWARE_PKGS="${INSTALLER_GPU_FIRMWARE_PKGS:-}"
INSTALLER_GPU_KERNEL_MODULES="${INSTALLER_GPU_KERNEL_MODULES:-}"
INSTALLER_LANGUAGES="${INSTALLER_LANGUAGES:-}"
SMOOTHISO_SERIAL_CONSOLE="${SMOOTHISO_SERIAL_CONSOLE:-0}"
SMOOTHISO_MANAGE_SMOOTHKERNEL="${SMOOTHISO_MANAGE_SMOOTHKERNEL:-0}"
SMOOTHKERNEL_IMAGE_PACKAGE="${SMOOTHKERNEL_IMAGE_PACKAGE:-}"
SMOOTHKERNEL_HEADERS_PACKAGE="${SMOOTHKERNEL_HEADERS_PACKAGE:-}"
SMOOTHKERNEL_LIBC_PACKAGE="${SMOOTHKERNEL_LIBC_PACKAGE:-}"
SMOOTHKERNEL_IMAGE_FILENAME="${SMOOTHKERNEL_IMAGE_FILENAME:-}"
SMOOTHKERNEL_HEADERS_FILENAME="${SMOOTHKERNEL_HEADERS_FILENAME:-}"
SMOOTHKERNEL_LIBC_FILENAME="${SMOOTHKERNEL_LIBC_FILENAME:-}"
PRODUCT_PACKAGES="${PRODUCT_PACKAGES:-}"
PRODUCT_DEBS_PACKAGES="${PRODUCT_DEBS_PACKAGES:-}"
WEB_UI_ROOT="${WEB_UI_ROOT:-}"
WEB_API_PORT="${WEB_API_PORT:-}"
WEB_API_PREFIX="${WEB_API_PREFIX:-/api/}"
ADMIN_EXTRA_GROUPS="${ADMIN_EXTRA_GROUPS:-}"
SMOOTHISO_MANAGE_BRANDING="${SMOOTHISO_MANAGE_BRANDING:-0}"
CONF

    # Copy the project's hooks into the initrd.
    if [ -d "$HOOKS_DIR" ]; then
        for hook in embed.sh packages.sh configure.sh firstboot.sh; do
            if [ -f "${HOOKS_DIR}/${hook}" ]; then
                cp "${HOOKS_DIR}/${hook}" "${tmp}/smoothiso-hooks/${hook}"
                chmod +x "${tmp}/smoothiso-hooks/${hook}"
            fi
        done
    fi

    # Installer frontend assets — only create /smoothiso-ui when there are
    # assets to populate it; an empty directory causes installer.sh to enable
    # the GUI path and then fail because no index.html is present.
    if [ -n "${SMOOTHGUI_FRONTEND_DIR}" ] && [ -d "${SMOOTHGUI_FRONTEND_DIR}" ]; then
        mkdir -p "${tmp}/smoothiso-ui"
        cp -a "${SMOOTHGUI_FRONTEND_DIR}/." "${tmp}/smoothiso-ui/"
        if [ -f "${tmp}/smoothiso-ui/index.installer.html" ]; then
            cp "${tmp}/smoothiso-ui/index.installer.html" "${tmp}/smoothiso-ui/index.html"
        fi
    elif [ -d "${HOOKS_DIR}/ui" ]; then
        mkdir -p "${tmp}/smoothiso-ui"
        cp -a "${HOOKS_DIR}/ui/." "${tmp}/smoothiso-ui/"
    fi

    # Shared backend bridge scripts.
    cp -a "${SMOOTHISO_DIR}/ui-backend/." "${tmp}/smoothiso-ui-backend/"
    chmod +x "${tmp}/smoothiso-ui-backend/start.sh"
    chmod +x "${tmp}/smoothiso-ui-backend/request" \
             "${tmp}/smoothiso-ui-backend/respond" \
             "${tmp}/smoothiso-ui-backend/status"

    # Call the project embed hook (e.g. to embed product binaries).
    if [ -f "${HOOKS_DIR}/embed.sh" ]; then
        echo "  Running project embed hook..."
        INITRD_TMP="$tmp" bash "${HOOKS_DIR}/embed.sh"
    fi

    # Normalize the usr-merge layout. setup_initrd seeds /lib /bin /sbin
    # as symlinks to the corresponding usr/ directory, but a non-usr-merged
    # .deb extraction (firefox-esr aux deps, partitioning tools, etc.) can
    # clobber the symlink with a real directory, leaving the staging tree
    # in a shape that won't merge into the d-i initrd (which keeps the
    # symlinks). Fold any such directory back into usr/<dir>/ and restore
    # the symlink before the merge.
    for d in lib bin sbin; do
        if [ -d "${tmp}/${d}" ] && [ ! -L "${tmp}/${d}" ]; then
            mkdir -p "${tmp}/usr/${d}"
            cp -a --no-clobber "${tmp}/${d}/." "${tmp}/usr/${d}/" 2>/dev/null || true
            rm -rf "${tmp}/${d}"
            ln -sf "usr/${d}" "${tmp}/${d}"
        fi
    done

    # Merge into stock initrd (extract, overlay, repack).
    local initrd="${WORK_DIR}/install.${ARCH}/initrd.gz"
    local initrd_root
    initrd_root=$(mktemp -d)
    (cd "$initrd_root" && zcat "$initrd" | cpio -id --quiet 2>/dev/null || true)
    cp -a --remove-destination "$tmp"/. "$initrd_root"/
    (cd "$initrd_root" && find . | cpio -o -H newc --quiet 2>/dev/null | gzip) > "$initrd"
    rm -rf "$initrd_root"
    rm -rf "$tmp"

    rm -rf "$(dirname "$POOL_DIR")"
}

# --- Rewrite boot menu ---

setup_boot() {
    echo "Configuring boot menu..."

    if [ "$BIOS_BOOT" = "1" ]; then
        cat > "${WORK_DIR}/isolinux/isolinux.cfg" << EOF
DEFAULT ${PRODUCT_ID}
TIMEOUT 50
PROMPT 1
MENU TITLE ${PRODUCT_NAME} Installer

LABEL ${PRODUCT_ID}
    MENU LABEL ${BOOT_MENU_TITLE}
    MENU DEFAULT
    kernel /install.${ARCH}/vmlinuz
    append auto=true priority=critical file=/preseed.cfg DEBCONF_DEBUG=5 console=ttyS0,115200n8 console=tty0 initrd=/install.${ARCH}/initrd.gz ---

LABEL ${PRODUCT_ID}-auto
    MENU LABEL ${BOOT_MENU_TITLE} (Automated — wipes the first disk)
    kernel /install.${ARCH}/vmlinuz
    append auto=true priority=critical file=/preseed.cfg DEBCONF_DEBUG=5 console=ttyS0,115200n8 console=tty0 smoothiso.disks=${AUTO_INSTALL_DISK} smoothiso.password=${AUTO_INSTALL_PASSWORD} initrd=/install.${ARCH}/initrd.gz ---

LABEL bootlocal
    MENU LABEL Boot from first hard disk
    localboot 0x80
EOF
    fi

    cat > "${WORK_DIR}/boot/grub/grub.cfg" << EOF
set default=0
set timeout=5
set timeout_style=menu

menuentry "${BOOT_MENU_TITLE}" {
    linux /install.${ARCH}/vmlinuz auto=true priority=critical file=/preseed.cfg DEBCONF_DEBUG=5 console=ttyS0,115200n8 console=tty0 ---
    initrd /install.${ARCH}/initrd.gz
}

menuentry "${BOOT_MENU_TITLE} (Automated — wipes the first disk)" {
    linux /install.${ARCH}/vmlinuz auto=true priority=critical file=/preseed.cfg DEBCONF_DEBUG=5 console=ttyS0,115200n8 console=tty0 smoothiso.disks=${AUTO_INSTALL_DISK} smoothiso.password=${AUTO_INSTALL_PASSWORD} ---
    initrd /install.${ARCH}/initrd.gz
}

menuentry "Boot from first hard disk" {
    set root=(hd0)
    chainloader +1
}
EOF
}

# --- Repack ISO ---

# build_offline_pool puts a self-contained package repository on the ISO so an
# install needs no network at all. It is opt-in (SMOOTHISO_OFFLINE=1) and,
# once requested, mandatory: any failure aborts the build rather than shipping
# an ISO that silently depends on the network. Two repositories are written,
# both in the standard dists/<suite>/main/binary-<arch> layout:
#
#   offline/base  the debootstrap mirror — exactly the base system debootstrap
#                 resolves, one version per package (debootstrap reads the
#                 first stanza it sees, so this one must not carry two).
#   offline/repo  the apt repository for everything installed afterwards: the
#                 full dependency closure of every package installer.sh and
#                 the project's hooks install, plus OFFLINE_EXTRA_DEBS.
#
# The closure is resolved against an empty dpkg status, so it is a superset of
# whatever the freshly bootstrapped target turns out to need.
build_offline_pool() {
    [ "$SMOOTHISO_OFFLINE" = "1" ] || return 0
    echo "Building offline package repository..."

    local tool
    for tool in debootstrap apt-get dpkg-scanpackages apt-ftparchive; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            echo "ERROR: SMOOTHISO_OFFLINE=1 needs ${tool} on the build host." >&2
            exit 1
        fi
    done
    local keyring="${OFFLINE_DEBIAN_KEYRING:-/usr/share/keyrings/debian-archive-keyring.gpg}"
    if [ ! -f "$keyring" ]; then
        echo "ERROR: Debian archive keyring not found: ${keyring} (install debian-archive-keyring)." >&2
        exit 1
    fi

    local off="${WORK_DIR}/offline"
    local scratch
    scratch=$(mktemp -d)
    rm -rf "$off"
    mkdir -p "$off/base/pool" "$off/repo/pool"

    # --- Base system (debootstrap) ---
    echo "  Downloading ${DEBIAN_SUITE}/${ARCH} base system..."
    mkdir -p "$scratch/dbs" "$scratch/dbs-cache"
    if ! debootstrap --download-only --arch="$ARCH" --keyring="$keyring" \
            --cache-dir="$scratch/dbs-cache" \
            "$DEBIAN_SUITE" "$scratch/dbs" "$DEBIAN_MIRROR" >"$scratch/dbs.log" 2>&1; then
        tail -n 20 "$scratch/dbs.log" >&2
        echo "ERROR: downloading the base system failed." >&2
        exit 1
    fi
    find "$scratch/dbs-cache" "$scratch/dbs" -name '*.deb' -exec cp -n {} "$off/base/pool/" \;

    # --- Everything installed after debootstrap (apt) ---
    # A private apt state directory, so the build host's own sources, pins and
    # dpkg status never leak into the result.
    local aptroot="$scratch/apt"
    mkdir -p "$aptroot/etc/apt/sources.list.d" "$aptroot/etc/apt/preferences.d" \
             "$aptroot/etc/apt/apt.conf.d" "$aptroot/etc/apt/trusted.gpg.d" \
             "$aptroot/var/lib/apt/lists/partial" \
             "$aptroot/var/cache/apt/archives/partial" "$aptroot/var/lib/dpkg"
    : > "$aptroot/var/lib/dpkg/status"
    cat > "$aptroot/etc/apt/sources.list" << SOURCES
deb [signed-by=${keyring}] ${DEBIAN_MIRROR} ${DEBIAN_SUITE} main contrib non-free-firmware
deb [signed-by=${keyring}] ${DEBIAN_MIRROR} ${DEBIAN_SUITE}-updates main contrib non-free-firmware
deb [signed-by=${keyring}] http://security.debian.org/debian-security ${DEBIAN_SUITE}-security main contrib non-free-firmware
SOURCES
    if [ -n "${OFFLINE_APT_SOURCES:-}" ]; then
        cp "$OFFLINE_APT_SOURCES" "$aptroot/etc/apt/sources.list.d/offline-extra.list"
    fi
    if [ -n "${OFFLINE_APT_PREFERENCES:-}" ]; then
        cp "$OFFLINE_APT_PREFERENCES" "$aptroot/etc/apt/preferences.d/offline-extra"
    fi
    local -a apt_opts=(
        -o Dir::Etc="$aptroot/etc/apt"
        -o Dir::State="$aptroot/var/lib/apt"
        -o Dir::State::status="$aptroot/var/lib/dpkg/status"
        -o Dir::Cache="$aptroot/var/cache/apt"
        -o APT::Architecture="$ARCH"
        -o APT::Architectures::="$ARCH"
        -o APT::Sandbox::User=root
        -o Debug::NoLocking=1
        -o Acquire::Languages=none
    )
    echo "  Refreshing package indexes..."
    if ! apt-get "${apt_opts[@]}" update -qq >"$scratch/apt.log" 2>&1 || \
       grep -q '^[EW]: Failed to fetch' "$scratch/apt.log"; then
        cat "$scratch/apt.log" >&2
        echo "ERROR: apt-get update for the offline repository failed." >&2
        exit 1
    fi

    local required_pkgs="${INSTALLER_BOOTLOADER_PACKAGES} ${INSTALLER_CORE_PACKAGES} ${INSTALLER_FIRMWARE_PACKAGES} ${INSTALLER_KERNEL_PACKAGES} ${INSTALLER_FILESYSTEM_PACKAGES} ${OFFLINE_EXTRA_PACKAGES:-}"
    echo "  Resolving packages:" $required_pkgs
    # shellcheck disable=SC2086
    if ! DEBIAN_FRONTEND=noninteractive apt-get "${apt_opts[@]}" install -y -qq \
            --download-only $required_pkgs >"$scratch/apt.log" 2>&1; then
        cat "$scratch/apt.log" >&2
        echo "ERROR: could not download the offline package set." >&2
        exit 1
    fi
    # Optional packages mirror installer.sh: install them if available, never
    # fail on them.
    local pkg
    for pkg in $INSTALLER_OPTIONAL_FILESYSTEM_PACKAGES; do
        DEBIAN_FRONTEND=noninteractive apt-get "${apt_opts[@]}" install -y -qq \
            --download-only "$pkg" >/dev/null 2>&1 || \
            echo "  Optional package ${pkg} unavailable; not included."
    done

    # Store each deb under its canonical name: apt's cache encodes an epoch as
    # "%3a", which a file: URI would decode back to ":" and then not find.
    local deb
    for deb in "$aptroot"/var/cache/apt/archives/*.deb ${OFFLINE_EXTRA_DEBS:-}; do
        [ -f "$deb" ] || { echo "ERROR: offline package not found: ${deb}" >&2; exit 1; }
        local name ver arch
        name=$(dpkg-deb -f "$deb" Package)
        ver=$(dpkg-deb -f "$deb" Version)
        arch=$(dpkg-deb -f "$deb" Architecture)
        cp "$deb" "$off/repo/pool/${name}_${ver#*:}_${arch}.deb"
    done

    offline_index_repo "$off/base" ""
    offline_index_repo "$off/repo" "--multiversion"
    rm -rf "$scratch"

    echo "  Offline base: $(find "$off/base/pool" -name '*.deb' | wc -l) packages, $(du -sh "$off/base" | cut -f1)."
    echo "  Offline repo: $(find "$off/repo/pool" -name '*.deb' | wc -l) packages, $(du -sh "$off/repo" | cut -f1)."
}

# offline_index_repo writes Packages and an (unsigned) Release for one offline
# repository. The repository is only ever read from the read-only install
# medium the installer booted from, which is the trust anchor here.
offline_index_repo() {
    local root="$1" multiversion="$2"
    local bin="dists/${DEBIAN_SUITE}/main/binary-${ARCH}"
    mkdir -p "$root/$bin"
    # shellcheck disable=SC2086
    (cd "$root" && dpkg-scanpackages $multiversion pool /dev/null > "$bin/Packages" 2>/dev/null)
    gzip -9kf "$root/$bin/Packages"
    apt-ftparchive \
        -o APT::FTPArchive::Release::Origin=smoothiso \
        -o APT::FTPArchive::Release::Suite="$DEBIAN_SUITE" \
        -o APT::FTPArchive::Release::Codename="$DEBIAN_SUITE" \
        -o APT::FTPArchive::Release::Architectures="$ARCH" \
        -o APT::FTPArchive::Release::Components=main \
        release "$root/dists/${DEBIAN_SUITE}" > "$root/Release.tmp"
    mv "$root/Release.tmp" "$root/dists/${DEBIAN_SUITE}/Release"
}

repack_iso() {
    echo "Repacking ISO..."
    mkdir -p "$(dirname "$ISO_OUTPUT_FILE")"

    # Exclude the offline pool from the media checksum manifest: it can be
    # hundreds of MB (slow to hash) and is verified per-package by debootstrap.
    (cd "$WORK_DIR" && find . -type f ! -name md5sum.txt ! -path './isolinux/*' \
        ! -path './offline/*' \
        -exec md5sum {} \; 2>/dev/null) > "${WORK_DIR}/md5sum.txt"

    # ISO 9660 caps the volume label at 32 chars; xorriso aborts with
    # `-volid: Text too long` rather than silently truncating. Build the
    # label here and trim if necessary so any version string is accepted.
    local volid="${ISO_LABEL} ${VERSION}"
    if [ "${#volid}" -gt 32 ]; then
        volid="${volid:0:32}"
    fi

    local -a xorriso_args=(
        -as mkisofs
        -o "$ISO_OUTPUT_FILE"
    )
    if [ "$BIOS_BOOT" = "1" ]; then
        # amd64: hybrid ISO with isolinux BIOS El Torito + EFI El Torito.
        xorriso_args+=(
            -isohybrid-mbr /usr/lib/ISOLINUX/isohdpfx.bin
            -c isolinux/boot.cat
            -b isolinux/isolinux.bin
            -no-emul-boot
            -boot-load-size 4
            -boot-info-table
            -eltorito-alt-boot
            -e boot/grub/efi.img
            -no-emul-boot
            -isohybrid-gpt-basdat
        )
    else
        # arm64: no BIOS — EFI-only El Torito record.
        xorriso_args+=(
            -e boot/grub/efi.img
            -no-emul-boot
            -isohybrid-gpt-basdat
        )
    fi
    xorriso_args+=(
        -V "$volid"
        "$WORK_DIR"
    )
    xorriso "${xorriso_args[@]}"

    echo ""
    echo "  ISO: ${ISO_OUTPUT_FILE}"
    echo "  Size: $(du -h "$ISO_OUTPUT_FILE" | cut -f1)"
}

# --- Main ---

main() {
    echo "=== ${PRODUCT_NAME} ISO Builder v${VERSION} ==="
    check_prereqs

    local src
    src=$(download_iso)

    extract_iso "$src"
    replace_installer_kernel
    setup_initrd
    setup_boot
    build_offline_pool
    repack_iso

    [ -n "$_INSTALLER_KERNEL_MODULES_STAGE" ] && rm -rf "$_INSTALLER_KERNEL_MODULES_STAGE"
    rm -rf "$WORK_DIR"
    echo "Done."
}

main
