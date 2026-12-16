#!/usr/bin/env python3
"""Semantic tamper-negative tests for scripts/install-usb4-safe.sh + scripts/verify-40gb.sh.

Builds valid unified-diff tampered patches (and tampered verify scripts) in a
temporary sandbox and asserts scripts/install-usb4-safe.sh --dry-run rejects
every one with a specific assertion message.
"""
import glob
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TARBALL_NAME = "gpu-unlock-3.0.0-beta-9c121fc27.tar.gz"

_env_src = Path(os.environ.get("GPU_UNLOCK_SRC", "/usr/src/gpu-unlock-3.0.0"))
if (_env_src / "kernel/gpu_unlock").is_dir():
    MOD_SRC = _env_src / "kernel/gpu_unlock"
else:
    MOD_SRC = _env_src


def find_orig_tarball() -> Path:
    candidates = []
    if os.environ.get("GPU_UNLOCK_TARBALL"):
        candidates.append(Path(os.environ["GPU_UNLOCK_TARBALL"]))
    if os.environ.get("GPU_UNLOCK_CACHE_DIR"):
        candidates.append(Path(os.environ["GPU_UNLOCK_CACHE_DIR"]) / TARBALL_NAME)
    xdg = os.environ.get("XDG_CACHE_HOME")
    if xdg:
        candidates.append(Path(xdg) / "gpu-unlock" / TARBALL_NAME)
    candidates.append(Path.home() / ".cache/gpu-unlock" / TARBALL_NAME)
    candidates.append(Path("/var/cache/gpu-unlock-usb4-safe") / TARBALL_NAME)
    for match in sorted(glob.glob(f"/var/cache/*gpu-unlock*/{TARBALL_NAME}")):
        candidates.append(Path(match))
    for path in candidates:
        if path.is_file():
            return path
    raise FileNotFoundError(
        f"Upstream tarball {TARBALL_NAME} not found; set GPU_UNLOCK_TARBALL or GPU_UNLOCK_CACHE_DIR"
    )


FLAT_FILES = [
    "config.c", "config.h", "fuses.h", "main.c", "pcie.c", "pcie.h",
    "recipes.c", "unlock.c", "unlock.h", "vram.h",
]


def patch_recipes(mod: Path, old: str, new: str) -> None:
    p = mod / "recipes.c"
    s = p.read_text()
    assert old in s, old
    p.write_text(s.replace(old, new, 1))


def patch_main(mod: Path, old: str, new: str) -> None:
    p = mod / "main.c"
    s = p.read_text()
    assert old in s, old
    p.write_text(s.replace(old, new, 1))


def patch_unlock(mod: Path, old: str, new: str) -> None:
    p = mod / "unlock.c"
    s = p.read_text()
    assert old in s, old
    p.write_text(s.replace(old, new, 1))


