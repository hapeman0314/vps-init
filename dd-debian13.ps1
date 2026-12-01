<#
.SYNOPSIS
  第一步：将新 KVM VPS 一键 DD 重装为纯净 Debian 13 (Trixie)，并直接注入本机 SSH 公钥。

.DESCRIPTION
  基于 bin456789/reinstall：
  1. 预检查虚拟化类型（自动拦截 OpenVZ / LXC 容器，避免把小鸡搞废）
  2. 自动读取本机 SSH 公钥（默认 ~/.ssh/id_ed25519.pub），通过 --ssh-key 写入新系统 root
  3. 执行 DD 重装 Debian 13 并自动重启（不设明文密码，重装完直接用本机私钥免密进入第二步）
  4. 自动清理本机 ~/.ssh/known_hosts 中的旧指纹，并轮询等待 Debian 13 就绪

.EXAMPLE
  .\dd-debian13.ps1 -HostIp 1.2.3.4
.EXAMPLE
  .\dd-debian13.ps1 -HostIp 1.2.3.4 -InitPort 22 -PubKeyPath "$HOME\.ssh\id_ed25519.pub"
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$HostIp,

    [string]$InitUser = "root",
    [int]$InitPort = 22,
    [string]$PubKeyPath = "",
    [int]$WaitTimeoutMinutes = 15,
    [switch]$NoWait,
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# 1. 定位本地 SSH 公钥
if (-not $PubKeyPath) {
    $candidates = @(
        (Join-Path $HOME ".ssh\id_ed25519.pub"),
        (Join-Path $HOME ".ssh\id_rsa.pub"),
        (Join-Path $HOME ".ssh\id_ecdsa.pub")
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) {
            $PubKeyPath = $c
            break
        }
    }
}
if (-not $PubKeyPath -or -not (Test-Path -LiteralPath $PubKeyPath)) {
    throw "未找到本机 SSH 公钥，请先生成密钥（ssh-keygen -t ed25519）或通过 -PubKeyPath 指定路径。"
}
$pubKey = (Get-Content -LiteralPath $PubKeyPath -Raw -Encoding UTF8).Trim()
if (-not $pubKey) {
    throw "公钥文件为空: $PubKeyPath"
}
$privKey = $PubKeyPath -replace '\.pub$', ''

if (-not $Force) {
    Write-Host "警告：此操作会清空 ${HostIp} 全部磁盘数据并重装为纯净 Debian 13 (Trixie)！" -ForegroundColor Yellow
    $ans = Read-Host "确认继续请输入 YES"
    if ($ans -ne "YES") {
        Write-Host "已取消。"
        exit 0
    }
}

$target = "${InitUser}@${HostIp}"
$pubKeySingleQuoted = $pubKey.Replace("'", "'\''")

# 2. 在远端检查虚拟化类型、拉取 bin456789/reinstall 并启动 DD 重装 Debian 13
Write-Host "[1/3] 连接 ${target}:${InitPort} 检查环境并下载 reinstall.sh ..." -ForegroundColor Cyan

$remoteDdCmd = @"
set -euo pipefail
virt="`$(systemd-detect-virt 2>/dev/null || echo unknown)"
echo "[INFO] 检测到虚拟化类型: `$virt"
case "`$virt" in
  openvz|lxc|lxc-libvirt|docker|podman)
    echo "[ERR ] 当前为容器虚拟化 (`$virt)，不支持 DD 重装系统，已中止！" >&2
    exit 1
    ;;
esac

cd /tmp
rm -f reinstall.sh
if command -v curl >/dev/null 2>&1; then
  curl -fsSL -o reinstall.sh https://raw.githubusercontent.com/bin456789/reinstall/main/reinstall.sh \
    || curl -fsSL -o reinstall.sh https://cnb.cool/bin456789/reinstall/-/git/raw/main/reinstall.sh
elif command -v wget >/dev/null 2>&1; then
  wget -qO reinstall.sh https://raw.githubusercontent.com/bin456789/reinstall/main/reinstall.sh \
    || wget -qO reinstall.sh https://cnb.cool/bin456789/reinstall/-/git/raw/main/reinstall.sh
