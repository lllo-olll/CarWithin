# LS6 万能远程基座协议（分支 ls6-remote-agent）

目标：调参数/换方案不再重打包 IPA。用户在建链页点「远程」一键连接
（固定密码首次输入存 iOS 钥匙串），Agent 远程扫描、选车、建链、切模式、
下发任意参数、清信任、拉脱敏日志、停止。本地点横幅/远程行、切后台
（未取网络参数时）立即停止；横幅常驻提示远程控制中。

## 鉴权

固定密码：App 请求头 `Authorization: Bearer <固定密码>`。
服务端只存密码 SHA-256 哈希（环境变量 `LS6_BRIDGE_PASSWORD_SHA256` 或
600 权限文件 `LS6_BRIDGE_PASSWORD_FILE`），仓库与文档只写占位符
`<FIXED_PASSWORD>`，真实密码由部署方另行配置，绝不进仓库。
v1 临时 ticket 机制保留兼容（admin 生成，32 位，限时）。

## 端点

- `POST https://jingtao.duckdns.org/ls6/v2/poll`（App ↔ 服务端，固定密码）
- `POST https://jingtao.duckdns.org/ls6/v1/poll`（兼容旧版，`[String:Int]`）
- admin 仅本机（127.0.0.1 control 端口，见 `server/ls6-bridge/README.md`）：
  `status` / `set_params` / `action` / `log` / `ticket` / `reset_params`。
- 公网其余路径一律 404；nginx 只代理两个 poll 路径。

## v2 请求（手机 → 服务端）

```json
{
  "ack": 12,
  "state": {"state":1,"ble":2,"devices":1,"rssi":-55,"mode":3,"round":2,
            "net":0,"kind":1002,"diag":40,"paramsVersion":5,"maxRounds":6,
            "elapsed":3200,"error":-1,"candidateAgeMs":1200},
  "paramsVersion": 5,
  "params": {"mode":3,"subscribeMs":-1},
  "events": ["脱敏事件摘要…"],
  "logTail": ["脱敏日志尾部…"]
}
```

`candidateAgeMs` 为最新发现候选距今毫秒（无候选 -1），供 Agent 判断
新鲜度。op1 自动选用最新发现候选（Agent op4 锁定且仍有效时优先）；
无候选时自动扫描、发现即连（一键到底，25 秒未发现放弃）。

只回传元数据：不含连接码、SSID、Wi-Fi 口令、密钥、身份文件；
日志尾部抹掉 IPv4 末段与 6 位数字串。

## v2 回复（服务端 → 手机）

```json
{"id":13,"op":8,"args":{"params":{"mode":4,"subscribeMs":500}},
 "params":{"mode":4},"paramsVersion":6,"pc":1,"progress":0,"total":0}
```

`id` 单调递增，手机对 `id <= ack` 的指令不重复执行（幂等）。
参数下发独立于指令：`paramsVersion` 大于手机已应用版本即合并应用，
下一次回传带新版本与全量已应用参数（含未知键原样保存）。

## 动作 op

| op | 语义 | args |
|---|---|---|
| 0 | 心跳 | — |
| 1 | 发起一轮 BLE 建链 | kind=1001/1002，delay=-1…5000 |
| 2 | 停止整个远程会话 | — |
| 3 | 扫描开关 | kind 0=停 1=开始 |
| 4 | 选择候选车机 | index，缺省最强信号 |
| 5 | 切换 BLE 模式 | mode=1…6 |
| 6 | 诊断摘要 | — |
| 7 | 停止当前轮次，保留会话 | — |
| 8 | 应用参数 | params 字典 |
| 9 | 清除配对信任 | — |
| 10 | 拉日志尾部 | — |
| 11 | 重置参数为默认 | — |
| 12 | 步进推进下一步 | — |
| 13 | 刷新状态（立即回传完整状态+日志尾部） | — |
| 14 | 重试当前阶段 | — |
| 15 | 跳过当前阶段（能跳的） | — |
| 16 | 重新扫描刷新候选 | — |

admin 命名动作：`{"op":"advance"|"refresh"|"retry"|"skip"|"rescan"}` 等价 op 12–16。

## 步进模式 stepMode

参数 `stepMode`（bool，默认 false）远程开启。开启后阶段边界暂停等 Agent 指令，
不自动推进。状态回传信封增加 `step` 对象：`stepMode/stage/stageName/paused/
nextAction/stageAgeMs`；state 整数表同步 `stepMode/stepStage/stepPaused/stageAgeMs`。
阶段：0 idle、1 scan、2 ble（连接/写请求/订阅/等回复）、3 wifi、4 auth、
5 negotiating、6 playing、7 done。
真暂停边界：发起 BLE 建链轮次前（op1 排队，op12 开始）、取得网络参数后
加入 Wi-Fi 前（op12 加入、op14 重试加入、op15 按已手动加入跳过）。
认证/协商在协议库与主界面内，无真暂停：op13 刷新、op7 停轮后重开。

未知 op 只确认不执行。

## 界面、卡顿与快速确认

