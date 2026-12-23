# 充电控制 (charge_limit) v2.5 —— 澎湃充控风格

适用于天玑 8100（MT6895 / REDMI K50，Android 17，KernelSU）的充电控制模块，替代原本只能锁 80% 的“自动旁路供电”。
控制界面参考 澎湃充控 HyperPower 1.2.0（状态 / 控制 / 日志 / 更多 四个页面，Miuix 风格）。

## 功能

| 功能 | 说明 | 本机 |
|---|---|---|
| 充电上限 0–100% \| 到上限停充：`auto` 先写 `current_cmd = 0 1`（旁路式，电池零电流、充电器直供）；若检测到仍在充电（大电流或电量反涨 ≥2%）自动升级 `input_suspend = 1` 硬切输入。回落到 上限−迟滞 恢复 \| ✅ \|
| 充电功率上限 | 3–100W（100=不限），换算电流写 `constant_charge_current` | ✅ |
| 温度闭环降速 | 开始降速温度 35–48℃、恢复温度、降速温区 0.5–5.0℃、降到最低功率 | ✅ |
| 四模式 | 保守 conservative / 官方 official / 极速 turbo / 自定义 custom | ✅ |
| 夜间模式 | 时段内自动切到指定模式，结束后恢复 | ✅ |
| 满充校准 | 每 N 天（7–90）自动充满到 100% 校准一次，或“立即满充一次” | ✅ |
| 轮询间隔可调 | 守护进程主循环间隔 1–60 秒（默认 3 秒），WebUI「控制 → 守护进程 → 轮询间隔」滑块调节，保存后下一轮即生效 | ✅ |
| 充电历史 | 每次插电自动记一次：开始/时长、电量起止、Wh、平均 W、峰值 ℃、采样点数；展开看温度/功率双曲线（按住看那一刻读数）；统计 记录次数/累计 Wh/历史最高 ℃；保留最近 60 次 | ✅ |
| 最近事件 | 类型徽章（状态/配置/交回官方/附加/错误/运行）、人性化文案、相对时间，默认 10 条可展开 | ✅ |
| 反馈问题 | 调试模式开关（每拍决策写入 debug.log，2 MB 上限丢最旧一半）、导出诊断报告到「下载」目录 | ✅ |
| 危险操作 | 清空全部记录（日志/充电历史/调试日志；保留设置与正在记录的这一次） | ✅ |
| SOC 上限 / 电量同步 / PPS 解锁 | 本机没有对应节点（HyperPower 在本机同样显示不可用） | ❌ |

## 原理与节点

- 停充：`/proc/mtk_battery_cmd/current_cmd` —— `0 1` 停充（USB 直供），`0 0` 恢复
- 限流：`/sys/class/power_supply/battery/constant_charge_current`（µA，原值 22000000，下限 700000）
- 温度：`/sys/class/power_supply/battery/temp`（0.1℃）
- 守护进程每 `POLL_SEC` 秒（默认 3 秒，1–60 可调）读一次配置与状态，配置改动即时生效（WebUI 保存后会 touch `recheck`）；停充/恢复那次确认各有 1 秒 sleep，所以状态切换那一拍约多 1–2 秒

### 模式参数（内置，不可调）

| 模式 | 功率上限 | 开始降速 | 恢复温度 | 温区 | 最低功率 |
|---|---|---|---|---|---|
| 保守 conservative | 12W | 38.0℃ | 36.0℃ | 2.0℃ | 3W |
| 官方 official | 不限流、不控温（充电上限仍生效） | — | — | — | — |
| 极速 turbo | 不限 | 44.0℃ | 42.0℃ | 1.5℃ | 10W |
| 自定义 custom | CUSTOM_POWER | CUSTOM_TIGHTEN | CUSTOM_RELAX | CUSTOM_SPAN10/10 | CUSTOM_MIN_POWER |

## 配置 `/data/adb/charge_limit/config.conf`

```
ENABLED=1              # 总开关
LIMIT=80               # 充电上限 0-100（100=不限）
HYSTERESIS=3           # 恢复迟滞 %
MODE=custom            # conservative | official | turbo | custom
CUSTOM_POWER=100       # 自定义：功率上限 W（3-100，100=不限）
CUSTOM_TIGHTEN=43      # 自定义：开始降速温度 ℃
CUSTOM_RELAX=41        # 自定义：恢复满速温度 ℃
CUSTOM_SPAN10=20       # 自定义：降速温区 ×10（20 = 2.0℃）
CUSTOM_MIN_POWER=3     # 自定义：降到最低功率 W
NIGHT_ENABLED=0        # 夜间模式
NIGHT_START=23:00
NIGHT_END=07:00
NIGHT_MODE=conservative
FULL_ENABLED=1         # 满充校准
FULL_INTERVAL_DAYS=30
FULL_LAST=0            # 上次满充时间戳（首次运行自动填入）
FULL_ACTIVE=0          # 1=正在满充校准
DEBUG=0                # 调试模式：1=每拍决策写入 debug.log
POLL_SEC=3             # 守护进程轮询间隔（秒，1-60）
```