def tamper(name: str, mod: Path) -> None:
    if name == "bar1_hazard":
        patch_recipes(mod, "\t.p2p = false,", "\t.p2p = false,\n\t.bar1 = GU_WRITE_TABLE(ga100_bar1),")
    elif name == "link_hazard":
        patch_recipes(mod, "\t.link_speed = 0,", "\t.link_speed = 2,")
    elif name == "p2p_hazard":
        patch_recipes(mod, "\t.p2p = false,", "\t.p2p = true,")
    elif name == "no_enodev":
        patch_main(mod, "\t\tret = -ENODEV;", "")
    elif name == "refcount_double_put":
        patch_main(mod, "\t\t\tfound = true;\n\t\t\tbreak;\n\t\t}\n\t}\n\tif (pdev)",
                   "\t\t\tfound = true;\n\t\t\tbreak;\n\t\t}\n\t\tpci_dev_put(pdev);\n\t}\n\tif (pdev)")
    elif name == "intel_only_gate":
        patch_unlock(mod, "gu_pcie_needs_flr_gate(work->pdev)", "pci_is_thunderbolt_attached(work->pdev)")
    elif name == "arm_after_claim":
        patch_unlock(mod,
            "\tif (!ret && !resume)\n\t\tret = quarantine_arm(work);\n\tif (!ret)\n\t\tret = unlock_transaction_claim(work);",
            "\tif (!ret)\n\t\tret = unlock_transaction_claim(work);\n\tif (!ret && !resume)\n\t\tret = quarantine_arm(work);")
    elif name == "empty_shell_return0":
        patch_main(mod, "return first_error ? first_error : -EIO;", "return 0;")
    elif name == "missing_disarm_verify":
        patch_unlock(mod, "if (ret || quarantine_is_armed(dev)) {", "if (0) {")
    elif name == "unguarded_flr":
        patch_unlock(mod,
            "\t\tif (gu_pcie_needs_flr_gate(work->pdev)) {\n\t\t\tusb4_quarantine_failed_unlock(work, ret);\n\t\t} else if (unlock_transaction_flr(work) || work->state != GU_QUIESCED) {",
            "\t\tusb4_quarantine_failed_unlock(work, ret);\n\t\tif (1) {\n\t\t\tunlock_transaction_flr(work);\n\t\t} else if (0) {")
    elif name == "r3_quiesced_disarm":
        patch_unlock(mod,
            "\tif (work->quarantine_owned &&\n\t    (proven_clean_handover || proven_zero_write_abort || proven_direct_flr)) {",
            "\tif (work->quarantine_owned &&\n\t    (proven_clean_handover || proven_zero_write_abort || proven_direct_flr ||\n\t     (!work->retained && !cleanup && (!work->firmware_started || work->state == GU_QUIESCED)))) {")
    elif name == "sltcap_fail_open":
        p = mod / "pcie.c"; s = p.read_text()
        a = "\t\tif (pcie_capability_read_dword(bridge, PCI_EXP_SLTCAP, &slot_cap))\n\t\t\treturn true;"
        assert a in s; p.write_text(s.replace(a, a.replace("return true;", "continue;")))
    elif name == "default_gate_false":
        p = mod / "pcie.c"; s = p.read_text()
        assert "\treturn !saw_bridge;" in s; p.write_text(s.replace("\treturn !saw_bridge;", "\treturn false;"))
    elif name == "untracked_preos_write":
        patch_unlock(mod,
            "\t/* Set BEFORE the write so any later poll/readback failure is post-write. */\n\twork->card_write_done = true;\n\twritel(value, work->bar + offset);",
            "\twritel(value, work->bar + offset);")
        patch_unlock(mod, "\twork->card_write_done = true;\n\twrite_bar(work, GU_PREOS_REQUEST_OFFSET",
                    "\twrite_bar(work, GU_PREOS_REQUEST_OFFSET")
    elif name == "untracked_preos_only":
        patch_unlock(mod, "\twork->card_write_done = true;\n\twrite_bar(work, GU_PREOS_REQUEST_OFFSET",
                    "\twrite_bar(work, GU_PREOS_REQUEST_OFFSET")
    elif name == "unpin_quarantine":
        patch_main(mod, "if (!gu_retained_cards && !gu_quarantined_cards)", "if (!gu_retained_cards)")
    elif name == "untracked_inforom_write":
        patch_unlock(mod, "\t\twork->card_write_done = true;\n\t\tret = gu_ecc_read_mode(",
                     "\t\tret = gu_ecc_read_mode(")
    elif name == "fuse_capture_on_failure":
        patch_main(mod, "\t\tif (!ret)\n\t\t\tgu_fuses_capture(&card->device, ret);",
                   "\t\tgu_fuses_capture(&card->device, ret);")
    elif name == "vram_add_in_collect":
        patch_main(mod, "\t\tif (!(options.enabled & GU_OPT_UNLOCK))\n\t\t\tcontinue;",
                   "\t\tif (options.enabled & GU_OPT_VRAM_TEMPS)\n\t\t\tgu_vram_add(pdev, kind);\n\t\tif (!(options.enabled & GU_OPT_UNLOCK))\n\t\t\tcontinue;")
    elif name == "vram_add_missing_on_success":
        patch_main(mod, "\t\tif (card->options.enabled & GU_OPT_VRAM_TEMPS)\n\t\t\tgu_vram_add(card->device.pdev, card->device.recipe->family->vram);\n", "")
    elif name == "recipe_align_removed":
        patch_recipes(mod,
            "\tif (prefix && (enable_count ||\n\t    (card->privileged.count &&\n\t     card->privileged.count > slots - (prefix % slots))))",
            "\tif (enable_count)")
    elif name == "recipe_roundup_removed":
        patch_recipes(mod, "\t\tprefix = roundup(prefix, slots);", "\t\tprefix = prefix;")
    elif name == "recipe_pad_tail_changed":
        patch_recipes(mod,
            "\tGU_WRITE(GU_WPR1_ADDR_HI_OFFSET, 0),\n\tGU_WRITE(GU_WPR1_ADDR_LO_OFFSET, 0x1ffffe00),",
            "\tGU_WRITE(GU_WPR1_ADDR_LO_OFFSET, 0x1ffffe00),\n\tGU_WRITE(GU_WPR1_ADDR_HI_OFFSET, 0),")
    elif name == "stale_r5_main_banner":
        patch_main(mod, "usb4-safe-r6", "usb4-safe-r5")
    elif name in ("verify_missing_endpoint", "verify_stale_r5_banner"):
        pass
    else:
        raise ValueError(name)


