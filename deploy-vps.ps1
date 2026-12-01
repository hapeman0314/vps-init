<#
.SYNOPSIS
  Windows 本地一键初始化新 VPS 并接入 PasarGuard 面板。

.DESCRIPTION
  自动读取本机 SSH 公钥，将 vps-init.sh 上传到全新 VPS 执行：
  - 创建运维用户（sudo 免密）并上传公钥
  - 切换 SSH 端口、禁用密码与 root 登录（防云厂商默认配置覆盖）
  - 配置 UFW 防火墙、开启 BBR + TCP 调优
  - 启动 PasarGuard Node 并自动注册到面板（Node + Host）
  - 执行完成后自动清理远端临时文件，并实测新端口私钥登录 + sudo 免密

.EXAMPLE
  .\deploy-vps.ps1 -HostIp 1.2.3.4 -NodeName "JP-Tokyo-01" -SshAlias jp1
.EXAMPLE
  .\deploy-vps.ps1 -HostIp 1.2.3.4 -NodeName "HK-01" -SshPort 2222 -InitPort 22 -PubKeyPath "$HOME\.ssh\id_ed25519.pub"
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$HostIp,

    [Parameter(Mandatory = $true)]
    [string]$NodeName,

    [string]$InitUser = "root",
    [int]$InitPort = 22,

    [string]$Username = "ops",
    [int]$SshPort = 2222,
    [string]$PubKeyPath = "",
    [string]$EnvFile = "$PSScriptRoot\vps-init.env",

    [string]$ProxyTcpPorts = "443",
    [string]$ProxyUdpPorts = "443",
    [string]$PanelUrl = "",
    [string]$PanelIp = "",
    [string]$PanelUser = "",
    [string]$NodeDomain = "",
    [int]$CoreConfigId = 0,
    [string]$UsageCoeff = "",

    [string]$HostRemark = "",
    [string]$HostAddress = "",
    [string]$HostInboundTag = "",
    [int]$HostPort = 0,
    [string]$HostSni = "",
    [string]$HostFingerprint = "",

    [string]$SshAlias = "",
    [switch]$SkipUpgrade,
    [switch]$SkipNode,
    [switch]$SkipPanel,
    [switch]$SkipHost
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
$pubKeyContent = (Get-Content -LiteralPath $PubKeyPath -Raw -Encoding UTF8).Trim()
if (-not $pubKeyContent) {
    throw "公钥文件为空: $PubKeyPath"
}

$initScriptPath = Join-Path $PSScriptRoot "vps-init.sh"
if (-not (Test-Path -LiteralPath $initScriptPath)) {
    throw "找不到 $initScriptPath"
}

