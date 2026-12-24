#!/usr/bin/env bash
# ==============================================================================
# CMP 170HX USB4 / Thunderbolt eGPU Idle-Drop Hardening Script
#
# Prevents idle GPU bus-drops (Xid 79 / Unknown header type 7f) triggered by
# Linux PCIe ASPM, Runtime PM, D3cold transitions, or idle driver teardown on
# USB4/Thunderbolt eGPU docks (e.g., AMD USB4 + ASMedia ASM246x + CMP 170HX).
#
# Design Guarantees:
#   1. Uses `pcie_aspm.policy=performance` via `/etc/default/grub.d/` drop-in
#      (NEVER `pcie_aspm=off`!). On Linux 7.0+ ACPI systems, `pcie_aspm=off`
#      removes ASPM/ClockPM from `_OSC`, causing the kernel to refuse native
#      PCIeHotplug (`pciehp`) OS control and breaking USB4 tunnel BAR
#      re-enumeration. Using a grub.d drop-in also keeps `/etc/default/grub`
#      SHA256 untouched for `install-usb4-safe.sh` and `rollback.sh`.
#   2. Installs `/etc/udev/rules.d/99-gpu-unlock-usb4-pm.rules` (ordered AFTER
#      distro `/usr/lib/udev/rules.d/71-nvidia.rules`, matched on
#      `add|bind|change`) so `71-nvidia.rules` cannot revert `power/control`
#      back to `auto` when the `nvidia` driver binds.
#   3. Installs an idempotent boot-time sweep oneshot service
#      (`gpu-unlock-usb4-pm-lock.service`) matching dynamically by PCI class/ID
#      and Thunderbolt subsystem (no hardcoded PCI bus numbers).
#   4. Installs a systemd drop-in for `nvidia-persistenced.service` enabling
#      `--persistence-mode --verbose` (removing `--no-persistence-mode`).
#   5. Does NOT touch live dropped GPUs, does NOT run `udevadm trigger`, does
#      NOT restart `nvidia-persistenced`, and does NOT reboot automatically.
#
# Modes:
#   --dry-run   Preview planned files and current state (non-root safe)
#   --apply     Back up current configs, install hardening files, run static checks (root)
#   --verify    Read-only post-boot runtime verification (root recommended)
#   --rollback  Remove all files installed by this script and refresh GRUB/udev/systemd (root)
# ==============================================================================
set -euo pipefail
exec </dev/null

readonly GRUB_DROPIN="/etc/default/grub.d/99-gpu-unlock-pcie-aspm.cfg"
readonly UDEV_PM_RULE="/etc/udev/rules.d/99-gpu-unlock-usb4-pm.rules"
readonly PM_LOCK_SCRIPT="/usr/local/sbin/gpu-unlock-usb4-pm-lock.sh"
readonly PM_LOCK_UNIT="/etc/systemd/system/gpu-unlock-usb4-pm-lock.service"
readonly PERSIST_DROPIN_DIR="/etc/systemd/system/nvidia-persistenced.service.d"
readonly PERSIST_DROPIN="${PERSIST_DROPIN_DIR}/10-gpu-unlock-persistence-mode.conf"
readonly BACKUP_ROOT="/var/backups/gpu-unlock-usb4-hardening"

MODE="dry-run"

info() { echo "[INFO] $*"; }
ok()   { echo "[ OK ] $*"; }
warn() { echo "[WARN] $*"; }
die()  { echo "[FAIL] $*" >&2; exit 1; }

usage() {
    cat <<EOF
Usage: $0 [--dry-run | --apply | --verify | --rollback]

Modes:
  --dry-run    Preview hardening files and inspect current host state (default, no writes)
  --apply      Back up configs, install hardening drop-ins/rules/service, run static checks (root)
  --verify     Read-only runtime check of ASPM policy, _OSC/pciehp, PCIe/TB PM, and persistenced
  --rollback   Remove all files installed by this script and reload GRUB/udev/systemd (root)
  -h, --help   Show this help
EOF
}

while (($#)); do
    case "$1" in
        --dry-run)  MODE="dry-run"; shift ;;
        --apply)    MODE="apply"; shift ;;
        --verify)   MODE="verify"; shift ;;
        --rollback) MODE="rollback"; shift ;;
        -h|--help)  usage; exit 0 ;;
        *)          echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
    esac
done

