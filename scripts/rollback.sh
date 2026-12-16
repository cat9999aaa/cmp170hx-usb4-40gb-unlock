#!/usr/bin/env bash
# ==============================================================================
# CMP 170HX USB4-Safe gpu-unlock Hardened Rollback Script
# Removes gpu_unlock DKMS/source/module, isolated 610.43.03 firmware assets,
# modprobe/udev configs, and nvidia-powerd mask, leaving the distribution's
# stock NVIDIA Open Kernel Module intact.
#
# Safety guarantees:
#   - Explicitly checks every module unload; never claims "cleanly removed" while
#     a module remains resident in RAM.
#   - Refreshes depmod + initramfs for ALL installed kernels, not just uname -r.
#   - Runs forward assertions (stock nvidia + DKMS + modprobe resolution) and
#     reverse assertions (no gpu_unlock in modprobe chain, DKMS, disk, or initrd).
#   - Does NOT touch stock NVIDIA driver packages, AMD/Mesa/Xorg, network,
#     GRUB, or sudoers. Does NOT reboot automatically.
#
# Exit codes:
#   0  Full rollback verified on disk and in RAM (no reboot required)
#   2  Rollback verified on disk, but module(s) still loaded in RAM (reboot required)
#   1  Rollback or verification failure
# ==============================================================================
set -euo pipefail
exec </dev/null

readonly MODPROBE_CONF="/etc/modprobe.d/99-gpu-unlock-usb4-safe.conf"
readonly BLACKLIST_NOUVEAU_CONF="/etc/modprobe.d/blacklist-nouveau-gpu-unlock.conf"
readonly DRACUT_OMIT_CONF="/etc/dracut.conf.d/99-gpu-unlock-omit-nvidia.conf"
readonly UDEV_RULE="/etc/udev/rules.d/79-gpu-unlock-usb4-safe.rules"
readonly STATE_DIR="/var/lib/gpu-unlock-usb4-safe"
readonly STATE_FILE="${STATE_DIR}/state.env"
readonly ORIGINAL_POWERD_STATE_FILE="${STATE_DIR}/original-nvidia-powerd.state"
readonly BACKUP_ROOT="/var/backups/gpu-unlock-usb4-safe"
readonly CACHE_DIR="/var/cache/gpu-unlock-usb4-safe"
readonly POWERD_UNIT="nvidia-powerd.service"
readonly POWERD_MASK_LINK="/etc/systemd/system/nvidia-powerd.service"
readonly POWERD_WANTS_LINK="/etc/systemd/system/multi-user.target.wants/nvidia-powerd.service"

KEEP_OMIT_NVIDIA=0
DRY_RUN=0
EXPECTED_NV_VERSION=""

usage() {
    cat <<EOF
Usage: sudo $0 [OPTIONS]

Options:
  --keep-omit-nvidia       Keep ${DRACUT_OMIT_CONF} so initrd continues to omit nvidia
  --dry-run                Print planned actions and current state without changing anything
  --driver-version <ver>   Assert a specific stock NVIDIA driver version remains intact
  -h, --help               Show this help

Exit codes:
  0  Fully clean (RAM + disk + DKMS + initrd)
  2  Disk clean, but modules still loaded in RAM (reboot required)
  1  Rollback or verification failure
EOF
}

while (($#)); do
    case "$1" in
        --keep-omit-nvidia) KEEP_OMIT_NVIDIA=1; shift ;;
        --dry-run)          DRY_RUN=1; shift ;;
        --driver-version)
            (($# >= 2)) || { echo "ERROR: --driver-version requires a value" >&2; exit 1; }
            EXPECTED_NV_VERSION="$2"; shift 2 ;;
        --driver-version=*)
            EXPECTED_NV_VERSION="${1#*=}"; shift ;;
        -h|--help)
            usage; exit 0 ;;
        *)
            echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
    esac
done

info() { echo "[INFO] $*"; }
ok()   { echo "[ OK ] $*"; }
warn() { echo "[WARN] $*"; }
die()  { echo "[FAIL] $*" >&2; exit 1; }

if [[ "$DRY_RUN" -eq 0 ]]; then
    [[ "$EUID" -eq 0 ]] || die "Please run with sudo: sudo $0 [--keep-omit-nvidia]"
fi
for bin in modinfo modprobe depmod update-initramfs lsinitrd dkms systemctl udevadm sha256sum; do
    command -v "$bin" >/dev/null || die "$bin is required"