- 界面只显示「开始」与稳定状态文案：横幅/状态行不随轮询刷新闪烁，
  只在阶段/链路类别/卡顿变化时更新，不显示秒数计数。远程模式下
  模式与扫描入口隐藏，Agent 自动选模式/扫描/选车；唯一需用户输入
  的是连接码弹窗。
- 卡顿：某阶段停留超过 stuckThresholdSec（默认 10s）无进展时，
  App 本地显示稳定提醒（卡在哪、可能需要手动操作什么，如刷新车机
  页面/手动加入热点/重启 App），同一卡点只提醒一次；状态信封增加
  `stuck` 对象（stage/ageMs/suggestion），state 整数表同步
  `stuck/stuckAgeMs/phaseAgeMs`，服务端 admin status 返回 `stuck`。
- 快速确认：跑不通快速退出本轮并自动重试（autoRetry 默认开，
  间隔 retryIntervalMs 默认 1s，最多 maxRounds 默认 12 轮），
  不一轮耗 30–100s。分段默认：BLE 连接 8s、等回复 10s、
  整轮 BLE 引导 12s（LS6 回复约 2.6s，余量充足）、Wi-Fi 取址
  20s（交接约 12s，不误杀正常流程）。步进模式下不自动重试。

## 参数清单（已知键，未知键保存并回传）

| 键 | 类型/范围 | 默认 | 生效通道 |
|---|---|---|---|
| mode | int 1–6 | 3 | 建链页模式，整套同步下表参数 |
| subscribeMs | int -1…5000 | 模式默认 | LS6.json；Agent 显式下发才覆盖模式默认，null 删除显式值恢复默认 |
| keepWaitingOnError10 | bool | 模式默认 | LS6.json；显式优先，null 恢复默认 |

六模式（V9 定义，op5/set_params 切模式整套同步，连接轮日志打印
实际生效的模式+顺序+subscribeMs+来源）：

| 模式 | 顺序 | requestKind | subscribeMs 默认 | keepWaitingOnError10 默认 |
|---|---|---|---|---|
| 1 先订阅·热点 | 先订阅再写 | 1002 | 0 | false |
| 2 先订阅·直连 | 先订阅再写 | 1001 | 0 | false |
| 3 先请求·热点 | 先写后立即订阅 | 1002 | 0 | true |
| 4 先请求·直连 | 先写后立即订阅 | 1001 | 0 | true |
| 5 配置实验·热点 | 先写后按 subscribeMs | 1002 | -1（不订阅） | true |
| 6 配置实验·直连 | 先写后按 subscribeMs | 1001 | -1（不订阅） | true |
| bootstrapTimeoutSec | int 5–60 | 12 | LS6.json timeoutSeconds（整轮 BLE 引导） |
| bleConnectTimeoutSec | int 3–30 | 8 | LS6.json（BLE 连接快速失败） |
| replyTimeoutSec | int 3–30 | 10 | LS6.json（等写响应/回复/订阅） |
| wifiJoinTimeoutSec | int 10–60 | 20 | Wi-Fi 取址（交接约 12s，保留余量） |
| autoRetry | bool | true | 本轮失败后自动快速重试下一轮 |
| retryIntervalMs | int 200–10000 | 1000 | 自动重试间隔（每轮重试前重新扫描刷新候选，扫描计入节奏） |
| candidateMaxAgeSec | int 3–60 | 15 | 候选最大年龄，超龄先扫描刷新再连 |
| stuckThresholdSec | int 5–60 | 10 | 卡顿判定阈值 |
| requestKind | int 1001/1002 | 模式默认 | 下一轮建链；显式优先，null 恢复默认 |
| comparisonDelayMs | int -1…5000 | -1 | 建链 delay |
| stepMode | bool | false | 步进模式阶段暂停 |
| askPin | bool | false | UserDefaults ls6AskPin |
| negotiationTimeoutSec | int 5–120 | 30 | env LS6_NEG_TIMEOUT_SECS（Rust） |
| dialEnabled | bool | true | env LS6_DIAL_ENABLED（Rust） |
| dialDelaySec | int 0–30 | 3 | env LS6_DIAL_DELAY_SECS（Rust） |
| canvasWidth/Height/Fps | int | 1280/640/30 | CarPlay 画布 |
| audioEnabled | bool | false | 参数仓（见未接入说明） |
| logVerbose | int 0–2 | 1 | env LS6_LOG_VERBOSE |
| sessionLimitSec | int 60–3600（硬上限） | 1200 | 远程会话 |
| maxRounds | int 1–20（硬上限） | 12 | 建链轮次（快速多轮撞） |
| pollIntervalMs | int 500–5000 | 1000 | 轮询节奏 |

参数持久化在手机 UserDefaults，重启保留；`reset_params`/op11 恢复默认。

## 未接入项

- audioEnabled：CarLink 音频路径当前写死关闭，参数已入仓，接入需改
  CarLinkVehicle 音频宣告，下一版处理。
- BLE 逐回调计时（sent/write/sub/first）未填充，状态以阶段/轮次/耗时为主。

## 部署

服务端代码在 `server/ls6-bridge/`，部署步骤见其 README（systemd、
nginx 只代理 poll、密码哈希占位符、admin 本机用法）。App 产物
`LS6-Remote-unsigned-<os>`，仅 ls6-remote-agent 分支触发打包。