emit_grub_dropin() {
    cat <<'EOF'
# Managed by cmp170hx-usb4-40gb-unlock (scripts/harden-usb4-idle.sh)
# Use pcie_aspm.policy=performance instead of pcie_aspm=off:
# - Preserves ACPI _OSC OS control (PCIeHotplug / pciehp) required by USB4 tunnel rebuild & BAR assignment;
# - Actively disables PCIe ASPM L0s/L1/L1SS globally across all PCIe links;
# - Leaves /etc/default/grub SHA256 untouched for install-usb4-safe.sh / rollback.sh.
GRUB_CMDLINE_LINUX_DEFAULT="${GRUB_CMDLINE_LINUX_DEFAULT} pcie_aspm.policy=performance"
EOF
}

emit_udev_rule() {
    cat <<'EOF'
# Managed by cmp170hx-usb4-40gb-unlock (scripts/harden-usb4-idle.sh)
# Ordered at 99- (after /usr/lib/udev/rules.d/71-nvidia.rules, 79-gpu-unlock-usb4-safe.rules,
# 80-drivers.rules, and 90-bolt.rules) and matched on add|bind|change so 71-nvidia.rules
# cannot reset NVIDIA PCI power/control back to "auto" on driver bind.

# 1. USB4 / Thunderbolt Host Controllers (PCI class 0x0c0340 = USB4 Host Interface)
ACTION=="add|bind|change", SUBSYSTEM=="pci", ATTR{class}=="0x0c0340", TEST=="power/control", ATTR{power/control}="on"
ACTION=="add|bind|change", SUBSYSTEM=="pci", ATTR{class}=="0x0c0340", TEST=="d3cold_allowed", ATTR{d3cold_allowed}="0"

# 2. AMD Strix / Strix Halo USB4 PCIe Root Bridges (1022:150a)
ACTION=="add|bind|change", SUBSYSTEM=="pci", ATTR{vendor}=="0x1022", ATTR{device}=="0x150a", TEST=="power/control", ATTR{power/control}="on"
ACTION=="add|bind|change", SUBSYSTEM=="pci", ATTR{vendor}=="0x1022", ATTR{device}=="0x150a", TEST=="d3cold_allowed", ATTR{d3cold_allowed}="0"

# 3. ASMedia ASM246x USB4 PCIe Switch Upstream/Downstream Ports (1b21:2461)
ACTION=="add|bind|change", SUBSYSTEM=="pci", ATTR{vendor}=="0x1b21", ATTR{device}=="0x2461", TEST=="power/control", ATTR{power/control}="on"
ACTION=="add|bind|change", SUBSYSTEM=="pci", ATTR{vendor}=="0x1b21", ATTR{device}=="0x2461", TEST=="d3cold_allowed", ATTR{d3cold_allowed}="0"

# 4. NVIDIA GA100 CMP 170HX (10de:2082 10GB / 10de:20c2 8GB) - overrides 71-nvidia.rules bind->auto
ACTION=="add|bind|change", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{device}=="0x2082|0x20c2", TEST=="power/control", ATTR{power/control}="on"
ACTION=="add|bind|change", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{device}=="0x2082|0x20c2", TEST=="d3cold_allowed", ATTR{d3cold_allowed}="0"

# 5. Thunderbolt / USB4 Host Routers & Peripherals (DEVTYPE=thunderbolt_device)
ACTION=="add|change", SUBSYSTEM=="thunderbolt", ENV{DEVTYPE}=="thunderbolt_device", TEST=="power/control", ATTR{power/control}="on"
EOF
}

