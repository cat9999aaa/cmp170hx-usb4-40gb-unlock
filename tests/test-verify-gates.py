#!/usr/bin/env python3
"""Synthetic boot-log tests for scripts/verify-40gb.sh gate logic."""
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/verify-40gb.sh"


def load_gate_ns():
    text = SCRIPT.read_text()
    py = text.split("<<'PY'\n", 1)[1].rsplit("\nPY", 1)[0]
    ns = {"re": re, "GIB": 1 << 30}
    exec(py[py.index("REQUIRED_40GB_MIB = "):py.index("def command(")], ns)
    exec(py[py.index("def read_first_line("):py.index("def prechecks(")], ns)
    return ns


BASE = [
    "[    2.018022] egpu-host kernel: pcieport 0000:00:01.2: pciehp: Slot(0-1): Link Down",
    "[    2.021005] egpu-host kernel: pcieport 0000:62:00.0: pciehp: Timeout on hotplug command 0x1038",
    "[    1.500000] egpu-host kernel: iommu: Default domain type: Translated",
    "[    5.700000] egpu-host kernel: gpu_unlock: BANNER 3.0.0-beta (flr_gate=strict-fail-closed)",
    "[    5.710000] egpu-host kernel: pci 0000:63:00.0: [10de:2082] type 00 class 0x030200 PCIe Endpoint",
    "[    5.711000] egpu-host kernel: pci 0000:63:00.0: BAR 0 [mem 0xa4000000-0xa4ffffff]",
    "[    5.712000] egpu-host kernel: pci 0000:63:00.0: BAR 1 [mem 0x13800000000-0x13803ffffff 64bit pref]: assigned",
    "[    5.713000] egpu-host kernel: pci 0000:63:00.0: 2.000 Gb/s available PCIe bandwidth, limited by 2.5 GT/s PCIe x1 link at 0000:00:01.2",
    "[    5.720000] egpu-host kernel: pci 0000:63:00.0: gpu_unlock: USB4 fault gate preflight passed (bar1=64 MiB)",
    "[    5.810000] egpu-host kernel: pci 0000:63:00.0: gpu_unlock: unlocked",
    "[    6.100000] egpu-host kernel: NVRM: loading NVIDIA UNIX Open Kernel Module for x86_64 620.73.04",
]


def render(banner="usb4-safe-r6"):
    return [l.replace("BANNER", banner) for l in BASE]


def main() -> int:
    ns = load_gate_ns()
    assert ns["REQUIRED_40GB_BANNER"] == "usb4-safe-r6"
    analyze = ns["analyze_boot_log"]

    clean, missing = analyze(render(), True, "CLEAN_R6")
    assert clean and not missing
    print("CASE clean_r6_boot: expected=PASS actual=PASS verdict=PASS (early BIOS->USB4 handoff & Default not false-positives)")

    for label, line in [
        ("post_enum_ep_link_down", "[    9.100000] egpu-host kernel: pci 0000:63:00.0: Link Down"),
        ("post_enum_ep_pciehp_timeout", "[    9.100000] egpu-host kernel: pcieport 0000:63:00.0: pciehp: Timeout on hotplug command 0x0000"),
        ("post_enum_ep_card_not_present", "[    9.100000] egpu-host kernel: pci 0000:63:00.0: Card not present"),
        ("post_enum_bridge_link_down", "[    9.100000] egpu-host kernel: pcieport 0000:62:00.0: pciehp: Slot(0-3): Link Down"),
        ("booter_0x1c", "[    6.200000] egpu-host kernel: NVRM: Booter failed with non-zero error code: 0x1c"),
        ("retained_1", "[    6.200000] egpu-host kernel: gpu_unlock: stage=handoff ret=-5 state=3 retained=1"),
        ("stage_flr", "[    6.200000] egpu-host kernel: gpu_unlock: stage=flr post_wpr2=0x0"),
        ("iommu_fault", "[    6.200000] egpu-host kernel: AMD-Vi: IOMMU fault: device 63:00.0"),
        ("early_no_gpu_in_40gb", "[    5.650000] egpu-host kernel: NVRM: No NVIDIA GPU found."),
    ]:
        lines = render()
        insert_at = 3 if label == "early_no_gpu_in_40gb" else len(lines)
        lines.insert(insert_at, line)
        clean, missing = analyze(lines, True, label)
        assert not clean and not missing, f"{label} escaped gate!"
        print(f"CASE {label}: expected=FAIL_GATE actual=FAIL_GATE BOOT_SEVERE>=1 verdict=PASS")

    for old in ("usb4-safe-r5", "usb4-safe-r4", "usb4-safe-r3"):
        clean, missing = analyze(render(old), True, f"STALE_{old}")
        assert clean and len(missing) == 1 and "usb4-safe-r6" in missing[0]
        print(f"CASE stale_banner_{old}: expected=REJECT actual=REJECT ({missing[0]}) verdict=PASS")

    print("ALL_VERIFY_GATE_SYNTHETIC_TESTS_PASSED")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
