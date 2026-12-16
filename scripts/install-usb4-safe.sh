#!/usr/bin/env bash
# ==============================================================================
# NVIDIA CMP 170HX (10GB, PCI 10de:2082) USB4-Safe 40GB Unlock Installer
# Based on Zagitta/gpu-unlock 3.0.0-beta (GPL-2.0-only) + usb4-safe-r6 patch
#
# Architecture & USB4 Safety Guarantees:
#   - Standalone pre-driver kernel module (gpu_unlock.ko, GPL-2.0-only) that
#     unlocks 40GB VRAM (FBPA_CFG1=0x02669000, LMR=0x0000028a) + full SM compute
#     (SS0=0x88888888, SS1=0x8) + HBM VRAM temps BEFORE stock nvidia binds.
#   - Keeps the distribution's stock NVIDIA Open Kernel Module 100% UNMODIFIED.
#   - Applies patches/gpu-unlock-usb4-safe.patch (usb4-safe-r6):
#       * Disables GA100 BAR1 64GB resize, PCIe Gen2 retrain, and multi-GPU P2P.
#       * Bounded wait for target PCI card + BAR0 assignment; returns -ENODEV
#         on timeout so USB4 hotplug re-runs gpu_unlock_init() (no empty shell).
#       * Strict fail-closed USB4/Thunderbolt topology & preflight gate;
#         suppresses pcie_flr()/pci_restore_state() on post-firmware failure,
#         arming driver_override="gpu_unlock_quarantined" and latching
#         usb4_quarantined until cold power-cycle.
#       * Full-path pre-write tracking (including paged InfoROM & PreOS writes),
#         positive-proof-only disarm, unlocked-only fuse/VRAM/HBM/PM hooks.
#       * Overflow-safe gu_recipe_prepare() prefix alignment (44 -> 45 via
#         idempotent WPR1_ADDR_LO tail-repeat) so the 40GB geometry suffix never
#         straddles a 5-slot Booter launch boundary.
#   - Masks nvidia-powerd.service (prevents early modprobe nvidia racing USB4
#     enumeration; restores original pre-mask state cleanly on rollback).
#   - Installs 79-gpu-unlock-usb4-safe.rules so 10de:2082 add events preload
#     gpu_unlock before 80-drivers.rules binds nvidia.
#   - Registers patched source in DKMS (/usr/src/gpu-unlock-3.0.0).
#   - Keeps BOTH nvidia* AND gpu_unlock OUT of initrd via dracut omit_drivers.
#   - Configures targets=all, card_wait_ms=15000, and
#     NVreg_DynamicPowerManagement=0x00 via modprobe.d (ZERO /etc/default/grub edits).
#   - Does NOT reload live GPU/unlock modules and does NOT reboot automatically.
#
# Modes:
#   (default)       Live installation (requires root)
#   --dry-run       Non-root sandbox build & source/firmware validation only
#   --verify-only   Read-only post-install assertions (root recommended for lsinitrd)
# ==============================================================================
set -euo pipefail
exec </dev/null

readonly GU_VERSION="3.0.0"
readonly GU_BRANCH="3.0.0-beta"
readonly GU_COMMIT="9c121fc27ff3f1df7f624fba2abf4d2bb7048e49"
readonly GU_TARBALL_NAME="gpu-unlock-3.0.0-beta-9c121fc27.tar.gz"
readonly GU_TARBALL_URL="https://github.com/Zagitta/gpu-unlock/archive/${GU_COMMIT}.tar.gz"
readonly FW_VER="610.43.03"
readonly FW_INSTALL_DIR="/usr/lib/firmware/gpu-unlock/${FW_VER}"
readonly DKMS_NAME="gpu-unlock"
readonly DKMS_VERSION="3.0.0"
readonly DKMS_SRC_DIR="/usr/src/gpu-unlock-${DKMS_VERSION}"
# DKMS 3.2+ override_dest_module_location() forces /updates/dkms on Ubuntu.
readonly DKMS_DEST_LOCATION="/updates/dkms"
readonly MODPROBE_CONF="/etc/modprobe.d/99-gpu-unlock-usb4-safe.conf"
readonly BLACKLIST_NOUVEAU_CONF="/etc/modprobe.d/blacklist-nouveau-gpu-unlock.conf"
readonly DRACUT_OMIT_CONF="/etc/dracut.conf.d/99-gpu-unlock-omit-nvidia.conf"
readonly UDEV_RULE="/etc/udev/rules.d/79-gpu-unlock-usb4-safe.rules"
readonly STATE_DIR="/var/lib/gpu-unlock-usb4-safe"
readonly BACKUP_ROOT="/var/backups/gpu-unlock-usb4-safe"
readonly ORIGINAL_POWERD_STATE_FILE="${STATE_DIR}/original-nvidia-powerd.state"
readonly GRUB_BASELINE_SHA_FILE="${STATE_DIR}/grub.sha256"
readonly POWERD_UNIT="nvidia-powerd.service"
readonly POWERD_MASK_LINK="/etc/systemd/system/nvidia-powerd.service"
readonly POWERD_WANTS_LINK="/etc/systemd/system/multi-user.target.wants/nvidia-powerd.service"
readonly PERSIST_CACHE="/var/cache/gpu-unlock-usb4-safe"

readonly FIRMWARE_FILES=(
    booter_load_ad102.bin booter_load_ga102.bin gsp_boot_ad102.bin gsp_boot_desc_ad102.bin
    booter_load_tu102.bin gsp_boot_tu102.bin gsp_boot_desc_tu102.bin sec2_bl_tu102.bin
    booter_load_ga100.bin falcon_loader.bin gsp_ga10x.bin gsp_tu10x.bin
    gsp_boot_ga102.bin gsp_boot_desc_ga102.bin
    gsp_boot_ga100.bin gsp_boot_desc_ga100.bin
)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
USB4_PATCH="${REPO_ROOT}/patches/gpu-unlock-usb4-safe.patch"
VERIFY_SCRIPT="${SCRIPT_DIR}/verify-40gb.sh"
KVER="$(uname -r)"
KSRC="/lib/modules/${KVER}/build"
MODE="install"
EXPECTED_NV_VERSION=""
PCI_BDF=""
CARD_WAIT_MS="15000"
SKIP_HW_CHECK=0
BACKUP_DIR=""

info() { echo "[INFO] $*"; }
ok()   { echo "[ OK ] $*"; }
warn() { echo "[WARN] $*"; }
die()  { echo "[FAIL] $*" >&2; exit 1; }

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

Options:
  --dry-run                Non-root sandbox: patch, source assertions, compile gpu_unlock.ko, verify assets
  --verify-only            Read-only assertions of installed module, DKMS, softdep order, udev, initrd, GRUB
  --driver-version <ver>   Enforce a specific stock NVIDIA driver version (default: auto-detect via modinfo)
  --pci-bdf <BDF>          Explicit CMP 170HX PCI address (e.g. 0000:63:00.0; default: auto-detect 10de:2082)
  --card-wait-ms <ms>      Bounded BAR0 readiness wait in ms (default: 15000)
  --patch <path>           Override path to gpu-unlock-usb4-safe.patch
  --skip-hw-check          Skip live lspci 10de:2082 check (for offline --dry-run CI builds)
  -h, --help               Show this help
EOF
}

while (($#)); do
    case "$1" in
        --dry-run)     MODE="dry-run"; shift ;;
        --verify-only) MODE="verify"; shift ;;
        --driver-version)
            (($# >= 2)) || die "--driver-version requires a value"
            EXPECTED_NV_VERSION="$2"; shift 2 ;;
        --driver-version=*)
            EXPECTED_NV_VERSION="${1#*=}"; shift ;;
        --pci-bdf)
            (($# >= 2)) || die "--pci-bdf requires a value"
            PCI_BDF="$2"; shift 2 ;;
        --pci-bdf=*)
            PCI_BDF="${1#*=}"; shift ;;
        --card-wait-ms)
            (($# >= 2)) || die "--card-wait-ms requires a value"
            CARD_WAIT_MS="$2"; shift 2 ;;
        --card-wait-ms=*)
            CARD_WAIT_MS="${1#*=}"; shift ;;
        --patch)
            (($# >= 2)) || die "--patch requires a path"
            USB4_PATCH="$2"; shift 2 ;;
        --patch=*)
            USB4_PATCH="${1#*=}"; shift ;;
        --skip-hw-check)
            SKIP_HW_CHECK=1; shift ;;
        -h|--help)
            usage; exit 0 ;;
        *)
            echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
    esac
