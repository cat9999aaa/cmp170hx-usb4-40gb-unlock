# CMP 170HX USB4 40GB Safe Unlock (`usb4-safe-r6`)

> **License**: `GPL-2.0-only` (see [`LICENSE`](LICENSE)) — matching upstream [`Zagitta/gpu-unlock`](https://github.com/Zagitta/gpu-unlock) (`SPDX-License-Identifier: GPL-2.0-only`).
>
> **Upstream Credits / 上游致谢**：
> - **[`Zagitta/gpu-unlock`](https://github.com/Zagitta/gpu-unlock)** (`3.0.0-beta`, commit `9c121fc27ff3f1df7f624fba2abf4d2bb7048e49`) — 原创 pre-driver 内核解锁框架、SEC2 Booter 事务引擎与 GA100 40GB 配方。本仓库仅包含面向 USB4 / Thunderbolt 显卡坞场景的增量安全补丁（`.patch`）、自动化部署/回滚/校验脚本、离线测试套件与工程方法论文档，**不包含**未经修改的上游源码包或专有 NVIDIA 固件二进制文件。
> - **[`matstatman/gpcprobe`](https://github.com/matstatman/gpcprobe)** — 用于只读审计 GA100 熔丝（40G/48G HBM 分区、SM/TPC/GPC、PCIe Gen 锁）的社区诊断工具。

---

## English Overview

This repository provides a **USB4 / Thunderbolt-safe 40GB unlock adaptation (`usb4-safe-r6`)**, automated DKMS installer, hardened rollback script, offline ASan/UBSan/LSan test suite, and 38 GiB anti-alias VRAM verifier for the **NVIDIA GA100 CMP 170HX (10GB, PCI `10de:2082` → 40GB)** attached over a **USB4 / Thunderbolt eGPU dock** (such as ASMedia ASM2464PD) on **Linux (including Kernel 7.0) with an AMD iGPU host**, keeping the distribution's stock NVIDIA Open Kernel Module **100% unmodified**.

### Why Stock eGPU Unlock Fails on USB4
On USB4/Thunderbolt tunneled PCIe bridges, upstream BAR1 64 GiB resize teardown, PCIe Gen2 link retraining (`PCI_EXP_LNKCTL_RL`), and post-failure endpoint FLR (`pcie_flr()` + `pci_restore_state()`) can drop the USB4 root link or hard-freeze the host. Moreover, disabling GA100 P2P writes shifts the recipe prefix length from 52 to 44 (`44 % 5 + 2 = 6 > 5`), causing `gu_recipe_prepare()` to reject the 2-entry 40GB geometry suffix with `-EINVAL (-22)`.

### Key Engineering Highlights (`usb4-safe-r6`)
1. **Strict Fail-Closed USB4 Topology Gate & Hazard Stripping**: Detects Thunderbolt/USB4, ASMedia bridges, AMD USB4 root ports, hotplug bridges, and SLTCAP read errors; strips GA100 BAR1 resize, PCIe Gen2 relink, and multi-GPU P2P traps; enforces preflight BAR1=64 MiB and link-up checks.
2. **Full-Path Pre-Write Tracking & Fail-Closed Quarantine**: Marks `card_write_done` *before* every BAR0 / PreOS / paged-InfoROM / FWSEC write; pre-arms verified PCI `driver_override="gpu_unlock_quarantined"` before claiming the device; disarms **only** on positive proof (`proven_clean_handover`, `proven_zero_write_abort`, or `proven_direct_flr`), otherwise suppresses USB4 FLR, clears Bus Master Enable (BME), pins the module (`usb4_quarantined=Y`), and skips fuse/VRAM/HBM/PM hooks.
3. **USB4 / `boltd` / `nvidia-powerd` Boot Race Decoupling**: Masks `nvidia-powerd.service` (preserving original state for rollback), omits `nvidia*` and `gpu_unlock` from `initrd` via `dracut`, preloads `gpu_unlock` via udev (`79-gpu-unlock-usb4-safe.rules`) before `80-drivers.rules`, and adds bounded `card_wait_ms` + `-ENODEV` hotplug deferral.
4. **Overflow-Safe `gu_recipe_prepare()` Slot Alignment (`44 → 45`)**: Pads the prefix by 1 idempotent `WPR1_ADDR_LO` write only when the geometry suffix would straddle a 5-slot Booter launch boundary, cleanly fitting `FBPA_CFG1` + `LOCAL_MEMORY_RANGE` in the final frame (`47` writes / `10` launches, ECC off).
5. **Offline Real-`recipes.c` Verification & 38 GiB Anti-Alias Readback**: Ships an offline ASan/UBSan/LSan test suite (real `recipes.c` + 26 semantic tamper-negative cases + 13 synthetic boot-log gates + `bwrap` rollback sandbox) and a 38 GiB simultaneous resident 64-bit readback verifier (`5,100,273,664` qwords, `0` mismatch).
6. **USB4 Idle-Drop Hardening (`scripts/harden-usb4-idle.sh`)**: Eliminates idle `Xid 79` / `header type 7f` bus-drops without breaking USB4 hotplug — uses `pcie_aspm.policy=performance` via `/etc/default/grub.d/` drop-in (**never `pcie_aspm=off`**, which causes Linux 7.0+ ACPI `_OSC` to refuse `pciehp` OS control and breaks USB4 BAR assignment), overrides distro `71-nvidia.rules` (`ACTION=="bind"` reverting `power/control=auto`) with `99-gpu-unlock-usb4-pm.rules` + a boot-time sweep oneshot locking PCIe & Thunderbolt routers to `active`/`d3cold_allowed=0`, and enables `nvidia-persistenced --persistence-mode`.

### Quick Start (Summary)
```bash
# 1. Dry-run build & patch validation (non-root, zero system writes)
./scripts/install-usb4-safe.sh --dry-run

# 2. Run full offline test suite (against installed DKMS tree or patched source)
./tests/run-all-tests.sh /usr/src/gpu-unlock-3.0.0

# 3. Live DKMS installation (keeps stock nvidia untouched; does not reboot)
sudo ./scripts/install-usb4-safe.sh

# 4. (Recommended for 24/7 USB4 eGPU) Harden against idle Xid 79 drops
./scripts/harden-usb4-idle.sh --dry-run
sudo ./scripts/harden-usb4-idle.sh --apply

# 5. Shut down host cleanly -> unplug eGPU dock AC power 60s -> cold boot
# 6. Final 40GB + 38 GiB simultaneous anti-alias readback & hardening verification
./scripts/verify-40gb.sh --require-40gb
sudo ./scripts/harden-usb4-idle.sh --verify

# Rollback to stock 10GB baseline at any time
sudo ./scripts/rollback.sh --keep-omit-nvidia
sudo ./scripts/harden-usb4-idle.sh --rollback
```

---

## 中文说明

### 适用场景

- **目标显卡**：NVIDIA GA100 **CMP 170HX 10GB**（PCI ID `10de:2082`）→ 解锁为 **40GB HBM2e（40960 MiB）+ 完整计算选择器（SS0/SS1）+ HBM 温度传感器（hwmon）**。
- **典型硬件链路**：AMD 核显主机（如 Ryzen AI Max+ 395 / Strix Halo）→ **USB4 / Thunderbolt 40 Gb/s 显卡坞**（如 ASMedia ASM2464PD）→ CMP 170HX。
- **软件栈**：Linux（已实测 Ubuntu 26.04.1 LTS / Kernel 7.0 + `dracut` + 原厂未改动的 NVIDIA Open Kernel Module `620.73.04`）。
- **核心设计原则**：
  - 原厂 `nvidia-open` 驱动 **100% 不打补丁、不替换**；
  - **零修改 `/etc/default/grub`**；
  - 任何异常均 **fail-closed（故障关闭隔离）**，宁可锁卡等待物理冷启，也绝不触发 USB4 隧道掉链、整机死机或未隔离强行绑定驱动。

---

### 核心问题与 5 项原创工程改造

详细原理、状态机与排障记录见 **[`docs/methodology-zh.md`](docs/methodology-zh.md)**，核心改造摘要如下：

| # | 工程改造 | 解决的真实痛点 |
|---|---|---|
| **1** | **严格 Fail-Closed USB4 拓扑闸门 + 危险项剥离** | `pci_is_thunderbolt_attached()` 仅识别 Intel TBT VSEC，无法覆盖 AMD USB4 根端口 + ASMedia 桥片。新增 `gu_pcie_needs_flr_gate()` 严格白名单证明直连路径，并剥离会导致 USB4 掉链/死机的 GA100 BAR1 64GB 重调、PCIe Gen2 重训与单卡无用的多卡 P2P trap 写入；写前预检 BAR1=64 MiB 与上下游链路状态。 |
| **2** | **全路径写前追踪 + Fail-Closed `driver_override` 隔离态** | 在所有 BAR0 写、PreOS 退出请求、分页 InfoROM 读取（`GU_ROM_ADDR_OFFSET_2`）与 FWSEC 启动**之前**置位 `card_write_done`；在 `claim` 之前先武装并回读确认 `driver_override="gpu_unlock_quarantined"`；仅凭正向证明（`proven_clean_handover` / `proven_zero_write_abort` / `proven_direct_flr`）才解除隔离，否则抑制 USB4 FLR、关闭 BME、驻留模块锁存 `usb4_quarantined=Y`，且绝不对失败卡注册 fuse/VRAM/HBM/PM 钩子。 |
| **3** | **USB4 / `boltd` / `nvidia-powerd` 启动时序解耦** | 解决开机时 `nvidia-powerd` 或 `initrd` 早于 `boltd` 授权提前拉起 `nvidia` 的竞态：屏蔽 `nvidia-powerd.service`（保留原始状态供无损回滚）、`dracut omit_drivers` 将 `nvidia*` 与 `gpu_unlock` 移出 initrd、udev `79-gpu-unlock-usb4-safe.rules` 在 `80-drivers.rules` 之前预载 `gpu_unlock`，配合模块内 `card_wait_ms` 有界等待与超时返回 `-ENODEV`（杜绝空壳驻留）。 |
| **4** | **`gu_recipe_prepare()` 无溢出槽位对齐修复（`44 → 45`）** | 关闭 GA100 `.p2p` 后前缀写数由 52 变为 44；在 5 槽/轮 Booter 批处理下 `44 % 5 + 2 = 6 > 5`，导致 2 条 40GB 几何写入跨帧并触发 `-EINVAL (-22)`。通过无溢出条件 `card->privileged.count > slots - (prefix % slots)` 对齐前缀到 45（复用上游幂等尾重复 `GU_WPR1_ADDR_LO_OFFSET=0x1ffffe00`），使 40GB 几何完整落入末帧（47 写 / 10 轮 launch）。 |
| **5** | **离线真实 `recipes.c` 测试套件 + 38 GiB 防混叠回读校验** | 无需 root 与真卡写操作即可运行：真实 `recipes.c` ASan/UBSan/LSan 状态机验证 + 26 组语义篡改负例 + 13 组合成启动日志门禁 + `bwrap` 回滚故障注入沙箱；冷启后使用 `scripts/verify-40gb.sh --require-40gb` 同时常驻 38 GiB（76×512 MiB）并完成全量 64-bit 可逆置换写回读，彻底排除 10 GiB 地址回绕假象。 |

---

### 仓库结构

```text
.
├── LICENSE                         # GPL-2.0-only（与上游 Zagitta/gpu-unlock 一致）
├── README.md                       # 本说明文档
├── docs/
│   ├── methodology-zh.md           # 完整工程方法论、排障指南与 gpcprobe 只读评估手册
│   └── usb4-idle-drop-hardening-zh.md # USB4 空载掉卡（Xid 79）根因分析、pcie_aspm=off 避坑与四层防掉卡加固指南
├── patches/
│   └── gpu-unlock-usb4-safe.patch  # usb4-safe-r6 补丁（基于 Zagitta/gpu-unlock 3.0.0-beta 9c121fc27）
├── scripts/
│   ├── install-usb4-safe.sh        # 自动化 DKMS 安装/预检/只读核验脚本（--dry-run / --verify-only）
│   ├── harden-usb4-idle.sh         # USB4/PCIe 空载防掉卡加固脚本（pcie_aspm.policy=performance / 99-udev / persistenced）
│   ├── rollback.sh                 # 加固型无损回滚脚本（--keep-omit-nvidia / --dry-run）
│   └── verify-40gb.sh              # 38 GiB 同时常驻防混叠回读与全启动日志门禁校验脚本
└── tests/
    ├── run-all-tests.sh            # 离线测试总入口（可指定已打补丁源码目录）
    ├── test-state-machine.py       # 真实 recipes.c + ASan/UBSan/LSan 端到端状态机测试
    ├── test-semantic-negatives.py  # 26 组安全/语义篡改负例拦截测试
    ├── test-verify-gates.py        # 13 组 verify-40gb.sh 合成启动日志门禁测试
    └── test-rollback-sandbox.sh    # bubblewrap 隔离回滚故障注入测试
```

---

### 使用步骤

#### 1. 前置检查与依赖
- 已安装对应内核的 headers（`/lib/modules/$(uname -r)/build`）、`dkms`、`gcc`、`make`、`patch`、`curl`、`python3`、`zstd`、`lspci`、`dracut`（`lsinitrd`），离线测试还需 `bubblewrap`（`bwrap`）。
- 已安装发行版原厂 NVIDIA Open Kernel Module（如 Ubuntu `nvidia-driver-620-open`）。
- Secure Boot 已关闭（或已自行配置 MOK 签名链路）。

#### 2. 非 root 沙箱预演（零系统写入）
```bash
./scripts/install-usb4-safe.sh --dry-run
```
会拉取（或复用缓存）上游 `Zagitta/gpu-unlock 3.0.0-beta (9c121fc27)`、合入 `patches/gpu-unlock-usb4-safe.patch`、运行全部源码安全断言、编译 `gpu_unlock.ko` 并校验隔离固件资产，退出时自动清理临时目录。

#### 3. 正式安装（DKMS 持久化，不热重载、不自动重启）
```bash
sudo ./scripts/install-usb4-safe.sh
```
安装完成后可随时运行只读核验：
```bash
sudo ./scripts/install-usb4-safe.sh --verify-only
```

#### 4. 物理冷启激活（关键！）
1. 正常关机（`sudo poweroff`）。
2. **拔掉 USB4/Thunderbolt 显卡坞电源线 15–30 秒**，确保 GA100 与桥片电容彻底放电。
3. 重新通电并冷启动主机。

#### 5. 40GB 真显存防混叠校验
先做只读启动日志与隔离态门禁快检（零 VRAM 分配）：
```bash
./scripts/verify-40gb.sh --verify-only --require-40gb
```
再执行完整 **38 GiB 同时常驻 + 全量 64-bit 写回读**最终验收：
```bash
./scripts/verify-40gb.sh --require-40gb
```
当输出 `RESULT=PASS_40GB_FINAL`、`MISMATCH_QWORDS=0`、`FINAL_40GB_ACCEPTED=YES` 且退出码为 `0` 时，即确认真 40GB 显存无回绕、无内核严重错误。

#### 6. 离线回归测试套件（无需 root、不触碰 GPU）
```bash
./tests/run-all-tests.sh /usr/src/gpu-unlock-3.0.0
```

---

### 关键排障经验（必读）

1. **`GA100 Booter failed with non-zero error code: 0x1c`**：
   - 在 USB4 显卡坞环境中，`0x1c` 属于**暖重启或前序驱动/GSP 异常后的硬件状态残留**（仅重启主机或重载 `nvidia` 驱动无法清零）。
   - **唯一可靠恢复动作**：主机彻底关机 → **物理断开显卡坞 AC 电源 15–30 秒** → 重新通电冷启。
2. **切勿对隔离态（quarantine）显卡执行热卸载或强行探测**：
   - 若启动日志或 `/sys/module/gpu_unlock/parameters/usb4_quarantined` 为 `Y`（或 PCI `driver_override` 为 `gpu_unlock_quarantined`），说明本次解锁在写卡后触发了安全隔离。
   - 此时**严禁**执行 `rmmod gpu_unlock`、清空 `driver_override`、强行 `nvidia-smi`/CUDA 或加载 `gpcprobe`。正确做法是保存日志后执行“关机 + 显卡坞断电 15–30 秒冷启”。
3. **空载掉卡（`Xid 79` / `header type 7f`）与 `pcie_aspm=off` 致命避坑**：
   - 在 24/7 空载运行中若出现 `Xid 79` 脱总线而 USB4 桥片仍在线，通常由主机侧 PCIe ASPM、`/usr/lib/udev/rules.d/71-nvidia.rules`（`ACTION=="bind"` 将 `power/control` 重置为 `auto`）、Thunderbolt 路由器长期 `suspended`、`nvidia-persistenced --no-persistence-mode` 或显卡坞电源轻载联动诱发。
   - **切勿在 GRUB 中使用 `pcie_aspm=off`**（在 Linux 7.0+ 会令 ACPI `_OSC` 拒绝接管 `PCIeHotplug`/`pciehp`，导致 USB4 隧道重建后 BAR 全零与探卡失败），应使用 **`pcie_aspm.policy=performance`**。详见 **[`docs/usb4-idle-drop-hardening-zh.md`](docs/usb4-idle-drop-hardening-zh.md)** 并使用 `sudo ./scripts/harden-usb4-idle.sh --apply` 一键加固。

---

### 实测验收参考数据（脱敏）

| 指标 | 实测结果 |
|---|---|
| 参考环境 | Ubuntu 26.04.1 LTS / Linux Kernel 7.0 / 原厂 NVIDIA Open Kernel Module `620.73.04` / AMD Strix Halo 主机 + ASM2464 USB4 40 Gb/s 显卡坞 |
| 冷启进入桌面耗时 | **`20.7s`**（`systemd-analyze`，全程零卡顿、零 `Xid`、零枚举后 `Link Down`、零 AER 计数） |
| 识别显存容量 | **`40960 MiB`**（40 GiB，20/24 FBPA，ECC 关闭，无容量扣减） |
| 38 GiB 防混叠全量校验 | 同时常驻 `76 × 512 MiB` = **`38.000 GiB`**（跨越 10/20/30 GiB 边界），全量 64-bit 校验 **`5,100,273,664` qwords，`0` mismatch**，测试期间新增内核严重日志 `0` 条 |
| 实测带宽 | 片内 HBM D2D **`669.5 GB/s`**；USB4 Gen1 x4 H2D `0.79 GB/s` / D2H `0.85 GB/s`（PCIe Replay `0`） |
| 离线测试套件 | 真实 `recipes.c` ASan/UBSan/LSan 状态机 + 26 组语义篡改负例 + 13 组日志门禁 + `bwrap` 回滚沙箱全部 `exit 0` |

---

### 附：结合 `matstatman/gpcprobe` 只读评估硅片熔丝潜力

当且仅当显卡已正常冷启并由 `nvidia` 驱动健康绑定（`usb4_quarantined=N`、`driver_override` 为空、无活跃 CUDA 进程）时，可瞬时加载 [`matstatman/gpcprobe`](https://github.com/matstatman/gpcprobe) 只读查看每张卡独有的熔丝体质（40G vs 48G 候选判定、活跃/软禁/坏硅 SM/TPC/GPC、6 颗 HBM Stack 分布及 PCIe Gen 熔丝锁），采集后立即 `rmmod gpcprobe`。详见 [`docs/methodology-zh.md`](docs/methodology-zh.md#五结合-matstatmangpcprobe-只读评估硅片熔丝潜力)。

---

### 无损回滚到原厂 10GB 基线

任何时候均可一键干净回滚（不改动原厂 `nvidia` 驱动与 GRUB）：

```bash
# 推荐：回滚 gpu_unlock，同时保留 initrd omit_drivers 避免 USB4 早载竞态
sudo ./scripts/rollback.sh --keep-omit-nvidia

# 或完全恢复（同时移除 dracut omit 配置）
sudo ./scripts/rollback.sh
```

退出码约定：
- `0`：磁盘、DKMS、配置、initrd 与内存模块已全部清理验证，无需重启；
- `2`：磁盘/DKMS/initrd 已彻底回滚验证，但内存中的内核模块仍被占用，重启主机即可彻底清除；
- `1`：回滚或校验异常，请查看 `[FAIL]` 输出。

---

### 风险免责声明

本项目涉及底层 Linux 内核模块（Ring 0）与 GPU 寄存器 / SEC2 固件交互：
- 仅面向具备 Linux 内核排障与本地物理断电恢复能力的高级用户与研究用途；
- 不同主板 BIOS、USB4 控制器固件、显卡坞桥片与显卡个体熔丝存在差异，**不保证适用于所有硬件组合**；
- 强烈建议在实施前确保**可物理接触电源**、留存独立备份，并首先运行 `--dry-run` 与离线测试套件；
- 使用本项目产生的一切软硬件风险由使用者自行承担。