emit_pm_lock_script() {
    cat <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

# Managed by cmp170hx-usb4-40gb-unlock (scripts/harden-usb4-idle.sh)
# Idempotent boot-time sweep locking USB4 NHI (+ parent bridge), USB4 PCIe
# bridges, ASMedia ASM246x switches, CMP 170HX GPUs, and Thunderbolt devices
# to power/control=on and d3cold_allowed=0 without relying on fixed bus numbers.

lock_pci() {
    local dev="$1"
    if [ -w "$dev/power/control" ]; then
        echo "on" > "$dev/power/control"
    fi
    if [ -w "$dev/d3cold_allowed" ]; then
        echo "0" > "$dev/d3cold_allowed"
    fi
}

lock_ancestors() {
    local cur="$1"
    local parent
    while true; do
        parent="$(dirname "$(readlink -f "$cur")")"
        if [ -r "$parent/vendor" ] && [ -r "$parent/device" ]; then
            lock_pci "$parent"
            cur="$parent"
        else
            break
        fi
    done
}

for d in /sys/bus/pci/devices/*; do
    [ -r "$d/vendor" ] && [ -r "$d/device" ] && [ -r "$d/class" ] || continue
    v="$(cat "$d/vendor")"
    p="$(cat "$d/device")"
    c="$(cat "$d/class")"
    case "${c}:${v}:${p}" in
        0x0c0340:*:*)
            lock_pci "$d"
            lock_ancestors "$d"
            ;;
        *:0x1022:0x150a|*:0x1b21:0x2461|*:0x10de:0x2082|*:0x10de:0x20c2)
            lock_pci "$d"
            lock_ancestors "$d"
            ;;
    esac
done

for tb in /sys/bus/thunderbolt/devices/*; do
    if [ -w "$tb/power/control" ]; then
        echo "on" > "$tb/power/control"
    fi
done

exit 0
EOF
}

emit_pm_lock_unit() {
    cat <<EOF
[Unit]
Description=CMP 170HX USB4/PCIe Runtime PM and D3cold Lock
After=systemd-udevd.service bolt.service nvidia-persistenced.service
Wants=bolt.service

[Service]
Type=oneshot
ExecStart=${PM_LOCK_SCRIPT}
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
}

emit_persistenced_dropin() {
    cat <<'EOF'
# Managed by cmp170hx-usb4-40gb-unlock (scripts/harden-usb4-idle.sh)
# Removes --no-persistence-mode and explicitly enables --persistence-mode.
# Note: --uvm-persistence-mode is intentionally omitted to keep idle VRAM clean.
[Service]
ExecStart=
ExecStart=/usr/bin/nvidia-persistenced --user nvidia-persistenced --persistence-mode --verbose
EOF
}

run_dry_run() {
    info "DRY-RUN: zero system changes will be made."
    echo ""
    echo "=== Planned file 1: ${GRUB_DROPIN} (0644 root:root) ==="
    emit_grub_dropin
    echo ""
    echo "=== Planned file 2: ${UDEV_PM_RULE} (0644 root:root) ==="
    emit_udev_rule
    echo ""
    echo "=== Planned file 3: ${PM_LOCK_SCRIPT} (0755 root:root) ==="
    emit_pm_lock_script
    echo ""
    echo "=== Planned file 4: ${PM_LOCK_UNIT} (0644 root:root) ==="
    emit_pm_lock_unit
    echo ""
    echo "=== Planned file 5: ${PERSIST_DROPIN} (0644 root:root) ==="
    emit_persistenced_dropin
    echo ""
    info "Current host snapshot:"
    echo "  cmdline     : $(cat /proc/cmdline)"
    echo "  aspm policy : $(cat /sys/module/pcie_aspm/parameters/policy 2>/dev/null || echo 'N/A')"
    echo "  /etc/default/grub sha256: $(sha256sum /etc/default/grub | awk '{print $1}')"
    ok "DRY-RUN complete. Review above and run 'sudo $0 --apply' when ready."
}

run_apply() {
    [[ "$EUID" -eq 0 ]] || die "--apply requires root (run with sudo)."
    for bin in update-grub grub-script-check udevadm systemctl sha256sum bash; do
        command -v "$bin" >/dev/null || die "Required tool not found: $bin"
    done
    grep -q 'default/grub\.d/\*\.cfg' /usr/sbin/grub-mkconfig 2>/dev/null \
        || die "/usr/sbin/grub-mkconfig does not source /etc/default/grub.d/*.cfg on this distro"

    local grub_sha_before ts bk
    grub_sha_before="$(sha256sum /etc/default/grub | awk '{print $1}')"
    ts="$(date +%Y%m%d_%H%M%S)"
    bk="${BACKUP_ROOT}/${ts}"
    mkdir -p "$bk"
    chmod 755 "$BACKUP_ROOT" "$bk"

    info "Backing up existing configuration to ${bk} ..."
    cp -a /boot/grub/grub.cfg "${bk}/grub.cfg.bak"
    cp -a /etc/default/grub "${bk}/grub.bak"
    sha256sum /etc/default/grub > "${bk}/grub.sha256"
    ls -la /etc/default/grub.d > "${bk}/grub.d-listing.txt" 2>&1 || true
    ls -la /etc/udev/rules.d > "${bk}/udev-rules.d-listing.txt" 2>&1 || true
    systemctl cat nvidia-persistenced > "${bk}/nvidia-persistenced.unit.orig.txt" 2>&1 || true
    for existing in "$GRUB_DROPIN" "$UDEV_PM_RULE" "$PM_LOCK_SCRIPT" "$PM_LOCK_UNIT" "$PERSIST_DROPIN"; do
        if [[ -e "$existing" ]]; then
            cp -a "$existing" "${bk}/$(basename "$existing").bak"
        fi
    done
    ok "Backup complete: ${bk}"

    install -d -m 0755 -o root -g root /etc/default/grub.d /usr/local/sbin "$PERSIST_DROPIN_DIR"
    emit_grub_dropin > "$GRUB_DROPIN"
    chmod 0644 "$GRUB_DROPIN" && chown root:root "$GRUB_DROPIN"

    emit_udev_rule > "$UDEV_PM_RULE"
    chmod 0644 "$UDEV_PM_RULE" && chown root:root "$UDEV_PM_RULE"

    emit_pm_lock_script > "$PM_LOCK_SCRIPT"
    chmod 0755 "$PM_LOCK_SCRIPT" && chown root:root "$PM_LOCK_SCRIPT"

    emit_pm_lock_unit > "$PM_LOCK_UNIT"
    chmod 0644 "$PM_LOCK_UNIT" && chown root:root "$PM_LOCK_UNIT"

    emit_persistenced_dropin > "$PERSIST_DROPIN"
    chmod 0644 "$PERSIST_DROPIN" && chown root:root "$PERSIST_DROPIN"

    info "Updating GRUB, reloading udev rules, enabling boot PM-lock unit (not touching live GPU)..."
    update-grub
    udevadm control --reload-rules
    systemctl daemon-reload
    systemctl enable "$(basename "$PM_LOCK_UNIT")"

    # Static verification gates
    local grub_sha_after
    grub_sha_after="$(sha256sum /etc/default/grub | awk '{print $1}')"
    [[ "$grub_sha_before" == "$grub_sha_after" ]] \
        || die "/etc/default/grub SHA256 changed unexpectedly!"
    ok "/etc/default/grub untouched (${grub_sha_after})"

    grub-script-check /boot/grub/grub.cfg
    grep -q 'pcie_aspm\.policy=performance' /boot/grub/grub.cfg \
        || die "pcie_aspm.policy=performance missing from generated /boot/grub/grub.cfg"
    if grep -q 'pcie_aspm=off' /boot/grub/grub.cfg; then
        die "Dangerous pcie_aspm=off detected in /boot/grub/grub.cfg (breaks ACPI _OSC/pciehp on USB4)"
    fi
    ok "GRUB config verified (pcie_aspm.policy=performance present, zero pcie_aspm=off)"

    bash -n "$PM_LOCK_SCRIPT"
    ok "Boot PM-lock script syntax OK"

    if udevadm verify --help >/dev/null 2>&1; then
        udevadm verify "$UDEV_PM_RULE"
        ok "udev rules verified via udevadm verify"
    fi

    [[ "$(systemctl is-enabled "$(basename "$PM_LOCK_UNIT")")" == "enabled" ]] \
        || die "${PM_LOCK_UNIT} is not enabled"
    systemd-analyze verify "$PM_LOCK_UNIT" nvidia-persistenced.service
    ok "systemd units verified (no live GPU/service touched)"

    info "Next step: reboot (or power-off + >=60s eGPU dock cold discharge if GPU was dropped), then run: sudo $0 --verify"
}

run_verify() {
    local fail=0
    info "Running read-only runtime verification..."

    if grep -q 'pcie_aspm\.policy=performance' /proc/cmdline; then
        ok "/proc/cmdline contains pcie_aspm.policy=performance"
    else
        warn "/proc/cmdline missing pcie_aspm.policy=performance: $(cat /proc/cmdline)"
        fail=1
    fi

    local policy
    policy="$(cat /sys/module/pcie_aspm/parameters/policy 2>/dev/null || echo 'UNAVAILABLE')"
    if [[ "$policy" == *"[performance]"* ]]; then
        ok "pcie_aspm policy active: ${policy}"
    else
        warn "pcie_aspm policy is not [performance]: ${policy}"
        fail=1
    fi

    if command -v journalctl >/dev/null && journalctl -b 0 -k --no-pager -g '_OSC: OS now controls .*PCIeHotplug' >/dev/null 2>&1; then
        ok "ACPI _OSC native PCIeHotplug (pciehp) OS control confirmed"
    else
        warn "Could not confirm ACPI _OSC PCIeHotplug OS control (run with sudo if journalctl is restricted)"
    fi

    echo "=== Target PCIe & Thunderbolt PM State ==="
    local d v p c b ctrl rstat d3c
    for d in /sys/bus/pci/devices/*; do
        [ -r "$d/vendor" ] && [ -r "$d/device" ] && [ -r "$d/class" ] || continue
        v="$(cat "$d/vendor")"
        p="$(cat "$d/device")"
        c="$(cat "$d/class")"
        b="$(basename "$d")"
        case "${c}:${v}:${p}" in
            0x0c0340:*:*|*:0x1022:0x150a|*:0x1b21:0x2461|*:0x10de:0x2082|*:0x10de:0x20c2)
                ctrl="$(cat "$d/power/control" 2>/dev/null || echo '?')"
                rstat="$(cat "$d/power/runtime_status" 2>/dev/null || echo '?')"
                d3c="N/A"
                if [ -r "$d/d3cold_allowed" ]; then
                    d3c="$(cat "$d/d3cold_allowed" 2>/dev/null || echo '?')"
                fi
                printf "  pci %-12s %s:%s ctrl=%-4s rstat=%-9s d3cold=%s\n" "$b" "$v" "$p" "$ctrl" "$rstat" "$d3c"
                if [[ "$ctrl" != "on" || "$rstat" != "active" || ( "$d3c" != "0" && "$d3c" != "N/A" ) ]]; then
                    fail=1
                fi
                ;;
        esac
    done

    local tb
    for tb in /sys/bus/thunderbolt/devices/*; do
        [ -r "$tb/power/control" ] || continue
        ctrl="$(cat "$tb/power/control" 2>/dev/null || echo '?')"
        rstat="$(cat "$tb/power/runtime_status" 2>/dev/null || echo '?')"
        printf "  tb  %-12s ctrl=%-4s rstat=%-9s susp_ms=%s\n" \
            "$(basename "$tb")" "$ctrl" "$rstat" "$(cat "$tb/power/runtime_suspended_time" 2>/dev/null || echo '?')"
        if [[ "$ctrl" != "on" || "$rstat" != "active" ]]; then
            fail=1
        fi
    done

    if systemctl is-active --quiet "$(basename "$PM_LOCK_UNIT")"; then
        ok "$(basename "$PM_LOCK_UNIT") is active"
    else
        warn "$(basename "$PM_LOCK_UNIT") is NOT active"
        fail=1
    fi

    if ps -ef | grep '[n]vidia-persistenced' | grep -q -- '--persistence-mode'; then
        ok "nvidia-persistenced running with --persistence-mode"
    else
        warn "nvidia-persistenced not running with --persistence-mode"
        fail=1
    fi

    if command -v nvidia-smi >/dev/null; then
        local pm_state
        pm_state="$(nvidia-smi --query-gpu=persistence_mode,memory.total,pcie.link.gen.current,pcie.link.width.current --format=csv,noheader 2>&1 || true)"
        echo "  nvidia-smi: ${pm_state}"
        if [[ "$pm_state" != *"Enabled"* ]]; then
            warn "nvidia-smi persistence_mode is not Enabled"
            fail=1
        fi
    fi

    if [[ "$fail" -eq 0 ]]; then
        ok "ALL USB4 IDLE-DROP HARDENING CHECKS PASSED"
        exit 0
    else
        die "One or more hardening checks failed (see warnings above)."
    fi
}

run_rollback() {
    [[ "$EUID" -eq 0 ]] || die "--rollback requires root (run with sudo)."
    info "Removing USB4 idle-drop hardening files..."
    rm -f "$GRUB_DROPIN" "$UDEV_PM_RULE" "$PM_LOCK_SCRIPT"
    systemctl disable "$(basename "$PM_LOCK_UNIT")" 2>/dev/null || true
    rm -f "$PM_LOCK_UNIT"
    rm -f "$PERSIST_DROPIN"
    rmdir "$PERSIST_DROPIN_DIR" 2>/dev/null || true
    update-grub
    udevadm control --reload-rules
    systemctl daemon-reload
    ok "Rollback complete. Reboot to restore default ASPM / Runtime PM / nvidia-persistenced behavior."
}

case "$MODE" in
    dry-run)  run_dry_run ;;
    apply)    run_apply ;;
    verify)   run_verify ;;
    rollback) run_rollback ;;
esac
