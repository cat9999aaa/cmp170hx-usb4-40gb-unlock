#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
    cat <<'EOF'
Usage: verify-40gb.sh [OPTIONS]

Cold-boot CMP 170HX (10de:2082) VRAM residency and anti-alias verification.
Uses only Bash, Python 3 standard library, and libcuda.so.1 Driver API.

Options:
  --gib <N|auto>           Target VRAM size in GiB (default: auto)
  --require-40gb           Final 40GB acceptance gate (exit 3 on gate failure):
                             * nvidia-smi memory.total MUST be exactly 40960 MiB
                             * no usb4_quarantined latch and no PCI driver_override
                             * boot log MUST show usb4-safe-r6 banner, USB4 preflight
                               passed, and gpu_unlock: unlocked
                             * MUST simultaneously allocate, write, and fully read back
                               exactly 38 GiB (crossing 10/20/30 GiB boundaries)
                             * MISMATCH_QWORDS=0, zero boot/delta severe GPU/USB4 errors
  --verify-only            Read-only prechecks + full-boot severe log + quarantine scan;
  --scan-boot-only         allocates zero VRAM (alias of --verify-only). Combine with
                           --require-40gb to test final gates without CUDA stress.
  --pci-bdf <BDF>          Explicit CMP 170HX PCI address (default: auto-detect 10de:2082)
  --driver-version <ver>   Enforce a specific NVIDIA driver version (default: auto)
  -h, --help               Show this help

Exit codes:
  0  PASS (check FINAL_40GB_ACCEPTED=YES for final 40GB acceptance)
  1  CUDA fatal error, incomplete coverage, or memory mismatch/alias
  2  CLI usage error
  3  Precheck, capacity/residency gate, quarantine, or kernel-log failure
EOF
}

gib="auto"
require_40gb=0
scan_boot_only=0
pci_bdf="auto"
driver_version="auto"

