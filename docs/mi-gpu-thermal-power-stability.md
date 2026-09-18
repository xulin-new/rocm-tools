# MI GPU 温度、功耗与稳定性测试

面向 AMD Instinct MI 系列（MI200 / MI210 / MI250 / MI300A / MI300X / MI325X 等）的温升、功耗墙、温度墙与长稳流程。脚本用 `sysfs` + `amd-smi`/`rocm-smi` 采样，用 HIP 占空比或 ROCm Validation Suite（RVS）加压。

## 1. 测什么

| 项目 | 来源 | 说明 |
| --- | --- | --- |
| GPU 占用 | `gpu_busy_percent` / SMI | 空载、50%、80%、100% 台阶 |
| 功耗 | `power1_average` / SMI | 瞬时与平均，对照功耗墙 |
| 功耗墙 | `power1_cap` / `amd-smi static --limit` / `rocm-smi --showmaxpower` | 软件功耗帽（PPT / Power Cap） |
| 温度 | edge / junction(hotspot) / HBM mem | 对照温度墙 |
| 温度墙 | `temp*_crit` / SMI slowdown / shutdown | 接近即应出现合法降频 |
| GFX / HBM 频率 | `pp_dpm_sclk` / `pp_dpm_mclk` | 判断降频是否由墙引起 |
| 降频原因 | `amd-smi metric --throttle` | POWER / THERMAL / CURRENT 等 |
| ECC / RAS | `amd-smi ras` / `rocm-smi --showrasinfo` / `dmesg` | CE、UE、XGMI、GPU reset |
| 稳定性 | 长稳 + 卸载后空载 | 无复位、频率与功耗可恢复 |

公开 SKU 的典型 TDP 仅作对照，**判定一律以板上读到的 cap / crit 为准**：

| SKU | 典型板级功耗上限（约） |
| --- | --- |
| MI210 | 300 W |
| MI250 / MI250X | 500–560 W |
| MI300A | 550–760 W（封装/底板相关） |
| MI300X | 750 W |
| MI325X | 1000 W 量级 |

junction 常用保护点约 100 °C 附近，以 `amd-smi static` / hwmon `temp*_crit` 为准。

## 2. 建议时长

热时间常数大约 10–15 分钟，台阶太短会低估稳态温度。

| Profile | 空载 | 50% | 80% | 100% | 长稳 @100% | 卸载空载 | 合计 | 用途 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `dev` | 12 s | 12 s | 12 s | 12 s | 12 s | 12 s | ~1.5 min | 无卡/脚本自检 |
| `smoke` | 1 min | 2 min | 2 min | 2 min | 5 min | 1 min | ~13 min | 脚本与链路冒烟 |
| `standard` | 15 min | 30 min | 30 min | 30 min | **4 h** | 15 min | ~6.5 h | 日常机房验收 |
| `qualify` | 30 min | 1 h | 1 h | 1 h | **12 h** | 30 min | ~16.5 h | 上线 / 换件 / 机柜认证 |

- 生产准入建议至少 `standard`；机柜或新 BIOS/ROCm 用 `qualify`。
- 需要 24 h 时把 soak 改为 86400 秒：改 `scripts/mi_gpu_stability.sh` 中 `qualify` 的 `SOAK`，或在 HIP 加载器上单独 `--duration 86400`。
- 多卡并行加压；记录单卡最热点，不要只看平均值。

## 3. 判定标准

分析脚本：`scripts/mi_gpu_analyze.py`，阈值：`configs/thresholds.json`。按 SKU 与风冷/液冷改阈值后再跑正式报告。

### 3.1 通过（PASS）

1. 全程 **UE（不可纠正 ECC）增量为 0**，无 `GPU reset` / `page retirement` / XGMI 断链。
2. junction / edge / mem 温度 **不超过 fail 阈值**（默认 100 / 90 / 95 °C）。
3. 功耗不超过 **当前 power cap 的 +5%**（采样抖动容差）。
4. 空载功耗与温度回到基线同一量级（卸载后 15 min 内，频率不再钉在 boost 异常值）。
5. 100% 段允许因功耗墙或温度墙降频；此时报告里应为 `expected_wall`，而不是无墙降频。
6. 50% / 80% 段平均 `gpu_busy` 落在目标 ±15%（占空比法；RVS 需先标定 `target_stress`）。

### 3.2 警告（WARN）

- junction ≥ 95 °C 但未到 fail。
- CE 速率 ≥ 10/h 且 < 100/h。
- 占用率偏离目标超过容差。
- sclk 跌幅 ≥ 20%，且功耗、温度都未接近墙（意外降频：电流墙、VR、PCIe、xgmi、驱动 bug）。

### 3.3 失败（FAIL）

- UE 增加，或内核日志出现 `amdgpu: GPU reset`、RAS fatal。
- CE ≥ 100/h（可按 HBM 容量改严）。
- 温度或功耗越过 fail / cap。
- 进程 hang、HIP 报错退出、卡消失、采样中断。
- 长稳中频率崩溃后不能随卸载恢复。

CE 不是零容忍，但应对照同 SKU 基线；同一机柜里某张卡 CE 高一个数量级应隔离。

## 4. 环境准备

```bash
# ROCm 用户态
which amd-smi rocm-smi rocminfo hipcc rvs
# 权限：可读 hwmon / dmesg；加压建议 root 或 video/render 组
sudo ./scripts/mi_gpu_check_env.sh
```

确认：