CASES = [
    ("bar1_hazard", "HAZARD DETECTED: ga100 family still enables .bar1 or .relink!"),
    ("link_hazard", "HAZARD DETECTED: ga100.link_speed is not 0!"),
    ("p2p_hazard", "HAZARD DETECTED: ga100.p2p is not false!"),
    ("no_enodev", "Missing P0 -ENODEV hotplug deferral!"),
    ("refcount_double_put", "P0 REFCOUNT HAZARD: pci_dev_put() inside target_card_present() while loop"),
    ("intel_only_gate", "P1 GATE BYPASS: unlock.c still uses Intel-only pci_is_thunderbolt_attached(work->pdev)!"),
    ("arm_after_claim", "HAZARD DETECTED: quarantine_arm() must run BEFORE unlock_transaction_claim()!"),
    ("empty_shell_return0", "activate_cards() does not return non-zero on clean all-failure!"),
    ("missing_disarm_verify", "HAZARD DETECTED: quarantine_disarm() does not verify driver_override clear!"),
    ("unguarded_flr", "Missing post-firmware fail-closed topology gate!"),
    ("r3_quiesced_disarm", "R3 FAIL-OPEN DETECTED: out-path still disarms on !firmware_started || state == GU_QUIESCED when ret!=0!"),
    ("sltcap_fail_open", "GATE HAZARD: SLTCAP read failure must return gate=true (fail-closed)!"),
    ("default_gate_false", "GATE HAZARD: gu_pcie_needs_flr_gate() must return !saw_bridge (true when no upstream bridge), never default false!"),
    ("untracked_preos_write", "WRITE-TRACK HAZARD: write_bar() must set card_write_done BEFORE writel()!"),
    ("untracked_preos_only", "WRITE-TRACK HAZARD: unlock_transaction_preos() does not mark card_write_done!"),
    ("unpin_quarantine", "LIFECYCLE HAZARD: activate_cards() would unload module while quarantine-pinned cards exist!"),
    ("untracked_inforom_write", "WRITE-TRACK HAZARD: gpu_unlock_run() must set work->card_write_done = true immediately BEFORE gu_ecc_read_mode()"),
    ("fuse_capture_on_failure", "FUSE HAZARD: gu_fuses_capture() must be guarded by if (!ret)"),
    ("vram_add_in_collect", "VRAM HAZARD: collect_cards() must not call gu_vram_add() before unlock succeeds!"),
    ("vram_add_missing_on_success", "VRAM HAZARD: gu_vram_add() must run in activate_cards() after the all-fail return and before HBM hooks"),
    ("recipe_align_removed", "RECIPE ALIGN HAZARD: gu_recipe_prepare() must round prefix up"),
    ("recipe_roundup_removed", "RECIPE ALIGN HAZARD: missing prefix = roundup(prefix, slots)!"),
    ("recipe_pad_tail_changed", "RECIPE PAD HAZARD: ga100_privileged last entry must remain absolute idempotent GU_WRITE(GU_WPR1_ADDR_LO_OFFSET, 0x1ffffe00)"),
    ("stale_r5_main_banner", "Missing v6 usb4-safe-r6 startup banner!"),
    ("verify_missing_endpoint", "VERIFY HAZARD: post_enum_pcie_re missing GPU endpoint"),
    ("verify_stale_r5_banner", "Verify script REQUIRED_40GB_BANNER is not synced to usb4-safe-r6!"),
]