done

[[ "$CARD_WAIT_MS" =~ ^[0-9]+$ ]] || die "--card-wait-ms must be a non-negative integer"

detect_pci_bdf() {
    if [[ -n "$PCI_BDF" ]]; then
        echo "$PCI_BDF"
        return 0
    fi
    lspci -D -d 10de:2082 2>/dev/null | awk 'NR==1 {print $1}' || true
}

resolve_expected_nv_version() {
    if [[ -n "$EXPECTED_NV_VERSION" ]]; then
        echo "$EXPECTED_NV_VERSION"
        return 0
    fi
    if [[ -r "${STATE_DIR}/state.env" ]]; then
        local saved
        saved="$(sed -n 's/^NV_VERSION=//p' "${STATE_DIR}/state.env" | head -n 1)"
        if [[ -n "$saved" ]]; then
            echo "$saved"
            return 0
        fi
    fi
    modinfo -F version nvidia 2>/dev/null || true
}

assert_safe_recipe_source() {
    local src="$1"
    grep -q "GA100(0x2082, cmp170hx_10gb_geometry" "${src}/recipes.c" \
        || die "Missing GA100 10GB 40GB recipe!"
    grep -q "0x02669000" "${src}/recipes.c" || die "Missing 40GB FBPA_CFG1 geometry!"
    grep -q "0x0000028a" "${src}/recipes.c" || die "Missing 40GB LOCAL_MEMORY_RANGE geometry!"
    grep -q "GU_SS0_UNLOCK" "${src}/registers.h" || die "Missing SS0 full-compute selector!"
    grep -q "GU_SS1_UNLOCK" "${src}/registers.h" || die "Missing SS1 full-compute selector!"

    local ga100_block
    ga100_block="$(awk '/^static const struct gu_family ga100 = \{/,/^\};/' "${src}/recipes.c")"
    if echo "$ga100_block" | grep -qE '^[[:space:]]*\.(bar1|relink)[[:space:]]*='; then
        die "HAZARD DETECTED: ga100 family still enables .bar1 or .relink!"
    fi
    echo "$ga100_block" | grep -qE '^[[:space:]]*\.link_speed[[:space:]]*=[[:space:]]*0,' \
        || die "HAZARD DETECTED: ga100.link_speed is not 0!"
    echo "$ga100_block" | grep -qE '^[[:space:]]*\.p2p[[:space:]]*=[[:space:]]*false,' \
        || die "HAZARD DETECTED: ga100.p2p is not false!"

    grep -q "gu_config_unlock_any" "${src}/config.c" || die "Missing P0 gu_config_unlock_any()!"
    grep -q "target_card_present" "${src}/main.c" || die "Missing P0 target_card_present()!"
    grep -q "card_wait_ms" "${src}/main.c" || die "Missing P0 card_wait_ms parameter!"
    grep -q "ret = -ENODEV;" "${src}/main.c" || die "Missing P0 -ENODEV hotplug deferral!"

    # Refcount ownership: target_card_present() while body must not call pci_dev_put(pdev).
    local tcp_body while_body
    tcp_body="$(awk '/^static bool target_card_present\(void\)/,/^}/' "${src}/main.c")"
    while_body="$(echo "$tcp_body" | awk '/while \(\(pdev = next_supported/,/^\t}/')"
    if echo "$while_body" | grep -q 'pci_dev_put'; then
        die "P0 REFCOUNT HAZARD: pci_dev_put() inside target_card_present() while loop (double-put with pci_get_device)!"
    fi
    echo "$tcp_body" | grep -q 'if (pdev)' || die "Missing post-loop pdev put in target_card_present()!"
    echo "$tcp_body" | grep -A 1 'if (pdev)' | grep -q 'pci_dev_put(pdev);' \
        || die "Missing single post-loop pci_dev_put(pdev) in target_card_present()!"

    # Empty-shell prevention + post-write quarantine-pinned lifecycle.
    grep -q 'if (attempted && !unlocked)' "${src}/main.c" || die "Missing all-failed guard in activate_cards()!"
    grep -q 'return first_error ? first_error : -EIO;' "${src}/main.c" || die "activate_cards() does not return non-zero on clean all-failure!"
    grep -q 'if (!gu_retained_cards && !gu_quarantined_cards)' "${src}/main.c" \
        || die "LIFECYCLE HAZARD: activate_cards() would unload module while quarantine-pinned cards exist!"

    # Strict fail-closed topology gate covering AMD USB4 + ASMedia + unknown/read-fail.
    local gate_body
    gate_body="$(awk '/^bool gu_pcie_needs_flr_gate\(/,/^}/' "${src}/pcie.c")"
    [[ -n "$gate_body" ]] || die "Missing gu_pcie_needs_flr_gate()!"
    echo "$gate_body" | grep -q 'PCI_VENDOR_ID_ASMEDIA' || die "FLR gate missing ASMedia bridge detection!"
    echo "$gate_body" | grep -q 'PCI_EXP_SLTCAP_HPC' || die "FLR gate missing hotplug bridge detection!"
    echo "$gate_body" | grep -q 'if (pcie_capability_read_dword(bridge, PCI_EXP_SLTCAP, &slot_cap))' \
        || die "GATE HAZARD: SLTCAP read result is not checked!"
    echo "$gate_body" | grep -A 1 'if (pcie_capability_read_dword(bridge, PCI_EXP_SLTCAP, &slot_cap))' | grep -q 'return true;' \
        || die "GATE HAZARD: SLTCAP read failure must return gate=true (fail-closed)!"
    echo "$gate_body" | grep -A 1 'if (!pci_is_pcie(bridge))' | grep -q 'return true;' \
        || die "GATE HAZARD: non-PCIe/unknown bridge must return gate=true!"
    echo "$gate_body" | grep -q 'pci_is_root_bus(bridge->bus)' \
        || die "GATE HAZARD: missing positive root-bus proof for direct path!"
    echo "$gate_body" | grep -q 'return !saw_bridge;' \
        || die "GATE HAZARD: gu_pcie_needs_flr_gate() must return !saw_bridge (true when no upstream bridge), never default false!"
    if echo "$gate_body" | grep -qE '^\s*return false;'; then
        die "GATE HAZARD: gu_pcie_needs_flr_gate() contains default-allow return false!"
    fi
    if grep -q 'pci_is_thunderbolt_attached(work->pdev)' "${src}/unlock.c"; then
        die "P1 GATE BYPASS: unlock.c still uses Intel-only pci_is_thunderbolt_attached(work->pdev)!"
    fi
    grep -q 'gu_pcie_needs_flr_gate(work->pdev)' "${src}/unlock.c" || die "unlock.c not using fail-closed gu_pcie_needs_flr_gate()!"

    # Pre-armed verified driver_override quarantine before any BAR0/claim write.
    grep -q 'quarantine_arm(work)' "${src}/unlock.c" || die "Missing pre-write quarantine_arm()!"
    grep -q 'quarantine_disarm(work)' "${src}/unlock.c" || die "Missing verified quarantine_disarm()!"
    grep -q 'quarantine_enforce(work' "${src}/unlock.c" || die "Missing fail-closed quarantine_enforce()!"
    grep -q 'device_set_driver_override(dev, GU_QUARANTINE_DRIVER)' "${src}/unlock.c" \
        || die "Missing PCI driver_override quarantine gate!"
    grep -q 'if (ret || !quarantine_is_armed(dev))' "${src}/unlock.c" \
        || die "HAZARD DETECTED: quarantine_arm() does not verify driver_override armed!"
    grep -q 'if (ret || quarantine_is_armed(dev))' "${src}/unlock.c" \
        || die "HAZARD DETECTED: quarantine_disarm() does not verify driver_override clear!"
    local run_body arm_line claim_line
    run_body="$(awk '/^int gpu_unlock_run\(/,/^}/' "${src}/unlock.c")"
    arm_line="$(echo "$run_body" | grep -n 'ret = quarantine_arm(work);' | cut -d: -f1 || true)"
    claim_line="$(echo "$run_body" | grep -n 'ret = unlock_transaction_claim(work);' | cut -d: -f1 || true)"
    [[ -n "$arm_line" && -n "$claim_line" && "$arm_line" -lt "$claim_line" ]] \
        || die "HAZARD DETECTED: quarantine_arm() must run BEFORE unlock_transaction_claim()!"
    local flr_block
    flr_block="$(awk '/if \(ret && work->firmware_started\) \{/,/^\t\}/' "${src}/unlock.c")"
    echo "$flr_block" | grep -q 'if (gu_pcie_needs_flr_gate(work->pdev))' \
        || die "Missing post-firmware fail-closed topology gate!"
    echo "$flr_block" | grep -q 'usb4_quarantine_failed_unlock(work, ret);' \
        || die "Missing USB4 FLR suppression branch!"
    echo "$flr_block" | grep -q 'else if (unlock_transaction_flr(work) || work->state != GU_QUIESCED)' \
        || die "HAZARD DETECTED: unlock_transaction_flr() not guarded behind non-tunneled else-if!"
    echo "$flr_block" | grep -q 'quarantine_enforce(work, "direct-flr-incomplete");' \
        || die "Missing direct-FLR failure quarantine enforcement!"
    echo "$flr_block" | grep -q 'work->direct_flr_verified = true;' \
        || die "Missing direct_flr_verified positive-proof flag on verified direct FLR!"

    # Write tracking: every BAR0 write (including PreOS and Falcon transport) sets card_write_done BEFORE writel().
    local wb_body preos_body ho_body wb_mark wb_write
    wb_body="$(awk '/^static void write_bar\(/,/^}/' "${src}/unlock.c")"
    wb_mark="$(echo "$wb_body" | grep -n 'work->card_write_done = true;' | cut -d: -f1 || true)"
    wb_write="$(echo "$wb_body" | grep -n 'writel(' | cut -d: -f1 || true)"
    [[ -n "$wb_mark" && -n "$wb_write" && "$wb_mark" -lt "$wb_write" ]] \
        || die "WRITE-TRACK HAZARD: write_bar() must set card_write_done BEFORE writel()!"
    preos_body="$(awk '/^static int unlock_transaction_preos\(/,/^}/' "${src}/unlock.c")"
    echo "$preos_body" | grep -q 'work->card_write_done = true;' \
        || die "WRITE-TRACK HAZARD: unlock_transaction_preos() does not mark card_write_done!"
    echo "$preos_body" | grep -q 'write_bar(work, GU_PREOS_REQUEST_OFFSET' \
        || die "Missing PreOS GU_PREOS_REQUEST_OFFSET write!"
    ho_body="$(awk '/^static int unlock_transaction_handover\(/,/^}/' "${src}/unlock.c")"
    echo "$ho_body" | grep -q 'work->handover_clean = true;' \
        || die "Missing handover_clean positive-proof flag at end of unlock_transaction_handover()!"

    # Positive-proof-only disarm: reject any fail-open on !firmware_started || state == GU_QUIESCED.
    if echo "$run_body" | grep -q '(!work->firmware_started || work->state == GU_QUIESCED)'; then
        die "R3 FAIL-OPEN DETECTED: out-path still disarms on !firmware_started || state == GU_QUIESCED when ret!=0!"
    fi
    grep -q 'proven_clean_handover = !ret && !cleanup && !work->retained &&' "${src}/unlock.c" \
        || die "Missing proven_clean_handover (requires ret==0 && cleanup==0 && !retained)!"
    grep -q 'work->handover_clean &&' "${src}/unlock.c" || die "proven_clean_handover missing handover_clean!"
    grep -q '(work->resume || work->overrides_captured);' "${src}/unlock.c" \
        || die "proven_clean_handover missing overrides_captured requirement!"
    grep -q 'proven_zero_write_abort = ret && !work->retained && !cleanup &&' "${src}/unlock.c" \
        || die "Missing proven_zero_write_abort!"
    grep -q '!work->card_write_done && !work->firmware_started &&' "${src}/unlock.c" \
        || die "proven_zero_write_abort must require !card_write_done && !firmware_started!"
    grep -q 'work->state == GU_ALLOCATED;' "${src}/unlock.c" \
        || die "proven_zero_write_abort must require state == GU_ALLOCATED!"
    grep -q 'proven_direct_flr = ret && !work->retained && !cleanup &&' "${src}/unlock.c" \
        || die "Missing proven_direct_flr!"
    grep -q 'keep_quarantine_pin = work->retained || quarantine_is_armed(&pdev->dev);' "${src}/unlock.c" \
        || die "Missing keep_quarantine_pin module lifecycle check!"
    grep -q 'gu_quarantined_cards++;' "${src}/unlock.c" || die "Missing gu_quarantined_cards accounting!"
    grep -q '__module_get(THIS_MODULE);' "${src}/unlock.c" || die "Missing module pin on quarantined post-write failure!"
    grep -q 'work->overrides_captured = true;' "${src}/unlock.c" || die "Missing overrides_captured flag!"

    # InfoROM paged-read write tracking before gu_ecc_read_mode().
    grep -q 'writel(page, bar + GU_ROM_ADDR_OFFSET_2)' "${src}/inforom.c" \
        || die "Missing paged InfoROM GU_ROM_ADDR_OFFSET_2 write in inforom.c!"
    local ecc_line inforom_mark_line
    ecc_line="$(echo "$run_body" | grep -n 'ret = gu_ecc_read_mode(' | cut -d: -f1 || true)"
    inforom_mark_line="$(echo "$run_body" | grep -n 'work->card_write_done = true;' | head -n 1 | cut -d: -f1 || true)"
    [[ -n "$ecc_line" && -n "$inforom_mark_line" && "$inforom_mark_line" -lt "$ecc_line" \
       && $((ecc_line - inforom_mark_line)) -le 5 ]] \
        || die "WRITE-TRACK HAZARD: gpu_unlock_run() must set work->card_write_done = true immediately BEFORE gu_ecc_read_mode() (paged InfoROM writes)!"

    # Failed-card fuse capture ban: only ret==0 may map BAR0 / write FUSEADDR.
    local uo_body
    uo_body="$(awk '/^static void unlock_one\(/,/^}/' "${src}/main.c")"
    echo "$uo_body" | grep -q 'gu_fuses_capture(&card->device, ret);' || die "Missing fuse capture in unlock_one()!"
    echo "$uo_body" | grep -B 1 'gu_fuses_capture(&card->device, ret);' | grep -q 'if (!ret)' \
        || die "FUSE HAZARD: gu_fuses_capture() must be guarded by if (!ret) so failed/quarantined/retained cards are never touched!"

    # Unlocked-only VRAM/hwmon registration.
    local cc_body ac_body allfail_line vram_line hbm_line
    cc_body="$(awk '/^static int collect_cards\(void\)/,/^}/' "${src}/main.c")"
    if echo "$cc_body" | grep -q 'gu_vram_add'; then
        die "VRAM HAZARD: collect_cards() must not call gu_vram_add() before unlock succeeds!"
    fi
    ac_body="$(awk '/^static int activate_cards\(void\)/,/^}/' "${src}/main.c")"
    allfail_line="$(echo "$ac_body" | grep -n 'if (attempted && !unlocked)' | cut -d: -f1 || true)"
    vram_line="$(echo "$ac_body" | grep -n 'gu_vram_add(card->device.pdev' | cut -d: -f1 || true)"
    hbm_line="$(echo "$ac_body" | grep -n 'gu_hbm_start(' | cut -d: -f1 || true)"
    [[ -n "$allfail_line" && -n "$vram_line" && -n "$hbm_line" \
       && "$allfail_line" -lt "$vram_line" && "$vram_line" -lt "$hbm_line" ]] \
        || die "VRAM HAZARD: gu_vram_add() must run in activate_cards() after the all-fail return and before HBM hooks (unlocked-only)!"

    # Recipe Booter slot alignment (GA100 .p2p=false: 44 -> 45 via idempotent WPR1_LO tail-repeat).
    local rp_body priv_last
    rp_body="$(awk '/^int gu_recipe_prepare\(/,/^}/' "${src}/recipes.c")"
    echo "$rp_body" | grep -q 'card->privileged.count > slots - (prefix % slots)' \
        || die "RECIPE ALIGN HAZARD: gu_recipe_prepare() must round prefix up when card->privileged (geometry) would straddle a launch boundary, not only when enable_count>0!"
    echo "$rp_body" | grep -q 'prefix = roundup(prefix, slots);' \
        || die "RECIPE ALIGN HAZARD: missing prefix = roundup(prefix, slots)!"
    echo "$rp_body" | grep -q 'prepared\[used\] = prepared\[used - 1\];' \
        || die "RECIPE ALIGN HAZARD: upstream idempotent tail-repeat fill removed!"
    echo "$rp_body" | grep -q '(prefix + enable_count) % slots + card->privileged.count > slots' \
        || die "RECIPE ALIGN HAZARD: geometry must still fit entirely in the final Booter invocation!"
    priv_last="$(awk '/^static const struct gu_reg_write ga100_privileged\[\] = \{/,/^\};/' "${src}/recipes.c" | grep -E '^\s*GU_(WRITE|OPTIONAL)' | tail -n 1)"
    [[ "$priv_last" == *'GU_WRITE(GU_WPR1_ADDR_LO_OFFSET, 0x1ffffe00)'* ]] \
        || die "RECIPE PAD HAZARD: ga100_privileged last entry must remain absolute idempotent GU_WRITE(GU_WPR1_ADDR_LO_OFFSET, 0x1ffffe00), got: $priv_last"
    grep -q 'GU_WPR2_ADDR_HI_OFFSET, 0' "${src}/unlock.c" \
        || die "RECIPE HAZARD: final Booter slot must keep GU_WPR2_ADDR_HI_OFFSET=0!"

    grep -q "usb4-safe-r6" "${src}/main.c" || die "Missing v6 usb4-safe-r6 startup banner!"
}