- `amd-smi static --limit` 或 `rocm-smi --showmaxpower` 中的功耗帽是预期值（未被错误拧低）。
- 性能级别为 `auto` 或 `high`：`rocm-smi --showperflevel`。
- RAS 打开：`amd-smi ras` / `rocm-smi --showrasinfo`。
- 固定风扇或液冷流量，避免把风道变化当成 GPU 问题。

## 5. 一键跑台阶 + 长稳

```bash
chmod +x scripts/*.sh
# 冒烟（无 GPU 时仍会写 CSV，分析可能 WARN）
./scripts/mi_gpu_stability.sh --out /tmp/mi-smoke --profile smoke

# 日常验收
sudo ./scripts/mi_gpu_stability.sh --out /var/tmp/mi-std --profile standard --devices all

# 指定 HIP 设备
sudo ./scripts/mi_gpu_stability.sh --out /var/tmp/mi-q --profile qualify --devices 0,1
```

产物目录：

| 文件 | 内容 |
| --- | --- |
| `metrics.csv` | 2 s 级占用、功耗、温度、频率、ECC |
| `smi.log` | 周期性 `amd-smi`/`rocm-smi` 与节流字段 |
| `limits.txt` | 开跑时的功耗墙 / 温度墙 |
| `dmesg_*.log` | 各阶段内核日志快照 |
| `report.txt` / `report.json` | 分阶段 PASS/WARN/FAIL |

单独监控（已有外部加压时）：

```bash
./scripts/mi_gpu_monitor.sh --out /tmp/mi-mon --phase load100 --duration 3600 --interval 2
```

单独加压：

```bash
hipcc -O3 -std=c++17 -o scripts/mi_gpu_load scripts/mi_gpu_load.cpp
./scripts/mi_gpu_load --device 0 --util 50 --duration 1800
```

`--util 0` 为空载等待；`--util 100` 为多 stream FMA 打满。50/80 用 200 ms 周期占空比逼近 `gpu_busy_percent`。

无 `hipcc` 时脚本会尝试 `rvs -c rvs/gst_*.conf`。GST 的 `target_stress`（GFLOPS）必须按卡标定：先 100% 跑 5 min 看平均功耗与占用，再线性缩小写进 `gst_50.conf` / `gst_80.conf`。更贴功耗墙用 `rvs/iet_tdp.conf`（IET `target_power` 单位为瓦）。

## 6. 功耗墙 / 温度墙怎么确认

1. 记录 cap：`power1_cap`、`amd-smi static --limit`。
2. 100% 段若 **功耗贴着 cap** 且 sclk 从峰值回落 → **功耗墙**（合法）。
3. 若 **junction 接近 crit / throttle 标 THERMAL** 且功耗未到 cap → **温度墙**（合法，但机柜散热可能不够）。
4. 若 sclk 大跌而功耗、温度都有余量 → **意外降频**（查 `amd-smi metric --throttle`、VR、PCIe ATS、XGMI、`dmesg`）。
5. 不要用 `--setpoweroverdrive` 在验收中偷偷抬墙；对比测试应先备份再恢复。

手工观察：

```bash
watch -n1 amd-smi monitor
amd-smi metric --throttle
rocm-smi --showpower --showtemp --showclocks --showuse --showmaxpower
```

## 7. ECC / 错误日志

每阶段结束抓 `dmesg`；分析脚本看 CSV 里 CE/UE 计数差。建议同时保存：

```bash
amd-smi ras
rocm-smi --showrasinfo
grep -iE 'amdgpu|ras|xgmi|ecc|gpu reset|page retir' /var/log/kern.log
```

关注：`UE`、`GPU reset`、`failed to initialize`、`XGMI` fatal、`SRAM ECC`、HBM `EDC`。出现 UE 或 reset 直接 FAIL，停机换卡或下架。

## 8. 空载与台阶操作要点

- **空载**：停掉训练/推理，等 10+ min 再取稳态；记下 idle 功耗（MI300X 常见几十瓦级，视驱动与时钟门控而定）。
- **50% / 80%**：优先 HIP `--util`；若改用功耗百分比，把 IET `target_power` 设为 cap×0.5 / 0.8，这测的是功耗台阶而非 busy%。
- **100%**：FMA 内核打满；若只要 TDP 贴墙，用 IET。
- **长稳**：固定 100%（或 IET@TDP），禁止中途改风扇曲线。
- **idle_post**：确认无粘滞高功耗、无风扇狂转、无残留 HIP 进程。

## 9. 结果解读示例

`report.txt` 片段：

```
OVERALL: WARN
== load100  result=PASS
   power_w: min=720.0 avg=748.1 p95=752.0 max=755.0
   sclk_mhz: min=1420.0 avg=1580.0 p95=1700.0 max=1700.0
   [INFO] expected_wall: sclk dropped to 1420 MHz with power wall
== soak  result=WARN
   [WARN] ecc_ce_rate: CE rate 12.0/h (delta=48)
```

贴墙降频 + 低速 CE → 可过验收但要建基线；UE 或 reset → 不能过。

## 10. 目录

```
configs/thresholds.json     # 判定阈值
docs/mi-gpu-thermal-power-stability.md
rvs/gst_50.conf gst_80.conf gst_100.conf iet_tdp.conf
scripts/mi_gpu_check_env.sh
scripts/mi_gpu_common.sh
scripts/mi_gpu_monitor.sh
scripts/mi_gpu_load.cpp
scripts/mi_gpu_stability.sh
scripts/mi_gpu_analyze.py
```
