#!/usr/bin/env bash
# bwrap-isolated rollback fault-injection tests (zero writes outside mktemp dir).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RB_SCRIPT="${ROOT}/scripts/rollback.sh"

setup_case() {
    T="$(mktemp -d /tmp/gpu-unlock-usb4-rb.XXXXXX)"
    mkdir -p "$T/proc" "$T/lib_modules/7.0.0-48-generic/updates/dkms" "$T/boot" \
             "$T/etc_modprobe" "$T/etc_dracut" "$T/etc_udev" "$T/etc_systemd/multi-user.target.wants" \
             "$T/usr_src/gpu-unlock-3.0.0" "$T/usr_lib_firmware/gpu-unlock" \
             "$T/usr_share_licenses/gpu-unlock-firmware" "$T/var_lib/gpu-unlock-usb4-safe" \
             "$T/var_lib/dkms/gpu-unlock/3.0.0" "$T/var_cache/gpu-unlock-usb4-safe" \
             "$T/var_backups/gpu-unlock-usb4-safe/20261216_101154" "$T/mockbin"
    touch "$T/lib_modules/7.0.0-48-generic/modules.dep"
    touch "$T/lib_modules/7.0.0-48-generic/updates/dkms/gpu_unlock.ko.zst"
    touch "$T/lib_modules/7.0.0-48-generic/updates/dkms/nvidia.ko.zst"
    touch "$T/boot/initrd.img-7.0.0-48-generic"
    echo "softdep nvidia pre: gpu_unlock" > "$T/etc_modprobe/99-gpu-unlock-usb4-safe.conf"
    echo "omit_drivers+=\" nvidia gpu_unlock \"" > "$T/etc_dracut/99-gpu-unlock-omit-nvidia.conf"
    echo 'RUN+="/sbin/modprobe gpu_unlock targets=all"' > "$T/etc_udev/79-gpu-unlock-usb4-safe.rules"
    cat > "$T/var_lib/gpu-unlock-usb4-safe/state.env" <<'EOF'
BACKUP_DIR=/var/backups/gpu-unlock-usb4-safe/20261216_101154
NV_VERSION=620.73.04
EOF
    echo "enabled" > "$T/var_lib/gpu-unlock-usb4-safe/original-nvidia-powerd.state"
    if [[ -r /etc/default/grub ]]; then
        sha256sum /etc/default/grub > "$T/var_backups/gpu-unlock-usb4-safe/20261216_101154/grub.sha256"
    fi
    ln -s /dev/null "$T/etc_systemd/nvidia-powerd.service"
    printf 'nvidia 16883712 0 - Live 0x0 (OE)\ngpu_unlock 237568 0 - Live 0x0 (OE)\n' > "$T/proc/modules"

    cat > "$T/mockbin/modprobe" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "-r" ]]; then
    [[ "${FAIL_UNLOAD:-0}" == "1" && "$2" == "nvidia" ]] && exit 1
    grep -v "^$2 " "$T/proc/modules" > "$T/proc/m.new" || true
    cat "$T/proc/m.new" > "$T/proc/modules"; rm -f "$T/proc/m.new"
    exit 0
fi
if [[ "$1" == "--show-depends" ]]; then
    [[ -f /etc/modprobe.d/99-gpu-unlock-usb4-safe.conf ]] && echo "insmod /lib/modules/7.0.0-48-generic/updates/dkms/gpu_unlock.ko.zst"
    echo "insmod /lib/modules/7.0.0-48-generic/updates/dkms/nvidia.ko.zst"
fi
EOF
    cat > "$T/mockbin/dkms" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "status" ]]; then
    [[ " $* " == *" -m nvidia"* ]] && echo "nvidia/620.73.04, 7.0.0-48-generic, x86_64: installed"
    [[ " $* " == *" -m gpu-unlock"* && -d "$T/var_lib/dkms/gpu-unlock" ]] && echo "gpu-unlock/3.0.0, 7.0.0-48-generic, x86_64: installed"
fi
[[ "$1" == "remove" ]] && rm -rf "$T/var_lib/dkms/gpu-unlock"
exit 0
EOF
    printf '#!/usr/bin/env bash\necho "usr/lib/modules/7.0.0-48-generic/kernel/fs/ext4/ext4.ko"\n' > "$T/mockbin/lsinitrd"
    printf '#!/usr/bin/env bash\n[[ "$1" == "-F" && "$2" == "version" ]] && echo "620.73.04"\n' > "$T/mockbin/modinfo"
    cat > "$T/mockbin/systemctl" <<'EOF'
#!/usr/bin/env bash
case "$1" in
    list-unit-files) echo "nvidia-powerd.service masked" ;;
    unmask) rm -f "$T/etc_systemd/nvidia-powerd.service"; echo disabled > "$T/pstate" ;;
    enable) echo enabled > "$T/pstate"; ln -sfn /usr/lib/systemd/system/nvidia-powerd.service "$T/etc_systemd/multi-user.target.wants/nvidia-powerd.service" ;;
    is-enabled) [[ -L "$T/etc_systemd/nvidia-powerd.service" ]] && { echo masked; exit 1; }; cat "$T/pstate" 2>/dev/null || echo enabled ;;
    is-active) echo inactive ;;
esac
exit 0
EOF
    for tool in depmod update-initramfs udevadm; do printf '#!/usr/bin/env bash\nexit 0\n' > "$T/mockbin/$tool"; done
    chmod +x "$T"/mockbin/*
}

run_rb() {
    bwrap --dev-bind / / --unshare-all --die-with-parent --uid 0 --gid 0 \
        --bind "$T/proc/modules" /proc/modules --bind "$T/lib_modules" /lib/modules --bind "$T/boot" /boot \
        --bind "$T/etc_modprobe" /etc/modprobe.d --bind "$T/etc_dracut" /etc/dracut.conf.d \
        --bind "$T/etc_udev" /etc/udev/rules.d --bind "$T/etc_systemd" /etc/systemd/system \
        --bind "$T/usr_src" /usr/src \
        --bind "$T/usr_lib_firmware" /usr/lib/firmware --bind "$T/usr_share_licenses" /usr/share/licenses \
        --bind "$T/var_cache" /var/cache --bind "$T/var_lib" /var/lib \
        --bind "$T/var_backups" /var/backups \
        --setenv PATH "$T/mockbin:/usr/bin:/bin" --setenv T "$T" "$@" bash "$RB_SCRIPT" --keep-omit-nvidia 2>&1
}

setup_case
set +e; out="$(run_rb)"; rc=$?; set -e
echo "CASE rollback_clean: cmd=bwrap rollback --keep-omit-nvidia expected_rc=0 actual_rc=$rc powerd=$(cat "$T/pstate")"
[[ $rc -eq 0 && "$(cat "$T/pstate")" == "enabled" && ! -e "$T/lib_modules/7.0.0-48-generic/updates/dkms/gpu_unlock.ko.zst" ]] || { echo "$out"; exit 1; }
rm -rf "$T"

setup_case
set +e; out="$(run_rb --setenv FAIL_UNLOAD 1)"; rc=$?; set -e
echo "CASE rollback_busy_module: expected_rc=2 actual_rc=$rc"
[[ $rc -eq 2 ]] || { echo "$out"; exit 1; }
rm -rf "$T"

echo "ALL_ROLLBACK_SANDBOX_TESTS_PASSED"
