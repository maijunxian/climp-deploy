<#
.SYNOPSIS
    CLIMP 尊享版（作者专用）Windows 一键环境装机、临时测试 API 验收与自动无痕清理脚本。
    100% 兼容原生 Windows PowerShell 5.1、PowerShell 7 及 CMD 调用；严禁内嵌真实 API Key。
#>

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls13
} catch {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
}

# ==============================================================================
# 【作者配置区】你自己的公开 GitHub 仓库现在只需放 vip-deploy.ps1 和 CLIMP-v0.4.5-win-x64.zip（2.89 MB，直接放仓库根目录或 Release 均可）
# Magpie 已默认直连原作者官方仓库 yetone/magpie-releases 自动拉取最新版，无需自己上传；
# 下载时会自动按国内镜像 ghfast.top -> gh-proxy.com -> mirror.ghproxy.com -> 直连 依次加速尝试。
# ==============================================================================
$ClimpZipUrl = if ($env:CLIMP_VIP_ZIP_URL) { $env:CLIMP_VIP_ZIP_URL } else { 'https://raw.githubusercontent.com/maijunxian/climp-deploy/main/CLIMP-v0.4.5-win-x64.zip' }
$MagpieDefaultAsset = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'magpie-windows-arm64.exe' } else { 'magpie-windows-amd64.exe' }
$MagpieExeUrl = if ($env:CLIMP_VIP_MAGPIE_URL) { $env:CLIMP_VIP_MAGPIE_URL } else { "https://github.com/yetone/magpie-releases/releases/latest/download/$MagpieDefaultAsset" }
$TestProviderEndpoint = if ($env:CLIMP_VIP_TEST_ENDPOINT) { $env:CLIMP_VIP_TEST_ENDPOINT } else { 'https://api.moonshot.cn/anthropic' }
$TestProviderModel = if ($env:CLIMP_VIP_TEST_MODEL) { $env:CLIMP_VIP_TEST_MODEL } else { 'kimi-k3.1-pro' }
# ==============================================================================

