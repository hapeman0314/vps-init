#!/usr/bin/env bash
# ==============================================================================
# 新 VPS 一键初始化脚本（Debian 11/12/13 & Ubuntu 22.04/24.04）
#
# 功能清单：
#   1. 更新系统软件包 + 基础依赖安装 + NTP 时间同步 + 可选 Swap + 文件句柄(nofile)优化
#   2. 创建运维用户 + sudo 免密（visudo 校验）+ 写入/校验 SSH 公钥
#   3. 切换 SSH 端口 + 禁用密码登录 + 禁用 root 登录（防云厂商/cloud-init/ssh.socket 覆盖）
#   4. 安装并配置 UFW 防火墙（新 SSH 端口 + 代理端口 + 仅放行面板 IP 访问 62050/62051）
#   5. 开启 BBR + TCP 内核调优（高吞吐代理场景优化）
#   6. 安装 Docker 并启动 PasarGuard Node (pasarguard/node:latest) + 自签 ECDSA 证书
#   7. 自动调用 PasarGuard Panel API 注册新 Node 并创建对应 Host（主机）
#
# 用法示例：
#   bash vps-init.sh --env-file ./vps-init.env --node-name "JP-Tokyo-01" --ssh-pubkey "ssh-ed25519 AAAA..."
#   或使用配套 Windows 脚本 deploy-vps.ps1 一键上传公钥并远程执行。
# ==============================================================================

set -euo pipefail

# ---------- 默认配置（可通过 --env-file / 环境变量 / CLI 参数覆盖） ----------
USERNAME="${USERNAME:-ops}"
SSH_PORT="${SSH_PORT:-2222}"
SSH_PUBKEY="${SSH_PUBKEY:-}"
SSH_PUBKEY_FILE="${SSH_PUBKEY_FILE:-}"
ALLOW_EXISTING_ROOT_KEY="${ALLOW_EXISTING_ROOT_KEY:-true}"

PROXY_TCP_PORTS="${PROXY_TCP_PORTS:-443}"
PROXY_UDP_PORTS="${PROXY_UDP_PORTS:-443}"

PANEL_URL="${PANEL_URL:-}"
PANEL_IP="${PANEL_IP:-}"
PANEL_USER="${PANEL_USER:-admin}"
PANEL_PASS="${PANEL_PASS:-}"

NODE_NAME="${NODE_NAME:-}"
NODE_IP="${NODE_IP:-}"
NODE_DOMAIN="${NODE_DOMAIN:-}"
NODE_SERVICE_PORT="${NODE_SERVICE_PORT:-62050}"
NODE_API_PORT="${NODE_API_PORT:-62051}"
NODE_CORE_CONFIG_ID="${NODE_CORE_CONFIG_ID:-1}"
NODE_USAGE_COEFF="${NODE_USAGE_COEFF:-1.0}"
PG_NODE_IMAGE="${PG_NODE_IMAGE:-pasarguard/node:latest}"

# PasarGuard Host（主机 / 客户端订阅条目）配置；留空项会自动从面板 Core 入站推导
HOST_REMARK="${HOST_REMARK:-}"
HOST_ADDRESS="${HOST_ADDRESS:-}"
HOST_INBOUND_TAG="${HOST_INBOUND_TAG:-}"
HOST_PORT="${HOST_PORT:-}"
HOST_SNI="${HOST_SNI:-}"
HOST_FINGERPRINT="${HOST_FINGERPRINT:-chrome}"

UPGRADE_PACKAGES="${UPGRADE_PACKAGES:-true}"  # 是否执行 apt full-upgrade 更新全部软件包
SWAP_MB="${SWAP_MB:-1024}"                    # 仅在系统无 swap 且内存 <= 2GB 时创建；设 0 跳过
SKIP_NODE="${SKIP_NODE:-false}"               # true 时跳过安装启动 pg-node
SKIP_PANEL="${SKIP_PANEL:-false}"             # true 时跳过向 PasarGuard 面板注册 Node 与 Host
SKIP_HOST="${SKIP_HOST:-false}"               # true 时仅添加 Node，不自动创建 Host
ENV_FILE=""

# ---------- 彩色日志 ----------
c_info='\033[1;34m'
c_ok='\033[1;32m'
c_warn='\033[1;33m'
c_err='\033[1;31m'
c_rst='\033[0m'

log_info() { echo -e "${c_info}[INFO]${c_rst} $*"; }
log_ok()   { echo -e "${c_ok}[ OK ]${c_rst} $*"; }
log_warn() { echo -e "${c_warn}[WARN]${c_rst} $*"; }
log_err()  { echo -e "${c_err}[ERR ]${c_rst} $*" >&2; }

die() { log_err "$*"; exit 1; }

usage() {
  cat <<'EOF'
用法: bash vps-init.sh [选项]

通用选项:
  --env-file <path>          从配置文件加载变量（推荐，避免密码留在 shell 历史）
  --username <name>          创建的运维用户名（默认: ops）
  --ssh-port <port>          新的 SSH 端口（默认: 2222）
  --ssh-pubkey <pubkey>      SSH 公钥内容（如 "ssh-ed25519 AAAA..."）
  --ssh-pubkey-file <path>   SSH 公钥文件路径

防火墙与代理端口:
  --proxy-tcp-ports <list>   放行的代理 TCP 端口，逗号分隔（默认: 443）
  --proxy-udp-ports <list>   放行的代理 UDP 端口，逗号分隔（默认: 443，设 none 不放行）
  --panel-ip <ip>            PasarGuard 面板公网 IP，用于 UFW 仅放行面板连 62050/62051

PasarGuard Node 与面板注册:
  --node-name <name>         面板中显示的节点名称（默认: 主机名）
  --node-ip <ip>             节点公网 IP（默认自动探测）
  --node-domain <domain>     可选：同时写入节点 TLS 证书 SAN 的域名
  --service-port <port>      pg-node gRPC 端口（默认: 62050）
  --api-port <port>          pg-node Xray API 端口（默认: 62051）
  --panel-url <url>          PasarGuard 面板地址（如 https://panel.example.com:8443）
  --panel-user <user>        面板管理员账号（默认: admin）
  --panel-pass <pass>        面板管理员密码（为空则跳过自动注册并打印凭据）
  --core-config-id <id>      关联的核心配置 ID（默认: 1）
  --usage-coeff <float>      流量倍率系数（默认: 1.0）
  --host-remark <name>       自动创建的 Host 备注名（默认与 --node-name 相同）
  --host-address <host>      自动创建的 Host 地址（默认优先用 --node-domain，否则用 --node-ip）
  --host-inbound-tag <tag>   绑定的入站 tag（默认自动读取核心配置第一个入站）
  --host-port <port>         Host 端口（默认自动读取核心入站端口，回退 443）
  --host-sni <sni>           Host SNI（默认自动读取核心入站 REALITY/TLS SNI）
  --host-fingerprint <fp>    Host uTLS 指纹（默认: chrome）
  --swap-mb <mb>             小内存自动创建的 Swap 大小 MB（默认: 1024，0=跳过）
  --skip-upgrade             跳过 apt full-upgrade 软件包更新
  --skip-node                跳过部署 PasarGuard Node
  --skip-panel               跳过调用面板 API 注册 Node 和 Host
  --skip-host                仅注册 Node，跳过自动创建 Host
  -h, --help                 显示帮助
EOF
}