# Keep final acceptance gates in sync with the kernel banner and endpoint link-down monitor.
assert_verify_script_sync() {
    local pe_body
    [[ -f "$VERIFY_SCRIPT" ]] || die "Missing verification script: $VERIFY_SCRIPT"
    grep -q 'REQUIRED_40GB_BANNER = "usb4-safe-r6"' "$VERIFY_SCRIPT" \
        || die "Verify script REQUIRED_40GB_BANNER is not synced to usb4-safe-r6!"
    pe_body="$(awk '/^def build_boot_regexes\(/,/^[[:space:]]*return /' "$VERIFY_SCRIPT")"
    echo "$pe_body" | grep -q 'endpoint_short' \
        || die "VERIFY HAZARD: build_boot_regexes() missing GPU endpoint BDF in post-enum PCIe monitor!"
    echo "$pe_body" | grep -q 'post_enum_targets.*endpoint_short' \
        || die "VERIFY HAZARD: post_enum_pcie_re missing GPU endpoint (post-enum Link Down/timeout/Card not present would escape)!"
}

# Resolve the TRUE pre-mask enablement of nvidia-powerd.service so idempotent
# re-installs never overwrite the original 'enabled' state with our own 'masked'.
resolve_original_powerd_state() {
    local candidate="" f
    if [[ -r "$ORIGINAL_POWERD_STATE_FILE" ]]; then
        candidate="$(tr -d '[:space:]' < "$ORIGINAL_POWERD_STATE_FILE")"
        if [[ -n "$candidate" && "$candidate" != "masked" && "$candidate" != "not-found" ]]; then
            echo "$candidate"
            return 0
        fi
    fi
    candidate="$(systemctl is-enabled "$POWERD_UNIT" 2>/dev/null || true)"
    if [[ -n "$candidate" && "$candidate" != "masked" && "$candidate" != "not-found" ]]; then
        echo "$candidate"
        return 0
    fi
    for f in $(find "$BACKUP_ROOT" -mindepth 2 -maxdepth 2 -name nvidia-powerd.is-enabled 2>/dev/null | sort); do
        candidate="$(tr -d '[:space:]' < "$f" 2>/dev/null || true)"
        if [[ -n "$candidate" && "$candidate" != "masked" && "$candidate" != "not-found" ]]; then
            echo "$candidate"
            return 0
        fi
    done
    echo "enabled"
}

