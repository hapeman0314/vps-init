# VPS-Init（新 VPS 一键初始化 + PasarGuard Node 自动接入）

面向 Debian / Ubuntu（推荐 Debian 13）新 VPS 的两步自动化配置工具集：

1. **第一步（可选）**：将新 KVM VPS DD 重装为纯净 **Debian 13 (Trixie)**，并直接注入本机 SSH 公钥。
2. **第二步（核心）**：系统软件包升级、SSH 安全加固、UFW 防火墙、BBR 与 TCP 调优、启动 `pasarguard/node`，并自动调用 PasarGuard Panel API 注册 **Node（节点）** 与 **Host（主机）**。

---

## 目录结构

| 文件 | 作用 |
| :--- | :--- |
| `dd-debian13.ps1` | Windows 第一步脚本：基于 `bin456789/reinstall` DD 重装纯净 Debian 13，注入本机公钥并等待上线 |
| `deploy-vps.ps1` | Windows 第二步脚本：自动上传本机公钥与 `vps-init.sh` 到新 VPS 执行、清理临时凭据、实测私钥登录并可选写入 `~/.ssh/config` |
| `vps-init.sh` | 运行在 VPS 本机的 Bash 初始化脚本（也可直接上传到 Linux 单独执行） |
| `vps-init.env.example` | 可复用的配置模板（复制为 `vps-init.env` 使用，已在 `.gitignore` 中忽略） |

---

## 前置准备

1. **本机已有 SSH 密钥对**（默认自动查找 `~/.ssh/id_ed25519.pub` / `id_rsa.pub` / `id_ecdsa.pub`）：
   ```powershell
   ssh-keygen -t ed25519
   ```
2. **准备本地配置 `vps-init.env`**（已被 `.gitignore` 忽略，不会提交到 Git）：
   ```powershell
   cd vps-init
   Copy-Item vps-init.env.example vps-init.env
   ```
   编辑 `vps-init.env`，填入你的 `USERNAME`、`SSH_PORT`、`PANEL_URL`、`PANEL_IP`（以及可选的 `PANEL_PASS`；若 `PANEL_PASS` 留空，`deploy-vps.ps1` 运行时会以隐藏输入方式安全提示输入）。
3. **DNS 与云厂商外层安全组**：
   - 如需给节点绑定域名，建议先在 DNS 解析好 A 记录（如 `jp1.example.com -> 新VPS IP`）；
   - 如云厂商带有控制台安全组（AWS / Oracle / GCP / 阿里云 / 腾讯云等），需在控制台提前放行：
     - 新 SSH 端口（例如 `2222/tcp`）
     - 代理入站端口（默认 `443/tcp`、`443/udp`）
     - PasarGuard 面板公网 IP 访问节点的 `62050/tcp`（及 `62051/tcp`）

---

## 快速使用（两步法）

### 第一步：DD 重装纯净 Debian 13（可选）

> 若 VPS 本身已是干净的 Debian 12/13 镜像，可直接跳过此步进入第二步。
> **警告**：DD 会清空整块磁盘，且不支持 OpenVZ / LXC 容器（脚本会自动拦截容器环境）。

```powershell
cd vps-init
.\dd-debian13.ps1 -HostIp 198.51.100.10
```

脚本会：
- 检测虚拟化类型并要求输入 `YES` 确认；
- 自动把本机公钥通过 `--ssh-key` 注入 Debian 13 的 `root`；
- 自动清理本机 `~/.ssh/known_hosts` 中该 IP 的旧指纹；
- 轮询等待 Debian 13 重装完成并上线（约 5–10 分钟，也可加 `-NoWait` 跳过等待并在云面板 VNC 观察进度）。

### 第二步：一键初始化并接入 PasarGuard

```powershell
.\deploy-vps.ps1 -HostIp 198.51.100.10 -NodeName "JP-Tokyo-01" -NodeDomain "jp1.example.com" -SshAlias jp1
```

