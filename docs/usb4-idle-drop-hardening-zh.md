# USB4 / Thunderbolt 显卡坞 + CMP 170HX 空载掉卡（`Xid 79` / `header type 7f`）根因分析与防掉卡加固指南

> 本文档总结在 **AMD Strix Halo USB4 主机 + ASMedia ASM246x 40 Gb/s 显卡坞（如内置 800W 电源的一体式显卡坞）+ CMP 170HX 40GB 解锁态** 下反复出现纯空载掉卡（`Xid 79` + `Unknown header type 7f`）的完整只读排障结论、**Linux 7.0+ 下 `pcie_aspm=off` 击穿 ACPI `_OSC`/`pciehp` 的关键避坑发现**，以及经实机冷启 + 静置 + 37 GiB CUDA 回读全项通过的主机侧加固方案。
>
> 配套自动化脚本：[`scripts/harden-usb4-idle.sh`](../scripts/harden-usb4-idle.sh)（支持 `--dry-run` / `--apply` / `--verify` / `--rollback`）。

---

## 一、典型故障现象与根因解剖

### 1. 现象特征
- 显卡在 **98.5%–99.6% 纯空载** 状态下（无 CUDA/推理进程、无 OOM）突然掉出总线：
  - `nvidia-smi` 报 `GPU0: <BDF>: Unknown Error`；
  - `vram-pci-*` 5 路 HBM 温度全部变为 `N/A`；
  - 内核记录 `NVRM: Xid: 79, GPU has fallen off the bus` + `Xid 154`；
  - `sudo lspci -nnvvv` 显示端点为 `!!! Unknown header type 7f`（配置空间全 `0xFF`，sysfs `current_link_speed=Unknown, current_link_width=63`），直连显卡槽位的 ASMedia 下游桥（`1b21:2461`）呈 `LnkSta: DLActive-`、`SltSta: PresDet-`、`DevSta: FatalErr+`、`CESta: BadTLP+`；
  - **但上游 USB4 隧道（`ASMedia 246x` 40 Gb/s）与桥片本身依然在线，内核零 `pciehp`/`thunderbolt` 断连日志**。

### 2. 四大主机侧节能缺口（已实证存在）
1. **PCIe ASPM 未关闭**：默认 `pcie_aspm=[default]`，开机重建 USB4 隧道时出现 `ASPM: current common clock configuration is inconsistent, reconfiguring`，下游桥仍暴露 `ASPM L1 / L1.1 / L1.2` 能力。
2. **`/usr/lib/udev/rules.d/71-nvidia.rules` 隐蔽覆写陷阱**：发行版官方 NVIDIA 驱动包自带的 `71-nvidia.rules` 第 29 行存在：
   ```udev
   ACTION=="bind", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x03[0-9]*", TEST=="power/control", ATTR{power/control}="auto"
   ```
   每次 `nvidia` 驱动绑定 GPU 时，udev 会把 `power/control` **强行改回 `auto`**！若自定义规则编号早于 `71` 或仅匹配 `ACTION=="add"`，会被直接覆盖。
3. **USB4 / Thunderbolt 路由器长期处于 `runtime_status=suspended`**：`thunderbolt` 宿主路由与 `ASMedia 246x` 外设默认 `power/control=auto`（`autosuspend_delay_ms=15000`），实测在 61 小时开机中 **99.99% 时间处于 `suspended`**，整条 PCIe 路径的 `d3cold_allowed` 也为 `1`。
4. **`nvidia-persistenced` 默认带 `--no-persistence-mode`**：空载无 CUDA 客户端时驱动卸载设备活跃态，既丧失持续心跳，又使显卡功耗降至极低载。

### 3. 主机侧加固 vs 显卡坞内置电源的故障隔离边界

部分内置大功率电源的 USB4 显卡坞中，ASM246x 桥片可由 USB4 VBUS/5VSB 维持供电，而显卡插槽与 8-pin 依赖 12V 主轨与电源联动电路（`PS_ON#`）：
- **主机侧加固可以彻底消除**：ASPM/L1SS 重配抖动、Linux Runtime PM / D3cold 休眠 USB4 路由器触发的底座联动误关断、以及 `nvidia-persistenced` 未开持久化导致的空载状态切换。
- **主机侧加固不能消除**：显卡坞内置电源自身轻载保护/过温保护/元器件瞬断、AC/8-pin/USB4 物理接触不良或排插电磁干扰。
- **排障价值**：完成主机全链路锁定与物理冷启后，若 72 小时以上稳态在线即可闭环；若全链路持续 `active` 且 `ASPM Disabled` 下仍出现底座电源灯熄灭重亮或 Xid 79，则可**无歧义定责显卡坞电源/硬件故障**。