assert_unique_installed_module() {
    local kver="$1" found count modinfo_path
    found="$(find "/lib/modules/${kver}" \
        -path "/lib/modules/${kver}/source" -prune -o \
        -path "/lib/modules/${kver}/build" -prune -o \
        -type f -name 'gpu_unlock.ko*' -print 2>/dev/null || true)"
    count="$(printf '%s\n' "$found" | grep -c . || true)"
    if [[ "$count" -ne 1 ]]; then
        echo "$found" >&2
        die "Expected exactly ONE gpu_unlock.ko* under /lib/modules/${kver}, found ${count}"
    fi
    case "$found" in
        "/lib/modules/${kver}${DKMS_DEST_LOCATION}/gpu_unlock.ko"*) ;;
        *) die "gpu_unlock.ko is not in unified DKMS path ${DKMS_DEST_LOCATION}: $found" ;;
    esac
    if [[ -d "/lib/modules/${kver}/updates/gpu-unlock" ]]; then
        die "Stale legacy /lib/modules/${kver}/updates/gpu-unlock directory still present!"
    fi
    modinfo_path="$(modinfo -n gpu_unlock 2>/dev/null || true)"
    [[ "$modinfo_path" == "$found" ]] \
        || die "modinfo -n gpu_unlock (${modinfo_path}) != unique on-disk module (${found})"
    ok "Unique effective gpu_unlock module verified: ${found} (matches modinfo, zero stale copies)"
}

check_softdep_uniqueness() {
    local matches count
    matches="$(grep -rhE '^[[:space:]]*softdep[[:space:]]+nvidia([[:space:]]|$)' \
        /etc/modprobe.d /run/modprobe.d /usr/lib/modprobe.d /lib/modprobe.d 2>/dev/null \
        | sed 's/[[:space:]]\+/ /g; s/^[[:space:]]*//; s/[[:space:]]*$//' || true)"
    count="$(printf '%s\n' "$matches" | grep -c . || true)"
    if [[ "$count" -ne 1 || "$matches" != "softdep nvidia pre: gpu_unlock" ]]; then
        echo "$matches" >&2
        die "Expected exactly ONE effective 'softdep nvidia pre: gpu_unlock' across modprobe.d dirs, found ${count}"
    fi
    ok "softdep uniqueness verified: exactly one effective 'softdep nvidia pre: gpu_unlock'"
}

assert_initrd_clean() {
    local initrd="$1" hits
    [[ -r "$initrd" ]] || die "Initrd not readable: $initrd (run as root)"
    hits="$(lsinitrd "$initrd" 2>/dev/null | grep -E '(gpu_unlock\.ko|cmpunlocker|/nvidia(-drm|-modeset|-uvm|-peermem)?\.ko(\.[a-z0-9]+)?$|firmware/nvidia/|firmware/gpu-unlock/)' || true)"
    if [[ -n "$hits" ]]; then
        echo "$hits" >&2
        die "SAFETY VIOLATION: GPU driver/unlock module or firmware found inside $initrd!"
    fi
    ok "lsinitrd confirmed 0 nvidia/gpu_unlock/cmpunlocker modules or firmware in $initrd"
}