done

BACKUP_DIR=""
if [[ -r "$STATE_FILE" ]]; then
    BACKUP_DIR="$(sed -n 's/^BACKUP_DIR=//p' "$STATE_FILE" | head -n 1)"
    if [[ -z "$EXPECTED_NV_VERSION" ]]; then
        EXPECTED_NV_VERSION="$(sed -n 's/^NV_VERSION=//p' "$STATE_FILE" | head -n 1)"
    fi
fi
if [[ -z "$BACKUP_DIR" || ! -d "$BACKUP_DIR" ]]; then
    BACKUP_DIR="$(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort | tail -n 1 || true)"
fi
if [[ -z "$EXPECTED_NV_VERSION" ]]; then
    EXPECTED_NV_VERSION="$(modinfo -F version nvidia 2>/dev/null || true)"
fi
info "Using backup reference: ${BACKUP_DIR:-none}"

grub_now=""
grub_want=""
if [[ -r /etc/default/grub ]]; then
    grub_now="$(sha256sum /etc/default/grub | awk '{print $1}')"
    if [[ -n "$BACKUP_DIR" && -r "${BACKUP_DIR}/grub.sha256" ]]; then
        grub_want="$(awk '{print $1}' "${BACKUP_DIR}/grub.sha256")"
        [[ "$grub_now" == "$grub_want" ]] || die "Pre-rollback check failed: /etc/default/grub SHA256 ($grub_now) != expected ($grub_want)"
    else
        grub_want="$grub_now"
    fi
fi

resolve_original_powerd_state() {
    local candidate="" f
    if [[ -r "$ORIGINAL_POWERD_STATE_FILE" ]]; then
        candidate="$(tr -d '[:space:]' < "$ORIGINAL_POWERD_STATE_FILE")"
        if [[ -n "$candidate" && "$candidate" != "masked" && "$candidate" != "not-found" ]]; then
            echo "$candidate"
            return 0
        fi
    fi
    for f in $(find "$BACKUP_ROOT" -mindepth 2 -maxdepth 2 -name nvidia-powerd.is-enabled 2>/dev/null | sort); do
        candidate="$(tr -d '[:space:]' < "$f" 2>/dev/null || true)"
        if [[ -n "$candidate" && "$candidate" != "masked" && "$candidate" != "not-found" ]]; then
            echo "$candidate"
            return 0
        fi
    done
    candidate="$(systemctl is-enabled "$POWERD_UNIT" 2>/dev/null || true)"
    if [[ -n "$candidate" && "$candidate" != "masked" && "$candidate" != "not-found" ]]; then
        echo "$candidate"
        return 0
    fi
    echo "enabled"
}

if [[ "$DRY_RUN" -eq 1 ]]; then
    prior_dry="$(resolve_original_powerd_state)"
    info "DRY-RUN: would stop nvidia-persistenced/nvidia-powerd, unload nvidia* and gpu_unlock (checking each)"
    info "DRY-RUN: would remove gpu-unlock DKMS entry, /usr/src/gpu-unlock-*, /lib/modules/*/updates/gpu-unlock, firmware, licenses"
    info "DRY-RUN: would remove $MODPROBE_CONF, $UDEV_RULE (keep_omit_nvidia=$KEEP_OMIT_NVIDIA)"
    info "DRY-RUN: would unmask $POWERD_UNIT, restore '$prior_dry', and assert is-enabled/mask-link/wants-link"
    info "DRY-RUN: would refresh all kernels' depmod + initramfs and run forward/reverse assertions"
    dkms status 2>&1 || true
    grep -E '^(gpu_unlock|nvidia)' /proc/modules || true
    modprobe --show-depends nvidia 2>&1 || true
    ok "DRY-RUN completed (zero changes)"
    exit 0
fi

REBOOT_REQUIRED=0
STILL_LOADED=""
ASSERT_FAIL=0
FAIL_REASONS=""

note_fail() {
    ASSERT_FAIL=1
    FAIL_REASONS="${FAIL_REASONS}"$'\n'"  - $*"
    echo "[FAIL] $*" >&2
}

module_loaded() { grep -q "^$1 " /proc/modules; }

PRIOR_POWERD="$(resolve_original_powerd_state)"
info "Resolved original ${POWERD_UNIT} pre-mask state: ${PRIOR_POWERD}"