def main() -> int:
    orig_tarball = find_orig_tarball()
    passed = 0
    with tempfile.TemporaryDirectory(prefix="gpu-unlock-usb4-neg-") as td:
        tmp = Path(td)
        pristine = tmp / "pristine"
        pristine.mkdir()
        subprocess.check_call(["tar", "xzf", str(orig_tarball), "-C", str(pristine), "--strip-components=1"])
        for name, expected_msg in CASES:
            case_dir = tmp / name
            (case_dir / "scripts").mkdir(parents=True)
            (case_dir / "patches").mkdir(parents=True)
            shutil.copy(ROOT / "scripts/install-usb4-safe.sh", case_dir / "scripts/")
            shutil.copy(ROOT / "scripts/verify-40gb.sh", case_dir / "scripts/")
            if name == "verify_missing_endpoint":
                vp = case_dir / "scripts/verify-40gb.sh"
                s = vp.read_text()
                needle = "post_enum_targets = bridge_shorts + [endpoint_short]"
                assert needle in s
                vp.write_text(s.replace(needle, "post_enum_targets = bridge_shorts", 1))
                patch_file = case_dir / "patches/gpu-unlock-usb4-safe.patch"
                shutil.copy(ROOT / "patches/gpu-unlock-usb4-safe.patch", patch_file)
            elif name == "verify_stale_r5_banner":
                vp = case_dir / "scripts/verify-40gb.sh"
                s = vp.read_text()
                assert 'REQUIRED_40GB_BANNER = "usb4-safe-r6"' in s
                vp.write_text(s.replace('REQUIRED_40GB_BANNER = "usb4-safe-r6"', 'REQUIRED_40GB_BANNER = "usb4-safe-r5"'))
                patch_file = case_dir / "patches/gpu-unlock-usb4-safe.patch"
                shutil.copy(ROOT / "patches/gpu-unlock-usb4-safe.patch", patch_file)
            else:
                mod = tmp / f"{name}-mod"
                shutil.copytree(MOD_SRC, mod)
                tamper(name, mod)
                lines = []
                for fname in FLAT_FILES:
                    rel = f"kernel/gpu_unlock/{fname}"
                    diff = subprocess.run(
                        ["diff", "-u", "--label", f"a/{rel}", "--label", f"b/{rel}", str(pristine / rel), str(mod / fname)],
                        text=True, stdout=subprocess.PIPE, check=False,
                    )
                    lines.append(diff.stdout)
                patch_file = case_dir / "patches/gpu-unlock-usb4-safe.patch"
                patch_file.write_text("".join(lines))
            env = os.environ.copy()
            env.setdefault("GPU_UNLOCK_CACHE_DIR", str(orig_tarball.parent))
            cmd = [str(case_dir / "scripts/install-usb4-safe.sh"), "--dry-run", "--skip-hw-check"]
            proc = subprocess.run(cmd, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=env)
            fail_lines = [l for l in proc.stdout.splitlines() if l.startswith("[FAIL]")]
            matched = any(expected_msg in l for l in fail_lines)
            ok = proc.returncode != 0 and matched
            print(f"CASE {name}: expected_rc=nonzero actual_rc={proc.returncode} matched={matched} verdict={'PASS' if ok else 'FAIL'}")
            for l in fail_lines[:1]:
                print(f"  output: {l}")
            if not ok:
                print(proc.stdout)
                return 1
            passed += 1
    print(f"ALL_{passed}_SEMANTIC_NEGATIVES_CAUGHT")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