while (($#)); do
    case "$1" in
        --gib)
            (($# >= 2)) || { printf 'ERROR: --gib requires a value\n' >&2; exit 2; }
            gib="$2"
            shift 2
            ;;
        --gib=*)
            gib="${1#*=}"
            shift
            ;;
        --require-40gb)
            require_40gb=1
            shift
            ;;
        --verify-only|--scan-boot-only)
            scan_boot_only=1
            shift
            ;;
        --pci-bdf)
            (($# >= 2)) || { printf 'ERROR: --pci-bdf requires a value\n' >&2; exit 2; }
            pci_bdf="$2"
            shift 2
            ;;
        --pci-bdf=*)
            pci_bdf="${1#*=}"
            shift
            ;;
        --driver-version)
            (($# >= 2)) || { printf 'ERROR: --driver-version requires a value\n' >&2; exit 2; }
            driver_version="$2"
            shift 2
            ;;
        --driver-version=*)
            driver_version="${1#*=}"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            printf 'ERROR: unknown argument: %s\n' "$1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

if [[ "$gib" != "auto" && ! "$gib" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    printf 'ERROR: --gib must be a positive number or auto\n' >&2
    exit 2
fi
if (( require_40gb )) && [[ "$gib" != "auto" && "$gib" != "38" && "$gib" != "38.0" && "$gib" != "38.00" ]]; then
    printf 'ERROR: --require-40gb mandates exactly 38 GiB (got --gib %s)\n' "$gib" >&2
    exit 2
fi

command -v python3 >/dev/null 2>&1 || { printf 'ERROR: python3 not found\n' >&2; exit 1; }
exec python3 - "$gib" "$require_40gb" "$scan_boot_only" "$pci_bdf" "$driver_version" <<'PY'
import array
import ctypes
import datetime
import os
import random
import re
import shutil
import subprocess
import sys
import time
import traceback
from decimal import Decimal, InvalidOperation

GIB = 1 << 30
MIB = 1 << 20
CHUNK = 16 * MIB
BLOCK = 512 * MIB
MASK64 = (1 << 64) - 1
REQUIRED_40GB_MIB = 40960
REQUIRED_40GB_BYTES = 38 * GIB
REQUIRED_40GB_BANNER = "usb4-safe-r6"
PCI_BDF_RE = re.compile(r"^[0-9a-fA-F]{4}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-7]$")

SEVERE_RE = re.compile(
    r"NVRM:\s*Xid|Booter failed|non-zero error code:\s*0x1c|\b0x1c\b|"
    r"RmInitAdapter failed|nvAssertFailed|Link Down|No NVIDIA GPU found|"
    r"fallen off|\b(?:IOMMU|AMD-Vi|DMAR)\b.*\bfault\b|"
    r"gpu_unlock:\s*unlock failed|\bstage=flr\b|retained=[1-9]\d*|"
    r"USB4 fault gate: unlock failed|USB4 quarantine latched|"
    r"CRITICAL: driver_override quarantine unconfirmed|refusing handoff",
    re.IGNORECASE,
)
GATE_SEVERE_RE = re.compile(
    r"NVRM:\s*Xid|Booter failed|non-zero error code:\s*0x1c|\b0x1c\b|"
    r"RmInitAdapter failed|nvAssertFailed|fallen off|"
    r"\b(?:IOMMU|AMD-Vi|DMAR)\b.*\bfault\b|"
    r"gpu_unlock:\s*unlock failed|\bstage=flr\b|retained=[1-9]\d*|"
    r"USB4 fault gate: unlock failed|USB4 quarantine latched|"
    r"CRITICAL: driver_override quarantine unconfirmed|refusing handoff",
    re.IGNORECASE,
)
NO_GPU_PROBE_RE = re.compile(r"NVRM:\s*No NVIDIA GPU found", re.IGNORECASE)


def short_bdf(bdf):
    parts = bdf.lower().split(":", 1)
    return parts[1] if len(parts) == 2 and len(parts[0]) == 4 else bdf.lower()


def build_boot_regexes(endpoint_bdf, bridge_bdfs=()):
    endpoint_full = endpoint_bdf.lower()
    endpoint_short = short_bdf(endpoint_full)
    bridge_shorts = [short_bdf(b) for b in bridge_bdfs if short_bdf(b) != endpoint_short]
    post_enum_targets = bridge_shorts + [endpoint_short]
    escaped_targets = "|".join(re.escape(b) for b in post_enum_targets)
    post_enum_pcie_re = re.compile(
        rf"(?:{escaped_targets}).*(?:Link Down|pciehp: Timeout|Card not present)",
        re.IGNORECASE,
    )
    gpu_enum_re = re.compile(rf"pci {re.escape(endpoint_full)}: \[10de:2082\]", re.IGNORECASE)
    boot_re = re.compile(
        rf"gpu_unlock|NVRM|Booter|Xid|Link Down|{escaped_targets}",
        re.IGNORECASE,
    )
    return boot_re, gpu_enum_re, post_enum_pcie_re


def emit(message=""):
    print(message, flush=True)


def command(args, timeout=30):
    try:
        return subprocess.run(args, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as exc:
        return subprocess.CompletedProcess(args, 124, str(exc))


def show_command(args, timeout=30):
    result = command(args, timeout)
    emit("$ " + " ".join(args))
    emit(result.stdout.rstrip())
    return result


def detect_gpu_bdf(requested_bdf):
    if requested_bdf != "auto":
        bdf = requested_bdf.lower()
        if len(bdf.split(":")) == 2:
            bdf = "0000:" + bdf
        if not PCI_BDF_RE.match(bdf):
            raise RuntimeError(f"invalid --pci-bdf format: {requested_bdf}")
        return bdf
    res = command(["lspci", "-D", "-d", "10de:2082"], 15)
    if res.returncode != 0 or not res.stdout.strip():
        raise RuntimeError("CMP 170HX (10de:2082) not found via lspci -D -d 10de:2082")
    return res.stdout.strip().splitlines()[0].split()[0].lower()


def discover_pci_chain(endpoint_bdf):
    sysfs_path = f"/sys/bus/pci/devices/{endpoint_bdf}"
    try:
        real = os.path.realpath(sysfs_path)
    except OSError:
        return [endpoint_bdf]
    chain = [seg.lower() for seg in real.split("/") if PCI_BDF_RE.match(seg)]
    if endpoint_bdf not in chain:
        chain.append(endpoint_bdf)
    return chain


def kernel_snapshot():
    sources = [
        ("dmesg", ["dmesg", "--color=never"]),
        ("journalctl", ["journalctl", "-k", "-b", "--no-pager", "-o", "short-monotonic"]),
    ]
    for name, args in sources:
        result = command(args, 30)
        if result.returncode == 0:
            return result.stdout.splitlines(), name
    return [], "unavailable"


def read_sysfs(device, name):
    path = f"/sys/bus/pci/devices/{device}/{name}"
    try:
        with open(path, encoding="utf-8") as handle:
            return handle.read().strip()
    except OSError:
        return "unavailable"


def bar1_size(endpoint_bdf):
    try:
        with open(f"/sys/bus/pci/devices/{endpoint_bdf}/resource", encoding="ascii") as handle:
            fields = handle.readlines()[1].split()
        return int(fields[1], 16) - int(fields[0], 16) + 1
    except (OSError, IndexError, ValueError) as exc:
        raise RuntimeError(f"cannot read {endpoint_bdf} BAR1 resource") from exc


class GateFailure(RuntimeError):
    pass


def read_first_line(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return handle.read().strip()
    except OSError:
        return None


def quarantine_state(endpoint_bdf):
    param = read_first_line("/sys/module/gpu_unlock/parameters/usb4_quarantined")
    if param is None:
        state = "ABSENT"
        quarantined = False
    else:
        state = param
        quarantined = param.upper() in ("Y", "1", "YES", "TRUE")
    override = read_first_line(f"/sys/bus/pci/devices/{endpoint_bdf}/driver_override")
    if override is None:
        override_text = "ABSENT"
    elif override in ("", "(null)"):
        override_text = "EMPTY"
    else:
        override_text = override
        quarantined = True
    return state, override_text, quarantined


def analyze_boot_log(boot_lines, require_40gb, mode_label, endpoint_bdf="0000:63:00.0", bridge_bdfs=("0000:00:01.2", "0000:61:00.0", "0000:62:00.0")):
    _, gpu_enum_re, post_enum_pcie_re = build_boot_regexes(endpoint_bdf, bridge_bdfs)
    emit(f"=== FULL BOOT LOG SCAN ({mode_label}) ===")
    severe = []
    handoff_transitions = []
    early_no_gpu = []
    last_enum = -1
    for idx, line in enumerate(boot_lines):
        if gpu_enum_re.search(line):
            last_enum = idx
    for idx, line in enumerate(boot_lines):
        if GATE_SEVERE_RE.search(line):
            severe.append(line)
        elif post_enum_pcie_re.search(line):
            if last_enum >= 0 and idx > last_enum:
                severe.append(line)
            else:
                handoff_transitions.append(line)
        elif NO_GPU_PROBE_RE.search(line):
            if require_40gb:
                severe.append(line)
            else:
                early_no_gpu.append(line)
    for line in handoff_transitions:
        emit("BOOT_HANDOFF_TRANSITION=" + line)
    for line in early_no_gpu:
        emit("EARLY_NO_GPU_PROBE=" + line)
    for line in severe:
        emit("BOOT_SEVERE=" + line)
    emit(f"BOOT_HANDOFF_TRANSITIONS={len(handoff_transitions)}")
    emit(f"EARLY_NO_GPU_PROBES={len(early_no_gpu)}")
    emit(f"BOOT_SEVERE_KERNEL_MESSAGES={len(severe)}")
    boot_clean = bool(boot_lines) and not severe
    emit(f"BOOT_LOG_SCAN={'CLEAN' if boot_clean else ('UNAVAILABLE' if not boot_lines else 'FAILED')}")

    req_banner = [l for l in boot_lines if REQUIRED_40GB_BANNER in l]
    preflight_ok = [l for l in boot_lines if "USB4 fault gate preflight passed" in l]
    unlocked_ok = [l for l in boot_lines if "gpu_unlock: unlocked" in l]
    emit(f"BOOT_REQUIRED_BANNER_COUNT={len(req_banner)}")
    emit(f"BOOT_USB4_PREFLIGHT_PASS_COUNT={len(preflight_ok)}")
    emit(f"BOOT_GPU_UNLOCKED_COUNT={len(unlocked_ok)}")
    missing_markers = []
    if require_40gb:
        if not req_banner:
            missing_markers.append(f"missing '{REQUIRED_40GB_BANNER}' banner (old module or unpatched build)")
        if not preflight_ok:
            missing_markers.append("missing 'USB4 fault gate preflight passed'")
        if not unlocked_ok:
            missing_markers.append("missing 'gpu_unlock: unlocked'")
    return boot_clean, missing_markers


def prechecks(endpoint_bdf, expected_driver="auto", require_40gb=False, scan_boot_only=False):
    for executable in ("lspci", "nvidia-smi"):
        if not shutil.which(executable):
            raise RuntimeError(f"missing required executable: {executable}")
    chain = discover_pci_chain(endpoint_bdf)
    bridge_bdfs = [b for b in chain if b != endpoint_bdf]
    boot_re, _, _ = build_boot_regexes(endpoint_bdf, bridge_bdfs)

    emit("=== COLD-BOOT PRECHECKS ===")
    emit("timestamp=" + datetime.datetime.now().astimezone().isoformat())
    emit("kernel=" + os.uname().release)
    emit("gpu_pci_bdf=" + endpoint_bdf)
    emit("pci_topology_chain=" + " -> ".join(chain))

    pci = show_command(["lspci", "-nnk", "-s", endpoint_bdf])
    if pci.returncode != 0 or "10de:2082" not in pci.stdout:
        raise RuntimeError(f"CMP 170HX 10de:2082 is not present at {endpoint_bdf}")
    if "Kernel driver in use: nvidia" not in pci.stdout:
        raise RuntimeError(f"{endpoint_bdf} is not bound to nvidia")
    smi = show_command(["nvidia-smi"], 20)
    if smi.returncode != 0:
        raise RuntimeError("nvidia-smi failed; refusing CUDA memory stress")
    query = command([
        "nvidia-smi",
        "--query-gpu=name,pci.bus_id,driver_version,memory.total,memory.used,memory.free",
        "--format=csv,noheader",
    ], 20)
    if query.returncode != 0:
        raise RuntimeError("nvidia-smi query failed: " + query.stdout.strip())
    target_fields = None
    ep_short = short_bdf(endpoint_bdf)
    for row in query.stdout.strip().splitlines():
        fields = [field.strip() for field in row.split(",")]
        if len(fields) == 6 and fields[1].lower().endswith(":" + ep_short):
            target_fields = fields
            break
    if target_fields is None:
        raise RuntimeError(f"GPU {endpoint_bdf} not found in nvidia-smi query output: {query.stdout.strip()}")
    name, bus_id, driver, total_text, used_text, free_text = target_fields
    if expected_driver != "auto" and driver != expected_driver:
        raise RuntimeError(f"driver {driver} does not match required {expected_driver}")
    total_mib = int(re.fullmatch(r"(\d+) MiB", total_text).group(1))
    emit(f"gpu_name={name}")
    emit(f"driver_version={driver}")
    emit(f"nvidia_smi_total_mib={total_mib}")
    emit(f"nvidia_smi_used={used_text}")
    emit(f"nvidia_smi_free={free_text}")
    if not os.path.isdir("/sys/module/gpu_unlock"):
        raise GateFailure("gpu_unlock module is not loaded")
    if not os.path.isdir("/sys/module/nvidia"):
        raise GateFailure("nvidia module is not loaded")
    q_state, override_text, quarantined = quarantine_state(endpoint_bdf)
    emit(f"USB4_QUARANTINED={q_state}")
    emit(f"GPU_DRIVER_OVERRIDE={override_text}")
    if quarantined:
        raise GateFailure(f"card/module is quarantined (usb4_quarantined={q_state}, driver_override={override_text})")
    if require_40gb and total_mib != REQUIRED_40GB_MIB:
        raise GateFailure(
            f"--require-40gb gate failed: memory.total={total_mib} MiB, required exactly {REQUIRED_40GB_MIB} MiB"
        )
    modules = command(["sh", "-c", "lsmod | grep -E '^(gpu_unlock|nvidia)'"])
    emit(modules.stdout.rstrip())
    for device in chain:
        emit(
            f"pci_link {device} speed={read_sysfs(device, 'current_link_speed')} "
            f"width={read_sysfs(device, 'current_link_width')} state={read_sysfs(device, 'power_state')}"
        )
    actual_bar1 = bar1_size(endpoint_bdf)
    emit(f"gpu_bar1_bytes={actual_bar1}")
    if actual_bar1 != 64 * MIB:
        raise RuntimeError(f"unsafe or unexpected BAR1 size: {actual_bar1} bytes; expected 64 MiB")
    if shutil.which("boltctl"):
        show_command(["boltctl"], 15)
    boot_lines, boot_source = kernel_snapshot()
    emit(f"kernel_log_source={boot_source}")
    relevant = [line for line in boot_lines if boot_re.search(line)]
    emit("=== RELEVANT BOOT LOG (last 80 matches) ===")
    emit("\n".join(relevant[-80:]))
    mode_label = "FINAL_40GB_REQUIRED" if require_40gb else ("BOOT_SCAN_ONLY" if scan_boot_only else "BASELINE")
    boot_clean, missing_markers = analyze_boot_log(
        boot_lines, require_40gb, mode_label, endpoint_bdf=endpoint_bdf, bridge_bdfs=bridge_bdfs
    )
    if not boot_clean:
        raise GateFailure("full-boot kernel log contains severe GPU/USB4 errors (see BOOT_SEVERE above)")
    if missing_markers:
        raise GateFailure("--require-40gb boot-log markers missing: " + "; ".join(missing_markers))
    if scan_boot_only:
        emit("RESULT=PASS")
        emit(f"PROFILE={'BOOT_SCAN_40GB_GATES_PASS' if require_40gb else 'BOOT_SCAN_BASELINE_CLEAN'}")
        emit(f"FINAL_40GB_ACCEPTED={'NO_SCAN_ONLY' if require_40gb else 'NO'}")
        return total_mib
    return total_mib


class Cuda:
    def __init__(self):
        self.lib = ctypes.CDLL("libcuda.so.1")
        self.lib.cuGetErrorName.argtypes = [ctypes.c_int, ctypes.POINTER(ctypes.c_char_p)]
        self.lib.cuGetErrorString.argtypes = [ctypes.c_int, ctypes.POINTER(ctypes.c_char_p)]
        signatures = {
            "cuInit": [ctypes.c_uint],
            "cuDriverGetVersion": [ctypes.POINTER(ctypes.c_int)],
            "cuDeviceGet": [ctypes.POINTER(ctypes.c_int), ctypes.c_int],
            "cuDeviceGetByPCIBusId": [ctypes.POINTER(ctypes.c_int), ctypes.c_char_p],
            "cuDeviceGetName": [ctypes.c_char_p, ctypes.c_int, ctypes.c_int],
            "cuCtxCreate_v2": [ctypes.POINTER(ctypes.c_void_p), ctypes.c_uint, ctypes.c_int],
            "cuCtxDestroy_v2": [ctypes.c_void_p],
            "cuCtxSynchronize": [],
            "cuMemGetInfo_v2": [ctypes.POINTER(ctypes.c_size_t), ctypes.POINTER(ctypes.c_size_t)],
            "cuMemAlloc_v2": [ctypes.POINTER(ctypes.c_uint64), ctypes.c_size_t],
            "cuMemFree_v2": [ctypes.c_uint64],
            "cuMemcpyHtoD_v2": [ctypes.c_uint64, ctypes.c_void_p, ctypes.c_size_t],
            "cuMemcpyDtoH_v2": [ctypes.c_void_p, ctypes.c_uint64, ctypes.c_size_t],
            "cuMemcpyDtoD_v2": [ctypes.c_uint64, ctypes.c_uint64, ctypes.c_size_t],
        }
        for name, argtypes in signatures.items():
            function = getattr(self.lib, name)
            function.argtypes = argtypes
            function.restype = ctypes.c_int

    def check(self, status, operation):
        if status == 0:
            return
        name = ctypes.c_char_p()
        description = ctypes.c_char_p()
        self.lib.cuGetErrorName(status, ctypes.byref(name))
        self.lib.cuGetErrorString(status, ctypes.byref(description))
        name_text = name.value.decode() if name.value else str(status)
        description_text = description.value.decode() if description.value else "unknown CUDA error"
        raise RuntimeError(f"{operation}: {name_text}: {description_text}")

    def call(self, name, *args):
        status = getattr(self.lib, name)(*args)
        self.check(status, name)
        return status


def make_tables():
    tables = []
    for plane in range(8):
        values = list(range(256))
        random.Random(0x170A100 + plane).shuffle(values)
        tables.append(bytes(values))
    return tables


TABLES = make_tables()


def make_pattern(start_word, word_count):
    words = array.array("Q", range(start_word, start_word + word_count))
    if words.itemsize != 8:
        raise RuntimeError("array('Q') is not 64-bit")
    if sys.byteorder != "little":
        words.byteswap()
    source = words.tobytes()
    result = bytearray(len(source))
    for plane, table in enumerate(TABLES):
        result[plane::8] = source[plane::8].translate(table)
    return result


def buffer_pointer(buffer):
    return ctypes.c_void_p(ctypes.addressof(ctypes.c_char.from_buffer(buffer)))


def gib_text(size):
    return f"{size / GIB:.3f} GiB ({size} bytes)"


def verify(endpoint_bdf, total_mib, requested_gib, require_40gb=False):
    kernel_before, kernel_source = kernel_snapshot()
    cuda = Cuda()
    context = ctypes.c_void_p()
    device = ctypes.c_int()
    blocks = []
    mismatches = 0
    readback_bytes = 0
    fatal = None
    gate_failed = False
    target_bytes = 0
    try:
        emit("=== CUDA DRIVER API ===")
        cuda.call("cuInit", 0)
        driver_version = ctypes.c_int()
        cuda.call("cuDriverGetVersion", ctypes.byref(driver_version))
        cuda.call("cuDeviceGetByPCIBusId", ctypes.byref(device), endpoint_bdf.encode("ascii"))
        device_name = ctypes.create_string_buffer(256)
        cuda.call("cuDeviceGetName", device_name, len(device_name), device)
        emit(f"libcuda=loaded cuDriverVersion={driver_version.value} device={device_name.value.decode(errors='replace')}")
        cuda.call("cuCtxCreate_v2", ctypes.byref(context), 0, device)
        free_before = ctypes.c_size_t()
        total = ctypes.c_size_t()
        cuda.call("cuMemGetInfo_v2", ctypes.byref(free_before), ctypes.byref(total))
        emit(f"cuda_total={gib_text(total.value)}")
        emit(f"cuda_free_before={gib_text(free_before.value)}")
        if require_40gb:
            if total_mib != REQUIRED_40GB_MIB:
                raise GateFailure(f"memory.total={total_mib} MiB != {REQUIRED_40GB_MIB} MiB")
            target_bytes = REQUIRED_40GB_BYTES
            selection = "require-40gb exact 38 GiB mandatory"
        elif requested_gib == "auto":
            cap = 8 * GIB if total_mib <= 12 * 1024 else 38 * GIB
            target_bytes = min(free_before.value - GIB, cap)
            target_bytes = target_bytes // CHUNK * CHUNK
            selection = f"auto min(free-1GiB,{cap // GIB}GiB), chunk-aligned"
        else:
            try:
                requested = Decimal(requested_gib)
            except InvalidOperation as exc:
                raise RuntimeError("invalid --gib value") from exc
            if requested <= 0:
                raise RuntimeError("--gib must be positive")
            target_bytes = int(requested * GIB) // CHUNK * CHUNK
            selection = f"explicit --gib {requested_gib}, chunk-aligned"
        if target_bytes < CHUNK:
            raise RuntimeError("selected target is smaller than one 16 MiB chunk")
        if target_bytes + GIB > free_before.value:
            raise RuntimeError(
                f"refusing target {gib_text(target_bytes)}: at least 1 GiB of CUDA free memory must remain"
            )
        emit(f"target_selection={selection}")
        emit(f"target_total={gib_text(target_bytes)}")
        emit("pattern=global qword index -> eight independent invertible byte permutations; globally unique and address-reversible")
        emit(f"allocation_block_bytes={BLOCK} io_chunk_bytes={CHUNK}")
        remaining = target_bytes
        allocation_start = time.perf_counter()
        while remaining:
            size = min(BLOCK, remaining)
            pointer = ctypes.c_uint64()
            cuda.call("cuMemAlloc_v2", ctypes.byref(pointer), size)
            blocks.append((pointer.value, size))
            remaining -= size
            emit(f"ALLOC block={len(blocks) - 1} device_ptr=0x{pointer.value:016x} bytes={size}")
        cuda.call("cuCtxSynchronize")
        emit(f"allocation_seconds={time.perf_counter() - allocation_start:.6f}")
        emit(f"SIMULTANEOUS_RESIDENT_BLOCKS={len(blocks)}")
        emit(f"SIMULTANEOUS_RESIDENT_BYTES={target_bytes}")
        free_after_alloc = ctypes.c_size_t()
        cuda.call("cuMemGetInfo_v2", ctypes.byref(free_after_alloc), ctypes.byref(total))
        emit(f"cuda_free_after_all_allocations={gib_text(free_after_alloc.value)}")
        emit(f"allocation_free_delta={gib_text(free_before.value - free_after_alloc.value)}")
        for boundary in (10, 20, 30):
            emit(f"BOUNDARY_{boundary}_GIB={'CROSSED' if target_bytes > boundary * GIB else 'NOT_REACHED'}")

        d2d_bytes = 0
        d2d_seconds = 0.0
        if len(blocks) >= 2:
            copy_size = min(blocks[0][1], blocks[1][1])
            for _ in range(4):
                started = time.perf_counter()
                cuda.call("cuMemcpyDtoD_v2", blocks[1][0], blocks[0][0], copy_size)
                cuda.call("cuCtxSynchronize")
                d2d_seconds += time.perf_counter() - started
                d2d_bytes += copy_size

        h2d_seconds = 0.0
        pattern_seconds = 0.0
        written_bytes = 0
        global_word = 0
        emit("=== WRITE ALL BLOCKS (all allocations remain live) ===")
        for block_index, (device_pointer, block_size) in enumerate(blocks):
            for block_offset in range(0, block_size, CHUNK):
                size = min(CHUNK, block_size - block_offset)
                started = time.perf_counter()
                pattern = make_pattern(global_word, size // 8)
                pattern_seconds += time.perf_counter() - started
                source = buffer_pointer(pattern)
                started = time.perf_counter()
                cuda.call("cuMemcpyHtoD_v2", device_pointer + block_offset, source, size)
                cuda.call("cuCtxSynchronize")
                h2d_seconds += time.perf_counter() - started
                written_bytes += size
                global_word += size // 8
            emit(f"WRITE_DONE block={block_index} cumulative_bytes={written_bytes}")
        if written_bytes != target_bytes:
            raise RuntimeError("internal write coverage mismatch")
        free_after_write = ctypes.c_size_t()
        cuda.call("cuMemGetInfo_v2", ctypes.byref(free_after_write), ctypes.byref(total))
        emit(f"cuda_free_after_all_writes={gib_text(free_after_write.value)}")
        emit(f"WRITE_COMPLETE_BYTES={written_bytes}")

        d2h_seconds = 0.0
        compare_seconds = 0.0
        global_word = 0
        emit("=== FULL 64-BIT READBACK AFTER ALL WRITES ===")
        for block_index, (device_pointer, block_size) in enumerate(blocks):
            for block_offset in range(0, block_size, CHUNK):
                size = min(CHUNK, block_size - block_offset)
                actual = ctypes.create_string_buffer(size)
                started = time.perf_counter()
                cuda.call("cuMemcpyDtoH_v2", ctypes.c_void_p(ctypes.addressof(actual)), device_pointer + block_offset, size)
                cuda.call("cuCtxSynchronize")
                d2h_seconds += time.perf_counter() - started
                readback_bytes += size
                started = time.perf_counter()
                expected = make_pattern(global_word, size // 8)
                if actual.raw != expected:
                    actual_words = array.array("Q")
                    actual_words.frombytes(actual.raw)
                    expected_words = array.array("Q")
                    expected_words.frombytes(expected)
                    if sys.byteorder != "little":
                        actual_words.byteswap()
                        expected_words.byteswap()
                    for word_offset, (observed, wanted) in enumerate(zip(actual_words, expected_words)):
                        if observed != wanted:
                            mismatches += 1
                            if mismatches <= 8:
                                byte_offset = readback_bytes - size + word_offset * 8
                                emit(
                                    f"MISMATCH offset=0x{byte_offset:x} expected=0x{wanted:016x} "
                                    f"observed=0x{observed:016x}"
                                )
                compare_seconds += time.perf_counter() - started
                global_word += size // 8
            emit(f"VERIFY_DONE block={block_index} cumulative_bytes={readback_bytes} cumulative_mismatches={mismatches}")

        emit("=== MEASURED RESULTS ===")
        emit(f"TOTAL_RESIDENT_BYTES={target_bytes}")
        emit(f"WRITE_COVERED_BYTES={written_bytes}")
        emit(f"READBACK_COVERED_BYTES={readback_bytes}")
        emit(f"VERIFIED_QWORDS={readback_bytes // 8}")
        emit(f"MISMATCH_QWORDS={mismatches}")
        emit(f"PATTERN_GENERATION_SECONDS={pattern_seconds:.6f}")
        emit(f"VERIFICATION_COMPARE_SECONDS={compare_seconds:.6f}")
        emit(f"H2D_BYTES={written_bytes} H2D_SECONDS={h2d_seconds:.6f} H2D_GBPS={written_bytes / 1e9 / h2d_seconds:.3f}")
        emit(f"D2H_BYTES={readback_bytes} D2H_SECONDS={d2h_seconds:.6f} D2H_GBPS={readback_bytes / 1e9 / d2h_seconds:.3f}")
        if d2d_seconds:
            emit(f"D2D_BYTES={d2d_bytes} D2D_SECONDS={d2d_seconds:.6f} D2D_GBPS={d2d_bytes / 1e9 / d2d_seconds:.3f}")
        else:
            emit("D2D_BYTES=0 D2D_SECONDS=0 D2D_GBPS=SKIP_SINGLE_BLOCK")
    except GateFailure as exc:
        fatal = exc
        gate_failed = True
        emit("GATE_FATAL=" + str(exc))
    except Exception as exc:
        fatal = exc
        emit("FATAL=" + str(exc))
        traceback.print_exc()
    finally:
        for pointer, _ in reversed(blocks):
            try:
                cuda.call("cuMemFree_v2", pointer)
            except Exception as cleanup_error:
                emit(f"CLEANUP_ERROR cuMemFree 0x{pointer:016x}: {cleanup_error}")
        if context.value:
            try:
                cuda.call("cuCtxDestroy_v2", context)
            except Exception as cleanup_error:
                emit(f"CLEANUP_ERROR cuCtxDestroy: {cleanup_error}")

    emit("=== SYNCHRONIZED KERNEL DELTA ===")
    kernel_after, after_source = kernel_snapshot()
    if kernel_source == "unavailable" or after_source == "unavailable":
        emit("KERNEL_DELTA=UNAVAILABLE")
        new_lines = []
    elif kernel_after[:len(kernel_before)] == kernel_before:
        new_lines = kernel_after[len(kernel_before):]
        emit(f"KERNEL_DELTA_SOURCE={after_source} NEW_LINES={len(new_lines)}")
        emit("\n".join(new_lines))
    else:
        emit("KERNEL_DELTA=UNSTABLE_PREFIX; treating matching current-boot messages as delta candidates")
        new_lines = [line for line in kernel_after if SEVERE_RE.search(line)]
        emit("\n".join(new_lines))
    severe = [line for line in new_lines if SEVERE_RE.search(line)]
    emit(f"NEW_SEVERE_KERNEL_MESSAGES={len(severe)}")
    for line in severe:
        emit("SEVERE=" + line)
    q_state_after, override_after, quarantined_after = quarantine_state(endpoint_bdf)
    emit(f"POST_TEST_USB4_QUARANTINED={q_state_after}")
    emit(f"POST_TEST_GPU_DRIVER_OVERRIDE={override_after}")
    emit(f"VERIFICATION_MODE={'FINAL_40GB_REQUIRED' if require_40gb else 'BASELINE'}")
    if gate_failed:
        emit("RESULT=FAIL_GATE")
        emit("FAILURE_CLASS=GATE")
        emit("FINAL_40GB_ACCEPTED=NO")
        return 3
    if fatal is not None:
        emit("RESULT=FAIL_FATAL")
        emit("FAILURE_CLASS=CUDA")
        emit("FINAL_40GB_ACCEPTED=NO")
        return 1
    if readback_bytes != target_bytes:
        emit("RESULT=FAIL_INCOMPLETE_COVERAGE")
        emit("FAILURE_CLASS=COVERAGE")
        emit("FINAL_40GB_ACCEPTED=NO")
        return 1
    if mismatches:
        emit("RESULT=FAIL_ALIAS_OR_CORRUPTION")
        emit("FAILURE_CLASS=ALIAS")
        emit("FINAL_40GB_ACCEPTED=NO")
        return 1
    if severe or quarantined_after:
        emit("RESULT=FAIL_KERNEL")
        emit("FAILURE_CLASS=KERNEL")
        emit("FINAL_40GB_ACCEPTED=NO")
        return 3
    if require_40gb:
        if total_mib != REQUIRED_40GB_MIB or target_bytes != REQUIRED_40GB_BYTES:
            emit("RESULT=FAIL_40GB_CAPACITY_OR_COVERAGE")
            emit("FAILURE_CLASS=GATE")
            emit("FINAL_40GB_ACCEPTED=NO")
            return 3
        if readback_bytes != REQUIRED_40GB_BYTES or target_bytes <= 30 * GIB:
            emit("RESULT=FAIL_40GB_BOUNDARY_OR_READBACK")
            emit("FAILURE_CLASS=GATE")
            emit("FINAL_40GB_ACCEPTED=NO")
            return 3
        emit("RESULT=PASS_40GB_FINAL")
        emit("PROFILE=PASS_40GB_38GIB_FULL_ANTI_ALIAS")
        emit("40GB_STATUS=FINAL_40GB_VALIDATED")
        emit("FINAL_40GB_ACCEPTED=YES")
        return 0
    emit("RESULT=PASS")
    if total_mib <= 12 * 1024:
        emit("PROFILE=PASS_10GB_BASELINE_8GIB")
        emit("40GB_STATUS=NOT_PRESENT_NOT_VALIDATED")
    elif target_bytes > 30 * GIB:
        emit("PROFILE=PASS_OVER_30GIB_FULL_ANTI_ALIAS")
        emit("40GB_STATUS=FULL_SELECTED_RESIDENCY_VALIDATED")
    elif target_bytes > 10 * GIB:
        emit("PROFILE=PASS_OVER_10GIB_FULL_ANTI_ALIAS")
        emit("40GB_STATUS=PARTIAL_SELECTED_RESIDENCY_VALIDATED")
    else:
        emit("PROFILE=PASS_LIMITED_COVERAGE")
        emit("40GB_STATUS=DEVICE_PRESENT_BUT_40GB_NOT_VALIDATED")
    emit("FINAL_40GB_ACCEPTED=NO")
    return 0


def main():
    requested_gib = sys.argv[1]
    require_40gb = sys.argv[2] == "1"
    scan_boot_only = sys.argv[3] == "1"
    requested_bdf = sys.argv[4]
    expected_driver = sys.argv[5]
    mode = "FINAL_40GB_REQUIRED" if require_40gb else ("BOOT_SCAN_ONLY" if scan_boot_only else "BASELINE")
    emit(f"VERIFICATION_MODE={mode}")
    try:
        endpoint_bdf = detect_gpu_bdf(requested_bdf)
        total_mib = prechecks(
            endpoint_bdf,
            expected_driver=expected_driver,
            require_40gb=require_40gb,
            scan_boot_only=scan_boot_only,
        )
    except GateFailure as exc:
        emit("PRECHECK_GATE_FATAL=" + str(exc))
        emit("RESULT=FAIL_GATE")
        emit("FAILURE_CLASS=GATE")
        emit("FINAL_40GB_ACCEPTED=NO")
        return 3
    except Exception as exc:
        emit("PRECHECK_FATAL=" + str(exc))
        emit("RESULT=FAIL_PRECHECK")
        emit("FAILURE_CLASS=GATE")
        emit("FINAL_40GB_ACCEPTED=NO")
        return 3
    if scan_boot_only:
        return 0
    return verify(endpoint_bdf, total_mib, requested_gib, require_40gb=require_40gb)


if __name__ == "__main__":
    sys.exit(main())
PY