---

## 二、致命避坑：USB4 显卡坞**严禁使用 `pcie_aspm=off`**，必须改用 `pcie_aspm.policy=performance`

这是 Linux（尤其 Kernel 7.0+）USB4 / Thunderbolt eGPU 场景下最容易踩中的内核级陷阱，已在实机上逐字节证实：

| 对比维度 | `pcie_aspm=off`（**严禁用于 USB4 eGPU**） | `pcie_aspm.policy=performance`（**正确方案**） |
|---|---|---|
| **ACPI `_OSC` 协商日志** | `acpi PNP0A08:00: _OSC: not requesting OS control; OS requires [ExtendedConfig ASPM ClockPM MSI]` | `acpi PNP0A08:00: _OSC: OS now controls [PCIeHotplug PME PCIeCapability]` |
| **原生 PCIe 热插拔（`pciehp`）** | **被完全禁用**（全程 0 条 `pciehp` 日志） | **完全正常**，USB4 隧道授权重建时自动重枚举并重新编程桥窗口与 BAR |
| **USB4 隧道重建后 170HX 状态** | `lspci -x` 实证桥片 `PCI_COMMAND=0x0000`、桥内存窗口全 `0`、170HX 硬件 `BAR0/1/3` 全 `0x0`；`gpu_unlock` 读 BAR0 返回 `0xffffffff` 并零写卡报错退出（`ret=-19`）；`nvidia` 反复报 `fallen off the bus` 刷屏 | 一次完成 `61/62/63` 重枚举与 BAR0/BAR1 分配；`gpu_unlock r6` 一次解锁 `40960 MiB`，`620.73.04` 无缝绑定并注册 5 路 HBM 温度 |
| **全机 PCIe ASPM 实际状态** | **反效果**：因放弃 `_OSC` 接管，内核不改写 BIOS 默认设置，网卡/Wi-Fi/NVMe 反而残留 **`ASPM L1 Enabled`** | `/sys/module/pcie_aspm/parameters/policy` 为 **`[performance]`**，**全机所有 PCIe 设备（含 USB4、网卡、Wi-Fi、NVMe、iGPU）均实测 `ASPM Disabled` 且 `L1SubCtl1` 全关** |
| **与 `/etc/default/grub` SHA256 兼容** | — | 通过 `/etc/default/grub.d/99-gpu-unlock-pcie-aspm.cfg` drop-in 注入，`/etc/default/grub` 哈希保持不变，与 `install-usb4-safe.sh` / `rollback.sh` 100% 兼容 |

---

## 三、四层主机侧防掉卡加固架构

[`scripts/harden-usb4-idle.sh`](../scripts/harden-usb4-idle.sh) 通过四处独立且可一键无损回滚的配置闭环所有主机侧缺口（**不改动** `/etc/default/grub` 与 `/etc/modprobe.d/99-gpu-unlock-usb4-safe.conf`）：

1. **GRUB Drop-in（`/etc/default/grub.d/99-gpu-unlock-pcie-aspm.cfg`）**：
   - 追加 `pcie_aspm.policy=performance` 并执行 `update-grub`，保留 `_OSC`/`pciehp` 且全局关闭 ASPM/L1SS。
2. **高优先级 udev 规则（`/etc/udev/rules.d/99-gpu-unlock-usb4-pm.rules`）**：
   - 编号 `99-`（晚于 `71-nvidia.rules`、`79-gpu-unlock-usb4-safe.rules`、`80-drivers.rules`、`90-bolt.rules`）；
   - 匹配 `ACTION=="add|bind|change"`，按 PCI Class (`0x0c0340` USB4 NHI) 与 VID:DID（`1022:150a`、`1b21:2461`、`10de:2082|0x20c2`）强制 `power/control="on"`、`d3cold_allowed="0"`，并对 `SUBSYSTEM=="thunderbolt", ENV{DEVTYPE}=="thunderbolt_device"` 强制 `power/control="on"`。
