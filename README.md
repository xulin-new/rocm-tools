# rocm-tools

ROCm / AMD Instinct 使用文档与现场脚本。

## MI GPU 温度、功耗、稳定性

空载 → 50% → 80% → 100% → 长稳 → 卸载空载，采样温度、功耗、频率、功耗墙/温度墙、降频原因、ECC。

- 文档：[docs/mi-gpu-thermal-power-stability.md](docs/mi-gpu-thermal-power-stability.md)（时长、判定标准、墙的判别）
- 一键测试：`./scripts/mi_gpu_stability.sh --out /tmp/mi-run --profile smoke|standard|qualify`
- 环境检查：`./scripts/mi_gpu_check_env.sh`
- 分析：`python3 scripts/mi_gpu_analyze.py --csv <metrics.csv> --thresholds configs/thresholds.json`
