# ls6-bridge 服务端

万能远程基座：App 主动轮询（poll）上报状态、拉取参数与指令；管理员只在本机
通过 loopback control 端口下发参数/指令、查看状态与日志。

纯 Python 3 标准库，无第三方依赖。**仓库里不含任何真实密码**，固定密码
只以 SHA-256 哈希形式配置在服务器上（占位符见下文，部署时替换）。

## 接口

### 公网（经 nginx HTTPS 代理，仅此两个路径）

| 路径 | 鉴权 | 请求 | 回复 |
|---|---|---|---|
| `POST /ls6/v1/poll` | `Bearer` 固定密码，或 admin 生成的一次性 ticket | `[String: Int]`，如 `{"ack": 3}` | `[String: Int]`，如 `{"id": 4, "op": 5, "value": 1, "paramsVersion": 2}`；整数型 `args` 会平铺进回复，非整数 `args` 只能走 v2 |
| `POST /ls6/v2/poll` | `Bearer` 固定密码（ticket 不可用） | 见下 | 见下 |

公网端口上其它任何路径/方法一律 `404`。鉴权失败 `401`；未配置固定密码时
v2 返回 `503` 并在服务端日志告警；请求体不是合法 JSON 对象或字段类型不对
返回 `400`；请求体超过 256 KiB 返回 `413`。

v2 请求（字段都可省略，省略按默认值）：

```json
{
  "ack": 3,
  "state": {"carplay": "connected"},
  "paramsVersion": 2,
  "params": {"volume": 10},
  "events": [{"type": "boot"}],
  "logTail": ["最近日志行", "..."]
}
```

- `ack`：App 已执行完的指令 id（`0` 表示还没执行过任何指令）。
- `state` / `params`：App 当前状态与已生效参数，仅供 admin 查看。
- `paramsVersion`：App 已生效的参数版本。
- `events`：事件数组（任意 JSON），服务端缓存最近 500 条。
- `logTail`：字符串（按行拆）或字符串数组，缓存最近 500 行。

v2 回复：

```json
{"id": 4, "op": 5, "args": {"value": 1}, "params": {"volume": 10}, "paramsVersion": 2}
```

- 指令队列幂等：队首指令在收到 `ack >= id` 之前，每次 poll 都重复下发同一
  `id`；ack 后才下发下一条。队列为空时回复心跳 `{"id": 0, "op": 0, "args": {}}`
  （`op: 0` 为心跳保留，admin 不能下发）。
- `params` 每次都全量下发，App 在 `paramsVersion` 比本地新时整体应用。

### Admin（仅本机，默认 `127.0.0.1:18765`，简单 HTTP JSON）

Admin 端口强制绑定 loopback（配置成非 loopback 会拒绝启动），且只接受
loopback 来源。**不要**在 nginx 里代理它，也不要开防火墙放行。

```bash
# 状态：最近心跳、App 状态、参数与版本、指令队列
curl -s http://127.0.0.1:18765/admin/status

# 合并参数（版本 +1，下次 poll 下发；值为 null 表示删除该键）
curl -s -X POST http://127.0.0.1:18765/admin/set_params \
  -H 'Content-Type: application/json' \
  -d '{"params": {"volume": 10, "label": "a"}}'

# 下发指令（id 单调递增，ack 前重复下发）
curl -s -X POST http://127.0.0.1:18765/admin/action \
  -H 'Content-Type: application/json' \
  -d '{"op": 5, "args": {"value": 1}}'

# 最近 events / logTail 缓存
curl -s http://127.0.0.1:18765/admin/log

# 生成 v1 一次性临时码（32 位十六进制，单次使用，默认 300 秒过期）
curl -s -X POST http://127.0.0.1:18765/admin/ticket \
  -H 'Content-Type: application/json' -d '{"ttl_seconds": 300}'

# 清空参数（版本 +1，App 下次 poll 收到空 params 后清除）
curl -s -X POST http://127.0.0.1:18765/admin/reset_params
```

## 环境变量