3. **开机幂等收敛服务（`/usr/local/sbin/gpu-unlock-usb4-pm-lock.sh` + `gpu-unlock-usb4-pm-lock.service`）**：
   - 在 `systemd-udevd`、`bolt.service`、`nvidia-persistenced.service` 之后按 VID:DID 扫描并沿父桥向上锁定（不硬编码总线号），同时使用显式 `if [ -w ... ]` 防护（避免 `domain0`/`domain1` 等无 `power/control` 节点在 `set -e` 下触发退出码 1）。
4. **`nvidia-persistenced` Drop-in（`/etc/systemd/system/nvidia-persistenced.service.d/10-gpu-unlock-persistence-mode.conf`）**：
   - 覆盖 `ExecStart=` 启用 `--persistence-mode --verbose`（移除 `--no-persistence-mode`）；
   - 与 `gpu_unlock`（`runtime_resume=N`、`vram_temps=Y`）完全正向协同：由 `71-nvidia.rules` 在 `gpu_unlock` 解锁且 `nvidia` 绑定后才启动，无早载竞态，并令 GSP 持续刷新 5 路 HBM 温度传感器。

---

## 四、部署、冷启复位与验证步骤

```bash
# 1. 非 root 预演，审阅拟写入的全部文件（零系统写入）
./scripts/harden-usb4-idle.sh --dry-run

# 2. 备份并落地全部加固配置（自动运行 grub-script-check / udevadm verify / systemd-analyze verify；不触碰活卡）
sudo ./scripts/harden-usb4-idle.sh --apply

# 3. 若当前 GPU 已处于掉卡态（Xid 79 / header type 7f）：
#    - 执行 sudo poweroff（不要暖重启！）
#    - 物理检查显卡坞底座温度与散热，拔下显卡坞 AC 电源线与 USB4 线静置放电 >= 60 秒
#    - 按实 PCIe 金手指、双 8-pin、AC 与 USB4 线缆后重新通电冷启
#    若当前 GPU 健康在线，常规重启（sudo reboot）即可生效。

# 4. 启动后只读验收
sudo ./scripts/harden-usb4-idle.sh --verify

# 5. 如需随时一键撤回本加固（不影响 40GB 解锁本身）
sudo ./scripts/harden-usb4-idle.sh --rollback
```

---

## 五、实机验收参考数据（脱敏）

在参考环境（Ubuntu 26.04.1 LTS / Linux `7.0.0-48-generic` / Stock `nvidia 620.73.04` / AMD Strix Halo + ASM2464 USB4 40 Gb/s 显卡坞 + CMP 170HX 10GB）实测结果：

| 验证维度 | 实测结果 |
|---|---|
| **ASPM & `_OSC`** | `/proc/cmdline` 含 `pcie_aspm.policy=performance`；策略 `[performance]`；`_OSC: OS now controls [PCIeHotplug PME PCIeCapability]`；全机所有 PCIe 节点 `ASPM Disabled` 且 `L1SubCtl1` 全关 |
| **40GB 解锁与持久化** | `gpu_unlock usb4-safe-r6` 一次通过，`nvidia-smi` 识别 `40960 MiB`（基线 `4 MiB`）、`Persistence-M = On`、PCIe Gen1 x4、35.4°C / 30.4W；`sensors` 5 路 HBM 温度全在线（32–35°C） |
| **84 秒纯空载 PM 静置复测** | 全部 USB4 NHI / 根桥 / ASM246x 桥片 / CMP 170HX 与 Thunderbolt `0-0`/`1-0`/`1-2` 持续 `ctrl=on`、`rstat=active`、`d3cold=0`，**84 秒纯空载窗口内 `Δsusp_ms = 0 ms`**（对比加固前 `1-0`/`1-2` 99.99% 处于 `suspended`） |
| **高位显存与算力复验** | `37.00 GiB`（`148 × 256 MiB`）读写 `mismatches=0`，HBM D2D **`1349.0 GB/s`**，FP32 FMA **`13.15 TFLOPS`**（PASS），释放后显存回落 `4 MiB`，内核增量零错误 |
| **兼容性与无回归** | `install-usb4-safe.sh --verify-only` 返回 `0`，`/etc/default/grub` SHA256 保持不变；NVMe（37.9°C）与 Wi-Fi 7（56–57°C）温度及稳定性均正常 |