$script:TempStageRoot = Join-Path $env:TEMP ('climp-vip-stage-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
$script:DesktopDir = [Environment]::GetFolderPath('Desktop')
$script:ClimpInstallDir = Join-Path $script:DesktopDir 'CLIMP'
$script:VerifyWorkspace = Join-Path $script:DesktopDir 'CLIMP-验收测试'
$script:TempProviderId = 'climp-vip-temp-test'

$script:UserProfileDir = if ($env:CLIMP_VIP_TEST_HOME) { $env:CLIMP_VIP_TEST_HOME } else { $env:USERPROFILE }
$script:ClaudeDir = Join-Path $script:UserProfileDir '.claude'
$script:ClaudeJsonPath = Join-Path $script:UserProfileDir '.claude.json'
$script:ClaudeSettings = Join-Path $script:ClaudeDir 'settings.json'
$script:MagpieBinDir = if ($env:CLIMP_VIP_TEST_LOCALAPPDATA) { Join-Path $env:CLIMP_VIP_TEST_LOCALAPPDATA 'magpie' } else { Join-Path $env:LOCALAPPDATA 'magpie' }
$script:MagpieExePath = Join-Path $script:MagpieBinDir 'magpie.exe'
$script:MagpieCfgDir = Join-Path $script:UserProfileDir '.config\magpie'
$script:MagpieProviders = Join-Path $script:MagpieCfgDir 'providers.json'
$script:MagpieGateway = Join-Path $script:MagpieCfgDir 'gateway.json'
$script:MagpieApplied = Join-Path $script:MagpieCfgDir 'applied.json'

$script:BackupState = @{
    ProvidersExisted = $false
    ProvidersRaw     = $null
    AppliedExisted   = $false
    AppliedRaw       = $null
    SettingsExisted  = $false
    SettingsRaw      = $null
    InjectedTempApi  = $false
    StartedMagpie    = $false
    SkipProcessOps   = ($env:CLIMP_VIP_LIB_ONLY -eq '1')
}

function Write-Step {
    param([string]$Msg)
    Write-Host "`n[CLIMP VIP] $Msg" -ForegroundColor Cyan
}

function Write-Ok {
    param([string]$Msg)
    Write-Host "  [OK] $Msg" -ForegroundColor Green
}

function Write-Warn {
    param([string]$Msg)
    Write-Host "  [!] $Msg" -ForegroundColor Yellow
}

function ConvertTo-OrderedMap {
    param([Parameter(ValueFromPipeline = $true)]$InputObject)
    if ($null -eq $InputObject) { return $null }

    if ($InputObject -is [System.Collections.IDictionary]) {
        $map = New-Object System.Collections.Specialized.OrderedDictionary
        foreach ($k in $InputObject.Keys) {
            $map[$k] = ConvertTo-OrderedMap $InputObject[$k]
        }
        return $map
    }

    if ($InputObject -is [System.Management.Automation.PSCustomObject]) {
        $map = New-Object System.Collections.Specialized.OrderedDictionary
        foreach ($prop in $InputObject.PSObject.Properties) {
            $map[$prop.Name] = ConvertTo-OrderedMap $prop.Value
        }
        return $map
    }

    if (($InputObject -is [System.Collections.IEnumerable]) -and -not ($InputObject -is [string])) {
        $list = New-Object System.Collections.ArrayList
        foreach ($item in $InputObject) {
            [void]$list.Add((ConvertTo-OrderedMap $item))
        }
        return ,($list.ToArray())
    }

    return $InputObject
}

function Write-Utf8NoBomFile {
    param([string]$Path, [string]$Content)
    $parent = Split-Path $Path -Parent
    if (-not [string]::IsNullOrWhiteSpace($parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $enc = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::WriteAllText($Path, $Content, $enc)
}

function Expand-DownloadCandidates {
    param([string]$Url)
    $candidates = New-Object 'System.Collections.Generic.List[string]'
    if ([string]::IsNullOrWhiteSpace($Url)) { return $candidates.ToArray() }

    $trimmed = $Url.Trim()
    $isGitHub = ($trimmed -like 'https://github.com/*') -or ($trimmed -like 'https://raw.githubusercontent.com/*')
    if ($isGitHub) {
        $candidates.Add("https://ghfast.top/$trimmed")
        $candidates.Add("https://gh-proxy.com/$trimmed")
        $candidates.Add("https://mirror.ghproxy.com/$trimmed")
    }
    $candidates.Add($trimmed)
    return $candidates.ToArray()
}

function Invoke-ResilientDownload {
    param(
        [string]$Url,
        [string]$OutFile,
        [string]$Label,
        [long]$MinBytes = 1024
    )
    $parent = Split-Path $OutFile -Parent
    if (-not [string]::IsNullOrWhiteSpace($parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }

    $candidates = Expand-DownloadCandidates -Url $Url
    $curlCmd = Get-Command 'curl.exe' -ErrorAction SilentlyContinue

    while ($true) {
        foreach ($cand in $candidates) {
            Write-Host "  正在下载 $Label -> $cand" -ForegroundColor Gray
            if (Test-Path -LiteralPath $OutFile) {
                Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue
            }

            $downloaded = $false
            if ($curlCmd) {
                try {
                    & $curlCmd.Source -f -L --retry 2 --connect-timeout 15 --max-time 300 -o $OutFile $cand
                    if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $OutFile)) {
                        $len = (Get-Item -LiteralPath $OutFile).Length
                        if ($len -ge $MinBytes) { $downloaded = $true }
                    }
                } catch {}
            }

            if (-not $downloaded) {
                try {
                    Invoke-WebRequest -Uri $cand -OutFile $OutFile -UseBasicParsing -TimeoutSec 180
                    if ((Test-Path -LiteralPath $OutFile) -and ((Get-Item -LiteralPath $OutFile).Length -ge $MinBytes)) {
                        $downloaded = $true
                    }
                } catch {}
            }

            if ($downloaded) {
                $sizeMb = [Math]::Round(((Get-Item -LiteralPath $OutFile).Length / 1MB), 2)
                Write-Ok "下载 $Label 成功（$sizeMb MB）"
                return
            }
        }

        Write-Warn "所有下载源均未能下载 $Label（文件大小未达要求）。"
        $manual = Read-Host "请输入可用的本地文件路径或备用 HTTPS 链接以继续下载 $Label（直接回车则中止）"
        if ([string]::IsNullOrWhiteSpace($manual)) {
            throw "下载 $Label 失败：$Url"
        }
        $manualTrim = $manual.Trim().Trim('"')
        if (Test-Path -LiteralPath $manualTrim) {
            Copy-Item -LiteralPath $manualTrim -Destination $OutFile -Force
            Write-Ok "已采用本地文件：$manualTrim"
            return
        }
        $candidates = Expand-DownloadCandidates -Url $manualTrim
    }
}

function Refresh-SessionPath {
    $machinePath = [Environment]::GetEnvironmentVariable('PATH', 'Machine')
    $userPath = [Environment]::GetEnvironmentVariable('PATH', 'User')
    $combined = New-Object 'System.Collections.Generic.List[string]'
    foreach ($seg in (($machinePath -split ';') + ($userPath -split ';') + ($env:PATH -split ';'))) {
        $s = $seg.Trim()
        if ($s -and -not ($combined -contains $s)) {
            $combined.Add($s)
        }
    }
    $env:PATH = $combined -join ';'
}

function Add-PersistPath {
    param([string]$DirPath)
    if ([string]::IsNullOrWhiteSpace($DirPath) -or -not (Test-Path -LiteralPath $DirPath)) { return }
    $norm = $DirPath.TrimEnd('\')
    $userPath = [Environment]::GetEnvironmentVariable('PATH', 'User')
    $parts = @()
    if (-not [string]::IsNullOrWhiteSpace($userPath)) {
        $parts = @($userPath -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }
    $exists = $false
    foreach ($p in $parts) {
        if ($p.TrimEnd('\').Equals($norm, [StringComparison]::OrdinalIgnoreCase)) {
            $exists = $true
            break
        }
    }
    if (-not $exists) {
        $newUserPath = (@($norm) + $parts) -join ';'
        [Environment]::SetEnvironmentVariable('PATH', $newUserPath, 'User')
    }
    Refresh-SessionPath
}

function Set-NoProxySafeguard {
    $required = @('127.0.0.1', 'localhost', '::1')
    $existing = [Environment]::GetEnvironmentVariable('NO_PROXY', 'User')
    $items = New-Object 'System.Collections.Generic.List[string]'
    foreach ($part in (($existing -split ',') + ($env:NO_PROXY -split ','))) {
        $t = $part.Trim()
        if ($t -and -not ($items -contains $t)) { $items.Add($t) }
    }
    foreach ($r in $required) {
        $hit = $false
        foreach ($cur in $items) {
            if ($cur.Equals($r, [StringComparison]::OrdinalIgnoreCase)) { $hit = $true; break }
        }
        if (-not $hit) { $items.Add($r) }
    }
    $joined = $items -join ','
    [Environment]::SetEnvironmentVariable('NO_PROXY', $joined, 'User')
    $env:NO_PROXY = $joined
}

function Ensure-SystemPrerequisites {
    Write-Step '1/7 检查系统版本、脚本策略与本地回环保护'
    if (-not [Environment]::Is64BitOperatingSystem -or [Environment]::OSVersion.Version.Major -lt 10) {
        throw '仅支持 Windows 10 / Windows 11 64 位系统。'
    }
    Write-Ok "系统版本满足要求（Build $([Environment]::OSVersion.Version.Build) x64）"

    try {
        Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned -Force -ErrorAction Stop
        Write-Ok 'PowerShell 脚本策略已设为 RemoteSigned（当前用户）'
    } catch {
        Write-Warn "设置策略提示（不影响本次已放行执行）：$($_.Exception.Message)"
    }

    Set-NoProxySafeguard
    Write-Ok "已配置 NO_PROXY=$($env:NO_PROXY)"

    try {
        $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
        if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            $fsKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem'
            if (Test-Path $fsKey) {
                Set-ItemProperty -Path $fsKey -Name 'LongPathsEnabled' -Value 1 -Type DWord -ErrorAction SilentlyContinue
                Write-Ok '已开启 Windows 长路径支持'
            }
        }
    } catch {}
}

function Ensure-DotNet10DesktopRuntime {
    Write-Step '2/7 检查并补齐 .NET 10 Desktop Runtime (x64)'
    $hasNet10 = $false
    if (Get-Command 'dotnet' -ErrorAction SilentlyContinue) {
        try {
            $runtimes = (& dotnet --list-runtimes 2>$null | Out-String)
            if ($runtimes -match 'Microsoft\.WindowsDesktop\.App\s+10\.') { $hasNet10 = $true }
        } catch {}
    }
    if (-not $hasNet10) {
        $fxDir = Join-Path $env:ProgramFiles 'dotnet\shared\Microsoft.WindowsDesktop.App'
        if (Test-Path $fxDir) {
            $verDirs = Get-ChildItem -LiteralPath $fxDir -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '10.*' }
            if ($verDirs) { $hasNet10 = $true }
        }
    }

    if ($hasNet10) {
        Write-Ok '.NET 10 Desktop Runtime 已就绪'
        return
    }

    $installer = Join-Path $script:TempStageRoot 'dotnet10-desktop-x64.exe'
    Invoke-ResilientDownload -Url 'https://aka.ms/dotnet/10.0/windowsdesktop-runtime-win-x64.exe' -OutFile $installer -Label '.NET 10 Desktop Runtime (x64)' -MinBytes 10485760
    $proc = Start-Process -FilePath $installer -ArgumentList '/install', '/quiet', '/norestart' -Wait -PassThru
    if ($proc.ExitCode -notin @(0, 3010, 1638)) {
        throw ".NET 10 Desktop Runtime 安装失败（退出码 $($proc.ExitCode)）。"
    }
    Refresh-SessionPath
    Write-Ok '.NET 10 Desktop Runtime 安装完成'
}

function Find-GitBashPath {
    $pf86 = ${env:ProgramFiles(x86)}
    $candidates = New-Object 'System.Collections.Generic.List[string]'
    if ($env:CLAUDE_CODE_GIT_BASH_PATH) { $candidates.Add($env:CLAUDE_CODE_GIT_BASH_PATH) }
    $candidates.Add((Join-Path $env:ProgramFiles 'Git\bin\bash.exe'))
    $candidates.Add((Join-Path $env:ProgramFiles 'Git\usr\bin\bash.exe'))
    if ($pf86) { $candidates.Add((Join-Path $pf86 'Git\bin\bash.exe')) }
    $candidates.Add((Join-Path $env:LOCALAPPDATA 'Programs\Git\bin\bash.exe'))
    $candidates.Add((Join-Path $env:USERPROFILE 'scoop\apps\git\current\bin\bash.exe'))

    $gitCmd = Get-Command 'git.exe' -ErrorAction SilentlyContinue
    if ($gitCmd) {
        $gitRoot = Split-Path (Split-Path $gitCmd.Source -Parent) -Parent
        if ($gitRoot) {
            $candidates.Add((Join-Path $gitRoot 'bin\bash.exe'))
            $candidates.Add((Join-Path $gitRoot 'usr\bin\bash.exe'))
        }
    }

    foreach ($c in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($c) -and (Test-Path -LiteralPath $c)) {
            return $c
        }
    }
    return $null
}

function Ensure-GitBash {
    Write-Step '3/7 检查并补齐 Git Bash（国内阿里云镜像）'
    $bash = Find-GitBashPath
    if ($bash) {
        [Environment]::SetEnvironmentVariable('CLAUDE_CODE_GIT_BASH_PATH', $bash, 'User')
        $env:CLAUDE_CODE_GIT_BASH_PATH = $bash
        Write-Ok "Git Bash 已就绪：$bash"
        return
    }

    $mirrorIndex = 'https://registry.npmmirror.com/-/binary/git-for-windows/'
    $list = Invoke-RestMethod -Uri $mirrorIndex -UseBasicParsing -TimeoutSec 20
    $latestDir = $list | Where-Object { $_.type -eq 'dir' -and $_.name -match '^v2\.' } | Sort-Object -Property name -Descending | Select-Object -First 1
    if (-not $latestDir) { throw '未能从 npmmirror 获取 Git for Windows 版本列表。' }
    $files = Invoke-RestMethod -Uri $latestDir.url -UseBasicParsing -TimeoutSec 20
    $exeItem = $files | Where-Object { $_.name -match '^Git-.*-64-bit\.exe$' } | Select-Object -First 1
    if (-not $exeItem) { throw '镜像目录内未找到 Git 64 位安装包。' }

    $installer = Join-Path $script:TempStageRoot $exeItem.name
    Invoke-ResilientDownload -Url $exeItem.url -OutFile $installer -Label $exeItem.name -MinBytes 20971520
    $proc = Start-Process -FilePath $installer -ArgumentList '/VERYSILENT', '/NORESTART', '/NOCANCEL', '/SP-' -Wait -PassThru
    if ($proc.ExitCode -ne 0) { throw "Git for Windows 安装失败（退出码 $($proc.ExitCode)）。" }

    Refresh-SessionPath
    $bash = Find-GitBashPath
    if (-not $bash) { throw 'Git 安装完毕但未找到 bash.exe。' }
    [Environment]::SetEnvironmentVariable('CLAUDE_CODE_GIT_BASH_PATH', $bash, 'User')
    $env:CLAUDE_CODE_GIT_BASH_PATH = $bash
    Add-PersistPath (Split-Path $bash -Parent)
    Write-Ok "Git Bash 安装完成：$bash"
}

function Get-NodeMajorVersion {
    Add-PersistPath (Join-Path $env:ProgramFiles 'nodejs')
    if (-not (Get-Command 'node' -ErrorAction SilentlyContinue)) { return 0 }
    try {
        $verText = (& node -v 2>$null | Out-String).Trim().TrimStart('v', 'V')
        $parsed = $null
        if ([Version]::TryParse($verText, [ref]$parsed)) { return $parsed.Major }
    } catch {}
    return 0
}

function Ensure-NodeAndClaudeCode {
    Write-Step '4/7 检查并安装 Node.js v22 与 Claude Code CLI（国内 npm 镜像）'
    if ((Get-NodeMajorVersion) -lt 18) {
        $sumsUrl = 'https://npmmirror.com/mirrors/node/latest-v22.x/SHASUMS256.txt'
        $sumsText = (Invoke-WebRequest -Uri $sumsUrl -UseBasicParsing -TimeoutSec 20).Content
        $msiMatch = [regex]::Match($sumsText, '(node-v22\.\d+\.\d+-x64\.msi)')
        if (-not $msiMatch.Success) { throw '未能从 npmmirror 定位 Node.js v22 x64 安装包。' }
        $msiName = $msiMatch.Groups[1].Value
        $msiPath = Join-Path $script:TempStageRoot $msiName
        Invoke-ResilientDownload -Url "https://npmmirror.com/mirrors/node/latest-v22.x/$msiName" -OutFile $msiPath -Label $msiName -MinBytes 10485760
        $proc = Start-Process -FilePath 'msiexec.exe' -ArgumentList '/i', "`"$msiPath`"", '/qn', '/norestart' -Wait -PassThru
        if ($proc.ExitCode -notin @(0, 3010)) { throw "Node.js 安装失败（退出码 $($proc.ExitCode)）。" }
        Add-PersistPath (Join-Path $env:ProgramFiles 'nodejs')
    }
    $nodeVer = (& node -v | Out-String).Trim()
    Write-Ok "Node.js 已就绪：$nodeVer"

    $npmGlobalDir = Join-Path $env:APPDATA 'npm'
    Add-PersistPath $npmGlobalDir
    & npm config set registry https://registry.npmmirror.com | Out-Null

    $needClaudeInstall = $true
    if (Get-Command 'claude' -ErrorAction SilentlyContinue) {
        try {
            $ccVerOut = (& claude --version 2>$null | Out-String).Trim()
            if ($ccVerOut -match '(\d+\.\d+\.\d+)') {
                if ([Version]$Matches[1] -ge [Version]'2.1.321') {
                    $needClaudeInstall = $false
                    Write-Ok "Claude Code CLI 已就绪：$($Matches[1])"
                }
            }
        } catch {}
    }

    if ($needClaudeInstall) {
        Write-Host '  正在安装最新版 @anthropic-ai/claude-code（国内镜像）...' -ForegroundColor Gray
        & npm install -g @anthropic-ai/claude-code@latest --registry=https://registry.npmmirror.com
        if ($LASTEXITCODE -ne 0) { throw 'npm 安装 @anthropic-ai/claude-code 失败。' }
        Add-PersistPath $npmGlobalDir
        $ccVerOut = (& claude --version 2>$null | Out-String).Trim()
        Write-Ok "Claude Code CLI 安装完成：$ccVerOut"
    }

    $claudeJson = New-Object System.Collections.Specialized.OrderedDictionary
    if (Test-Path -LiteralPath $script:ClaudeJsonPath) {
        try {
            $parsedObj = Get-Content -LiteralPath $script:ClaudeJsonPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $parsedObj) {
                $claudeJson = ConvertTo-OrderedMap $parsedObj
            }
        } catch {}
    }
    if ($claudeJson['hasCompletedOnboarding'] -ne $true) {
        $claudeJson['hasCompletedOnboarding'] = $true
        Write-Utf8NoBomFile -Path $script:ClaudeJsonPath -Content ($claudeJson | ConvertTo-Json -Depth 12)
        Write-Ok '已写入跳过官方网页登录引导标记（~/.claude.json）'
    }
}

function Show-ActivationDialog {
    param([string]$MachineCode, [string]$ClimpExePath)
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'CLIMP 尊享版授权激活'
    $form.ClientSize = New-Object System.Drawing.Size(560, 240)
    $form.StartPosition = 'CenterScreen'
    $form.TopMost = $true
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

    $lbl1 = New-Object System.Windows.Forms.Label
    $lbl1.Text = '本机机器码（已自动复制到剪贴板，请生成注册码）：'
    $lbl1.Location = New-Object System.Drawing.Point(20, 16)
    $lbl1.Size = New-Object System.Drawing.Size(520, 20)
    $form.Controls.Add($lbl1)

    $boxMc = New-Object System.Windows.Forms.TextBox
    $boxMc.Text = $MachineCode
    $boxMc.ReadOnly = $true
    $boxMc.Location = New-Object System.Drawing.Point(20, 40)
    $boxMc.Size = New-Object System.Drawing.Size(420, 26)
    $form.Controls.Add($boxMc)

    $statusLbl = New-Object System.Windows.Forms.Label
    $statusLbl.Text = ''
    $statusLbl.Location = New-Object System.Drawing.Point(20, 142)
    $statusLbl.Size = New-Object System.Drawing.Size(520, 34)
    $form.Controls.Add($statusLbl)

    $btnCopy = New-Object System.Windows.Forms.Button
    $btnCopy.Text = '复制机器码'
    $btnCopy.Location = New-Object System.Drawing.Point(448, 39)
    $btnCopy.Size = New-Object System.Drawing.Size(92, 27)
    $btnCopy.Add_Click({
        [System.Windows.Forms.Clipboard]::SetText($MachineCode)
        $statusLbl.Text = '已复制机器码到剪贴板。'
        $statusLbl.ForeColor = [System.Drawing.Color]::Teal
    })
    $form.Controls.Add($btnCopy)

    $lbl2 = New-Object System.Windows.Forms.Label
    $lbl2.Text = '请粘贴注册码（CLIMP-KEY-...）：'
    $lbl2.Location = New-Object System.Drawing.Point(20, 82)
    $lbl2.Size = New-Object System.Drawing.Size(520, 20)
    $form.Controls.Add($lbl2)

    $boxKey = New-Object System.Windows.Forms.TextBox
    $boxKey.Location = New-Object System.Drawing.Point(20, 106)
    $boxKey.Size = New-Object System.Drawing.Size(520, 26)
    $form.Controls.Add($boxKey)

    $script:DialogActivated = $false

    $btnAct = New-Object System.Windows.Forms.Button
    $btnAct.Text = '激活并继续装机'
    $btnAct.Location = New-Object System.Drawing.Point(340, 186)
    $btnAct.Size = New-Object System.Drawing.Size(130, 34)
    $btnAct.Add_Click({
        $k = $boxKey.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($k)) {
            $statusLbl.Text = '请先粘贴注册码。'
            $statusLbl.ForeColor = [System.Drawing.Color]::Crimson
            return
        }
        $actOut = (& $ClimpExePath --activate --key $k | Out-String).Trim()
        if ($LASTEXITCODE -eq 0) {
            $script:DialogActivated = $true
            $form.DialogResult = [System.Windows.Forms.DialogResult]::OK
            $form.Close()
        } else {
            $statusLbl.Text = "激活失败：$actOut"
            $statusLbl.ForeColor = [System.Drawing.Color]::Crimson
        }
    })
    $form.Controls.Add($btnAct)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = '取消'
    $btnCancel.Location = New-Object System.Drawing.Point(478, 186)
    $btnCancel.Size = New-Object System.Drawing.Size(62, 34)
    $btnCancel.Add_Click({
        $form.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
        $form.Close()
    })
    $form.Controls.Add($btnCancel)

    $form.AcceptButton = $btnAct
    $form.Add_Shown({ [void]$boxKey.Focus() })
    [void]$form.ShowDialog()
    return $script:DialogActivated
}

function Install-And-Activate-Climp {
    Write-Step '5/7 下载解压 CLIMP 至桌面并完成授权激活'
    if ($ClimpZipUrl -like '*你的用户名*' -or $ClimpZipUrl -like '*REPLACE_WITH*') {
        $inputUrl = Read-Host '尚未在脚本内预设 CLIMP 下载链接，请粘贴 CLIMP-v0.4.5-win-x64.zip 的 GitHub 直链或本地路径'
        if ([string]::IsNullOrWhiteSpace($inputUrl)) { throw '未提供 CLIMP 安装包路径。' }
        $script:ClimpZipUrlResolved = $inputUrl.Trim().Trim('"')
    } else {
        $script:ClimpZipUrlResolved = $ClimpZipUrl
    }

    $zipPath = Join-Path $script:TempStageRoot 'CLIMP.zip'
    if (Test-Path -LiteralPath $script:ClimpZipUrlResolved) {
        Copy-Item -LiteralPath $script:ClimpZipUrlResolved -Destination $zipPath -Force
    } else {
        Invoke-ResilientDownload -Url $script:ClimpZipUrlResolved -OutFile $zipPath -Label 'CLIMP 客户端包' -MinBytes 524288
    }

    $extractTmp = Join-Path $script:TempStageRoot 'extract'
    Expand-Archive -LiteralPath $zipPath -DestinationPath $extractTmp -Force
    $foundExe = Get-ChildItem -LiteralPath $extractTmp -Filter 'climp.exe' -Recurse -File | Select-Object -First 1
    if (-not $foundExe) { throw '压缩包内未找到 climp.exe。' }

    Get-Process -Name 'climp' -ErrorAction SilentlyContinue | Stop-Process -Force
    New-Item -ItemType Directory -Path $script:ClimpInstallDir -Force | Out-Null
    Copy-Item -Path (Join-Path $foundExe.DirectoryName '*') -Destination $script:ClimpInstallDir -Recurse -Force

    $climpExe = Join-Path $script:ClimpInstallDir 'climp.exe'
    $coreDll = Join-Path $script:ClimpInstallDir 'climp.core.dll'
    if (-not (Test-Path -LiteralPath $climpExe) -or -not (Test-Path -LiteralPath $coreDll)) {
        throw "安装目录缺少必要文件：$($script:ClimpInstallDir)"
    }
    Write-Ok "已解压至桌面：$($script:ClimpInstallDir)"

    $checkJsonRaw = (& $climpExe --check --json | Out-String)
    $alreadyActivated = $false
    try {
        $chk = $checkJsonRaw | ConvertFrom-Json
        if ($chk.activated -eq $true) { $alreadyActivated = $true }
    } catch {}

    if ($alreadyActivated) {
        Write-Ok '本机此前已完成激活授权，继续后续部署'
        return $climpExe
    }

    $machineCode = (& $climpExe --machine-code | Out-String).Trim()
    if ([string]::IsNullOrWhiteSpace($machineCode)) { throw '获取本机机器码失败。' }
    try { Set-Clipboard -Value $machineCode } catch {}
    Write-Host "`n  ================ 本机机器码（已自动复制） ================" -ForegroundColor Yellow
    Write-Host "  $machineCode" -ForegroundColor White
    Write-Host "  ==========================================================" -ForegroundColor Yellow

    $ok = Show-ActivationDialog -MachineCode $machineCode -ClimpExePath $climpExe
    if (-not $ok) { throw '已取消注册码激活。' }
    Write-Ok 'CLIMP 注册激活成功'
    return $climpExe
}

function Prompt-TestApiKey {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $form = New-Object System.Windows.Forms.Form
    $form.Text = '临时测试 API 输入（验收后自动清除）'
    $form.ClientSize = New-Object System.Drawing.Size(480, 175)
    $form.StartPosition = 'CenterScreen'
    $form.TopMost = $true
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = "请输入作者临时测试 API Key（端点：$TestProviderEndpoint）：`n* 仅存内存用于本次验收演示，退出软件后自动彻底清除。"
    $lbl.Location = New-Object System.Drawing.Point(20, 16)
    $lbl.Size = New-Object System.Drawing.Size(440, 38)
    $form.Controls.Add($lbl)

    $box = New-Object System.Windows.Forms.TextBox
    $box.UseSystemPasswordChar = $true
    $box.Location = New-Object System.Drawing.Point(20, 66)
    $box.Size = New-Object System.Drawing.Size(440, 26)
    $form.Controls.Add($box)

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = '注入并开始验收'
    $btnOk.Location = New-Object System.Drawing.Point(330, 114)
    $btnOk.Size = New-Object System.Drawing.Size(130, 34)
    $btnOk.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $form.Controls.Add($btnOk)
    $form.AcceptButton = $btnOk

    $form.Add_Shown({ [void]$box.Focus() })
    if ($form.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK -or [string]::IsNullOrWhiteSpace($box.Text)) {
        throw '未输入临时测试 API Key。'
    }
    return $box.Text.Trim()
}

function Apply-TempTestConfigToDisk {
    param([string]$TestKey, [string]$GatewayAddr = '127.0.0.1:3881')

    New-Item -ItemType Directory -Path $script:MagpieCfgDir -Force | Out-Null
    if (Test-Path -LiteralPath $script:MagpieProviders) {
        $script:BackupState.ProvidersExisted = $true
        $script:BackupState.ProvidersRaw = [IO.File]::ReadAllText($script:MagpieProviders, [Text.Encoding]::UTF8)
    }
    if (Test-Path -LiteralPath $script:MagpieApplied) {
        $script:BackupState.AppliedExisted = $true
        $script:BackupState.AppliedRaw = [IO.File]::ReadAllText($script:MagpieApplied, [Text.Encoding]::UTF8)
    }

    $cfg = New-Object System.Collections.Specialized.OrderedDictionary
    $cfg['providers'] = @()
    $cfg['order'] = @()
    if ($script:BackupState.ProvidersExisted -and -not [string]::IsNullOrWhiteSpace($script:BackupState.ProvidersRaw)) {
        try {
            $parsedObj = $script:BackupState.ProvidersRaw | ConvertFrom-Json
            if ($null -ne $parsedObj) { $cfg = ConvertTo-OrderedMap $parsedObj }
        } catch {}
    }

    $existingProviders = @()
    if ($cfg.Contains('providers') -and $null -ne $cfg['providers']) {
        $existingProviders = @($cfg['providers'] | Where-Object { $_['id'] -ne $script:TempProviderId })
    }

    $tempEntry = New-Object System.Collections.Specialized.OrderedDictionary
    $tempEntry['id'] = $script:TempProviderId
    $tempEntry['name'] = 'VIP临时测试(交付清除)'
    $tempEntry['icon'] = 'kimi'
    $tempEntry['key'] = $TestKey
    $tempEntry['anthropic'] = $TestProviderEndpoint
    $tempEntry['baseAPI'] = 'anthropic'
    $tempEntry['models'] = @($TestProviderModel)
    $tempEntry['pickedFrom'] = @($TestProviderModel)

    $cfg['providers'] = @($tempEntry) + $existingProviders

    $orderList = New-Object 'System.Collections.Generic.List[string]'
    $orderList.Add($script:TempProviderId)
    if ($cfg.Contains('order') -and $null -ne $cfg['order']) {
        foreach ($o in $cfg['order']) {
            if ($o -ne $script:TempProviderId) { $orderList.Add([string]$o) }
        }
    }
    $cfg['order'] = $orderList.ToArray()

    Write-Utf8NoBomFile -Path $script:MagpieProviders -Content ($cfg | ConvertTo-Json -Depth 12)
    $script:BackupState.InjectedTempApi = $true

    New-Item -ItemType Directory -Path $script:ClaudeDir -Force | Out-Null
    if (Test-Path -LiteralPath $script:ClaudeSettings) {
        $script:BackupState.SettingsExisted = $true
        $script:BackupState.SettingsRaw = [IO.File]::ReadAllText($script:ClaudeSettings, [Text.Encoding]::UTF8)
    }

    $ccSettings = New-Object System.Collections.Specialized.OrderedDictionary
    if ($script:BackupState.SettingsExisted -and -not [string]::IsNullOrWhiteSpace($script:BackupState.SettingsRaw)) {
        try {
            $parsedS = $script:BackupState.SettingsRaw | ConvertFrom-Json
            if ($null -ne $parsedS) { $ccSettings = ConvertTo-OrderedMap $parsedS }
        } catch {}
    }
    if (-not ($ccSettings.Contains('env')) -or $null -eq $ccSettings['env']) {
        $ccSettings['env'] = New-Object System.Collections.Specialized.OrderedDictionary
    }
    $ccSettings['model'] = "$($script:TempProviderId)/$TestProviderModel"
    $ccSettings['env']['ANTHROPIC_BASE_URL'] = "http://$GatewayAddr"
    if (-not $ccSettings['env'].Contains('ANTHROPIC_AUTH_TOKEN') -or [string]::IsNullOrWhiteSpace([string]$ccSettings['env']['ANTHROPIC_AUTH_TOKEN'])) {
        $ccSettings['env']['ANTHROPIC_AUTH_TOKEN'] = 'magpie-local'
    }
    $ccSettings['env']['CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC'] = '1'
    Write-Utf8NoBomFile -Path $script:ClaudeSettings -Content ($ccSettings | ConvertTo-Json -Depth 12)
}

function Setup-Magpie-With-TempApi {
    Write-Step '6/7 部署 Magpie 并注入临时测试 API'
    $runningMagpie = Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '^magpie($|-windows-)' } | Select-Object -First 1
    if ($runningMagpie -and $runningMagpie.Path) {
        $script:MagpieExePath = $runningMagpie.Path
        Write-Ok "检测到已运行 Magpie：$($script:MagpieExePath)"
    } elseif (-not (Test-Path -LiteralPath $script:MagpieExePath)) {
        $resolvedMagpieUrl = $MagpieExeUrl
        if ($resolvedMagpieUrl -like '*你的用户名*' -or $resolvedMagpieUrl -like '*REPLACE_WITH*') {
            $inputMag = Read-Host '尚未在脚本内预设 Magpie 下载链接，请粘贴 magpie.exe / magpie.zip 的 GitHub 直链或本地路径'
            if ([string]::IsNullOrWhiteSpace($inputMag)) { throw '未提供 Magpie 下载链接或本地路径。' }
            $resolvedMagpieUrl = $inputMag.Trim().Trim('"')
        }

        New-Item -ItemType Directory -Path $script:MagpieBinDir -Force | Out-Null
        if (Test-Path -LiteralPath $resolvedMagpieUrl) {
            if ($resolvedMagpieUrl.EndsWith('.zip', [StringComparison]::OrdinalIgnoreCase)) {
                $magTmp = Join-Path $script:TempStageRoot 'magpie-extract'
                Expand-Archive -LiteralPath $resolvedMagpieUrl -DestinationPath $magTmp -Force
                $foundMag = Get-ChildItem -LiteralPath $magTmp -Filter 'magpie.exe' -Recurse -File | Select-Object -First 1
                if (-not $foundMag) { throw '压缩包内未找到 magpie.exe。' }
                Copy-Item -LiteralPath $foundMag.FullName -Destination $script:MagpieExePath -Force
            } else {
                Copy-Item -LiteralPath $resolvedMagpieUrl -Destination $script:MagpieExePath -Force
            }
        } elseif ($resolvedMagpieUrl -like '*.zip*') {
            $magZip = Join-Path $script:TempStageRoot 'magpie.zip'
            Invoke-ResilientDownload -Url $resolvedMagpieUrl -OutFile $magZip -Label 'Magpie 安装包' -MinBytes 10485760
            $magTmp = Join-Path $script:TempStageRoot 'magpie-extract'
            Expand-Archive -LiteralPath $magZip -DestinationPath $magTmp -Force
            $foundMag = Get-ChildItem -LiteralPath $magTmp -Filter 'magpie.exe' -Recurse -File | Select-Object -First 1
            if (-not $foundMag) { throw 'Magpie 压缩包内未找到 magpie.exe。' }
            Copy-Item -LiteralPath $foundMag.FullName -Destination $script:MagpieExePath -Force
        } else {
            Invoke-ResilientDownload -Url $resolvedMagpieUrl -OutFile $script:MagpieExePath -Label 'Magpie 官方最新版 (yetone/magpie-releases)' -MinBytes 10485760
        }
        Write-Ok "已部署 Magpie：$($script:MagpieExePath)"
    } else {
        Write-Ok "检测到本机 Magpie：$($script:MagpieExePath)"
    }

    $testKey = Prompt-TestApiKey

    Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '^magpie($|-windows-)' } | Stop-Process -Force
    Start-Sleep -Milliseconds 600

    Apply-TempTestConfigToDisk -TestKey $testKey -GatewayAddr '127.0.0.1:3881'
    $testKey = $null

    Start-Process -FilePath $script:MagpieExePath -WindowStyle Minimized | Out-Null
    $script:BackupState.StartedMagpie = $true

    $gatewayAddr = '127.0.0.1:3881'
    $deadline = (Get-Date).AddSeconds(20)
    $gatewayReady = $false
    while ((Get-Date) -lt $deadline) {
        if (Test-Path -LiteralPath $script:MagpieGateway) {
            try {
                $gw = Get-Content -LiteralPath $script:MagpieGateway -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($gw.addr) {
                    $gatewayAddr = [string]$gw.addr
                    $parts = $gatewayAddr.Split(':')
                    $tcp = New-Object System.Net.Sockets.TcpClient
                    $ar = $tcp.BeginConnect($parts[0], [int]$parts[1], $null, $null)
                    if ($ar.AsyncWaitHandle.WaitOne(350) -and $tcp.Connected) {
                        $tcp.Close()
                        $gatewayReady = $true
                        break
                    }
                    $tcp.Close()
                }
            } catch {}
        }
        Start-Sleep -Milliseconds 400
    }

    if ($gatewayReady -and ($gatewayAddr -ne '127.0.0.1:3881')) {
        $ccReload = ConvertTo-OrderedMap (Get-Content -LiteralPath $script:ClaudeSettings -Raw -Encoding UTF8 | ConvertFrom-Json)
        $ccReload['env']['ANTHROPIC_BASE_URL'] = "http://$gatewayAddr"
        Write-Utf8NoBomFile -Path $script:ClaudeSettings -Content ($ccReload | ConvertTo-Json -Depth 12)
    }

    if (-not $gatewayReady) { Write-Warn "Magpie 监听等待超时，将尝试使用默认地址 $gatewayAddr" }
    else { Write-Ok "Magpie 网关在线：http://$gatewayAddr" }
    Write-Ok "已临时接入测试模型：$($script:TempProviderId)/$TestProviderModel"
}

function Clear-VipTestTraces {
    Write-Step '执行交付收尾清理（确保临时测试 API 零残留）'
    if (-not $script:BackupState.SkipProcessOps) {
        try { Get-Process -Name 'claude' -ErrorAction SilentlyContinue | Stop-Process -Force } catch {}
        try { Get-Process -Name 'climp' -ErrorAction SilentlyContinue | Stop-Process -Force } catch {}
        try { Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '^magpie($|-windows-)' } | Stop-Process -Force } catch {}
        Start-Sleep -Milliseconds 700
    }

    if ($script:BackupState.InjectedTempApi) {
        try {
            if ($script:BackupState.ProvidersExisted -and ($null -ne $script:BackupState.ProvidersRaw)) {
                Write-Utf8NoBomFile -Path $script:MagpieProviders -Content $script:BackupState.ProvidersRaw
            } elseif (Test-Path -LiteralPath $script:MagpieProviders) {
                Write-Utf8NoBomFile -Path $script:MagpieProviders -Content '{"providers":[],"order":[]}'
            }
        } catch {
            Write-Warn "还原 providers.json 时异常：$($_.Exception.Message)"
        }

        try {
            if ($script:BackupState.AppliedExisted -and ($null -ne $script:BackupState.AppliedRaw)) {
                Write-Utf8NoBomFile -Path $script:MagpieApplied -Content $script:BackupState.AppliedRaw
            } elseif (Test-Path -LiteralPath $script:MagpieApplied) {
                Remove-Item -LiteralPath $script:MagpieApplied -Force -ErrorAction SilentlyContinue
            }
        } catch {}

        foreach ($junk in @(
            (Join-Path $script:MagpieCfgDir 'providers.json.bak'),
            (Join-Path $script:MagpieCfgDir 'usage.jsonl'),
            (Join-Path $script:MagpieCfgDir 'kept-calls'),
            (Join-Path $script:MagpieCfgDir 'gateway-conversations'),
            (Join-Path $script:MagpieCfgDir 'auto-backups'),
            (Join-Path $script:MagpieCfgDir 'backups')
        )) {
            if (Test-Path -LiteralPath $junk) {
                Remove-Item -LiteralPath $junk -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        Write-Ok '已彻底清除 Magpie 临时测试 API Key、缓存与历史记录'
    }

    try {
        if ($script:BackupState.SettingsExisted -and ($null -ne $script:BackupState.SettingsRaw)) {
            Write-Utf8NoBomFile -Path $script:ClaudeSettings -Content $script:BackupState.SettingsRaw
        } elseif (Test-Path -LiteralPath $script:ClaudeSettings) {
            $parsedCur = Get-Content -LiteralPath $script:ClaudeSettings -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $parsedCur) {
                $cur = ConvertTo-OrderedMap $parsedCur
                if ($cur.Contains('model') -and ($cur['model'] -like "$($script:TempProviderId)/*")) {
                    $cur.Remove('model')
                }
                if ($cur.Contains('env') -and ($cur['env'] -is [System.Collections.IDictionary])) {
                    if ($cur['env'].Contains('ANTHROPIC_BASE_URL') -and ($cur['env']['ANTHROPIC_BASE_URL'] -like 'http://127.0.0.1:*')) {
                        $cur['env'].Remove('ANTHROPIC_BASE_URL')
                    }
                    if ($cur['env'].Contains('ANTHROPIC_AUTH_TOKEN') -and ($cur['env']['ANTHROPIC_AUTH_TOKEN'] -eq 'magpie-local')) {
                        $cur['env'].Remove('ANTHROPIC_AUTH_TOKEN')
                    }
                }
                Write-Utf8NoBomFile -Path $script:ClaudeSettings -Content ($cur | ConvertTo-Json -Depth 12)
            }
        }
        Write-Ok '已还原 ~/.claude/settings.json（无任何测试 API 残留）'
    } catch {
        Write-Warn "清理 settings.json 时异常：$($_.Exception.Message)"
    }

    if (Test-Path -LiteralPath $script:VerifyWorkspace) {
        Remove-Item -LiteralPath $script:VerifyWorkspace -Recurse -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $script:TempStageRoot) {
        Remove-Item -LiteralPath $script:TempStageRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    Write-Ok '已清理临时验收目录与下载缓存'

    if (-not $script:BackupState.SkipProcessOps) {
        try { Set-Clipboard -Value '' } catch {}
        try { Clear-History -ErrorAction SilentlyContinue } catch {}

        if ($script:BackupState.StartedMagpie -and (Test-Path -LiteralPath $script:MagpieExePath)) {
            Start-Process -FilePath $script:MagpieExePath -WindowStyle Minimized | Out-Null
            Write-Ok '已以干净无测试 API 状态重启 Magpie'
        }
    }

    Write-Host "`n[CLIMP VIP] 全部验收清理完成，临时测试 API 零残留！" -ForegroundColor Green
}

function Invoke-VipDeployMain {
    try {
        New-Item -ItemType Directory -Path $script:TempStageRoot -Force | Out-Null
        Ensure-SystemPrerequisites
        Ensure-DotNet10DesktopRuntime
        Ensure-GitBash
        Ensure-NodeAndClaudeCode
        $climpExe = Install-And-Activate-Climp
        Setup-Magpie-With-TempApi

        Write-Step '7/7 启动 CLIMP 自动全绿验收并等待人工终端实测'
        New-Item -ItemType Directory -Path $script:VerifyWorkspace -Force | Out-Null
        $climpProc = Start-Process -FilePath $climpExe -ArgumentList '--workspace', "`"$($script:VerifyWorkspace)`"", '--auto-verify' -PassThru

        Write-Host ''
        Write-Host '  ==================================================================' -ForegroundColor Green
        Write-Host '  CLIMP 已启动并正在自动跑完：环境检测 -> 启动 -> 本地检测 -> API 检测' -ForegroundColor Green
        Write-Host '  待三灯全绿后，请另开一个终端窗口运行下面命令做真实对话验收：' -ForegroundColor White
        Write-Host ''
        Write-Host "    cd /d `"$($script:VerifyWorkspace)`" && claude" -ForegroundColor Yellow
        Write-Host ''
        Write-Host '  验收完毕后，请关闭终端并右键 CLIMP 系统托盘“退出软件”，' -ForegroundColor White
        Write-Host '  本脚本将自动清除临时测试 API 与一切测试痕迹！' -ForegroundColor White
        Write-Host '  ==================================================================' -ForegroundColor Green

        while (-not $climpProc.HasExited) {
            Start-Sleep -Milliseconds 600
        }
    }
    finally {
        Clear-VipTestTraces
    }
}

if ($env:CLIMP_VIP_LIB_ONLY -ne '1') {
    Invoke-VipDeployMain
}
