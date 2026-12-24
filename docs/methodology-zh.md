# CMP 170HX USB4 40GB 安全解锁工程方法论（`usb4-safe-r6`）

> 本文档完整记录将 **NVIDIA GA100 CMP 170HX（10GB，`10de:2082`）** 在 **USB4 / Thunderbolt 显卡坞 + Linux（含 7.0 内核）+ AMD iGPU 主机** 环境下安全解锁至 **40GB HBM2e（40960 MiB）** 的根因分析、五项原创工程改造、排障准则、38 GiB 防混叠验收方法、`gpcprobe` 只读熔丝评估及无损回滚方案。
>
> 上游基础：[`Zagitta/gpu-unlock`](https://github.com/Zagitta/gpu-unlock)（`3.0.0-beta`，commit `9c121fc27ff3f1df7f624fba2abf4d2bb7048e49`，`GPL-2.0-only`）与 [`matstatman/gpcprobe`](https://github.com/matstatman/gpcprobe)。

---

## 一、背景与 USB4 显卡坞的核心风险

在直插主板 PCIe 插槽的台式机/服务器上，社区 `Zagitta/gpu-unlock 3.0.0-beta` 能够作为独立的 pre-driver 内核模块，在原厂 NVIDIA Open Kernel Module 绑定之前，通过 GA100 SEC2 Booter 写入特权寄存器与 40GB 显存几何（`FBPA_CFG1=0x02669000`、`LOCAL_MEMORY_RANGE=0x0000028a`），同时开启完整计算选择器（`SS0/SS1`）与 HBM 温度传感，全程无需魔改原厂 `nvidia` 驱动。

但当 CMP 170HX 通过 **USB4 / Thunderbolt 隧道**（典型链路：AMD USB4 根端口 → ASMedia ASM2464PD 桥片 → PCIe Endpoint）外接时，直接照搬直插方案会暴露出五类致命工程问题：

1. **PCIe 资源重调与链路重训击穿 USB4 隧道**：
   - GA100 上游配方默认开启 BAR1 64 GiB 重调（`ga100_bar1`）与 PCIe Gen2 重训（`ga100_relink` / `PCI_EXP_LNKCTL_RL`）。在 ASM2464 USB4 隧道上，拆解上游桥窗口重调 BAR1 会触发根端口 `Link Down`，对下游交换端口发链路重训甚至可直接导致主机硬死机。
2. **失败路径上的 FLR 反而会锁死隧道**：
   - 上游在解锁中途失败时会调用 `pcie_flr()` + `pci_restore_state()` 试图复位显卡；在 USB4/ASM2464 隧道上，端点 FLR + 状态恢复极易卡死热插拔端口。同时内核自带的 `pci_is_thunderbolt_attached()` 仅检查 Intel TBT VSEC，在 AMD USB4 + ASMedia 拓扑上会返回 `false`，导致保护失效。
3. **半写失败后若被 `nvidia` 接管会产生不可预测行为**：
   - 一旦事务已向显卡执行了任何 BAR0、PreOS 或分页 InfoROM 写入后中途失败，必须确保 `nvidia`/`nouveau` 绝对无法绑定该卡，也不能在失败卡上继续挂接 `fuses`、`vram` hwmon、`HBM` 或 `PM` 钩子。
4. **开机启动竞态（`initrd` / `nvidia-powerd` vs `boltd`）**：
   - USB4 显卡坞在用户态 `boltd` 授权之后才会完成 PCIe 枚举和 BAR0 分配。若 `dracut` 将 `nvidia`/`gpu_unlock` 打进 `initrd`，或 `nvidia-powerd.service` 在 USB4 枚举前提前触发 `modprobe nvidia`，就会出现 `NVRM: No NVIDIA GPU found`、`gpu_unlock` 空壳驻留，随后真正热插拔时解锁模块不再执行。
5. **关闭 GA100 P2P 后触发 Booter 槽位跨帧 `-EINVAL (-22)`**：
   - 单卡 USB4 场景剥离 8 条多卡 P2P 写入后，GA100 前缀写入数从 `52` 降为 `44`；每轮 SEC2 Booter launch 携带 `5` 条有效写入 + `1` 条固定末槽 `GU_WPR2_ADDR_HI_OFFSET=0`。此时 `44 % 5 + 2 = 6 > 5`，导致 2 条 40GB 几何写入跨越 launch 边界，上游 `gu_recipe_prepare()` 校验直接返回 `-EINVAL (-22)`。

---

## 二、五项原创工程改造详解（`usb4-safe-r6`）

补丁文件位于 [`patches/gpu-unlock-usb4-safe.patch`](../patches/gpu-unlock-usb4-safe.patch)，仅修改 `kernel/gpu_unlock/` 下 10 个文件，严格遵循原厂驱动零修改、GRUB 零修改原则。

### 改造 1：严格 Fail-Closed USB4 拓扑闸门与危险项剥离

- **`pcie.c` — `gu_pcie_needs_flr_gate(struct pci_dev *pdev)`**：
  - 彻底取代仅识别 Intel VSEC 的 `pci_is_thunderbolt_attached()`。
  - 采用**严格 fail-closed（默认拦截，仅正向证明放行）**语义：沿 `pci_upstream_bridge()` 逐级回溯至 PCI 根总线，以下任一情况均判定为受保护链路（返回 `true`）：
    - `pci_is_thunderbolt_attached(pdev)` 或 `!pci_is_pcie(pdev)`；
    - 链路存在 `PCI_VENDOR_ID_ASMEDIA` 桥片或 AMD USB4 根端口（`1022:150a` / `1022:150b`）；
    - 桥片标记 `is_thunderbolt`、`is_hotplug_bridge`，或非 PCIe 桥；
    - 读取 `PCI_EXP_SLTCAP` 失败，或置位 `PCI_EXP_SLTCAP_HPC | PCI_EXP_SLTCAP_HPS`；
    - 未发现上游桥（`!saw_bridge`）或最顶层桥未挂在 `pci_is_root_bus()` 下。
- **`recipes.c` — 剥离 USB4 高危表项**：
  - 对 `ga100` 家族禁用 `.bar1`、`.relink`，将 `.link_speed = 0`、`.p2p = false`。
  - 保留 40GB 显存几何（`FBPA_CFG1=0x02669000`、`LOCAL_MEMORY_RANGE=0x0000028a`）、完整计算选择器（`SS0`/`SS1`）与 HBM 温度传感。
- **`unlock.c` — `usb4_preflight_gate()` 写前预检**：
  - 在任何固件加载前校验：配方不含 BAR1/relink、当前 BAR1 长度精确为 `64 MiB`、PCI Vendor/Device 配置空间身份一致、端点与上游桥 `LNKSTA` 均处于 Link Up（且支持 DLLLARC 时 `DLLLA` 有效）。任一项失败则在**零写卡**状态下直接中止。

### 改造 2：全路径写前追踪 + Fail-Closed `driver_override` 隔离态

- **写前预武装（`quarantine_arm`）**：
  - 在 `unlock_transaction_claim()` 映射任何 BAR0 之前，先检查设备是否已携带 `driver_override`（避免覆盖既有隔离态或管理员策略），随后设置 `driver_override = "gpu_unlock_quarantined"` 并在自旋锁下回读校验 `quarantine_is_armed()`。武装失败直接中止。
- **全路径写前标记（`card_write_done`）**：
  - 在 `write_bar()` 的 `writel()` 之前、`pci_set_master()` 之前、`unlock_transaction_preos()` 写 `GU_PREOS_REQUEST_OFFSET` 之前、`run_host_writes()` 之前、`gu_memory_finalize()` 之前，以及 **`gu_ecc_read_mode()` 之前**（因为 `inforom.c` 的分页读取 `read_prom()` 会写 `GU_ROM_ADDR_OFFSET_2`），全部强制置位 `work->card_write_done = true`。
- **仅凭正向证明解除隔离（Positive-Proof-Only Disarm）**：
  - 事务退出时，绝不根据 `!firmware_started` 或 `state == GU_QUIESCED` 推断安全，仅当以下三种严格正向证明之一成立时才调用 `quarantine_disarm()` 并校验回读清空：
    1. `proven_clean_handover`：`ret == 0 && cleanup == 0 && !retained && handover_clean && (resume || overrides_captured)`；
    2. `proven_zero_write_abort`：`ret != 0 && !retained && !cleanup && !card_write_done && !firmware_started && state == GU_ALLOCATED`（未向卡写入过哪怕 1 字节）；
    3. `proven_direct_flr`：非 USB4 直连链路且完整 FLR 复位与后检通过。
- **故障隔离与模块驻留**：
  - 凡未满足上述正向证明的失败路径：在 USB4 链路上严格抑制 `pcie_flr()`/`pci_restore_state()`；调用 `pci_clear_master()` 关闭 BME；保持 `driver_override="gpu_unlock_quarantined"`；锁存只读模块参数 `usb4_quarantined=Y`；执行 `__module_get(THIS_MODULE)` 将模块钉在仅隔离模式直至物理冷启。
- **仅成功卡挂接外设钩子**：
  - `main.c` 中 `gu_fuses_capture()` 严格包裹在 `if (!ret)` 内；`gu_vram_add()` 从 `collect_cards()` 移至 `activate_cards()` 全失败提前返回之后，确保失败/隔离卡零 BAR0 映射、零 fuse 写、零 VRAM 轮询、零 HBM/PM 钩子。

### 改造 3：启动时序解耦（`nvidia-powerd` / `dracut` / `udev` / `card_wait_ms`）

| 环节 | 配置文件 / 机制 | 作用 |
|---|---|---|
| 屏蔽抢跑服务 | `systemctl mask nvidia-powerd.service`（记录原状态于 `/var/lib/gpu-unlock-usb4-safe/original-nvidia-powerd.state`） | 防止笔记本 Dynamic Boost 守护进程在 USB4 枚举前提前触发 `modprobe nvidia`（在 CMP 170HX 上该服务本身也会报 `0x26` 退出）。 |
| 移出 initrd | `/etc/dracut.conf.d/99-gpu-unlock-omit-nvidia.conf` | `omit_drivers+=" nvidia nvidia_drm nvidia_modeset nvidia_uvm nvidia_peermem gpu_unlock "`，确保早期启动镜像零 GPU 模块与固件，等待 `boltd` 授权后再加载。 |
| udev 预加载 | `/etc/udev/rules.d/79-gpu-unlock-usb4-safe.rules` | 排在 `80-drivers.rules` 之前，匹配 `10de:2082` PCI `add` 事件时先行 `modprobe gpu_unlock targets=all`。 |
| 依赖顺序与防休眠重置 | `/etc/modprobe.d/99-gpu-unlock-usb4-safe.conf` | `softdep nvidia pre: gpu_unlock`、`options gpu_unlock targets=all card_wait_ms=15000`、`options nvidia NVreg_DynamicPowerManagement=0x00`（防止空闲 D3cold 掉电重置 40GB 解锁态）。 |
| 有界等待与热插拔重入 | `main.c`：`target_card_present()` + `-ENODEV` | 等待目标卡完成 BAR0 分配（默认最多 15 秒）；若超时或未找到目标卡返回 `-ENODEV`，杜绝模块空壳常驻，确保后续热插拔必能重新执行 `gpu_unlock_init()`。修复 `target_card_present()` 中 `pci_get_device()` 引用计数所有权（循环内禁止 `pci_dev_put`，仅循环外单次释放）。 |

### 改造 4：`gu_recipe_prepare()` 无溢出槽位对齐修复（`44 → 45`）

在 `kernel/gpu_unlock/recipes.c` 中：

```c
	if (prefix && (enable_count ||
	    (card->privileged.count &&
	     card->privileged.count > slots - (prefix % slots))))
		prefix = roundup(prefix, slots);
```

数学与安全性证明（GA100 `ga100_payload.writes = 6`，末槽固定保留给 `GU_WPR2_ADDR_HI_OFFSET = 0`，每轮可用槽数 `slots = 5`）：

- **CMP 170HX 10GB (`0x2082`, `.p2p=false`, ECC 关)**：
  - `prefix = ampere_selectors(2) + ga100_privileged(42) = 44`，`44 % 5 = 4`，`geometry(2) > 5 - 4(1)` → 对齐至 `prefix = 45`；
  - 槽位 `prepared[44]` 复用上游既有的尾重复填充 `prepared[used] = prepared[used - 1]`，即 `GU_WRITE(GU_WPR1_ADDR_LO_OFFSET, 0x1ffffe00)`（绝对写、`keep=0`、`check_mask=~0u`，与前一条 `WPR1_HI=0` 成对，完全幂等，不引入任何新寄存器地址）；
  - 总计 `47` 条写入、`10` 轮 Booter launch；末帧（launch #9，`idx 45..46`）完整承载 `FBPA_CFG1=0x02669000` 与 `LOCAL_MEMORY_RANGE=0x0000028a`，末槽保持 `WPR2_ADDR_HI=0`。
- **CMP 170HX 10GB (`0x2082`, `.p2p=false`, ECC 开)**：
  - `prefix = 45`，`ecc_enable = 11`，`geometry = 2`，总计 `58` 条写入、`12` 轮 launch；末帧（launch #11，`idx 55..57`）包含最后 1 条 ECC 写 + 2 条几何写（`3 <= 5`），不跨帧。
- **零多余填充与边界防护**：
  - 若上游 `.p2p=true`（`prefix=52`，`52 % 5 + 2 = 4 <= 5`），条件不触发，零额外填充；
  - `prefix == 0` 时不进入分支，无 `prepared[used - 1]` 下溢风险；
  - 采用减法形式 `card->privileged.count > slots - (prefix % slots)` 避免无符号整数加法溢出；
  - 非法参数（`writes < 2`、`writes > GU_PAYLOAD_MAX_WRITES`、`geometry > slots`、`enable_count % slots + geometry > slots`）仍严格返回 `-EINVAL`。

### 改造 5：离线真实 `recipes.c` 测试套件与 38 GiB 防混叠回读校验

- **离线测试套件（[`tests/run-all-tests.sh`](../tests/run-all-tests.sh)）**：
  1. `tests/test-state-machine.py`：直接编译完整的真实 `recipes.c`（不 mock `gu_recipe_prepare()`），结合 `main.c`/`pcie.c`/`unlock.c`/`inforom.c`/`vram.c` 核心状态机，在 **ASan + UBSan + LSan** 下验证引用计数、拓扑白名单、分页 InfoROM 写前标记、混合成功+隔离、零写中止卸载、全成功 47 写/10 轮及 ECC 开 58 写/12 轮、负例边界，以及回退 r6 对齐条件即精准复现 `-EINVAL (-22)` 的负向证明。
  2. `tests/test-semantic-negatives.py`：**26 组**语义篡改负例，逐一生成合法 unified diff 破坏关键安全不变量（如恢复 `.bar1`/`.relink`/`.p2p`、删去 `-ENODEV`、循环内双 put、改回 Intel-only gate、延迟 `quarantine_arm`、删去 InfoROM/PreOS 写前标记、失败卡读 fuse、去掉 r6 槽位对齐、校验脚本漏监控端点等），验证安装器 `--dry-run` 100% 精准拦截。
  3. `tests/test-verify-gates.py`：**13 组**合成启动日志门禁测试，覆盖正常冷启、枚举后 `Link Down`/`pciehp Timeout`/`Card not present`、`Booter 0x1c`、`retained=1`、`stage=flr`、`IOMMU fault`、早期 `No NVIDIA GPU found` 以及旧版横幅拒绝。
  4. `tests/test-rollback-sandbox.sh`：基于 `bubblewrap`（`bwrap`）的完全隔离沙箱，注入模块正常卸载（`rc=0`）与模块忙驻留（`rc=2`）两种故障，验证回滚脚本零越界写入且严格恢复 `nvidia-powerd` 状态。
- **38 GiB 防混叠真显存校验（[`scripts/verify-40gb.sh`](../scripts/verify-40gb.sh)）**：
  - 仅靠 `nvidia-smi` 显示 `40960 MiB` 或分片写完即释放无法证明高地址未发生 10 GiB 地址回绕（aliasing）。
  - `verify-40gb.sh --require-40gb` 强制：
    1. 校验 `nvidia-smi` 容量精确 `40960 MiB`、`usb4_quarantined=N`、`driver_override` 为空、BAR1 为 `64 MiB`、全启动日志包含 `usb4-safe-r6` / `USB4 fault gate preflight passed` / `gpu_unlock: unlocked` 且零严重错误；
    2. 通过 CUDA Driver API (`libcuda.so.1`) **一次性同时分配并常驻 `76 × 512 MiB = 38.000 GiB`**（保留至少 1 GiB 余量，跨越 10/20/30 GiB 边界）；
    3. 按全局 64-bit qword 索引经过 8 组独立可逆字节置换生成全局唯一地址敏感数据，**先写满全部 38 GiB（不释放任何块）**，再**全量回读逐 qword 校验**（`5,100,273,664` qwords 要求 `MISMATCH_QWORDS=0`）；
    4. 测试结束后比对同步内核日志增量，确保新增严重错误/Xid/AER/掉链为 `0` 且未触发隔离。

---

## 三、关键排障经验与操作红线

### 1. `GA100 Booter 0x1c` 的根因与恢复

若启动日志出现：
```text
NVRM: Booter failed with non-zero error code: 0x1c
NVRM: RmInitAdapter failed!
```
- **本质**：该现象属于 **暖重启或前次 GSP/驱动异常后残留于 GA100 与 USB4 桥片的硬件状态污染**，并不等同于硬件损坏或驱动版本不兼容。
- **无效操作**：在同一次通电周期内执行 `modprobe -r nvidia && modprobe nvidia` 或仅执行系统 `reboot`（暖重启），往往无法重置显卡坞内部供电域，会持续复现 `0x1c`（4/4 GSP-RM boot attempts exceeded）。
- **标准恢复流程**：
  1. 停止所有 GPU 探测，执行系统彻底关机（`sudo poweroff`）；
  2. **物理拔除 USB4/Thunderbolt 显卡坞的 AC 供电 15–30 秒**（彻底泄放电容）；
  3. 重新接通显卡坞电源并冷启主机。

### 2. 隔离态（Quarantine）操作红线

当 `/sys/module/gpu_unlock/parameters/usb4_quarantined` 为 `Y` 或 `/sys/bus/pci/devices/<BDF>/driver_override` 为 `gpu_unlock_quarantined` 时：
- **严禁** `rmmod gpu_unlock` 或强制卸载模块（模块已通过 `__module_get` 自锁保护 DMA 与隔离状态）；
- **严禁**手动向 `driver_override` 写入空串或强行 `bind` `nvidia` 驱动；
- **严禁**运行 `nvidia-smi` 探测、CUDA 程序或加载 `gpcprobe`；
- **正确处理**：记录 `journalctl -k -b` 日志用于分析原因 → 确认是否需要升级/回滚磁盘模块 → 执行“彻底关机 + 显卡坞物理断电 15–30 秒冷启”。

---

## 四、实测验收参考数据（脱敏）

以下为在参考平台完成物理冷启后一次完整的端到端验收结果：

- **参考平台**：Ubuntu 26.04.1 LTS / Linux Kernel 7.0 / Stock NVIDIA Open Kernel Module `620.73.04` / AMD Strix Halo 主机 + ASMedia ASM2464 USB4 40 Gb/s 显卡坞（`policy: iommu`）+ CMP 170HX 10GB（`10de:2082`）。
- **启动与解锁过程**：
  - `systemd-analyze` 总耗时 **`20.7s`** 平滑进入桌面；
  - `boltd` 授权后约 `0.15s` 完成 PCIe 枚举与 BAR0/BAR1（`64 MiB`）分配；
  - `gpu_unlock: usb4-safe-r6` 一次性通过 `claim → preflight → layout → dma → gfw → preos → ECC(disabled) → fwsec 47/47 (10 launches) → memory(0xa00000000 = 40 GiB) → handover → handoff (ret=0, state=4, retained=0, quarantined=0)`；
  - 原厂 `nvidia 620.73.04` 随即无缝接管，注册 5 路 HBM 温度 `hwmon`；全链路 PCIe AER 纠错/非致命/致命计数器全部为 `0`。
- **`./scripts/verify-40gb.sh --require-40gb` 验收结果**：
  - `nvidia_smi_total_mib = 40960`
  - `SIMULTANEOUS_RESIDENT_BLOCKS = 76`（`76 × 512 MiB` = **`38.000 GiB` / `40,802,189,312 bytes`**）
  - `BOUNDARY_10_GIB = CROSSED`、`BOUNDARY_20_GIB = CROSSED`、`BOUNDARY_30_GIB = CROSSED`
  - `VERIFIED_QWORDS = 5100273664`、`MISMATCH_QWORDS = 0`
  - 片内 HBM `D2D_GBPS = 669.5 GB/s`；USB4 Gen1 x4 `H2D_GBPS = 0.79 GB/s`、`D2H_GBPS = 0.85 GB/s`
  - `NEW_SEVERE_KERNEL_MESSAGES = 0`、`RESULT = PASS_40GB_FINAL`、`FINAL_40GB_ACCEPTED = YES`（`exit 0`）

---

## 五、结合 `matstatman/gpcprobe` 只读评估硅片熔丝潜力

不同批次 CMP 170HX 的物理坏硅分布差异很大，解锁 40GB 后可通过社区只读工具 [`matstatman/gpcprobe`](https://github.com/matstatman/gpcprobe) 快速摸清手头显卡的完整硅片体质（是否为 48GB 候选、SM/TPC 软屏蔽数量、HBM Stack 健康度及 PCIe 速率熔丝）。

### 安全前置条件（缺一不可）
1. **绝不在 quarantine 态加载**：必须确认 `cat /sys/module/gpu_unlock/parameters/usb4_quarantined` 为 `N`，且 PCI `driver_override` 为空；
2. 显卡已被原厂 `nvidia` 正常绑定，`enable=1`、PCI Command `Mem+` 有效，且无活跃 CUDA/推理进程；
3. 采用**瞬时加载 → 采集 → 立即 `rmmod gpcprobe` → 清理临时目录**的方式，不要将其持久化进 DKMS 或 initrd。

### 关键熔丝字段解读指南

| 评估维度 | 关注字段 | 判断标准 |
|---|---|---|
| **40G vs 48G 候选** | `OPT_FBP_DISABLE` vs `OPT_FBP_DEFECTIVE`<br>`OPT_FBPA_DISABLE` vs `OPT_FBPA_DEFECTIVE` | 若 `DISABLE == DEFECTIVE`（`disabled not defective: none`），说明被禁用的 2 个 FBP（4 个 FBPA）全部属于物理坏硅，**40 GiB（10/12 FBP，20/24 FBPA）即为 100% 物理上限**；仅当存在 `disabled not defective` 的好 FBP 时才存在理论上的更高显存分区潜力。 |
| **SM / TPC / GPC 体质** | `OPT_GPC_DISABLE` / `OPT_GPC_DEFECTIVE` 及各 GPC 的 `TPC defective/disable/status` | 区分物理损坏（`defective`）与商业软屏蔽（`soft-disabled`）。注：当前纯软件 `gpu-unlock` 不覆写 GPC/TPC 硬件熔丝，活跃 SM 数以 `status` 为准。 |
| **HBM 堆栈分布** | 6 颗 HBM Stack（每颗对应 2 个 FBP / 4 个 FBPA） | 典型 40 GiB 卡为 4 颗满血（8 GiB × 4）+ 2 颗半血（4 GiB × 2）= 40 GiB（5120-bit）。 |
| **PCIe 熔丝锁** | `OPT_PCIE_LANE_DISABLE`、`OPT_GEN23`、`OPT_DISABLE_GEN3_SPEED` | 若 `OPT_DISABLE_GEN3_SPEED=0x1`，则硬件熔丝封锁 Gen3/Gen4；在 USB4 桥上保持 `relink=disabled`（Gen1 x4）换取零 Replay/零掉链稳态，大显存模型计算瓶颈主要在片内 HBM 带宽（~670 GB/s）。 |
| **ECC 与 GSP 状态** | `FUSE_ECC_EN`、`FBPA_ECC_CTRL`、`OPT_SECURE_GSP_DEBUG_DIS` | `FUSE_ECC_EN=0`、`ecc=0` 表示无 ECC 扣减，完整释放 40960 MiB。 |

---

## 六、回滚与灾难恢复

### 1. 标准无损回滚
```bash
sudo ./scripts/rollback.sh --keep-omit-nvidia
```
- 卸载并注销 `gpu-unlock` DKMS 模块、删除 `/usr/src/gpu-unlock-*`、`/usr/lib/firmware/gpu-unlock`、modprobe 与 udev 规则；
- 读取备份的真实预屏蔽状态，将 `nvidia-powerd.service` 恢复原状；
- 为所有已安装内核刷新 `depmod` 与 `initramfs`；
- 执行正反向断言：确认磁盘/DKMS/initrd 中零 `gpu_unlock` 残留、原厂 `nvidia` DKMS 完好、`/etc/default/grub` SHA256 未变。

### 2. 未验证边界说明
- 本方案的核心验证聚焦于 **冷启完整解锁链路、40960 MiB 识别、38 GiB 同时常驻防混叠全量回读、空载防掉卡加固与无损回滚**；
- 长时间满载（250W+）散热热稳定性与系统休眠唤醒（suspend/resume）恢复高度依赖具体显卡坞散热改造与主板 ACPI 行为，部署生产负载前请自行结合温控与压力测试充分验证。

---

## 七、USB4 空载掉卡（`Xid 79`）防掉卡加固延伸

在 24/7 空载运行中若出现 `Xid 79` / `header type 7f` 掉卡而 USB4 桥片仍在线，需同步排查主机侧四层节能缺口（ASPM、发行版 `71-nvidia.rules` 在 `bind` 时强制覆写 `power/control=auto`、Thunderbolt 路由器长期 `suspended`、`nvidia-persistenced --no-persistence-mode`）与显卡坞内置电源联动行为。特别注意：**Linux 7.0+ 下严禁使用 `pcie_aspm=off`**（会破坏 ACPI `_OSC`/`pciehp` 导致 USB4 重建隧道后 BAR 未编程），必须使用 **`pcie_aspm.policy=performance`**。

完整根因实证、四层加固方案与一键部署/校验/回滚脚本见 **[`docs/usb4-idle-drop-hardening-zh.md`](usb4-idle-drop-hardening-zh.md)** 与 [`scripts/harden-usb4-idle.sh`](../scripts/harden-usb4-idle.sh)。