# 2. 准备临时上传目录（统一转换为 LF 换行，避免 Windows CRLF 导致 bash 报错）
$tmpLocal = Join-Path ([System.IO.Path]::GetTempPath()) ("vps-init-" + [System.Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $tmpLocal -Force | Out-Null

try {
    $lfScript = (Get-Content -LiteralPath $initScriptPath -Raw -Encoding UTF8) -replace "`r`n", "`n"
    $localScriptLf = Join-Path $tmpLocal "vps-init.sh"
    [System.IO.File]::WriteAllText($localScriptLf, $lfScript, (New-Object System.Text.UTF8Encoding($false)))

    $localPubKey = Join-Path $tmpLocal "user.pub"
    [System.IO.File]::WriteAllText($localPubKey, ($pubKeyContent -replace "`r`n", "`n") + "`n", (New-Object System.Text.UTF8Encoding($false)))

    # 3. 组装临时 env 文件（CLI 参数优先于 vps-init.env；未配置 PANEL_PASS 时安全交互输入）
    $envLines = New-Object System.Collections.Generic.List[string]
    $envMap = @{}
    if (Test-Path -LiteralPath $EnvFile) {
        foreach ($line in (Get-Content -LiteralPath $EnvFile -Encoding UTF8)) {
            $envLines.Add($line)
            if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
                $k = $Matches[1]
                $v = $Matches[2].Trim().Trim('"').Trim("'")
                $envMap[$k] = $v
            }
        }
    }

    # 若未通过命令行显式传 -Username / -SshPort，则沿用 vps-init.env 中的值
    $effectiveUser = if ($PSBoundParameters.ContainsKey('Username')) { $Username } elseif ($envMap.ContainsKey('USERNAME') -and $envMap['USERNAME']) { $envMap['USERNAME'] } else { $Username }
    $effectivePort = if ($PSBoundParameters.ContainsKey('SshPort')) { $SshPort } elseif ($envMap.ContainsKey('SSH_PORT') -and $envMap['SSH_PORT']) { [int]$envMap['SSH_PORT'] } else { $SshPort }
    $hasPanelUrl = [bool]$PanelUrl -or ($envMap.ContainsKey('PANEL_URL') -and [bool]$envMap['PANEL_URL'])
    $hasPanelPass = $envMap.ContainsKey('PANEL_PASS') -and [bool]$envMap['PANEL_PASS']

    if (-not $SkipNode -and -not $SkipPanel -and $hasPanelUrl -and -not $hasPanelPass) {
        $sec = Read-Host -Prompt "请输入 PasarGuard 面板密码（直接回车跳过自动注册面板）" -AsSecureString
        $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try {
            $plainPass = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
        } finally {
            [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        }
        if ($plainPass) {
            $escapedPass = $plainPass.Replace("'", "'\''")
            $envLines.Add("PANEL_PASS='$escapedPass'")
        }
    }

    $envLines.Add("USERNAME='$effectiveUser'")
    $envLines.Add("SSH_PORT='$effectivePort'")
    $envLines.Add("NODE_NAME='$NodeName'")
    $envLines.Add("NODE_IP='$HostIp'")
    if ($PSBoundParameters.ContainsKey('ProxyTcpPorts')) { $envLines.Add("PROXY_TCP_PORTS='$ProxyTcpPorts'") }
    if ($PSBoundParameters.ContainsKey('ProxyUdpPorts')) { $envLines.Add("PROXY_UDP_PORTS='$ProxyUdpPorts'") }
    if ($PanelUrl)        { $envLines.Add("PANEL_URL='$PanelUrl'") }
    if ($PanelIp)         { $envLines.Add("PANEL_IP='$PanelIp'") }
    if ($PanelUser)       { $envLines.Add("PANEL_USER='$PanelUser'") }
    if ($NodeDomain)      { $envLines.Add("NODE_DOMAIN='$NodeDomain'") }
    if ($CoreConfigId -gt 0) { $envLines.Add("NODE_CORE_CONFIG_ID='$CoreConfigId'") }
    if ($UsageCoeff)      { $envLines.Add("NODE_USAGE_COEFF='$UsageCoeff'") }
    if ($HostRemark)      { $envLines.Add("HOST_REMARK='$HostRemark'") }
    if ($HostAddress)     { $envLines.Add("HOST_ADDRESS='$HostAddress'") }
    if ($HostInboundTag)  { $envLines.Add("HOST_INBOUND_TAG='$HostInboundTag'") }
    if ($HostPort -gt 0)  { $envLines.Add("HOST_PORT='$HostPort'") }
    if ($HostSni)         { $envLines.Add("HOST_SNI='$HostSni'") }
    if ($HostFingerprint) { $envLines.Add("HOST_FINGERPRINT='$HostFingerprint'") }
    if ($SkipUpgrade)     { $envLines.Add("UPGRADE_PACKAGES='false'") }
    if ($SkipNode)        { $envLines.Add("SKIP_NODE='true'") }
    if ($SkipPanel)       { $envLines.Add("SKIP_PANEL='true'") }
    if ($SkipHost)        { $envLines.Add("SKIP_HOST='true'") }

    $localEnv = Join-Path $tmpLocal "run.env"
    [System.IO.File]::WriteAllText($localEnv, ($envLines -join "`n") + "`n", (New-Object System.Text.UTF8Encoding($false)))

    # 4. 上传到远端临时目录并执行（加超时与心跳，防止跨境网络丢包导致无限卡死）
    $remoteDir = "/tmp/vps-init-" + [System.Guid]::NewGuid().ToString("N").Substring(0, 12)
    $target = "${InitUser}@${HostIp}"
    $privKey = $PubKeyPath -replace '\.pub$', ''
    $commonSshOpts = @(
        "-o", "ConnectTimeout=15",
        "-o", "ServerAliveInterval=15",
        "-o", "ServerAliveCountMax=3",
        "-o", "StrictHostKeyChecking=accept-new"
    )
    if (Test-Path -LiteralPath $privKey) {
        $commonSshOpts += @("-i", $privKey)
    }

    Write-Host "[1/3] 上传初始化脚本与本机公钥 ($PubKeyPath) 到 ${target}:${InitPort} ..." -ForegroundColor Cyan
    & ssh -p $InitPort @commonSshOpts $target "mkdir -p '$remoteDir' && chmod 700 '$remoteDir'"
    if ($LASTEXITCODE -ne 0) { throw "SSH 连接失败，请检查初始 IP/端口/认证方式。" }

    & scp -P $InitPort @commonSshOpts $localScriptLf $localPubKey $localEnv "${target}:${remoteDir}/"
    if ($LASTEXITCODE -ne 0) { throw "SCP 上传失败。" }

    Write-Host "[2/3] 在远端执行初始化脚本（结束后自动清除含密码的临时文件）..." -ForegroundColor Cyan
    $sudoPrefix = if ($InitUser -ne "root") { "sudo " } else { "" }
    $remoteCmd = "chmod 600 '$remoteDir/run.env' && trap '${sudoPrefix}rm -rf ""$remoteDir""' EXIT && ${sudoPrefix}bash '$remoteDir/vps-init.sh' --env-file '$remoteDir/run.env' --ssh-pubkey-file '$remoteDir/user.pub'"
    & ssh -t -p $InitPort @commonSshOpts $target $remoteCmd
    if ($LASTEXITCODE -ne 0) { throw "远端 vps-init.sh 执行失败（退出码 $LASTEXITCODE）。" }

    # 5. 验证新端口 + 私钥登录 + sudo 免密
    Write-Host "[3/3] 实测新端口私钥登录及 sudo 免密: ssh -p ${effectivePort} ${effectiveUser}@${HostIp} ..." -ForegroundColor Cyan
    $sshVerifyArgs = @("-p", "$effectivePort", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "StrictHostKeyChecking=accept-new")
    if (Test-Path -LiteralPath $privKey) {
        $sshVerifyArgs += @("-i", $privKey)
    }
    $sshVerifyArgs += @("${effectiveUser}@${HostIp}", "echo 'SSH OK:' \$(whoami) && sudo -n id -un")
    & ssh @sshVerifyArgs
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "新端口私钥验证失败！如果云厂商有外层安全组，请先在控制台放行 ${effectivePort}/tcp 后再测试。"
    } else {
        Write-Host "[ OK ] 私钥登录与 sudo 免密验证全部通过！" -ForegroundColor Green
    }

    # 6. 可选：写入本机 ~/.ssh/config 别名
    if ($SshAlias) {
        $sshConfigPath = Join-Path $HOME ".ssh\config"
        $existingCfg = if (Test-Path -LiteralPath $sshConfigPath) { Get-Content -LiteralPath $sshConfigPath -Raw -Encoding UTF8 } else { "" }
        if ($existingCfg -match "(?m)^Host\s+$([regex]::Escape($SshAlias))\s*$") {
            Write-Warning "~/.ssh/config 中已存在 Host $SshAlias，跳过自动追加。"
        } else {
            $idLine = if (Test-Path -LiteralPath $privKey) { "`n    IdentityFile $privKey" } else { "" }
            $block = @"

Host $SshAlias
    HostName $HostIp
    Port $effectivePort
    User $effectiveUser$idLine
"@
            Add-Content -LiteralPath $sshConfigPath -Value $block -Encoding UTF8
            Write-Host "[ OK ] 已追加 SSH 别名到 ~/.ssh/config，以后可直接运行: ssh $SshAlias" -ForegroundColor Green
        }
    }
} finally {
    Remove-Item -LiteralPath $tmpLocal -Recurse -Force -ErrorAction SilentlyContinue
}