| 变量 | 默认 | 说明 |
|---|---|---|
| `LS6_BRIDGE_HOST` | `127.0.0.1` | 公网 poll 监听地址（放 nginx 后面时保持 loopback） |
| `LS6_BRIDGE_PORT` | `18764` | 公网 poll 监听端口 |
| `LS6_BRIDGE_ADMIN_HOST` | `127.0.0.1` | admin 监听地址，必须是 loopback |
| `LS6_BRIDGE_ADMIN_PORT` | `18765` | admin 监听端口 |
| `LS6_BRIDGE_PASSWORD_SHA256` | 未设置 | 固定密码的 SHA-256 十六进制哈希 |
| `LS6_BRIDGE_PASSWORD_FILE` | 未设置 | 含哈希的文件路径（权限应为 `600`；与上项同时设置时以文件为准，每次校验都重读，可轮换密码不重启） |
| `LS6_BRIDGE_STATE_FILE` | 未设置 | 状态 JSON 文件路径；设置后参数、参数版本、指令队列与 id 计数重启保留（文件自动以 `600` 原子写入） |
| `LS6_BRIDGE_TICKET_TTL_SECONDS` | `300` | ticket 默认有效期 |
| `LS6_BRIDGE_LOG_LEVEL` | `INFO` | 日志级别 |

校验用 `hmac.compare_digest` 比较 `sha256(提交的密码)` 与配置的哈希；
哈希本身不能当密码用。

## 生成密码哈希（占位符，部署时替换）

不要把真实密码写进仓库、systemd unit 的明文字段或 shell 历史。用交互式
读入生成哈希文件：

```bash
sudo install -d -m 700 -o ls6bridge -g ls6bridge /etc/ls6-bridge
read -rsp 'New bridge password: ' PW; echo
printf '%s' "$PW" | sha256sum | cut -d' ' -f1 | \
  sudo -u ls6bridge tee /etc/ls6-bridge/password.sha256 >/dev/null
unset PW
sudo chmod 600 /etc/ls6-bridge/password.sha256
sudo chown ls6bridge:ls6bridge /etc/ls6-bridge/password.sha256
```

（等价的一次性写法是 `printf '%s' 'REPLACE_WITH_YOUR_PASSWORD' | sha256sum`，
但真实密码会进 shell 历史，不推荐。）

## 部署

```bash
sudo useradd --system --home /var/lib/ls6-bridge --shell /usr/sbin/nologin ls6bridge
sudo install -d -m 755 /opt/ls6-bridge
sudo install -m 644 bridge.py /opt/ls6-bridge/bridge.py
sudo install -d -m 700 -o ls6bridge -g ls6bridge /var/lib/ls6-bridge
```

systemd unit `/etc/systemd/system/ls6-bridge.service`：

```ini
[Unit]
Description=LS6 bridge (poll server)
After=network.target

[Service]
User=ls6bridge
Group=ls6bridge
ExecStart=/usr/bin/python3 /opt/ls6-bridge/bridge.py
Environment=LS6_BRIDGE_HOST=127.0.0.1
Environment=LS6_BRIDGE_PORT=18764
Environment=LS6_BRIDGE_ADMIN_HOST=127.0.0.1
Environment=LS6_BRIDGE_ADMIN_PORT=18765
Environment=LS6_BRIDGE_PASSWORD_FILE=/etc/ls6-bridge/password.sha256
Environment=LS6_BRIDGE_STATE_FILE=/var/lib/ls6-bridge/state.json
Restart=on-failure
RestartSec=2
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=/var/lib/ls6-bridge

[Install]
WantedBy=multi-user.target
```

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now ls6-bridge
curl -s http://127.0.0.1:18765/admin/status   # passwordConfigured 应为 true
```

nginx 只代理两个 poll 路径（精确匹配），其余路径保持默认 404；
admin 端口 18765 绝不出现在 nginx 配置里：

```nginx
# 放在已有的 HTTPS server {} 块内
location = /ls6/v1/poll {
    limit_except POST { deny all; }
    client_max_body_size 256k;
    proxy_pass http://127.0.0.1:18764;
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-For $remote_addr;
}

location = /ls6/v2/poll {
    limit_except POST { deny all; }
    client_max_body_size 256k;
    proxy_pass http://127.0.0.1:18764;
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-For $remote_addr;
}
```

固定密码走 `Authorization: Bearer ...`，必须只经 HTTPS 传输；
密码请用高熵随机串，不要与其它服务复用。

## 本地测试

```bash
cd server/ls6-bridge
python3 -m unittest test_bridge -v
```

覆盖：密码校验（含未配置时 v2 拒绝、密码文件）、v1/v2 poll、ticket 单次
使用、`set_params` 合并/删除/下发、`reset_params`、指令幂等与 ack 推进、
admin 本机命令与非 loopback 拒绝绑定、公网/admin 未知路径 404、状态文件
持久化（参数/版本/队列/id 重启保留）。