若暂未绑定域名，省略 `-NodeDomain` 即可（Host 地址自动回退为节点 IP）：

```powershell
.\deploy-vps.ps1 -HostIp 198.51.100.10 -NodeName "JP-Tokyo-01" -SshAlias jp1
```

---

## `vps-init.sh` 执行内容明细

1. **系统更新与基础环境**：
   - 执行非交互式 `apt-get update && apt-get full-upgrade && apt-get autoremove`；
   - 安装 `curl`、`jq`、`openssl`、`sudo`、`ufw`、`openssh-server`、`systemd-timesyncd` 并启用 NTP 校时；
   - 提高 `nofile` 限制至 `1048576`；若内存 ≤ 2GB 且无 Swap，自动创建 `1024MB` `/swapfile`（`vm.swappiness=10`）。
2. **用户与公钥**：
   - 创建运维用户（默认 `ops`，可在 `vps-init.env` 自定义）并配置 `/etc/sudoers.d/90-<user>` 免密 `sudo`（经 `visudo -cf` 校验）；
   - 写入并校验 `authorized_keys`（强安全闸门：无有效公钥则拒绝关闭密码/root 登录）。
3. **UFW 防火墙**（在重启 `sshd` 之前启用）：
   - 默认拒绝入站、放行出站；
   - 放行新 SSH 端口（默认 `2222/tcp`）与代理入站端口（默认 `443/tcp`、`443/udp`）；
   - `62050/tcp` 与 `62051/tcp` **仅允许 `PANEL_IP` 访问**。
4. **SSH 加固（防厂商默认配置覆盖）**：
   - 注释 `/etc/ssh/sshd_config` 与其他 `/etc/ssh/sshd_config.d/*.conf`（如 `40-billing.conf`、`50-cloud-init.conf`）中的冲突项；
   - 写入优先级最高的 `/etc/ssh/sshd_config.d/00-hardening.conf`（切端口、禁用 root 登录、禁用密码与交互认证、仅公钥登录）；
   - 写入 `/etc/cloud/cloud.cfg.d/99-disable-ssh-pwauth.cfg` 防止重启被 `cloud-init` 覆盖；
   - 自动停用 Ubuntu 22.10+ / 24.04 的 `ssh.socket` 避免自定义端口失效；
   - 重启前执行 `sshd -t` 与 `sshd -T` 校验最终生效配置。
5. **BBR + 按内存自适应 TCP 调优**：
   - 写入 `/etc/sysctl.d/zzz-99-tcp-tuning.conf`（`fq + bbr`、`tcp_mtu_probing`、`tcp_fastopen`、`ip_forward=1` 等）；
   - 按物理内存自动匹配 `rmem/wmem` 上限与连接队列（≤512MB → 8MB/2048，1GB → 16MB/4096，2GB → 32MB/8192，≥4GB → 64MB/16384）。
6. **Docker、PasarGuard Node 与宿主机管理服务**：
   - 安装 Docker Engine 与 Compose 插件，配置日志轮转（`max-size: 20m, max-file: 3`）；
   - 在 `/var/lib/pg-node/certs/` 生成 10 年自签 ECDSA 证书（SAN 含节点 IP + `localhost` + 可选域名）与随机 UUID `API_KEY`；
   - 在 `/opt/pg-node/` 拉起 `pasarguard/node:latest`（`62050`，`network_mode: host` + `cap_add: NET_ADMIN`）；
   - 安装 `pg-node` CLI 与 `pg-node-service`（`PasarGuard/node-serviced`，监听 `62051`），支持在 PasarGuard 面板直接在线升级 Xray 核心与远程重启节点。
7. **PasarGuard 面板自动注册 Node & Host**：
   - 调用 `POST /api/node` 注册新节点并等待 3 秒回查连通状态（按名称/IP 幂等防重）；
   - 自动读取对应 Core 配置的入站 `tag`、`port`、`sni`，调用 `POST /api/host/` 创建客户端订阅条目（幂等防重）。