info "Step 1/5: Stopping NVIDIA daemons and unloading modules with explicit checks..."
systemctl stop nvidia-persistenced.service 2>/dev/null || warn "Failed to stop nvidia-persistenced.service"
systemctl stop nvidia-powerd.service 2>/dev/null || true

for mod in nvidia_peermem nvidia_drm nvidia_uvm nvidia_modeset nvidia gpu_unlock; do
    if ! module_loaded "$mod"; then
        ok "Module $mod is not loaded"
        continue
    fi
    rc=0
    err="$(modprobe -r "$mod" 2>&1)" || rc=$?
    if module_loaded "$mod"; then
        refcnt="$(awk -v m="$mod" '$1 == m {print $3}' /proc/modules)"
        REBOOT_REQUIRED=1
        STILL_LOADED="${STILL_LOADED} ${mod}(refcnt=${refcnt:-?})"
        warn "Module $mod still loaded after modprobe -r (rc=${rc}, refcnt=${refcnt:-?}): ${err:-in use}"
    else
        ok "Unloaded $mod (modprobe rc=${rc})"
    fi
done

info "Step 2/5: Removing gpu_unlock DKMS registration, source, modules, firmware, and configs..."
if dkms status -m gpu-unlock 2>/dev/null | grep -q .; then
    while read -r line; do
        v="$(echo "$line" | sed -n 's/^gpu-unlock\/\([^,]*\).*/\1/p')"
        k="$(echo "$line" | sed -n 's/^gpu-unlock\/[^,]*, \([^,]*\).*/\1/p')"
        [[ -n "$v" ]] || continue
        if dkms remove -m gpu-unlock -v "$v" --all; then
            ok "Removed gpu-unlock/$v from DKMS"
        else
            warn "dkms remove -m gpu-unlock -v $v --all returned nonzero; retrying for kernel $k"
            if [[ -n "$k" ]]; then
                dkms remove -m gpu-unlock -v "$v" -k "$k" --force || warn "Failed to remove DKMS gpu-unlock/$v for $k"
            fi
        fi
    done < <(dkms status -m gpu-unlock 2>/dev/null || true)
fi
if dkms status -m gpu-unlock 2>/dev/null | grep -q .; then
    note_fail "gpu-unlock still present in dkms status after removal"
fi

rm -rf /usr/src/gpu-unlock-* \
       /lib/modules/*/updates/gpu-unlock \
       /var/lib/dkms/gpu-unlock \
       /usr/lib/firmware/gpu-unlock \
       /usr/share/licenses/gpu-unlock-firmware \
       /usr/share/licenses/gpu-unlock \
       "$STATE_DIR" \
       "$CACHE_DIR"
rm -f /lib/modules/*/updates/dkms/gpu_unlock.ko*

rm -f "$MODPROBE_CONF" "$UDEV_RULE" \
      /usr/lib/modprobe.d/gpu-unlock.conf \
      /run/modprobe.d/gpu-unlock-ecc.conf \
      /etc/modprobe.d/cmp-pcie-gen2.conf \
      /etc/modprobe.d/cmp-ecc-10gb.conf

if [[ -n "$BACKUP_DIR" && -f "${BACKUP_DIR}/created-blacklist-nouveau" ]]; then
    rm -f "$BLACKLIST_NOUVEAU_CONF"
    info "Removed ${BLACKLIST_NOUVEAU_CONF} (created by installer)"
elif [[ -f "$BLACKLIST_NOUVEAU_CONF" ]]; then
    info "Preserving pre-existing ${BLACKLIST_NOUVEAU_CONF}"
fi

if [[ "$KEEP_OMIT_NVIDIA" -eq 0 ]]; then
    rm -f "$DRACUT_OMIT_CONF"
    info "Removed $DRACUT_OMIT_CONF"
else
    info "Keeping $DRACUT_OMIT_CONF (--keep-omit-nvidia): initrd will continue to omit nvidia until this file is manually removed"
fi

if [[ -L "$POWERD_MASK_LINK" ]] || systemctl list-unit-files "$POWERD_UNIT" 2>/dev/null | grep -q "$POWERD_UNIT"; then
    info "Restoring ${POWERD_UNIT} to original state '${PRIOR_POWERD}'..."
    systemctl unmask "$POWERD_UNIT" || note_fail "Failed to unmask ${POWERD_UNIT}"
    case "$PRIOR_POWERD" in
        enabled)
            systemctl enable "$POWERD_UNIT" || note_fail "Failed to re-enable ${POWERD_UNIT}"
            ;;
        disabled)
            systemctl disable "$POWERD_UNIT" || note_fail "Failed to disable ${POWERD_UNIT}"
            ;;
        *)
            note_fail "Refusing to guess unknown original ${POWERD_UNIT} state '${PRIOR_POWERD}'"
            ;;
    esac