assert_modprobe_chain() {
    local dep_out first second total
    dep_out="$(modprobe --show-depends nvidia 2>/dev/null)" || die "modprobe --show-depends nvidia failed"
    info "modprobe --show-depends nvidia:"
    echo "$dep_out"
    total="$(printf '%s\n' "$dep_out" | grep -c '^insmod ' || true)"
    [[ "$total" -eq 2 ]] || die "Expected exactly 2 insmod lines (gpu_unlock -> nvidia), got ${total}"
    first="$(printf '%s\n' "$dep_out" | sed -n '1p')"
    second="$(printf '%s\n' "$dep_out" | sed -n '2p')"
    echo "$first" | grep -qE "/updates/dkms/gpu_unlock\.ko([. ][^ ]*)? .*targets=all" \
        || die "First insmod must be patched /updates/dkms/gpu_unlock.ko with targets=all, got: $first"
    echo "$first" | grep -q "card_wait_ms=${CARD_WAIT_MS}" \
        || die "gpu_unlock pre-dependency missing card_wait_ms=${CARD_WAIT_MS}, got: $first"
    echo "$second" | grep -qE '/updates/dkms/nvidia\.ko' \
        || die "Second insmod must be stock DKMS nvidia.ko, got: $second"
    if echo "$dep_out" | grep -q 'cmpunlocker'; then
        die "Hazardous legacy cmpunlocker dependency detected!"
    fi
    ok "modprobe chain strictly ordered: patched gpu_unlock.ko (targets=all card_wait_ms=${CARD_WAIT_MS}) -> stock nvidia.ko"
}

verify_installed() {
    local sb_state nv_ver want_nv installed_ko grub_now grub_want initrd now_enabled orig_powerd gpu_bdf
    info "Running read-only post-install verification for kernel ${KVER}..."

    if command -v mokutil >/dev/null; then
        sb_state="$(mokutil --sb-state 2>/dev/null || true)"
        [[ "${sb_state,,}" == *"secureboot enabled"* ]] && die "Secure Boot enabled; unsigned/MOK module cannot load"
    fi

    want_nv="$(resolve_expected_nv_version)"
    nv_ver="$(modinfo -F version nvidia 2>/dev/null || true)"
    [[ -n "$nv_ver" ]] || die "Stock nvidia module not found via modinfo"
    if [[ -n "$want_nv" && "$nv_ver" != "$want_nv" ]]; then
        die "Stock nvidia version changed: got '${nv_ver}', expected '${want_nv}'"
    fi
    dkms status -m nvidia 2>/dev/null | grep -q "nvidia/${nv_ver}.*installed" \
        || die "Stock nvidia DKMS ${nv_ver} not installed"
    ok "Stock nvidia ${nv_ver} intact (modinfo + DKMS)"

    dkms status -m "$DKMS_NAME" -v "$DKMS_VERSION" -k "$KVER" 2>/dev/null | grep -q "installed" \
        || die "gpu-unlock/${DKMS_VERSION} not installed in DKMS for ${KVER}"
    [[ -f "$DKMS_SRC_DIR/dkms.conf" && -f "$DKMS_SRC_DIR/Makefile" && -f "$DKMS_SRC_DIR/main.c" ]] \
        || die "Missing flat DKMS source tree: $DKMS_SRC_DIR"
    assert_safe_recipe_source "$DKMS_SRC_DIR"
    ok "DKMS gpu-unlock/${DKMS_VERSION} installed for ${KVER} with USB4-safe r6 source assertions passing"

    grep -qxF "DEST_MODULE_LOCATION[0]=\"${DKMS_DEST_LOCATION}\"" "${DKMS_SRC_DIR}/dkms.conf" \
        || die "dkms.conf DEST_MODULE_LOCATION does not match unified ${DKMS_DEST_LOCATION}"
    assert_unique_installed_module "$KVER"
    installed_ko="$(modinfo -n gpu_unlock 2>/dev/null || true)"
    [[ -n "$installed_ko" && -r "$installed_ko" ]] || die "gpu_unlock.ko not resolvable via modinfo"
    [[ "$(modinfo -F version "$installed_ko")" == "$GU_VERSION" ]] || die "Unexpected gpu_unlock version"
    [[ "$(modinfo -F vermagic "$installed_ko")" == "${KVER} "* ]] || die "Unexpected gpu_unlock vermagic"
    modinfo -p "$installed_ko" | grep -q '^card_wait_ms:' || die "Installed gpu_unlock lacks card_wait_ms param"
    modinfo -p "$installed_ko" | grep -q '^usb4_quarantined:' || die "Installed gpu_unlock lacks usb4_quarantined param"
    modinfo -p "$installed_ko" | grep -q '^targets:' || die "Installed gpu_unlock lacks targets param"
    ok "On-disk gpu_unlock verified: ${installed_ko} (version=${GU_VERSION}, vermagic=${KVER})"

    for f in "${FIRMWARE_FILES[@]}"; do
        [[ -s "${FW_INSTALL_DIR}/${f}" ]] || die "Missing firmware asset: ${FW_INSTALL_DIR}/${f}"
    done
    ok "All ${#FIRMWARE_FILES[@]} isolated ${FW_VER} firmware assets present"

    check_softdep_uniqueness
    assert_modprobe_chain

    [[ -f "$UDEV_RULE" ]] || die "Missing udev rule: $UDEV_RULE"
    grep -q 'RUN+="/sbin/modprobe gpu_unlock targets=all"' "$UDEV_RULE" || die "udev rule missing gpu_unlock preload"
    if grep -qE 'ENV\{MODALIAS\}=[^=]' "$UDEV_RULE"; then
        die "udev forbids assigning read-only ENV{MODALIAS}; quarantine is enforced by kernel driver_override"
    fi
    ok "udev hotplug preload rule verified (ordered before 80-drivers.rules; quarantine enforced by PCI driver_override)"

    if systemctl list-unit-files "$POWERD_UNIT" 2>/dev/null | grep -q "$POWERD_UNIT"; then
        now_enabled="$(systemctl is-enabled "$POWERD_UNIT" 2>&1 || true)"
        [[ "$now_enabled" == "masked" ]] || die "${POWERD_UNIT} must be masked, got '${now_enabled}'"
        [[ "$(readlink "$POWERD_MASK_LINK" 2>/dev/null || true)" == "/dev/null" ]] \
            || die "${POWERD_MASK_LINK} is not a symlink to /dev/null"
        [[ -s "$ORIGINAL_POWERD_STATE_FILE" ]] || die "Missing original nvidia-powerd state record: $ORIGINAL_POWERD_STATE_FILE"
        orig_powerd="$(tr -d '[:space:]' < "$ORIGINAL_POWERD_STATE_FILE")"
        [[ -n "$orig_powerd" && "$orig_powerd" != "masked" && "$orig_powerd" != "not-found" ]] \
            || die "Original nvidia-powerd state was clobbered by mask: '${orig_powerd}'"
        ok "nvidia-powerd.service masked (original pre-mask state '${orig_powerd}' preserved for rollback)"
    fi

    [[ -f "$DRACUT_OMIT_CONF" ]] || die "Missing dracut omit config: $DRACUT_OMIT_CONF"
    grep -q 'gpu_unlock' "$DRACUT_OMIT_CONF" || die "dracut omit config missing gpu_unlock"
    grep -q 'nvidia' "$DRACUT_OMIT_CONF" || die "dracut omit config missing nvidia"

    initrd="/boot/initrd.img-${KVER}"
    [[ -f "$initrd" ]] || die "Missing initrd: $initrd"
    assert_initrd_clean "$initrd"
    sha256sum "$initrd"

    if [[ -r /etc/default/grub ]]; then
        grub_now="$(sha256sum /etc/default/grub | awk '{print $1}')"
        if [[ -r "$GRUB_BASELINE_SHA_FILE" ]]; then
            grub_want="$(awk '{print $1}' "$GRUB_BASELINE_SHA_FILE")"
            [[ "$grub_now" == "$grub_want" ]] || die "GRUB config changed unexpectedly: $grub_now != $grub_want"
            ok "GRUB /etc/default/grub untouched (${grub_now})"
        else
            info "GRUB /etc/default/grub SHA256: ${grub_now}"
        fi
    fi

    local live_quar live_override smi_out
    gpu_bdf="$(detect_pci_bdf)"
    live_quar="$(cat /sys/module/gpu_unlock/parameters/usb4_quarantined 2>/dev/null || echo ABSENT)"
    if [[ -n "$gpu_bdf" ]]; then
        live_override="$(cat "/sys/bus/pci/devices/${gpu_bdf}/driver_override" 2>/dev/null || echo ABSENT)"
    else
        live_override="ABSENT"
    fi
    if [[ "$live_quar" == "Y" || "$live_override" == "gpu_unlock_quarantined" ]]; then
        echo "RUNTIME_GPU_STATE=EXPECTED_QUARANTINE (usb4_quarantined=${live_quar}, driver_override=${live_override}; nvidia-smi skipped on quarantined GPU; static/DKMS/initrd/config checks passed; GPU runtime NOT validated — cold boot required)"
    else
        smi_out="$(nvidia-smi --query-gpu=driver_version,memory.total,pci.bus_id --format=csv,noheader 2>&1 || true)"
        echo "$smi_out"
        if [[ -n "$nv_ver" && "$smi_out" == *"$nv_ver"* ]]; then
            echo "RUNTIME_GPU_STATE=ONLINE_UNVALIDATED (driver responding; --verify-only does NOT validate 40GB — run scripts/verify-40gb.sh --require-40gb)"
        else
            echo "RUNTIME_GPU_STATE=ABSENT_OR_ERROR (nvidia-smi did not report ${nv_ver}; static/DKMS/initrd/config checks passed, GPU runtime NOT validated)"
        fi
    fi
    ok "VERIFY-ONLY: ALL STATIC/DKMS/CONFIG CHECKS PASSED (final 40GB acceptance remains gated on scripts/verify-40gb.sh --require-40gb)"
}