---

## 常用参数示例

### `deploy-vps.ps1`

| 参数 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `-HostIp` | 必填 | 新 VPS 公网 IP |
| `-NodeName` | 必填 | PasarGuard 节点名（也作为默认 Host 备注名） |
| `-NodeDomain` | 空 | 节点域名（写入节点证书 SAN，并作为默认 Host 地址） |
| `-SshAlias` | 空 | 自动追加到本机 `~/.ssh/config` 的别名（之后可直接 `ssh <别名>`） |
| `-Username` | `ops`（优先读 `.env`） | 创建的免密 sudo 运维用户名 |
| `-SshPort` | `2222`（优先读 `.env`） | 切换后的 SSH 端口 |
| `-InitPort` | `22` | 首次连接新 VPS 的初始 SSH 端口 |
| `-PubKeyPath` | 自动探测 | 指定本机 SSH 公钥路径 |
| `-ProxyTcpPorts` | `443` | UFW 放行的代理 TCP 端口（逗号分隔） |
| `-ProxyUdpPorts` | `443` | UFW 放行的代理 UDP 端口（逗号分隔，填 `none` 不放行） |
| `-PanelUrl` / `-PanelIp` | 读 `.env` | PasarGuard 面板地址与面板公网 IP |
| `-CoreConfigId` | `1` | 绑定的 PasarGuard Core 配置 ID |
| `-UsageCoeff` | `1.0` | 面板流量倍率系数（如 `2.0`、`0.5`） |
| `-HostRemark` / `-HostAddress` / `-HostInboundTag` / `-HostPort` / `-HostSni` | 自动推导 | 显式覆盖自动创建的 Host 字段 |
| `-SkipUpgrade` | 否 | 跳过 `apt full-upgrade` 软件包更新 |
| `-SkipHost` | 否 | 仅添加 Node，不自动创建 Host |
| `-SkipPanel` | 否 | 仅部署节点容器，不调用面板 API |
| `-SkipNode` | 否 | 仅做系统与 SSH/UFW/BBR 初始化，不装 Docker 与 `pg-node` |

示例（2x 倍率节点 + 指定 Core #2 + 额外放行 8443）：

```powershell
.\deploy-vps.ps1 -HostIp 198.51.100.10 -NodeName "US-SJ-2x" -NodeDomain "sj.example.com" -UsageCoeff 2.0 -CoreConfigId 2 -ProxyTcpPorts "443,8443" -SshAlias sj
```

### 直接在 VPS 上手动运行 `vps-init.sh`

```bash
bash vps-init.sh \
  --node-name "JP-Tokyo-01" \
  --node-domain "jp1.example.com" \
  --username "ops" \
  --ssh-port 2222 \
  --ssh-pubkey "ssh-ed25519 AAAA..." \
  --panel-url "https://panel.example.com:8443" \
  --panel-ip "203.0.113.10" \
  --panel-pass "你的面板密码"
```

查看全部选项：

```bash
bash vps-init.sh --help
```

---

## 注意事项

- **不要立刻关掉当前 SSH 会话**：如手动在 VPS 上跑脚本，务必先另开终端验证新端口私钥登录与 `sudo id` 正常，再关闭原 root 窗口（`deploy-vps.ps1` 会自动完成此验证）。
- **内核升级后重启**：若 `apt full-upgrade` 更新了内核，脚本末尾会提示存在 `/var/run/reboot-required`，确认新 SSH 可登录后执行 `sudo reboot` 即可。
- **更换 VPS 公网 IP**：节点 TLS 证书 SAN 绑定的是初始公网 IP；若日后更换 IP，删除 `/var/lib/pg-node/certs/ssl_*.pem` 后重跑脚本或重新签发证书，并在面板同步更新证书与地址。
- **敏感文件安全**：`vps-init.env` 包含面板地址与密码，已在 `.gitignore` 中忽略，请勿强制提交到公开仓库。