fi
udevadm control --reload || note_fail "udevadm control --reload failed"
systemctl daemon-reload || note_fail "systemctl daemon-reload failed"

if [[ -L "$POWERD_MASK_LINK" ]] || systemctl list-unit-files "$POWERD_UNIT" 2>/dev/null | grep -q "$POWERD_UNIT"; then
    powerd_enabled_after="$(systemctl is-enabled "$POWERD_UNIT" 2>&1 || true)"
    powerd_active_after="$(systemctl is-active "$POWERD_UNIT" 2>&1 || true)"
    info "Post-rollback ${POWERD_UNIT}: is-enabled=${powerd_enabled_after} is-active=${powerd_active_after}"
    [[ "$powerd_enabled_after" == "$PRIOR_POWERD" ]] \
        || note_fail "${POWERD_UNIT} is-enabled is '${powerd_enabled_after}', expected '${PRIOR_POWERD}'"
    if [[ -L "$POWERD_MASK_LINK" && "$(readlink "$POWERD_MASK_LINK")" == "/dev/null" ]]; then
        note_fail "${POWERD_UNIT} is still masked (${POWERD_MASK_LINK} -> /dev/null)"
    fi
    if [[ "$PRIOR_POWERD" == "enabled" ]]; then
        [[ -L "$POWERD_WANTS_LINK" ]] \
            || note_fail "Expected enablement symlink missing: ${POWERD_WANTS_LINK}"
    fi
    [[ "$powerd_active_after" != "active" ]] \
        || warn "${POWERD_UNIT} is still active after stop"
fi
if [[ "$ASSERT_FAIL" -eq 0 ]]; then
    ok "Removed gpu_unlock artifacts and verified ${POWERD_UNIT} restored to '${PRIOR_POWERD}'"
fi

info "Step 3/5: Refreshing depmod and initramfs for ALL installed kernels..."
for mod_dir in /lib/modules/*/; do
    k="$(basename "$mod_dir")"
    if [[ -f "${mod_dir}/modules.dep" ]]; then
        depmod -a "$k" || note_fail "depmod -a $k failed"
    fi
done
for boot_initrd in /boot/initrd.img-*; do
    [[ -e "$boot_initrd" ]] || continue
    bk="$(basename "$boot_initrd")"
    bk="${bk#initrd.img-}"
    [[ -d "/lib/modules/${bk}" ]] || continue
    info "Rebuilding initramfs for ${bk}..."
    if ! update-initramfs -u -k "$bk"; then
        if [[ -r "${BACKUP_DIR}/initrd.img-${bk}.bak" ]]; then
            warn "update-initramfs failed for ${bk}; restoring pre-change initrd backup"
            cp -a "${BACKUP_DIR}/initrd.img-${bk}.bak" "$boot_initrd"
        fi
        note_fail "update-initramfs -u -k ${bk} failed"
    fi
done

info "Step 4/5: Reverse assertions (no gpu_unlock residue in RAM, modprobe, DKMS, disk, initrd)..."
if module_loaded gpu_unlock; then
    REBOOT_REQUIRED=1
fi
if module_loaded nvidia; then
    REBOOT_REQUIRED=1
fi

dep_out="$(modprobe --show-depends nvidia 2>/dev/null || true)"
if echo "$dep_out" | grep -qE 'gpu_unlock|cmpunlocker'; then
    note_fail "modprobe --show-depends nvidia still references gpu_unlock/cmpunlocker"
fi
if grep -rnE '^[[:space:]]*(softdep[[:space:]]+nvidia.*gpu_unlock|options[[:space:]]+gpu_unlock)' \
    /etc/modprobe.d /run/modprobe.d /usr/lib/modprobe.d /lib/modprobe.d 2>/dev/null | grep -q .; then
    note_fail "Residual gpu_unlock modprobe rules found"
fi
if compgen -G '/lib/modules/*/updates/gpu-unlock' >/dev/null; then
    note_fail "Residual /lib/modules/*/updates/gpu-unlock directory found"