else
  echo "[ERR ] 未找到 curl 或 wget，无法下载 reinstall.sh" >&2
  exit 1
fi

echo "[INFO] 启动 Debian 13 重装任务（已注入本机 SSH 公钥，用户: root）..."
bash reinstall.sh debian 13 --username root --ssh-key '$pubKeySingleQuoted'
echo "[ OK ] 重装镜像准备完成，3 秒后重启进入 Debian 13 安装流程..."
nohup bash -c 'sleep 3 && reboot' >/dev/null 2>&1 &
"@

$remoteDdCmdLf = $remoteDdCmd -replace "`r`n", "`n"
& ssh -p $InitPort -o StrictHostKeyChecking=accept-new $target $remoteDdCmdLf
if ($LASTEXITCODE -ne 0) {
    throw "DD 准备阶段失败（退出码 $LASTEXITCODE）。"
}

# 3. 清理本机 known_hosts 旧指纹，避免重装后 SSH 报 Host Key Changed
Write-Host "[2/3] 清理本机 ~/.ssh/known_hosts 中 ${HostIp} 的旧指纹..." -ForegroundColor Cyan
& ssh-keygen -R $HostIp 2>$null | Out-Null
if ($InitPort -ne 22) {
    & ssh-keygen -R "[${HostIp}]:${InitPort}" 2>$null | Out-Null
}

if ($NoWait) {
    Write-Host "[ OK ] 已触发重启重装 Debian 13（约需 5~10 分钟，可在云面板 VNC 查看进度）。" -ForegroundColor Green
    Write-Host "       重装完成后运行第二步: .\deploy-vps.ps1 -HostIp $HostIp -NodeName `"节点名`" -SshAlias 别名"
    exit 0
}

# 4. 轮询等待新 Debian 13 上线（DD 完成后默认 22 端口 + 已注入私钥的 root 登录）
Write-Host "[3/3] 等待 Debian 13 重装完成并重新上线（通常需要 5~10 分钟，期间可在面板 VNC 观察进度）..." -ForegroundColor Cyan
Start-Sleep -Seconds 60

$deadline = (Get-Date).AddMinutes($WaitTimeoutMinutes)
$online = $false
$osPretty = ""

while ((Get-Date) -lt $deadline) {
    # 轮询期间使用 UserKnownHostsFile=NUL，避免把临时 netboot 安装器的主机指纹写入 known_hosts
    $sshArgs = @("-p", "22", "-o", "BatchMode=yes", "-o", "ConnectTimeout=6", "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=NUL")
    if (Test-Path -LiteralPath $privKey) {
        $sshArgs += @("-i", $privKey)
    }
    $sshArgs += @("root@${HostIp}", "grep '^PRETTY_NAME=' /etc/os-release 2>/dev/null | cut -d= -f2- | tr -d '""'")

    $out = & ssh @sshArgs 2>$null
    if ($LASTEXITCODE -eq 0 -and $out -match "Debian.*13|trixie") {
        $online = $true
        $osPretty = ($out | Select-Object -First 1).Trim()
        break
    }
    Write-Host ("  [{0}] 仍在安装中，15 秒后重试..." -f (Get-Date -Format "HH:mm:ss")) -ForegroundColor DarkGray
    Start-Sleep -Seconds 15
}

if ($online) {
    Write-Host ""
    Write-Host "[ OK ] Debian 13 重装完成并已上线: $osPretty" -ForegroundColor Green
    Write-Host "       现在可直接执行第二步（免密登录，无需再输 root 密码）：" -ForegroundColor Green
    Write-Host "       .\deploy-vps.ps1 -HostIp $HostIp -NodeName `"JP-Tokyo-01`" -NodeDomain `"jp1.example.com`" -SshAlias jp1" -ForegroundColor White
} else {
    Write-Warning "超过 ${WaitTimeoutMinutes} 分钟仍未检测到 Debian 13 上线，请通过云厂商 VNC 检查安装进度。"
    Write-Host "上线后执行第二步: .\deploy-vps.ps1 -HostIp $HostIp -NodeName `"节点名`" -SshAlias 别名"
}