# ---------- 预解析 --env-file，再解析 CLI（保证 CLI 优先级高于 env-file） ----------
RAW_ARGS=("$@")
for ((i=0; i<${#RAW_ARGS[@]}; i++)); do
  if [[ "${RAW_ARGS[$i]}" == "--env-file" ]] && (( i + 1 < ${#RAW_ARGS[@]} )); then
    ENV_FILE="${RAW_ARGS[$((i+1))]}"
  fi
done

if [[ -n "$ENV_FILE" ]]; then
  [[ -f "$ENV_FILE" ]] || die "找不到 env 文件: $ENV_FILE"
  # shellcheck disable=SC1090
  set -a; source "$ENV_FILE"; set +a
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env-file)        shift 2 ;;
    --username)        USERNAME="$2"; shift 2 ;;
    --ssh-port)        SSH_PORT="$2"; shift 2 ;;
    --ssh-pubkey)      SSH_PUBKEY="$2"; shift 2 ;;
    --ssh-pubkey-file) SSH_PUBKEY_FILE="$2"; shift 2 ;;
    --proxy-tcp-ports) PROXY_TCP_PORTS="$2"; shift 2 ;;
    --proxy-udp-ports) PROXY_UDP_PORTS="$2"; shift 2 ;;
    --panel-ip)        PANEL_IP="$2"; shift 2 ;;
    --panel-url)       PANEL_URL="$2"; shift 2 ;;
    --panel-user)      PANEL_USER="$2"; shift 2 ;;
    --panel-pass)      PANEL_PASS="$2"; shift 2 ;;
    --node-name)       NODE_NAME="$2"; shift 2 ;;
    --node-ip)         NODE_IP="$2"; shift 2 ;;
    --node-domain)     NODE_DOMAIN="$2"; shift 2 ;;
    --service-port)    NODE_SERVICE_PORT="$2"; shift 2 ;;
    --api-port)        NODE_API_PORT="$2"; shift 2 ;;
    --core-config-id)    NODE_CORE_CONFIG_ID="$2"; shift 2 ;;
    --usage-coeff)       NODE_USAGE_COEFF="$2"; shift 2 ;;
    --host-remark)       HOST_REMARK="$2"; shift 2 ;;
    --host-address)      HOST_ADDRESS="$2"; shift 2 ;;
    --host-inbound-tag)  HOST_INBOUND_TAG="$2"; shift 2 ;;
    --host-port)         HOST_PORT="$2"; shift 2 ;;
    --host-sni)          HOST_SNI="$2"; shift 2 ;;
    --host-fingerprint)  HOST_FINGERPRINT="$2"; shift 2 ;;
    --swap-mb)           SWAP_MB="$2"; shift 2 ;;
    --skip-upgrade)      UPGRADE_PACKAGES="false"; shift ;;
    --skip-node)         SKIP_NODE="true"; shift ;;
    --skip-panel)        SKIP_PANEL="true"; shift ;;
    --skip-host)         SKIP_HOST="true"; shift ;;
    -h|--help)           usage; exit 0 ;;
    *)                 die "未知参数: $1（使用 --help 查看用法）" ;;
  esac
done

# ---------- 1. 基础检查与依赖安装 ----------
preflight() {
  [[ "$(id -u)" -eq 0 ]] || die "请以 root 权限运行本脚本。"
  command -v apt-get >/dev/null 2>&1 || die "本脚本仅支持 Debian / Ubuntu (apt-get) 系统。"
  [[ "$SSH_PORT" =~ ^[0-9]+$ ]] && (( SSH_PORT >= 1 && SSH_PORT <= 65535 )) || die "非法 SSH 端口: $SSH_PORT"

  if [[ -z "$NODE_IP" ]]; then
    NODE_IP="$(curl -4 -fsS --max-time 8 https://api.ipify.org 2>/dev/null \
      || curl -4 -fsS --max-time 8 https://ifconfig.me 2>/dev/null \
      || hostname -I | awk '{print $1}')"
  fi
  [[ -n "$NODE_IP" ]] || die "无法自动探测本机公网 IPv4，请通过 --node-ip 手动指定。"

  if [[ -z "$NODE_NAME" ]]; then
    NODE_NAME="$(hostname -s)"
  fi

  log_info "目标主机: ${NODE_NAME} (${NODE_IP}) | 运维用户: ${USERNAME} | 新 SSH 端口: ${SSH_PORT}"

  export DEBIAN_FRONTEND=noninteractive
  log_info "更新软件源..."
  apt-get update -qq
  if [[ "$UPGRADE_PACKAGES" == "true" ]]; then
    log_info "升级系统软件包 (apt-get full-upgrade)..."
    apt-get -y -qq \
      -o Dpkg::Options::="--force-confdef" \
      -o Dpkg::Options::="--force-confold" \
      full-upgrade >/dev/null
    apt-get -y -qq autoremove >/dev/null
    log_ok "系统软件包已更新至最新"
  fi

  log_info "安装基础组件 (curl, jq, openssl, unzip, sudo, ufw, systemd-timesyncd)..."
  apt-get install -y -qq curl ca-certificates gnupg lsb-release openssl jq unzip sudo ufw openssh-server systemd-timesyncd >/dev/null

  # 开启 NTP 时间同步（VLESS REALITY / TLS 对时间精度敏感）
  timedatectl set-ntp true >/dev/null 2>&1 || true
  systemctl enable --now systemd-timesyncd >/dev/null 2>&1 || true
  log_ok "基础组件安装与 NTP 时间同步完成（当前时间: $(date -u '+%Y-%m-%d %H:%M:%S UTC')）"
}