if [[ "$MODE" == "verify" ]]; then
    verify_installed
    exit 0
fi

if [[ "$MODE" == "install" && "$EUID" -ne 0 ]]; then
    die "Live installation requires root. Run with sudo, or pass --dry-run / --verify-only."
fi
[[ -f "$USB4_PATCH" ]] || die "Missing USB4-safe patch: $USB4_PATCH"
[[ -d "$KSRC" ]] || die "Kernel headers not found: $KSRC"
for bin in curl patch make gcc modinfo python3 zstd tar dkms depmod update-initramfs lsinitrd lspci sha256sum systemctl udevadm; do
    command -v "$bin" >/dev/null || die "$bin is required"
done
if [[ "$MODE" == "install" ]]; then
    grep -q 'dracut' /usr/sbin/update-initramfs \
        || die "update-initramfs is not the dracut backend; configure your initramfs omit_drivers manually before proceeding"
fi
if command -v mokutil >/dev/null; then
    sb_state="$(mokutil --sb-state 2>/dev/null || true)"
    [[ "${sb_state,,}" == *"secureboot enabled"* ]] && die "Secure Boot is enabled; unsigned gpu_unlock.ko cannot load."
fi
if [[ "$SKIP_HW_CHECK" -eq 0 ]]; then
    DETECTED_BDF="$(detect_pci_bdf)"
    [[ -n "$DETECTED_BDF" ]] || die "CMP 170HX 10GB (10de:2082) not detected in lspci (pass --skip-hw-check for offline --dry-run)."
else
    DETECTED_BDF="skipped"
fi

NV_VER="$(modinfo -F version nvidia 2>/dev/null || true)"
[[ -n "$NV_VER" ]] || die "Stock nvidia kernel module not found via modinfo. Install your distribution's stock nvidia-open driver first."
if [[ -n "$EXPECTED_NV_VERSION" && "$NV_VER" != "$EXPECTED_NV_VERSION" ]]; then
    die "Expected stock nvidia ${EXPECTED_NV_VERSION} installed, got '${NV_VER}'"
fi

# Re-install safety: ensure no foreign softdep nvidia rule exists before we write ours.
if [[ "$MODE" == "install" ]]; then
    foreign_softdep="$(grep -rnE '^[[:space:]]*softdep[[:space:]]+nvidia([[:space:]]|$)' \
        /etc/modprobe.d /run/modprobe.d /usr/lib/modprobe.d /lib/modprobe.d 2>/dev/null \
        | grep -v "^${MODPROBE_CONF}:" || true)"
    [[ -z "$foreign_softdep" ]] || die "Conflicting softdep nvidia rule(s) detected:\n$foreign_softdep"
fi
ok "Pre-flight checks passed (kernel=${KVER}, stock_nvidia=${NV_VER}, GPU=${DETECTED_BDF}, mode=${MODE})"

CACHE_SEARCH_DIRS=()
[[ -n "${GPU_UNLOCK_CACHE_DIR:-}" ]] && CACHE_SEARCH_DIRS+=("${GPU_UNLOCK_CACHE_DIR}")
CACHE_SEARCH_DIRS+=("$PERSIST_CACHE")
if [[ -n "${SUDO_USER:-}" ]]; then
    SUDO_HOME="$(getent passwd "${SUDO_USER}" | cut -d: -f6 || true)"
    [[ -n "$SUDO_HOME" ]] && CACHE_SEARCH_DIRS+=("${SUDO_HOME}/.cache/gpu-unlock")
fi
[[ -n "${XDG_CACHE_HOME:-}" ]] && CACHE_SEARCH_DIRS+=("${XDG_CACHE_HOME}/gpu-unlock")
[[ -n "${HOME:-}" ]] && CACHE_SEARCH_DIRS+=("${HOME}/.cache/gpu-unlock")

BUILD_DIR="$(mktemp -d /tmp/gpu-unlock-usb4-build.XXXXXX)"
trap 'rm -rf "$BUILD_DIR"' EXIT
info "Build sandbox: $BUILD_DIR"

TARBALL_PATH=""
for dir in "${CACHE_SEARCH_DIRS[@]}"; do
    if [[ -r "${dir}/${GU_TARBALL_NAME}" ]]; then
        TARBALL_PATH="${dir}/${GU_TARBALL_NAME}"
        info "Reusing cached source tarball: ${TARBALL_PATH}"
        break
    fi
done
if [[ -z "$TARBALL_PATH" ]]; then
    TARBALL_PATH="${BUILD_DIR}/${GU_TARBALL_NAME}"
    info "Downloading Zagitta/gpu-unlock ${GU_BRANCH} (${GU_COMMIT})..."
    curl -fSL "$GU_TARBALL_URL" -o "${TARBALL_PATH}.part"
    mv "${TARBALL_PATH}.part" "$TARBALL_PATH"
fi

mkdir -p "${BUILD_DIR}/src"
tar xzf "$TARBALL_PATH" -C "${BUILD_DIR}/src" --strip-components=1

info "Applying USB4-safe r6 patch (${USB4_PATCH})..."
(
    cd "${BUILD_DIR}/src"
    patch -p1 < "$USB4_PATCH"
    assert_safe_recipe_source "${BUILD_DIR}/src/kernel/gpu_unlock"
)
assert_verify_script_sync
ok "USB4-safe r6 patch applied cleanly; positive & negative source assertions passed"

info "Compiling USB4-safe gpu_unlock.ko against ${KVER}..."
make -C "${BUILD_DIR}/src/kernel/gpu_unlock" KDIR="$KSRC" -j"$(nproc)"
KO_PATH="${BUILD_DIR}/src/kernel/gpu_unlock/gpu_unlock.ko"
[[ -f "$KO_PATH" ]] || die "gpu_unlock.ko was not built!"
KO_VER="$(modinfo -F version "$KO_PATH" 2>/dev/null || true)"
KO_VMAGIC="$(modinfo -F vermagic "$KO_PATH" 2>/dev/null || true)"
[[ "$KO_VER" == "$GU_VERSION" ]] || die "Unexpected gpu_unlock.ko version: '${KO_VER}'"
[[ "$KO_VMAGIC" == "${KVER} "* ]] || die "Unexpected gpu_unlock.ko vermagic: '${KO_VMAGIC}'"
modinfo -p "$KO_PATH" | grep -q '^card_wait_ms:' || die "Built module missing card_wait_ms"
modinfo -p "$KO_PATH" | grep -q '^usb4_quarantined:' || die "Built module missing usb4_quarantined"
ok "Sandbox compiled gpu_unlock.ko (version=${KO_VER}, vermagic=${KO_VMAGIC})"