fi
if compgen -G '/usr/src/gpu-unlock-*' >/dev/null; then
    note_fail "Residual /usr/src/gpu-unlock-* directory found"
fi
if compgen -G '/var/lib/dkms/gpu-unlock*' >/dev/null; then
    note_fail "Residual /var/lib/dkms/gpu-unlock* tree found"
fi
stale_ko="$(find /lib/modules -path '*/source' -prune -o -path '*/build' -prune -o -type f -name 'gpu_unlock.ko*' -print 2>/dev/null || true)"
[[ -z "$stale_ko" ]] || note_fail "Residual gpu_unlock.ko* under /lib/modules: $stale_ko"

for boot_initrd in /boot/initrd.img-*; do
    [[ -r "$boot_initrd" ]] || continue
    hits="$(lsinitrd "$boot_initrd" 2>/dev/null | grep -E '(gpu_unlock\.ko|cmpunlocker)' || true)"
    if [[ -n "$hits" ]]; then
        note_fail "Residual gpu_unlock/cmpunlocker in $boot_initrd: $hits"
    fi
    if [[ "$KEEP_OMIT_NVIDIA" -eq 1 || -f "$DRACUT_OMIT_CONF" ]]; then
        nv_hits="$(lsinitrd "$boot_initrd" 2>/dev/null | grep -E '(/nvidia(-drm|-modeset|-uvm|-peermem)?\.ko(\.[a-z0-9]+)?$|firmware/nvidia/)' || true)"
        [[ -z "$nv_hits" ]] || note_fail "Residual nvidia module/firmware in $boot_initrd despite omit rule: $nv_hits"
    fi
done
[[ "$ASSERT_FAIL" -eq 0 ]] && ok "Reverse assertions passed (no gpu_unlock residue on disk or in initrd)"

info "Step 5/5: Forward assertions (stock nvidia ${EXPECTED_NV_VERSION:-auto} integrity)..."
NV_VER="$(modinfo -F version nvidia 2>/dev/null || true)"
if [[ -n "$EXPECTED_NV_VERSION" ]]; then
    [[ "$NV_VER" == "$EXPECTED_NV_VERSION" ]] || note_fail "Stock nvidia version is '${NV_VER:-none}', expected ${EXPECTED_NV_VERSION}"
else
    [[ -n "$NV_VER" ]] || note_fail "Stock nvidia module not found via modinfo"
fi
echo "$dep_out" | grep -q '/updates/dkms/nvidia\.ko' || note_fail "modprobe --show-depends nvidia does not resolve stock DKMS nvidia.ko"
if [[ -n "$NV_VER" ]]; then
    dkms status -m nvidia 2>/dev/null | grep -q "nvidia/${NV_VER}.*installed" \
        || note_fail "Stock nvidia DKMS ${NV_VER} not installed"
fi
if command -v dpkg >/dev/null; then
    dpkg_audit="$(dpkg --audit 2>&1 || true)"
    [[ -z "$dpkg_audit" ]] || note_fail "dpkg --audit not clean: $dpkg_audit"
fi
if [[ -r /etc/default/grub && -n "$grub_want" ]]; then
    grub_after="$(sha256sum /etc/default/grub | awk '{print $1}')"
    [[ "$grub_after" == "$grub_want" ]] || note_fail "/etc/default/grub changed during rollback"
fi

echo ""
echo "========================================================================"
echo " modinfo nvidia version: ${NV_VER:-unknown}"
echo " modprobe --show-depends nvidia:"
echo "$dep_out"
if [[ "$ASSERT_FAIL" -ne 0 ]]; then
    echo " [FAIL] Rollback completed with assertion failures:${FAIL_REASONS}"
    exit 1
fi
if [[ "$REBOOT_REQUIRED" -ne 0 ]]; then
    echo " [WARN] REBOOT_REQUIRED=1: disk/config/DKMS/initrd rollback VERIFIED, but"
    echo "        modules remain loaded in RAM:${STILL_LOADED:- nvidia/gpu_unlock}"
    echo "        (Desktop/CUDA process holds them; not killed by design). A reboot"
    echo "        is required to clear memory. Stock nvidia (${NV_VER}) is intact."
    exit 2
fi
echo " [DONE] gpu-unlock FULLY removed and verified (RAM + disk + DKMS + initrd)."
echo "        Stock nvidia (${NV_VER}) intact; no reboot required."
echo "========================================================================"
exit 0