# ---------- 2. 可选小内存 Swap + 文件句柄优化 ----------
setup_system_limits() {
  cat > /etc/security/limits.d/99-nofile.conf <<'EOF'
* soft nofile 1048576
* hard nofile 1048576
root soft nofile 1048576
root hard nofile 1048576
EOF

  if (( SWAP_MB > 0 )); then
    local mem_mb has_swap
    mem_mb="$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)"
    has_swap="$(swapon --show --noheadings | wc -l)"
    if (( has_swap == 0 && mem_mb <= 2048 )); then
      log_info "检测到内存 ${mem_mb}MB 且无 Swap，创建 ${SWAP_MB}MB /swapfile..."
      if [[ ! -f /swapfile ]]; then
        fallocate -l "${SWAP_MB}M" /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count="${SWAP_MB}" status=none
        chmod 600 /swapfile
        mkswap /swapfile >/dev/null
      fi
      swapon /swapfile
      grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
      echo 'vm.swappiness=10' > /etc/sysctl.d/99-swap.conf
      log_ok "已启用 ${SWAP_MB}MB Swap (vm.swappiness=10)"
    fi
  fi
}

# ---------- 3. 创建运维用户、sudo 免密、配置 SSH 公钥 ----------
setup_user_and_ssh_key() {
  if id "$USERNAME" >/dev/null 2>&1; then
    log_info "用户 ${USERNAME} 已存在，确保加入 sudo 组..."
    usermod -aG sudo "$USERNAME"
  else
    log_info "创建用户 ${USERNAME} 并加入 sudo 组..."
    useradd -m -s /bin/bash -G sudo "$USERNAME"
    passwd -l "$USERNAME" >/dev/null 2>&1 || true
  fi

  local sudoers_file="/etc/sudoers.d/90-${USERNAME}"
  local tmp_sudoers
  tmp_sudoers="$(mktemp)"
  printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$USERNAME" > "$tmp_sudoers"
  chmod 0440 "$tmp_sudoers"
  visudo -cf "$tmp_sudoers" >/dev/null || { rm -f "$tmp_sudoers"; die "sudoers 语法校验失败"; }
  mv "$tmp_sudoers" "$sudoers_file"
  chown root:root "$sudoers_file"
  chmod 0440 "$sudoers_file"
  log_ok "已配置 ${USERNAME} sudo 免密 (${sudoers_file})"

  local user_home ssh_dir auth_keys
  user_home="$(getent passwd "$USERNAME" | cut -d: -f6)"
  ssh_dir="${user_home}/.ssh"
  auth_keys="${ssh_dir}/authorized_keys"
  mkdir -p "$ssh_dir"
  touch "$auth_keys"

  local key_added="false"
  if [[ -n "$SSH_PUBKEY_FILE" ]]; then
    [[ -f "$SSH_PUBKEY_FILE" ]] || die "指定的公钥文件不存在: $SSH_PUBKEY_FILE"
    while IFS= read -r line; do
      [[ -n "${line// /}" && "$line" != \#* ]] || continue
      grep -qxF "$line" "$auth_keys" || echo "$line" >> "$auth_keys"
      key_added="true"
    done < "$SSH_PUBKEY_FILE"
  fi

  if [[ -n "$SSH_PUBKEY" ]]; then
    while IFS= read -r line; do
      [[ -n "${line// /}" && "$line" != \#* ]] || continue
      grep -qxF "$line" "$auth_keys" || echo "$line" >> "$auth_keys"
      key_added="true"
    done <<< "$SSH_PUBKEY"
  fi

  if [[ "$key_added" == "false" && "$ALLOW_EXISTING_ROOT_KEY" == "true" && -s /root/.ssh/authorized_keys ]]; then
    log_warn "未显式传入公钥，自动复用 /root/.ssh/authorized_keys 到 ${USERNAME}"
    while IFS= read -r line; do
      [[ -n "${line// /}" && "$line" != \#* ]] || continue
      grep -qxF "$line" "$auth_keys" || echo "$line" >> "$auth_keys"
    done < /root/.ssh/authorized_keys
  fi

  chown -R "${USERNAME}:${USERNAME}" "$ssh_dir"
  chmod 700 "$ssh_dir"
  chmod 600 "$auth_keys"

  # 强安全闸门：确认至少有一条合法 SSH 公钥，否则绝不禁用密码/root登录！
  if [[ ! -s "$auth_keys" ]] || ! ssh-keygen -lf "$auth_keys" >/dev/null 2>&1; then
    die "安全中止：${auth_keys} 为空或不包含合法 SSH 公钥！请通过 --ssh-pubkey 或 --ssh-pubkey-file 提供公钥，避免锁死服务器。"
  fi
  log_ok "已验证 ${USERNAME} 的 SSH 公钥："
  ssh-keygen -lf "$auth_keys" | sed 's/^/       /'
}

# ---------- 4. 配置 UFW 防火墙（务必在重启 sshd 之前放行新端口！） ----------
setup_ufw() {
  log_info "配置 UFW 防火墙..."
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null

  # 放行新 SSH 端口
  ufw allow "${SSH_PORT}/tcp" comment "SSH" >/dev/null

  # 放行代理入站 TCP 端口
  if [[ -n "$PROXY_TCP_PORTS" && "$PROXY_TCP_PORTS" != "none" ]]; then
    IFS=',' read -ra tcp_arr <<< "$PROXY_TCP_PORTS"
    for p in "${tcp_arr[@]}"; do
      p="${p// /}"
      [[ -n "$p" ]] && ufw allow "${p}/tcp" comment "Proxy-TCP" >/dev/null
    done
  fi

  # 放行代理入站 UDP 端口（如 Hysteria2 / QUIC / WireGuard）
  if [[ -n "$PROXY_UDP_PORTS" && "$PROXY_UDP_PORTS" != "none" ]]; then
    IFS=',' read -ra udp_arr <<< "$PROXY_UDP_PORTS"
    for p in "${udp_arr[@]}"; do
      p="${p// /}"
      [[ -n "$p" ]] && ufw allow "${p}/udp" comment "Proxy-UDP" >/dev/null
    done
  fi

  # PasarGuard Node 通信端口：仅允许面板 IP 访问（安全加固）
  if [[ "$SKIP_NODE" != "true" ]]; then
    if [[ -n "$PANEL_IP" ]]; then
      ufw allow from "$PANEL_IP" to any port "$NODE_SERVICE_PORT" proto tcp comment "PG-Node-gRPC" >/dev/null
      ufw allow from "$PANEL_IP" to any port "$NODE_API_PORT" proto tcp comment "PG-Node-API" >/dev/null
    else
      log_warn "未指定 PANEL_IP，暂时对所有来源放行 ${NODE_SERVICE_PORT}/tcp 和 ${NODE_API_PORT}/tcp（建议后续限制为面板 IP）"
      ufw allow "${NODE_SERVICE_PORT}/tcp" comment "PG-Node-gRPC" >/dev/null
      ufw allow "${NODE_API_PORT}/tcp" comment "PG-Node-API" >/dev/null
    fi
  fi

  ufw --force enable >/dev/null
  log_ok "UFW 已启用，当前规则："
  ufw status numbered | sed 's/^/       /'
}

# ---------- 5. SSH 加固（切端口、禁密码、禁 root，防云厂商/cloud-init/ssh.socket 覆盖） ----------
setup_ssh_hardening() {
  log_info "加固 SSH 配置并切换端口至 ${SSH_PORT}..."

  mkdir -p /etc/ssh/sshd_config.d
  cp -a /etc/ssh/sshd_config "/etc/ssh/sshd_config.bak.$(date +%Y%m%d%H%M%S)"

  # 1) 注释掉主配置及其他 drop-in 文件里可能冲突的厂商/默认指令
  local directive_regex='^[[:space:]]*(Port|PermitRootLogin|PasswordAuthentication|KbdInteractiveAuthentication|ChallengeResponseAuthentication|PubkeyAuthentication|UsePAM)[[:space:]]'
  sed -i -E "s/${directive_regex}/# [disabled-by-vps-init] &/I" /etc/ssh/sshd_config

  for f in /etc/ssh/sshd_config.d/*.conf; do
    [[ -e "$f" ]] || continue
    [[ "$(basename "$f")" == "00-hardening.conf" ]] && continue
    sed -i -E "s/${directive_regex}/# [disabled-by-vps-init] &/I" "$f"
  done

  # 2) 确保 /etc/ssh/sshd_config 顶部包含 Include /etc/ssh/sshd_config.d/*.conf
  if ! grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config; then
    sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
  fi

  # 3) 写入字典序最优先的 00-hardening.conf（OpenSSH 首条匹配生效）
  local kbd_opt="KbdInteractiveAuthentication no"
  if ! sshd -T -o "KbdInteractiveAuthentication=no" >/dev/null 2>&1; then
    kbd_opt="ChallengeResponseAuthentication no"
  fi
  cat > /etc/ssh/sshd_config.d/00-hardening.conf <<EOF
# Managed by vps-init.sh
Port ${SSH_PORT}
PermitRootLogin no
PasswordAuthentication no
${kbd_opt}
PubkeyAuthentication yes
UsePAM yes
MaxAuthTries 4
LoginGraceTime 30
ClientAliveInterval 60
ClientAliveCountMax 3
EOF
  chmod 600 /etc/ssh/sshd_config.d/00-hardening.conf

  # 4) 防止 cloud-init 重启后把 PasswordAuthentication / root 登录改回去
  if [[ -d /etc/cloud/cloud.cfg.d ]]; then
    cat > /etc/cloud/cloud.cfg.d/99-disable-ssh-pwauth.cfg <<'EOF'
ssh_pwauth: false
disable_root: true
EOF
  fi

  # 5) 解决 Ubuntu 22.10+ / 24.04 systemd ssh.socket 接管 22 端口导致 Port 不生效的问题
  if systemctl list-unit-files ssh.socket >/dev/null 2>&1; then
    if systemctl is-enabled ssh.socket >/dev/null 2>&1 || systemctl is-active ssh.socket >/dev/null 2>&1; then
      log_info "检测到 systemd ssh.socket，切换为常规 ssh.service 以确保自定义端口生效..."
      systemctl disable --now ssh.socket >/dev/null 2>&1 || true
    fi
  fi

  # 6) 预校验语法和最终生效配置
  mkdir -p /run/sshd
  sshd -t || die "sshd 配置语法检查失败，已中止重启！"

  local eff
  eff="$(sshd -T)"
  echo "$eff" | grep -qx "port ${SSH_PORT}"                || die "sshd -T 生效端口不是 ${SSH_PORT}！"
  echo "$eff" | grep -qx "permitrootlogin no"              || die "sshd -T permitrootlogin 未生效为 no！"
  echo "$eff" | grep -qx "passwordauthentication no"       || die "sshd -T passwordauthentication 未生效为 no！"
  echo "$eff" | grep -Eq '^(kbdinteractiveauthentication|challengeresponseauthentication) no$' \
                                                            || die "sshd -T 交互式键盘认证未生效为 no！"
  echo "$eff" | grep -qx "pubkeyauthentication yes"        || die "sshd -T pubkeyauthentication 未生效为 yes！"

  # 7) 重启 sshd（兼容 Debian 的 ssh 与部分系统的 sshd）
  local ssh_svc="ssh"
  systemctl list-unit-files sshd.service >/dev/null 2>&1 && ! systemctl list-unit-files ssh.service >/dev/null 2>&1 && ssh_svc="sshd"
  systemctl enable "$ssh_svc" >/dev/null 2>&1 || true
  systemctl restart "$ssh_svc"

  sleep 1
  if ss -tln | grep -Eq ":${SSH_PORT}[[:space:]]"; then
    log_ok "SSH 已在新端口 ${SSH_PORT} 监听，已彻底禁用 root 与密码登录（sshd -T 校验通过）"
  else
    die "SSH 重启后未在端口 ${SSH_PORT} 检测到监听，请立即检查 systemctl status ${ssh_svc}！"
  fi
}

# ---------- 6. 开启 BBR + 按内存自适应 TCP 调优 ----------
setup_bbr_and_tcp_tuning() {
  log_info "配置 BBR 与按内存自适应 TCP 内核参数调优..."
  modprobe tcp_bbr 2>/dev/null || true

  local mem_mb buf_def buf_max backlog tier_label
  mem_mb="$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)"
  if (( mem_mb <= 640 )); then
    tier_label="<=512MB"
    buf_def=131072      # 128 KB
    buf_max=8388608     # 8 MB
    backlog=2048
  elif (( mem_mb <= 1536 )); then
    tier_label="1GB"
    buf_def=262144      # 256 KB
    buf_max=16777216    # 16 MB
    backlog=4096
  elif (( mem_mb <= 3584 )); then
    tier_label="2GB"
    buf_def=262144      # 256 KB
    buf_max=33554432    # 32 MB
    backlog=8192
  else
    tier_label=">=4GB"
    buf_def=262144      # 256 KB
    buf_max=67108864    # 64 MB
    backlog=16384
  fi

  cat > /etc/sysctl.d/zzz-99-tcp-tuning.conf <<EOF
# Managed by vps-init.sh (BBR + Adaptive TCP Tuning | Mem=${mem_mb}MB, Tier=${tier_label})
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 3
net.core.rmem_default = ${buf_def}
net.core.wmem_default = ${buf_def}
net.core.rmem_max = ${buf_max}
net.core.wmem_max = ${buf_max}
net.ipv4.tcp_rmem = 4096 ${buf_def} ${buf_max}
net.ipv4.tcp_wmem = 4096 ${buf_def} ${buf_max}
net.ipv4.tcp_notsent_lowat = 131072
net.core.netdev_max_backlog = ${backlog}
net.core.somaxconn = ${backlog}
net.ipv4.ip_forward = 1
EOF

  sysctl --system >/dev/null 2>&1 || sysctl -p /etc/sysctl.d/zzz-99-tcp-tuning.conf >/dev/null
  local cc qdisc
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)"
  qdisc="$(sysctl -n net.core.default_qdisc 2>/dev/null || true)"
  if [[ "$cc" == "bbr" ]]; then
    log_ok "BBR 与 TCP 调优已生效 (congestion_control=${cc}, qdisc=${qdisc}, mem=${mem_mb}MB -> tier=${tier_label}, max_buf=$((buf_max / 1048576))MB, backlog=${backlog})"
  else
    log_warn "当前内核拥塞控制为 ${cc}（未启用 bbr，可能是 OpenVZ/LXC 容器内核限制）"
  fi
}

# ---------- 7. 安装 Docker 并启动 PasarGuard Node ----------
PG_API_KEY=""
PG_CERT_PATH="/var/lib/pg-node/certs/ssl_cert.pem"
PG_KEY_PATH="/var/lib/pg-node/certs/ssl_key.pem"

setup_docker_and_pg_node() {
  if [[ "$SKIP_NODE" == "true" ]]; then
    log_info "已指定 --skip-node，跳过 PasarGuard Node 部署。"
    return
  fi

  if ! command -v docker >/dev/null 2>&1; then
    log_info "安装 Docker Engine + Compose 插件..."
    curl -fsSL https://get.docker.com | sh >/dev/null
    systemctl enable --now docker
  fi
  usermod -aG docker "$USERNAME" 2>/dev/null || true

  # 配置 Docker 默认日志轮转，避免日志撑爆硬盘
  if [[ ! -f /etc/docker/daemon.json ]]; then
    mkdir -p /etc/docker
    cat > /etc/docker/daemon.json <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "20m",
    "max-file": "3"
  }
}
EOF
    systemctl reload docker 2>/dev/null || systemctl restart docker
  fi

  mkdir -p /opt/pg-node /var/lib/pg-node/certs

  # 若已有 .env 则复用原 API_KEY（保证脚本可重复执行幂等）
  if [[ -f /opt/pg-node/.env ]]; then
    PG_API_KEY="$(grep -E '^API_KEY=' /opt/pg-node/.env | cut -d= -f2- | tr -d '"' | tr -d "'" || true)"
  fi
  if [[ -z "$PG_API_KEY" ]]; then
    PG_API_KEY="$(cat /proc/sys/kernel/random/uuid)"
  fi

  # 生成 10 年自签 ECDSA 证书（SAN 含节点公网 IP + localhost + 可选域名）
  if [[ ! -s "$PG_CERT_PATH" || ! -s "$PG_KEY_PATH" ]]; then
    local san="IP:${NODE_IP},IP:127.0.0.1,DNS:localhost"
    [[ -n "$NODE_DOMAIN" ]] && san="${san},DNS:${NODE_DOMAIN}"
    log_info "生成 pg-node 自签 ECDSA TLS 证书 (SAN=${san})..."
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
      -nodes -days 3650 \
      -keyout "$PG_KEY_PATH" \
      -out "$PG_CERT_PATH" \
      -subj "/CN=${NODE_IP}" \
      -addext "subjectAltName=${san}" >/dev/null 2>&1
    chmod 600 "$PG_KEY_PATH"
    chmod 644 "$PG_CERT_PATH"
  else
    log_info "检测到已有 pg-node 证书，保留复用: ${PG_CERT_PATH}"
  fi

  cat > /opt/pg-node/.env <<EOF
SERVICE_PORT=${NODE_SERVICE_PORT}
API_PORT=${NODE_API_PORT}
SERVICE_PROTOCOL=grpc
API_KEY=${PG_API_KEY}
SSL_CERT_FILE=${PG_CERT_PATH}
SSL_KEY_FILE=${PG_KEY_PATH}
PG_NODE_WG_HOST_ROUTING=1
EOF
  chmod 600 /opt/pg-node/.env

  cat > /opt/pg-node/docker-compose.yml <<EOF
services:
  node:
    container_name: node
    image: ${PG_NODE_IMAGE}
    restart: always
    network_mode: host
    cap_add:
      - NET_ADMIN
    env_file: .env
    volumes:
      - /var/lib/pg-node:/var/lib/pg-node
EOF

  log_info "拉取镜像并启动 PasarGuard Node (${PG_NODE_IMAGE})..."
  (cd /opt/pg-node && docker compose pull -q && docker compose up -d)

  local ready="false"
  for _ in $(seq 1 20); do
    if ss -tln | grep -Eq ":${NODE_SERVICE_PORT}[[:space:]]"; then
      ready="true"
      break
    fi
    sleep 1
  done
  if [[ "$ready" == "true" ]]; then
    log_ok "PasarGuard Node 已启动并监听端口 ${NODE_SERVICE_PORT}"
  else
    log_warn "未在 20 秒内检测到 ${NODE_SERVICE_PORT} 监听，请检查: docker logs node"
  fi

  setup_pg_node_service
}

# ---------- 7b. 安装 pg-node CLI 与 pg-node-service（支持面板在线更新 Xray 核心） ----------
setup_pg_node_service() {
  local app_name="pg-node"
  local app_dir="/opt/${app_name}"
  local env_file="${app_dir}/.env"
  local cli_bin="/usr/local/bin/${app_name}"
  local lib_dir="/usr/local/lib/pasarguard-scripts/lib"
  local svc_name="${app_name}-service"
  local svc_bin="/usr/local/bin/${svc_name}"
  local svc_unit="/etc/systemd/system/${svc_name}.service"

  log_info "安装 pg-node CLI 与 ${svc_name}（监听 ${NODE_API_PORT}，供面板在线升级 Xray 核心）..."

  # 1) 安装 yq (mikefarah/yq，pg-node core-update 依赖) 与 pg-node CLI / 共享脚本库
  local arch platform yq_arch release_json latest_ver asset_name asset_url
  arch="$(uname -m)"
  case "$arch" in
    x86_64|amd64)   platform="Linux_x86_64"; yq_arch="amd64" ;;
    aarch64|arm64)  platform="Linux_arm64";  yq_arch="arm64" ;;
    armv7l|armv7)   platform="Linux_armv7";  yq_arch="arm" ;;
    *)
      log_warn "不支持的架构 ${arch}，跳过 ${svc_name} 安装。"
      return
      ;;
  esac

  if ! command -v yq >/dev/null 2>&1 || ! yq --version 2>&1 | grep -qi 'mikefarah'; then
    curl -fsSL --max-time 25 "https://github.com/mikefarah/yq/releases/latest/download/yq_linux_${yq_arch}" -o /usr/local/bin/yq \
      && chmod 755 /usr/local/bin/yq \
      || log_warn "下载 mikefarah/yq 失败，可能影响 pg-node core-update"
  fi

  mkdir -p "$lib_dir"
  local tmpd
  tmpd="$(mktemp -d)"
  if curl -fsSL --max-time 20 "https://raw.githubusercontent.com/PasarGuard/scripts/main/pg-node.sh" -o "${tmpd}/pg-node.sh"; then
    sed -i "s|^APP_NAME=.*|APP_NAME=\"${app_name}\"|" "${tmpd}/pg-node.sh"
    install -m 755 "${tmpd}/pg-node.sh" "$cli_bin"
    for lib_file in common.sh system.sh docker.sh github.sh; do
      curl -fsSL --max-time 15 "https://raw.githubusercontent.com/PasarGuard/scripts/main/lib/${lib_file}" -o "${tmpd}/${lib_file}" \
        && install -m 644 "${tmpd}/${lib_file}" "${lib_dir}/${lib_file}" || true
    done
  else
    log_warn "下载 pg-node.sh 失败，跳过 ${svc_name} 安装（不影响节点正常代理，仅无法从面板一键更新内核）"
    rm -rf "$tmpd"
    return
  fi

  # 2) 下载 PasarGuard/node-serviced 二进制
  release_json="$(curl -fsSL --max-time 20 "https://api.github.com/repos/PasarGuard/node-serviced/releases/latest" || true)"
  latest_ver="$(echo "$release_json" | jq -r '.tag_name // empty' | sed 's/^v//')"
  asset_name="node-serviced_${latest_ver}_${platform}.tar.gz"
  asset_url="$(echo "$release_json" | jq -r --arg n "$asset_name" '.assets[]? | select(.name == $n) | .browser_download_url' | head -n 1)"

  if [[ -z "$latest_ver" || -z "$asset_url" ]]; then
    log_warn "无法获取 node-serviced (${platform}) 下载地址，跳过 ${svc_name} 安装。"
    rm -rf "$tmpd"
    return
  fi

  if ! curl -fsSL --max-time 30 "$asset_url" -o "${tmpd}/${asset_name}" \
    || ! tar -xzf "${tmpd}/${asset_name}" -C "$tmpd" node-serviced; then
    log_warn "下载或解压 node-serviced 失败，跳过 ${svc_name} 安装。"
    rm -rf "$tmpd"
    return
  fi

  systemctl stop "$svc_name" >/dev/null 2>&1 || true
  install -m 755 "${tmpd}/node-serviced" "$svc_bin"
  rm -rf "$tmpd"

  # 3) 配置并启动 systemd 守护进程
  cat > "$svc_unit" <<EOF
[Unit]
Description=PasarGuard Node Service API (${app_name})
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=${svc_bin}
WorkingDirectory=${app_dir}
Restart=on-failure
RestartSec=5
TimeoutStartSec=30
TimeoutStopSec=10
Environment="ENV_FILE=${env_file}"
Environment="APP_NAME=${app_name}"
Environment="PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable --now "$svc_name" >/dev/null 2>&1

  local svc_ready="false"
  for _ in $(seq 1 10); do
    if ss -tln | grep -Eq ":${NODE_API_PORT}[[:space:]]"; then
      svc_ready="true"
      break
    fi
    sleep 1
  done
  if [[ "$svc_ready" == "true" ]]; then
    log_ok "${svc_name} (v${latest_ver}) 已启动并监听端口 ${NODE_API_PORT}（面板可直接在线升级 Xray 核心）"
  else
    log_warn "${svc_name} 未在端口 ${NODE_API_PORT} 检测到监听，请检查: journalctl -u ${svc_name} -n 30"
  fi
}

# ---------- 8. 调用 PasarGuard Panel API 自动添加 Node 与 Host ----------
PANEL_TOKEN=""
HOST_CREATED_DESC=""

panel_login() {
  if [[ -n "$PANEL_TOKEN" ]]; then
    return 0
  fi
  local base="${PANEL_URL%/}"
  PANEL_TOKEN="$(curl -fsS --max-time 15 -X POST "${base}/api/admin/token" \
    -H "Content-Type: application/x-www-form-urlencoded" \
    --data-urlencode "username=${PANEL_USER}" \
    --data-urlencode "password=${PANEL_PASS}" \
    | jq -r '.access_token // empty')"
  [[ -n "$PANEL_TOKEN" ]] || die "PasarGuard 面板登录失败，请检查 PANEL_URL / PANEL_USER / PANEL_PASS"
}

register_node_in_panel() {
  if [[ "$SKIP_NODE" == "true" || "$SKIP_PANEL" == "true" ]]; then
    log_info "跳过 PasarGuard 面板 Node 注册。"
    return
  fi
  if [[ -z "$PANEL_URL" || -z "$PANEL_PASS" ]]; then
    log_warn "未提供 PANEL_URL 或 PANEL_PASS，跳过自动调用面板 API。你可以在面板手动添加节点："
    log_warn "  名称: ${NODE_NAME} | 地址: ${NODE_IP} | 端口: ${NODE_SERVICE_PORT} | API端口: ${NODE_API_PORT}"
    log_warn "  API_KEY: ${PG_API_KEY}"
    log_warn "  证书文件: ${PG_CERT_PATH}"
    return
  fi

  local base="${PANEL_URL%/}"
  log_info "登录 PasarGuard 面板 (${base}) 并注册节点 ${NODE_NAME} (${NODE_IP})..."
  panel_login

  local cert_pem payload resp http_code body node_id
  cert_pem="$(cat "$PG_CERT_PATH")"
  payload="$(jq -n \
    --arg name "$NODE_NAME" \
    --arg address "$NODE_IP" \
    --argjson port "$NODE_SERVICE_PORT" \
    --argjson api_port "$NODE_API_PORT" \
    --argjson usage_coefficient "$NODE_USAGE_COEFF" \
    --arg connection_type "grpc" \
    --arg server_ca "$cert_pem" \
    --argjson core_config_id "$NODE_CORE_CONFIG_ID" \
    --arg api_key "$PG_API_KEY" \
    '{
      name: $name,
      address: $address,
      port: $port,
      api_port: $api_port,
      usage_coefficient: $usage_coefficient,
      connection_type: $connection_type,
      server_ca: $server_ca,
      keep_alive: 0,
      core_config_id: $core_config_id,
      api_key: $api_key,
      data_limit: 0,
      data_limit_reset_strategy: "no_reset",
      reset_time: -1,
      default_timeout: 10,
      internal_timeout: 15,
      proxy_url: null
    }')"

  # 幂等检查：若同名或同 IP 节点已存在，复用其 ID 并确保证书与 API_KEY 同步
  local existing_id
  existing_id="$(curl -fsS --max-time 15 "${base}/api/nodes" \
    -H "Authorization: Bearer ${PANEL_TOKEN}" \
    | jq -r --arg name "$NODE_NAME" --arg addr "$NODE_IP" \
        '.nodes[]? | select(.name == $name or .address == $addr) | .id' | head -n 1)"

  if [[ -n "$existing_id" ]]; then
    node_id="$existing_id"
    log_warn "面板中已存在匹配节点 (id=${node_id}, name=${NODE_NAME} 或 address=${NODE_IP})，跳过重复创建并同步证书与 API_KEY..."
  else
    resp="$(curl -sS --max-time 20 -w '\n%{http_code}' -X POST "${base}/api/node" \
      -H "Authorization: Bearer ${PANEL_TOKEN}" \
      -H "Content-Type: application/json" \
      -d "$payload")"
    http_code="$(echo "$resp" | tail -n 1)"
    body="$(echo "$resp" | sed '$d')"

    if [[ "$http_code" != "200" && "$http_code" != "201" ]]; then
      die "注册节点失败 (HTTP ${http_code}): ${body}"
    fi
    node_id="$(echo "$body" | jq -r '.id // empty')"
    [[ -n "$node_id" ]] || die "注册节点成功但未返回节点 ID: ${body}"
    log_ok "节点已添加到 PasarGuard 面板 (id=${node_id}, name=${NODE_NAME})，正在写入节点证书与 API_KEY..."
  fi

  # PasarGuard POST /api/node 会自动生成占位 server_ca 与 api_key，需通过 PUT 写入节点真实凭据并重连
  resp="$(curl -sS --max-time 20 -w '\n%{http_code}' -X PUT "${base}/api/node/${node_id}" \
    -H "Authorization: Bearer ${PANEL_TOKEN}" \
    -H "Content-Type: application/json" \
    -d "$payload")"
  http_code="$(echo "$resp" | tail -n 1)"
  body="$(echo "$resp" | sed '$d')"
  if [[ "$http_code" != "200" && "$http_code" != "201" ]]; then
    die "更新节点证书与 API_KEY 失败 (HTTP ${http_code}): ${body}"
  fi

  curl -fsS --max-time 15 -X POST "${base}/api/node/${node_id}/reconnect" \
    -H "Authorization: Bearer ${PANEL_TOKEN}" >/dev/null 2>&1 || true

  log_info "等待 3 秒校验节点连通状态..."
  sleep 3

  local status_line
  status_line="$(curl -fsS --max-time 15 "${base}/api/node/${node_id}" \
    -H "Authorization: Bearer ${PANEL_TOKEN}" \
    | jq -r '"status=\(.status) xray=\(.xray_version) node=\(.node_version) msg=\(.message)"')"
  log_ok "面板节点状态: ${status_line}"
}

register_host_in_panel() {
  if [[ "$SKIP_NODE" == "true" || "$SKIP_PANEL" == "true" || "$SKIP_HOST" == "true" ]]; then
    log_info "跳过 PasarGuard 面板 Host 自动创建。"
    return
  fi
  if [[ -z "$PANEL_URL" || -z "$PANEL_PASS" ]]; then
    return
  fi

  local base="${PANEL_URL%/}"
  panel_login

  local remark="${HOST_REMARK:-$NODE_NAME}"
  local address="${HOST_ADDRESS:-${NODE_DOMAIN:-$NODE_IP}}"
  local inbound_tag="$HOST_INBOUND_TAG"
  local port="$HOST_PORT"
  local sni="$HOST_SNI"

  # 若未显式指定入站/端口/SNI，则自动从关联 Core 配置读取第一个入站参数
  if [[ -z "$inbound_tag" || -z "$port" || -z "$sni" ]]; then
    local core_json
    core_json="$(curl -fsS --max-time 15 "${base}/api/core/${NODE_CORE_CONFIG_ID}" \
      -H "Authorization: Bearer ${PANEL_TOKEN}")"

    if [[ -z "$inbound_tag" ]]; then
      inbound_tag="$(echo "$core_json" | jq -r '.config.inbounds[0].tag // empty')"
    fi
    [[ -n "$inbound_tag" ]] || die "无法从 Core #${NODE_CORE_CONFIG_ID} 自动获取 inbound_tag，请通过 --host-inbound-tag 指定。"

    if [[ -z "$port" ]]; then
      port="$(echo "$core_json" | jq -r --arg tag "$inbound_tag" \
        '(.config.inbounds[]? | select(.tag == $tag) | .port) // 443' | head -n 1)"
    fi
    if [[ -z "$sni" ]]; then
      sni="$(echo "$core_json" | jq -r --arg tag "$inbound_tag" \
        '(.config.inbounds[]? | select(.tag == $tag) | (.streamSettings.realitySettings.serverNames[0] // .streamSettings.tlsSettings.serverName)) // empty' | head -n 1)"
    fi
  fi

  # 幂等检查：同 inbound_tag 下已有同名或同地址的 Host 则跳过，并计算下一个 priority
  local hosts_json existing_host_id next_priority
  hosts_json="$(curl -fsS --max-time 15 "${base}/api/hosts" \
    -H "Authorization: Bearer ${PANEL_TOKEN}")"

  existing_host_id="$(echo "$hosts_json" \
    | jq -r --arg tag "$inbound_tag" --arg remark "$remark" --arg addr "$address" \
        '.[]? | select(.inbound_tag == $tag and (.remark == $remark or ((.address // []) | index($addr) != null))) | .id' | head -n 1)"

  if [[ -n "$existing_host_id" ]]; then
    log_warn "面板中已存在匹配 Host (id=${existing_host_id}, remark=${remark}, address=${address}, inbound=${inbound_tag})，跳过重复创建。"
    HOST_CREATED_DESC="${remark} -> ${address}:${port} (已存在 id=${existing_host_id})"
    return
  fi

  next_priority="$(echo "$hosts_json" | jq -r '([.[]?.priority // 0] | max // 0) + 1')"

  local sni_json payload resp http_code body
  if [[ -n "$sni" ]]; then
    sni_json="$(jq -n --arg s "$sni" '[$s]')"
  else
    sni_json="[]"
  fi

  payload="$(jq -n \
    --arg remark "$remark" \
    --arg address "$address" \
    --arg inbound_tag "$inbound_tag" \
    --argjson port "$port" \
    --argjson sni "$sni_json" \
    --arg fingerprint "$HOST_FINGERPRINT" \
    --argjson priority "$next_priority" \
    '{
      remark: $remark,
      address: [$address],
      inbound_tag: $inbound_tag,
      port: $port,
      sni: $sni,
      host: [],
      path: "",
      security: "inbound_default",
      alpn: [],
      fingerprint: $fingerprint,
      allowinsecure: false,
      is_disabled: false,
      random_user_agent: false,
      use_sni_as_host: false,
      priority: $priority,
      status: []
    }')"

  log_info "在 PasarGuard 面板自动创建 Host: ${remark} -> ${address}:${port} (inbound=${inbound_tag}, sni=${sni:-none})..."
  resp="$(curl -sS --max-time 20 -w '\n%{http_code}' -X POST "${base}/api/host/" \
    -H "Authorization: Bearer ${PANEL_TOKEN}" \
    -H "Content-Type: application/json" \
    -d "$payload")"
  http_code="$(echo "$resp" | tail -n 1)"
  body="$(echo "$resp" | sed '$d')"

  if [[ "$http_code" != "200" && "$http_code" != "201" ]]; then
    die "创建 Host 失败 (HTTP ${http_code}): ${body}"
  fi

  local new_hid
  new_hid="$(echo "$body" | jq -r '.id // empty')"
  HOST_CREATED_DESC="${remark} -> ${address}:${port} (id=${new_hid}, inbound=${inbound_tag})"
  log_ok "Host 已创建: ${HOST_CREATED_DESC}"
}

# ---------- 汇总输出 ----------
print_summary() {
  echo ""
  echo "======================================================================"
  log_ok "VPS 初始化完成！请按以下信息验证新连接（先别关闭当前终端！）"
  echo "----------------------------------------------------------------------"
  echo "  系统版本    : $(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-unknown}")"
  echo "  新 SSH 登录 : ssh -p ${SSH_PORT} ${USERNAME}@${NODE_IP}"
  echo "  Sudo 免密   : 已启用 (${USERNAME})"
  echo "  安全状态    : root 登录已禁用 / 密码登录已禁用 / UFW 已开启"
  echo "  BBR 状态    : $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
  if [[ "$SKIP_NODE" != "true" ]]; then
    echo "  PG Node     : ${NODE_NAME} -> ${NODE_IP}:${NODE_SERVICE_PORT} (API:${NODE_API_PORT})"
    echo "  PG API_KEY  : ${PG_API_KEY}"
    echo "  PG Cert     : ${PG_CERT_PATH}"
  fi
  if [[ -n "$HOST_CREATED_DESC" ]]; then
    echo "  PG Host     : ${HOST_CREATED_DESC}"
  fi
  echo "----------------------------------------------------------------------"
  if [[ -f /var/run/reboot-required ]]; then
    log_warn "本次 apt 更新包含新内核/底层库，建议在验证新 SSH 登录正常后执行 sudo reboot。"
  fi
  echo "  提示：若云厂商有外层安全组，请确保控制台已放行 ${SSH_PORT}/tcp, ${PROXY_TCP_PORTS}/tcp, 面板IP->${NODE_SERVICE_PORT}/tcp"
  echo "======================================================================"
}

main() {
  preflight
  setup_system_limits
  setup_user_and_ssh_key
  setup_ufw
  setup_ssh_hardening
  setup_bbr_and_tcp_tuning
  setup_docker_and_pg_node
  register_node_in_panel
  register_host_in_panel
  print_summary
}

main "$@"