ASSETS_DIR=""
for dir in "${CACHE_SEARCH_DIRS[@]}"; do
    if [[ -d "${dir}/assets" ]]; then
        all_ok=1
        for f in "${FIRMWARE_FILES[@]}"; do
            [[ -r "${dir}/assets/${f}" ]] || { all_ok=0; break; }
        done
        if [[ "$all_ok" -eq 1 && -r "${dir}/assets/NVIDIA-LICENSE" ]]; then
            ASSETS_DIR="${dir}/assets"
            info "Reusing verified extracted firmware assets: ${ASSETS_DIR}"
            break
        fi
    fi
done

if [[ -z "$ASSETS_DIR" ]]; then
    INPUTS_DIR=""
    for dir in "${CACHE_SEARCH_DIRS[@]}"; do
        if [[ -r "${dir}/inputs/NVIDIA-kernel-module-source-${FW_VER}.tar.xz" && \
              -r "${dir}/inputs/NVIDIA-Linux-x86_64-${FW_VER}-no-compat32.run" ]]; then
            INPUTS_DIR="${dir}/inputs"
            break
        fi
    done
    if [[ -z "$INPUTS_DIR" ]]; then
        INPUTS_DIR="${BUILD_DIR}/inputs"
        python3 "${BUILD_DIR}/src/firmware/fetch_artifacts.py" "$INPUTS_DIR"
    fi
    ASSETS_DIR="${BUILD_DIR}/assets"
    make -C "${BUILD_DIR}/src" firmware INPUTS="$INPUTS_DIR" ASSETS="$ASSETS_DIR"
    rm -rf "${ASSETS_DIR}.src"
fi
for f in "${FIRMWARE_FILES[@]}"; do
    [[ -s "${ASSETS_DIR}/${f}" ]] || die "Missing or empty firmware asset: ${ASSETS_DIR}/${f}"
done
ok "All ${#FIRMWARE_FILES[@]} firmware assets verified ready"

if [[ "$MODE" == "dry-run" ]]; then
    modinfo "$KO_PATH" | grep -E "^(filename|version|vermagic|description|parm):"
    ok "Dry-run completed with ZERO system modifications (build sandbox will be cleaned on exit)."
    exit 0
fi

BACKUP_DIR="${BACKUP_ROOT}/$(date +%Y%m%d_%H%M%S)"
info "Creating independent pre-change backup at ${BACKUP_DIR}..."
mkdir -p "$BACKUP_DIR"
cp -a "/boot/initrd.img-${KVER}" "${BACKUP_DIR}/initrd.img-${KVER}.bak"
sha256sum "/boot/initrd.img-${KVER}" "${BACKUP_DIR}/initrd.img-${KVER}.bak" > "${BACKUP_DIR}/initrd-pre.sha256"
if [[ -r /etc/default/grub ]]; then
    cp -a /etc/default/grub "${BACKUP_DIR}/grub.bak"
    sha256sum /etc/default/grub > "${BACKUP_DIR}/grub.sha256"
fi
cp -a /etc/modprobe.d "${BACKUP_DIR}/modprobe.d.bak"
[[ -d /etc/dracut.conf.d ]] && cp -a /etc/dracut.conf.d "${BACKUP_DIR}/dracut.conf.d.bak"
[[ -f "$UDEV_RULE" ]] && cp -a "$UDEV_RULE" "${BACKUP_DIR}/udev-rule.bak"
dpkg -l '*nvidia*' > "${BACKUP_DIR}/dpkg-nvidia.txt" 2>&1 || true
dkms status > "${BACKUP_DIR}/dkms-status.txt" 2>&1 || true
modinfo nvidia > "${BACKUP_DIR}/modinfo-nvidia.txt" 2>&1 || true
ORIG_POWERD_STATE="$(resolve_original_powerd_state)"
printf '%s\n' "$ORIG_POWERD_STATE" > "${BACKUP_DIR}/nvidia-powerd.is-enabled"
info "Original nvidia-powerd pre-mask state recorded as '${ORIG_POWERD_STATE}'"
sha256sum "$USB4_PATCH" > "${BACKUP_DIR}/patch.sha256"
ls -la /boot/initrd* > "${BACKUP_DIR}/boot-initrd-ls.txt" 2>&1 || true
ok "Independent backup saved & checksummed at ${BACKUP_DIR}"

if [[ "${ASSETS_DIR}" != "${PERSIST_CACHE}/assets" ]]; then
    info "Persisting firmware cache to ${PERSIST_CACHE}..."
    mkdir -p "${PERSIST_CACHE}/assets"
    if [[ "${TARBALL_PATH}" != "${PERSIST_CACHE}/${GU_TARBALL_NAME}" ]]; then
        install -m 0644 "${TARBALL_PATH}" "${PERSIST_CACHE}/${GU_TARBALL_NAME}"
    fi
    for f in "${FIRMWARE_FILES[@]}" NVIDIA-LICENSE; do
        install -m 0644 "${ASSETS_DIR}/${f}" "${PERSIST_CACHE}/assets/${f}"
    done
fi

info "Installing isolated ${FW_VER} firmware assets to ${FW_INSTALL_DIR}..."
mkdir -p "$FW_INSTALL_DIR"
for f in "${FIRMWARE_FILES[@]}"; do
    install -m 0644 "${ASSETS_DIR}/${f}" "${FW_INSTALL_DIR}/${f}"
done
mkdir -p /usr/share/licenses/gpu-unlock-firmware /usr/share/licenses/gpu-unlock
install -m 0644 "${ASSETS_DIR}/NVIDIA-LICENSE" /usr/share/licenses/gpu-unlock-firmware/NVIDIA-LICENSE
install -m 0644 "${BUILD_DIR}/src/firmware/NOTICE.md" /usr/share/licenses/gpu-unlock-firmware/NOTICE.md
install -m 0644 "${BUILD_DIR}/src"/licenses/*.txt /usr/share/licenses/gpu-unlock/

info "Staging patched DKMS source tree to ${DKMS_SRC_DIR}..."
rm -rf "${DKMS_SRC_DIR}.new"
mkdir -p "${DKMS_SRC_DIR}.new"
cp -a "${BUILD_DIR}/src/kernel/gpu_unlock/." "${DKMS_SRC_DIR}.new/"
find "${DKMS_SRC_DIR}.new" -maxdepth 1 -type f \( -name '*.o' -o -name '*.ko' -o -name '*.mod*' -o -name '.*.cmd' -o -name 'Module.symvers' -o -name 'modules.order' \) -delete
sed -i "s|^DEST_MODULE_LOCATION\[0\]=.*|DEST_MODULE_LOCATION[0]=\"${DKMS_DEST_LOCATION}\"|" "${DKMS_SRC_DIR}.new/dkms.conf"
grep -qx 'PACKAGE_VERSION="3.0.0"' "${DKMS_SRC_DIR}.new/dkms.conf" || die "Unexpected DKMS PACKAGE_VERSION"
grep -qxF "DEST_MODULE_LOCATION[0]=\"${DKMS_DEST_LOCATION}\"" "${DKMS_SRC_DIR}.new/dkms.conf" || die "Failed to set DKMS DEST_MODULE_LOCATION"
install -m 0644 "$USB4_PATCH" "${DKMS_SRC_DIR}.new/gpu-unlock-usb4-safe.patch"
cat > "${DKMS_SRC_DIR}.new/USB4_SAFE_BUILD_INFO" <<EOF
upstream_branch=${GU_BRANCH}
upstream_commit=${GU_COMMIT}
patch_sha256=$(sha256sum "$USB4_PATCH" | awk '{print $1}')
installed_at=$(date -Is)
adaptation=usb4-safe-r6 (bar1=off relink=off p2p=off refcount-fix wait+ENODEV strict-fail-closed-topology prearmed-quarantine full-write-track-incl-inforom positive-proof-disarm unlocked-only-fuses-vram recipe-prefix-roundup-align)
EOF
rm -rf "$DKMS_SRC_DIR"
mv "${DKMS_SRC_DIR}.new" "$DKMS_SRC_DIR"

if dkms status -m "$DKMS_NAME" 2>/dev/null | grep -q .; then
    info "Removing previous DKMS registration of ${DKMS_NAME}..."
    while read -r line; do
        old_v="$(echo "$line" | sed -n 's/^gpu-unlock\/\([^,]*\).*/\1/p')"
        [[ -n "$old_v" ]] || continue
        dkms remove -m "$DKMS_NAME" -v "$old_v" --all || die "Failed to remove previous DKMS registration ${DKMS_NAME}/${old_v}"
    done < <(dkms status -m "$DKMS_NAME" 2>/dev/null || true)