改完保存即可，守护进程最多等一轮（POLL_SEC 秒）自动读取，无需重启。也可以用 KernelSU 管理器 → 模块 → 充电控制 → 打开 WebUI 界面调节（控制页最下方「守护进程 → 轮询间隔」）。

## 文件

- `module.prop`、`service.sh`、`charge_limit.sh`（守护进程）、`webui.sh`（WebUI 后端）、`webroot/index.html`、`webroot/theme.css`、`uninstall.sh`

## 日志与状态

- 日志：`/data/adb/charge_limit/charge_limit.log`（最近事件来源，256 KB 轮转；WebUI 改设置也会记一条 `config: KEY=VAL`）
- 充电历史：`/data/adb/charge_limit/sessions.tsv`（每行一次：`start|end|soc0|soc1|电量mWh|平均功率0.1W|峰值0.1℃|点数`，最多 60 行）
- 曲线采样：`/data/adb/charge_limit/sessions/<start>.tsv`，正在记录的那次是 `sessions/cur.tsv`（每 10 秒一个点 `时间 电量 温度0.1℃ 功率0.1W`）
- 调试日志：`/data/adb/charge_limit/debug.log`（仅 DEBUG=1 时写入，2 MB 上限）
- 诊断报告：WebUI「导出诊断日志」→ `/sdcard/Download/charge_limit_diag_<时间>.txt`（写不进去时落到 `/data/adb/charge_limit/diag_<时间>.txt`）
- 状态：`/data/adb/charge_limit/state`（`1` 已停充 / `0` 未停充）、`effmode`（当前生效模式）

## WebUI 后端命令（`sh webui.sh ...`）

`status` 单行 KV · `set KEY VALUE` · `log`（最近 120 行） · `sessions`（当前记录 + 历史，`||` 分隔） · `session <start>`（采样点 `t,soc,temp,p;`） · `export`（导出诊断报告，输出路径） · `clear`（清空记录，保留设置与 cur.tsv）

## 注意

- 不要与“自动旁路供电 (bypass_charger)”等其它充电控制模块同时启用（bp 模块已停用：`/data/adb/modules/bypass_charger/disable`）。
- 卸载时 `uninstall.sh` 会停止守护进程、恢复充电、还原电流上限并清理配置目录。
- 官方模式下模块不碰电流节点（系统自己管理），但充电上限/迟滞仍然生效。
- 限流被释放（官方模式 / 关闭 / 拔电）时只会把节点还原一次，之后不再干预系统自身的动态限流。
## 变更记录

### v2.5 (2026-12-23)
- 修复「到 60% 上限后仍一路充到 100%」：新增停充方式 `STOP_METHOD = auto | cmd | suspend | both`（WebUI「控制 → 守护进程 → 停充方式」）。`auto` 先走旁路式 `current_cmd=0 1`；若随后 2 拍电池仍在充电（`current_now <= -200mA`）或电量比停充时反涨 ≥2%，自动升级为 `input_suspend=1` 硬切输入并写日志。
  实测依据：12-23 10:30 在 60% 停充成功，但低电量快充（充电泵 cp_master/cp_slave 在线）时 `current_cmd` 会被系统绕过，11:30 已到 100%。
- 修复「停止状态被反复清除」：拔线判定改为 online + VBUS 电压双条件，并要求连续 3 拍才记日志；不再无条件写 `0 0` 清停止状态。原来一次信号抖动就是 `unplugged -> clear stop state`，形成 停-清-充-停 抖动。
- 修复「自己挂起输入被误判成拔线」：`input_suspend=1` 会把 `usb/online` 打成 0，现用 VBUS 电压（≥3.5V）兜底判定充电器仍接着。
- 重新插上且未到上限时恢复充电（旧逻辑靠拔线清状态实现，现改为显式 `replugged` 判定）。
- WebUI 增加「停充方式」选择与当前值显示；状态接口新增 `STOP_METHOD`、`SUSPENDED`。
- 说明：硬切输入时手机会用电池供电，电量缓慢下降，`battery/status` 正确显示 Discharging；旁路式停充时系统状态位可能仍显示 Charging（内核行为，非模块失效）。