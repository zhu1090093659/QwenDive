# QwenDive macOS 客户端 + local1 Strata 网关部署说明

## 1. 架构

```
macOS 客户端 (QwenDive.app)
  |-- WSS wss://192.168.31.50:8151/ws/skydive-native (自签 TLS, 上行二进制 0x01 关键帧 + JSON 控制/事件)
  v
local1 QwenDive Gateway (systemd user: qwendive-gateway.service, 0 GPU, Python 3.12)
  |-- HTTP http://127.0.0.1:8080/v1/chat/completions (Bearer 鉴权, trust_env=False 绕过本机代理)
  v
local1 Strata 推理服务 (model: qwen4-35b-a3b-ud-iq4_xs, context 262144)
```

- 大脑推理由 Strata 本地模型承担；网关只负责会话状态机、多步规划、敏感操作审批门禁与事件转发。
- macOS 客户端在 `config` 消息携带 `"platform": "macos"`（`win_ctx.platform` 也会自动标记），网关据此选用 macOS 系统提示词（Safari/访达/备忘录等应用名、`cmd`/`option` 修饰键、`/bin/zsh` 后台命令、`dy < 0` 向下滚动、`clear` 使用 `cmd+a`）。
- 默认仍是 Windows 语义（`client_platform = "windows"`），原 Windows 客户端（`client/`）行为不变。

## 2. local1 目录与密钥文件

- 部署目录：`/home/zcl/apps/qwendive`
- Python 虚拟环境：`/home/zcl/apps/qwendive/.venv`（Python 3.12 + PyAV + FastAPI + httpx + websockets + Pillow）
- 自签证书：`/home/zcl/apps/qwendive/certs/key.pem` 与 `cert.pem`
- 环境文件：`/home/zcl/apps/qwendive/.env`（权限必须为 `600`，不进 Git）：

```dotenv
QWENDIVE_VLLM_API_KEY=<从 ~/.config/qwendive/.env 获取真实 key 后填入>
QWENDIVE_TOKEN=<在 local1 执行 python3 -c "import secrets;print(secrets.token_urlsafe(24))" 生成>
QWENDIVE_VLLM_URL=http://127.0.0.1:8080/v1
QWENDIVE_VLLM_MODEL=qwen4-35b-a3b-ud-iq4_xs
QWENDIVE_CPU_GATEWAY=1
```

查看实际 token / key（仅在 local1 本机执行，不要外传）：

```bash
grep '^QWENDIVE_TOKEN=' /home/zcl/apps/qwendive/.env
```

可选环境变量：
- `STRATA_API_KEY`：当 `QWENDIVE_VLLM_API_KEY` 为空时作为 Bearer key 回退读取。
- `QWENDIVE_VLLM_TRUST_ENV=1`：显式允许 VLM 请求使用 `HTTP_PROXY`/`HTTPS_PROXY`；默认 `0`（不读代理环境变量，防止本机代理截获 Strata 请求）。

## 3. systemd 用户服务与日志管理（在 local1 执行）

unit 文件：`~/.config/systemd/user/qwendive-gateway.service`

```bash
# 状态 / 启停 / 重载
systemctl --user status qwendive-gateway.service --no-pager
systemctl --user restart qwendive-gateway.service
systemctl --user stop qwendive-gateway.service
systemctl --user start qwendive-gateway.service
systemctl --user is-active qwendive-gateway.service

# 实时日志与历史日志
journalctl --user -u qwendive-gateway.service -f
journalctl --user -u qwendive-gateway.service --since "10 min ago" --no-pager

# 监听端口与健康检查（健康检查会请求 Strata /v1/models 验证 Bearer 鉴权链路）
ss -tln | grep 8151
curl -sk https://127.0.0.1:8151/api/health

# 更新代码后同步并重启
rsync -az --exclude '__pycache__' --exclude '.venv' server/ local1:/home/zcl/apps/qwendive/server/
ssh local1 'systemctl --user restart qwendive-gateway.service'
```

也可以使用脚本手动启动（前台调试用，启动前需先在 `.env` 配好两个密钥）：

```bash
QWENDIVE_ENV_FILE=/home/zcl/apps/qwendive/.env /home/zcl/apps/qwendive/server/scripts/start_gateway_strata.sh
```

注意：Strata 服务（`strata-qwen4-abl.service`）由独立流程管理，不要在本网关停启或修改其配置。

## 4. macOS 客户端配置

编辑 Mac 上 `~/.qwendive/config.json`：

```json
{
  "server_url": "wss://192.168.31.50:8151/ws/skydive-native",
  "token": "<从 local1 /home/zcl/apps/qwendive/.env 的 QWENDIVE_TOKEN 获取>",
  "safety_mode": "smart",
  "listen_mode": "smart",
  "annotate_only": false,
  "cert_fingerprint_sha256": "<openssl x509 -in cert.pem -noout -fingerprint -sha256 去掉冒号的小写值，可留空>"
}
```

权限建议设为 `chmod 600 ~/.qwendive/config.json`。客户端连接后会自动发送 `platform: "macos"` 与 `tts_engine: "client_sapi"`（在 Mac 本地朗读 `speak_text`）。

## 5. 测试与冒烟（在 local1 venv 中执行）

```bash
cd /home/zcl/apps/qwendive
./.venv/bin/python -m unittest tests.test_server_macos -v
./.venv/bin/python -m unittest tests.test_workflow -v
./.venv/bin/python tests/smoke_gateway_e2e.py
```

`smoke_gateway_e2e.py` 会自动读取 `.env` 中的 `QWENDIVE_TOKEN`，连接 `wss://127.0.0.1:8151/ws/skydive-native`，模拟一张带「确定」按钮的 macOS 桌面截图，依次验证「点击画面中间的确定按钮」动作规划链路与「讲解当前画面」视觉问答链路，并检查 systemd journal 中无 `Traceback`。

## local1 防火墙（ufw）放行说明

网关监听 8151/tcp。若 local1 开启 ufw，需放行来源受限规则（与 Strata 8080 配置风格一致），否则同局域网 Mac 连接会超时（本机 127.0.0.1 自测正常但外部超时）：

```bash
sudo ufw allow from 192.168.31.0/24 to any port 8151 proto tcp comment "QwenDive gateway LAN"
sudo ufw allow from 100.64.0.0/10 to any port 8151 proto tcp comment "QwenDive gateway Tailscale"
```

本次部署已添加以上两条规则，并已从 Mac 实测 `https://192.168.31.50:8151/api/health` 返回 `vlm_ok: true`。

## 全双工流式规划开关（QWENDIVE_STREAM_PLAN）

网关对 Mac 平台默认开启流式紧凑 JSON 规划（`QWENDIVE_STREAM_PLAN` 默认 `1`）：不传 `response_format`，用增量括号配对在首个 JSON 对象闭合时立即返回并断流取消后续生成；失败自动回退一次 `json_schema`。同时网关支持客户端上行 `{"type":"local_partial","text":"..."}` 实现 partial 急停（`partial_stop`）与规划期软抢占（`preempt_partial`）。

回退原 `json_schema` 规划：在 `/home/zcl/apps/qwendive/.env` 中追加 `QWENDIVE_STREAM_PLAN=0`，然后执行 `systemctl --user restart qwendive-gateway.service`（不影响 Strata 服务）。