fi
rm -rf /lib/modules/*/updates/gpu-unlock
info "Registering and building gpu-unlock/${DKMS_VERSION} in DKMS for ${KVER}..."
dkms add -m "$DKMS_NAME" -v "$DKMS_VERSION"
dkms install -m "$DKMS_NAME" -v "$DKMS_VERSION" -k "$KVER" --force
for mod_kver in /lib/modules/*; do
    mk="$(basename "$mod_kver")"
    [[ "$mk" == "$KVER" ]] && continue
    if [[ -e "${mod_kver}/build" ]]; then
        info "Building gpu-unlock DKMS for additional kernel ${mk}..."
        dkms install -m "$DKMS_NAME" -v "$DKMS_VERSION" -k "$mk" --force \
            || warn "DKMS build failed for ${mk}; inspect before booting that kernel"
    else
        info "Skipping DKMS build for ${mk} (no kernel headers/build symlink installed)"
    fi
done

info "Writing modprobe, udev, and dracut USB4-safe configuration..."
cat > "$MODPROBE_CONF" <<EOF
# Managed by gpu-unlock-usb4-safe (Zagitta/gpu-unlock 3.0.0-beta usb4-safe-r6)
# Load gpu_unlock immediately before stock nvidia AFTER boltd authorizes USB4,
# without editing /etc/default/grub.
softdep nvidia pre: gpu_unlock
options gpu_unlock targets=all card_wait_ms=${CARD_WAIT_MS}
# Prevent idle D3cold runtime power-off from resetting the unlock.
options nvidia NVreg_DynamicPowerManagement=0x00
EOF

if [[ ! -f "$BLACKLIST_NOUVEAU_CONF" ]]; then
    cat > "$BLACKLIST_NOUVEAU_CONF" <<'EOF'
blacklist nouveau
options nouveau modeset=0
EOF
    touch "${BACKUP_DIR}/created-blacklist-nouveau"
fi

rm -f /etc/modprobe.d/cmp-pcie-gen2.conf /etc/modprobe.d/cmp-ecc-10gb.conf \
      /usr/lib/modprobe.d/gpu-unlock.conf /run/modprobe.d/gpu-unlock-ecc.conf

cat > "$UDEV_RULE" <<'EOF'
# Managed by gpu-unlock-usb4-safe (Zagitta/gpu-unlock 3.0.0-beta usb4-safe-r6)
# Ordered before 80-drivers.rules so gpu_unlock runs before nvidia binds 10de:2082
# on USB4/Thunderbolt hotplug (after boltd authorizes the eGPU dock).
# If a prior USB4 unlock failed after firmware start, the kernel sets
# device.driver_override="gpu_unlock_quarantined" so the PCI core refuses to
# bind nvidia to that card until cold power-cycle.
ACTION=="add", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{device}=="0x2082", ENV{MODALIAS}=="?*", \
    RUN+="/sbin/modprobe gpu_unlock targets=all"
EOF
udevadm control --reload

cat > "$DRACUT_OMIT_CONF" <<'EOF'
# Managed by gpu-unlock-usb4-safe
# Prevent dracut hostonly mode from packing nvidia or gpu_unlock into initrd,
# avoiding early initrd load racing against USB4 boltd authorization.
omit_drivers+=" nvidia nvidia_drm nvidia_modeset nvidia_uvm nvidia_peermem gpu_unlock "
EOF

mkdir -p "$STATE_DIR"
if [[ -r "${BACKUP_DIR}/grub.sha256" ]]; then
    cp -a "${BACKUP_DIR}/grub.sha256" "$GRUB_BASELINE_SHA_FILE"
fi
if systemctl list-unit-files "$POWERD_UNIT" 2>/dev/null | grep -q "$POWERD_UNIT"; then
    info "Disabling and masking ${POWERD_UNIT} (original state '${ORIG_POWERD_STATE}' preserved)..."
    printf '%s\n' "$ORIG_POWERD_STATE" > "$ORIGINAL_POWERD_STATE_FILE"
    systemctl disable "$POWERD_UNIT" 2>/dev/null || true
    systemctl mask "$POWERD_UNIT"
    systemctl daemon-reload
fi

info "Refreshing depmod and rebuilding initramfs for ${KVER}..."
depmod -a "$KVER"
update-initramfs -u -k "$KVER"
for boot_initrd in /boot/initrd.img-*; do
    [[ -e "$boot_initrd" ]] || continue
    bk="$(basename "$boot_initrd")"
    bk="${bk#initrd.img-}"
    [[ "$bk" == "$KVER" ]] && continue
    if [[ -d "/lib/modules/${bk}" ]]; then
        info "Refreshing depmod + initramfs for additional boot kernel ${bk}..."
        depmod -a "$bk"
        update-initramfs -u -k "$bk"
    fi
done

{
    echo "BACKUP_DIR=${BACKUP_DIR}"
    echo "KVER=${KVER}"
    echo "NV_VERSION=${NV_VER}"
    echo "DKMS_MODULE=${DKMS_NAME}/${DKMS_VERSION}"
    echo "DKMS_DEST_LOCATION=${DKMS_DEST_LOCATION}"
    echo "ORIGINAL_POWERD_STATE=${ORIG_POWERD_STATE}"
    echo "CARD_WAIT_MS=${CARD_WAIT_MS}"
    echo "PATCH_SHA256=$(sha256sum "$USB4_PATCH" | awk '{print $1}')"
    echo "INITRD_POST_SHA256=$(sha256sum "/boot/initrd.img-${KVER}" | awk '{print $1}')"
    echo "INSTALLED_AT=$(date -Is)"
} > "${STATE_DIR}/state.env"
cp -a "${STATE_DIR}/state.env" "${BACKUP_DIR}/post-install-state.env"
sha256sum "/boot/initrd.img-${KVER}" > "${BACKUP_DIR}/initrd-post.sha256"

verify_installed

echo ""
echo "========================================================================"
echo " [DONE] USB4-Safe Zagitta/gpu-unlock ${GU_VERSION} (usb4-safe-r6) installed via DKMS."
echo " - Stock nvidia (${NV_VER}): UNTOUCHED"
echo " - Race fix: nvidia-powerd masked + udev preload + bounded wait / -ENODEV"
echo " - USB4 gate: preflight check + FLR/pci_restore_state suppressed on USB4"
echo " - Persistence: DKMS ${DKMS_NAME}/${DKMS_VERSION} -> ${DKMS_SRC_DIR}"
echo " - initrd: 0 nvidia/gpu_unlock modules (SHA256 recorded in ${STATE_DIR}/state.env)"
echo " - Live modules were NOT reloaded; reboot/cold power-cycle required to activate."
echo " - Independent backup: ${BACKUP_DIR}"
echo " - Rollback: sudo ${SCRIPT_DIR}/rollback.sh --keep-omit-nvidia"
echo ""
echo " NEXT STEP:"
echo "   1. Power off the host cleanly."
echo "   2. Physically disconnect AC power from the USB4/Thunderbolt eGPU dock for 15-30 seconds."
echo "   3. Reconnect dock power and cold-boot the host, then verify:"
echo "        journalctl -k -b | grep -iE 'gpu_unlock|NVRM|Booter|Xid|Link Down'"
echo "        nvidia-smi   # expect 40960 MiB"
echo "        ${SCRIPT_DIR}/verify-40gb.sh --require-40gb"
echo "========================================================================"
