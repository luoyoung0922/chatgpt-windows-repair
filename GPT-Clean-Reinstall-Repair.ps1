#requires -Version 5.1
<#
.SYNOPSIS
  ChatGPT/Codex Windows clean reinstall and personal workspace repair.
.DESCRIPTION
  默认：卸载已知 OpenAI 桌面包（所有用户），删除当前用户已知本地数据，
  卸载 npm Codex CLI，重新安装新版 ChatGPT 桌面端、登录、修复个人 Workspace，
  再安装 npm CLI。不会扫描磁盘删除名称包含 GPT 的所有文件。
  请以本人 Windows 账户的管理员 PowerShell 5.1 运行。
  会永久删除本地会话、缓存、登录配置、自定义技能等；请先自行备份。
.EXAMPLE
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\GPT-Clean-Reinstall-Repair.ps1"
.EXAMPLE
  .\GPT-Clean-Reinstall-Repair.ps1 -RepairOnly
.EXAMPLE
  .\GPT-Clean-Reinstall-Repair.ps1 -Resume
.EXAMPLE
  .\GPT-Clean-Reinstall-Repair.ps1 -Preview
.NOTES
  官方新版 Windows Store ID: 9PLM9XGG6VKS (learn.chatgpt.com/docs/enterprise/windows-deployment)
  Workspace API: experimental; https://github.com/openai/codex/issues/62572
  API docs: https://github.com/openai/codex/tree/main/codex-rs/app-server
  OAuth、MFA、Windows UAC 需要用户本人操作。远程控制 Passkey 问题不在本脚本修复范围内。
#>
[CmdletBinding(DefaultParameterSetName='Clean')]
param(
    [Parameter(ParameterSetName='Repair', Mandatory=$true)][switch]$RepairOnly,
    [Parameter(ParameterSetName='Resume', Mandatory=$true)][switch]$Resume,
    [Parameter(ParameterSetName='Preview', Mandatory=$true)][switch]$Preview,
    [switch]$SkipCli,
    [Parameter(ParameterSetName='Clean')][Parameter(ParameterSetName='Resume')][string]$MsixPath
)

$ErrorActionPreference = 'Stop'
$StoreId = '9PLM9XGG6VKS'
$PackagePattern = '^OpenAI\.(?:Codex|CodexPrimaryRuntime\..+|ChatGPT(?:-Desktop)?)$'
$DataPattern = '^OpenAI\.(?:(?:Codex|ChatGPT(?:-Desktop)?)_2p2nqsd0c76g0|CodexPrimaryRuntime\.v[0-9-]+_3k8sg7r9htsxt|Codex_backup_(?:[0-9]{8}_[0-9]{6}|clean_[a-f0-9]{32}))$'
$DefaultCodexHome = Join-Path $env:USERPROFILE '.codex'
$PackagesDir = Join-Path $env:LOCALAPPDATA 'Packages'
$LogFile = Join-Path $env:TEMP ('GPT-Repair-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '.log')
$script:Phase = 'preflight'
$script:CliWarning = $false
$script:ExitCode = 0

function Say([string]$Message, [ConsoleColor]$Color = 'Gray') {
    Write-Host $Message -ForegroundColor $Color
    Add-Content -LiteralPath $LogFile -Encoding UTF8 -Value ('{0:HH:mm:ss} {1}' -f (Get-Date), $Message)
}

function Get-OpenAIPackages {
    @(Get-AppxPackage -AllUsers | Where-Object { $_.Name -match $PackagePattern -and $_.PackageFamilyName -match $DataPattern })
}

function Get-MainPackage {
    # 新版桌面端：按包标识定位。不要把旧 Classic 应用当作新版。
    Get-AppxPackage -Name 'OpenAI.Codex' | Where-Object { $_.PackageFamilyName -eq 'OpenAI.Codex_2p2nqsd0c76g0' } | Sort-Object Version -Descending | Select-Object -First 1
}

function Assert-CleanupRoots {
    foreach ($dir in @($env:USERPROFILE,$env:LOCALAPPDATA,$env:APPDATA,$PackagesDir)) {
        $node = Get-Item -LiteralPath $dir -Force
        while ($node) {
            if ($node.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "检测到重定向目录，停止清理以保护链接目标：$($node.FullName)"
            }
            $node = $node.Parent
        }
    }
}

function Get-DataTargets {
    $paths = @(
        $DefaultCodexHome
        (Join-Path $env:LOCALAPPDATA 'OpenAI')
        (Join-Path $env:APPDATA 'OpenAI')
        (Join-Path $env:LOCALAPPDATA 'ChatGPT')
        (Join-Path $env:APPDATA 'ChatGPT')
        (Join-Path $env:LOCALAPPDATA 'Codex')
        (Join-Path $env:APPDATA 'Codex')
    )
    if (Test-Path -LiteralPath $PackagesDir) {
        $paths += @(Get-ChildItem -LiteralPath $PackagesDir -Directory -Force |
            Where-Object { $_.Name -match $DataPattern } |
            Select-Object -ExpandProperty FullName)
    }
    @($paths | Sort-Object -Unique)
}

function Remove-SafeTree([string]$Path) {
    # 不递归穿过目录联接、符号链接或其他重解析点（兼容 PS 5.1）。
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $item = Get-Item -LiteralPath $Path -Force
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        if ($item.PSIsContainer) { [IO.Directory]::Delete($item.FullName, $false) }
        else { [IO.File]::Delete($item.FullName) }
        return
    }
    if ($item.PSIsContainer) {
        foreach ($child in @(Get-ChildItem -LiteralPath $item.FullName -Force)) {
            Remove-SafeTree -Path $child.FullName
        }
        if ($item.Attributes -band [IO.FileAttributes]::ReadOnly) {
            $item.Attributes = $item.Attributes -band (-bnot [IO.FileAttributes]::ReadOnly)
        }
        [IO.Directory]::Delete($item.FullName, $false)
    } else {
        Remove-Item -LiteralPath $item.FullName -Force -ErrorAction Stop
    }
}

function Stop-OpenAIProcesses {
    # 不终止浏览器、Node 全部进程或其他 Windows 服务。
    # 只处理当前会话中来自已验证应用包目录的进程。请手动退出独立 CLI。
    $sessionNumber = [Diagnostics.Process]::GetCurrentProcess().SessionId
    $roots = @(Get-OpenAIPackages | Where-Object InstallLocation |
        ForEach-Object { $_.InstallLocation.TrimEnd('\') + '\' })
    for ($pass = 0; $pass -le 3; $pass++) {
        $procs = @(Get-CimInstance Win32_Process | Where-Object {
            $proc = $_
            $inPackage = $false
            if ($proc.ExecutablePath) {
                foreach ($root in $roots) {
                    if ($proc.ExecutablePath.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
                        $inPackage = $true
                        break
                    }
                }
            }
            $inPackage -and $proc.SessionId -eq $sessionNumber
        })
        if ($procs.Count -eq 0) { return }
        if ($pass -eq 3) { throw "桌面进程仍在运行，请手动退出后重试。" }
        # 先结束桌面父进程，避免自动重启 app-server。
        foreach ($proc in @($procs | Sort-Object @{Expression={if ($_.Name -ieq 'codex.exe') {1} else {0}}})) {
            try { Stop-Process -Id $proc.ProcessId -Force -ErrorAction Stop }
            catch {
                if (Get-Process -Id $proc.ProcessId -ErrorAction SilentlyContinue) { throw }
            }
        }
        Start-Sleep -Milliseconds 800
    }
}

function Check-DefaultCodexHome {
    # 不能把用户配置的任意 CODEX_HOME 当作可递归删除的目录。
    foreach ($scope in @('Process','User','Machine')) {
        $v = [Environment]::GetEnvironmentVariable('CODEX_HOME', $scope)
        if (-not [string]::IsNullOrWhiteSpace($v)) {
            $full = [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($v)).TrimEnd('\')
            if ($full -ine $DefaultCodexHome.TrimEnd('\')) {
                throw '检测到自定义 CODEX_HOME。为防误删项目或其他磁盘，请先自行处理该路径；未开始清理。也可使用 -RepairOnly。'
            }
        }
    }
}

function Clean-OpenAI {
    $script:Phase = 'stop'
    Say '【1/5】关闭 ChatGPT / Codex 进程...' Cyan
    Stop-OpenAIProcesses

    $script:Phase = 'uninstall'
    Say '【2/5】卸载桌面应用、Runtime 和 npm CLI...' Cyan
    $pkgs = @(Get-OpenAIPackages)
    # 先移开仍存在的主应用数据，避免 0x80073D05。
    $families = @('OpenAI.Codex_2p2nqsd0c76g0','OpenAI.ChatGPT-Desktop_2p2nqsd0c76g0')
    $families += @($pkgs | Where-Object { $_.Name -notlike 'OpenAI.CodexPrimaryRuntime.*' } |
        Select-Object -ExpandProperty PackageFamilyName)
    foreach ($family in @($families | Sort-Object -Unique)) {
        if ($family -notmatch $DataPattern -or $family -match '[\\/]') { continue }
        $path = Join-Path $PackagesDir $family
        if (Test-Path -LiteralPath $path) {
            $newName = 'OpenAI.Codex_backup_clean_' + [Guid]::NewGuid().ToString('N')
            Rename-Item -LiteralPath $path -NewName $newName -ErrorAction Stop
            Say "已暂时移开旧应用数据: $family"
        }
    }
    # 主程序优先，运行时其次。仅精确匹配本脚本的 OpenAI 包白名单。
    foreach ($pkg in @($pkgs | Sort-Object @{Expression={if ($_.Name -like 'OpenAI.CodexPrimaryRuntime.*') {1} else {0}}})) {
        $still = @(Get-OpenAIPackages | Where-Object PackageFullName -eq $pkg.PackageFullName)
        if ($still.Count -eq 0) { continue }
        Say "卸载: $($pkg.Name)"
        Remove-AppxPackage -Package $pkg.PackageFullName -AllUsers -ErrorAction Stop
    }
    if (@(Get-OpenAIPackages).Count -gt 0) {
        throw '仍有 OpenAI 应用包未移除；请重启后再运行默认模式。'
    }
    $npm = Get-Command npm.cmd -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($npm) {
        & $npm.Source uninstall -g '@openai/codex'
        if ($LASTEXITCODE -ne 0) { throw "npm 卸载失败，退出码 $LASTEXITCODE。" }
    } else {
        Say '没有检测到 npm.cmd；无法卸载由其他工具安装的 CLI。' Yellow
        $script:CliWarning = $true
    }
    if (Get-Command codex -All -ErrorAction SilentlyContinue) {
        Say 'PATH 仍有 codex 命令，可能由非 npm 方式安装；脚本不会盲目删除未知程序。' Yellow
        $script:CliWarning = $true
    }

    $script:Phase = 'delete-local-data'
    Say '【3/5】删除当前账户下已知 GPT/Codex 本地文件（包括旧备份）...' Cyan
    foreach ($path in @(Get-DataTargets)) {
        if (Test-Path -LiteralPath $path) {
            Remove-SafeTree -Path $path
            if (Test-Path -LiteralPath $path) { throw "目录未完全删除：$path" }
            Say "已删除: $path"
        }
    }
    if (@(Get-DataTargets | Where-Object { Test-Path -LiteralPath $_ }).Count -gt 0) {
        throw '本地数据仍有残留，请检查日志。'
    }
    Say '已知应用包和当前用户数据清理检查通过。' Green
}

function Wait-MainPackage([int]$Seconds = 30) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($timer.Elapsed.TotalSeconds -lt $Seconds) {
        $found = Get-MainPackage
        if ($found -and $found.InstallLocation) { return $found }
        Start-Sleep -Seconds 2
    }
    return $null
}

function Install-Desktop {
    $script:Phase = 'install'
    Say '【4/5】安装新版 ChatGPT 桌面端...' Cyan
    $existing = Get-MainPackage
    if ($existing -and $existing.InstallLocation) { Say '新版桌面应用已安装，跳过重复安装。'; return }
    $oldVolume = $null
    $changed = $false
    try {
        # 临时选择 Windows 系统卷；此次结束后尽量恢复此前默认安装位置。
        $oldVolume = Get-AppxDefaultVolume
        $systemVolume = Get-AppxVolume | Where-Object { $_.IsSystemVolume -and -not $_.IsOffline } | Select-Object -First 1
        if (-not $systemVolume -or -not $oldVolume) { throw '无法确定当前默认卷或系统卷。请在设置中确认应用安装位置后重试。' }
        if ($oldVolume.Name -ne $systemVolume.Name) {
            Set-AppxDefaultVolume -Volume $systemVolume -ErrorAction Stop
            $changed = $true
            Say '已临时将应用默认安装位置设为系统卷。'
        }

        if ($MsixPath) {
            Say '使用用户指定的官方 MSIX 安装包。Windows 将执行软件包签名及部署校验。'
            Add-AppxPackage -Path $MsixPath -ErrorAction Stop
        } else {
            $winget = Get-Command winget.exe -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($winget) {
                & $winget.Source install --id $StoreId --exact --source msstore --accept-source-agreements --accept-package-agreements
                if ($LASTEXITCODE -ne 0) {
                    Say "WinGet 返回退出码 $LASTEXITCODE；检查应用是否已注册。" Yellow
                }
            } else {
                Say '未发现 WinGet，改用 Microsoft Store。' Yellow
            }
        }

        $installed = Wait-MainPackage 30
        if (-not $installed -and -not $MsixPath) {
            Say '自动安装未检测到新版桌面包，正在打开官方 Microsoft Store 页面。' Yellow
            Start-Process "ms-windows-store://pdp/?productid=$StoreId"
            $null = Read-Host '请确认发布者为 OpenAI，安装完成后返回本窗口按 Enter；如安装失败请 Ctrl+C 停止'
            $installed = Wait-MainPackage 30
        }
        if (-not $installed) {
            throw '没有检测到 OpenAI.Codex 新版应用包。若报 0x80073D05/0x80073CF6，重启并检查 Get-AppxLog；清理已完成时可用 -Resume 继续。'
        }
        Say "桌面端已安装: $($installed.Version)" Green
    }
    finally {
        if ($changed -and $oldVolume) {
            try {
                Set-AppxDefaultVolume -Volume $oldVolume -ErrorAction Stop
                Say '已恢复原来的默认应用安装位置。'
            } catch {
                Say '未能恢复原默认安装卷；请在 Windows 设置 > 系统 > 存储 > 保存新内容的位置中手动恢复。' Yellow
            }
        }
    }
}

function Get-BundledExe {
    $pkg = Get-MainPackage
    if (-not $pkg) { throw '没有找到新版 OpenAI.Codex 应用包；请先完成安装。' }
    $exePath = Join-Path $pkg.InstallLocation 'app\resources\codex.exe'
    if (-not (Test-Path -LiteralPath $exePath -PathType Leaf)) {
        throw '内置 codex.exe 不在预期的安装路径中。新版可能更改目录；停止，不使用不明可执行文件。'
    }
    return $exePath
}

function Get-LoginStatus([string]$Exe) {
    # Windows PowerShell 5.1 将原生命令 stderr 包装为 ErrorRecord；
    # 登录状态可能写到 stderr，捕获两条流但不写入日志。
    $oldPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $lines = @(& $Exe login status 2>&1)
        $code = $LASTEXITCODE
        return ($code -eq 0 -and ((($lines | ForEach-Object { [string]$_ }) -join ' ') -match '(?i)Logged in using ChatGPT'))
    }
    finally { $ErrorActionPreference = $oldPreference }
}

function Ensure-Login([string]$Exe) {
    $script:Phase = 'login'
    & $Exe --version
    if ($LASTEXITCODE -ne 0) { throw '桌面端内置 Codex 引擎无法启动。' }
    # login status 只显示登录状态；不打印或读取 auth.json 内容。
    if (-not (Get-LoginStatus -Exe $Exe)) {
        Say '需要 ChatGPT 账号登录。请在弹出的浏览器中使用本人账户完成官方授权。' Cyan
        Say '浏览器授权链接、验证码、令牌不要截图或粘贴到聊天中；日志不记录它们。' Yellow
        & $Exe login
        if ($LASTEXITCODE -ne 0) {
            throw '登录没有完成。可用内置 codex.exe login --device-auth 手动认证，再使用 -RepairOnly。'
        }
        if (-not (Get-LoginStatus -Exe $Exe)) {
            throw '未确认 ChatGPT 模式登录，停止修复。'
        }
    }
    Say 'ChatGPT 登录成功。' Green
}

function Repair-Workspace([string]$Exe) {
    $rp = $null
    $script:Phase = 'workspace-initialize'

    function Invoke-WorkspaceRpc($Id, $Method, $Params, [int]$TimeoutMs = 60000) {
        $req = @{ id=$Id; method=$Method; params=$Params } | ConvertTo-Json -Depth 10 -Compress
        $rp.StandardInput.WriteLine($req)
        $timer = [Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            $left = $TimeoutMs - [int]$timer.ElapsedMilliseconds
            if ($left -le 0) { throw 'TIMEOUT' }
            $task = $rp.StandardOutput.ReadLineAsync()
            if (-not $task.Wait($left)) { throw 'TIMEOUT' }
            $line = $task.Result
            if ($null -eq $line) { throw 'SERVER_EXITED' }
            try { $reply = $line | ConvertFrom-Json -ErrorAction Stop }
            catch { throw 'INVALID_RPC_RESPONSE' }
            if ($null -ne $reply.method) {
                if ($null -ne $reply.id) { throw 'CLIENT_REQUEST_REQUIRED' }
                continue
            }
            if ($reply.id -ne $Id) { continue }
            if ($reply.error) { throw ('RPC_ERROR_' + $reply.error.code) }
            return $reply.result
        }
    }

    try {
        $busy = @(Get-CimInstance Win32_Process -Filter "Name = 'codex.exe'" |
            Where-Object { $_.ExecutablePath -ieq $Exe -and $_.CommandLine -match '(?i)app-server' })
        if ($busy.Count -gt 0) { throw '桌面端 app-server 仍在运行，请完全退出后使用 -RepairOnly。' }
        $si = New-Object Diagnostics.ProcessStartInfo
        $si.FileName = $Exe
        $si.Arguments = 'app-server'
        $si.WorkingDirectory = $env:USERPROFILE
        $si.UseShellExecute = $false
        $si.CreateNoWindow = $true
        $si.RedirectStandardInput = $true
        $si.RedirectStandardOutput = $true
        $si.RedirectStandardError = $true
        $si.StandardOutputEncoding = [Text.Encoding]::UTF8
        $rp = [Diagnostics.Process]::Start($si)
        $rp.StandardInput.AutoFlush = $true
        $null = $rp.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)

        $null = Invoke-WorkspaceRpc 0 'initialize' @{
            clientInfo = @{name='workspace_repair';version='1.1.0'}
            capabilities = @{experimentalApi=$true}
        }
        $rp.StandardInput.WriteLine('{"method":"initialized","params":{}}')

        # 按以下次序：初始化 -> 列表 -> 需要时切换 -> 读取账户。
        $script:Phase = 'workspace-list'
        $list = Invoke-WorkspaceRpc 1 'accountSession/list' @{refreshWorkspaceMetadata=$true}
        $session = @($list.sessions | Where-Object {
            $_.isActive -eq $true -and $_.sessionId -eq $list.activeSessionId -and $_.sessionId
        })
        if ($session.Count -ne 1) { throw '无法确定唯一活动账号；不进行切换。' }
        $active = $session[0]
        $personal = @($active.workspaces | Where-Object {
            $_.kind -eq 'personal' -and $_.accountId -and -not $_.isDeactivated
        })
        $available = @($active.workspaces | Where-Object { $_.accountId -and -not $_.isDeactivated })
        Say ("可用 Workspace 数量: {0}；Personal 数量: {1}" -f $available.Count,$personal.Count)

        if ($active.selectedWorkspaceAccountId) {
            $script:Phase = 'workspace-account-read'
            $before = Invoke-WorkspaceRpc 2 'account/read' @{refreshToken=$false}
            if ($null -ne $before.account -and $null -ne $before.workspaceRouting) {
                Say 'Workspace 已选中：True；账户信息可用：True；Workspace 路由可用：True（无需切换）' Green
                return
            }
            throw '已有选中的工作区，但账户/路由仍异常；不强制重复切换，请检查应用版本或联系支持。'
        }
        if ($personal.Count -ne 1 -or $available.Count -ne 1) {
            throw '不是唯一可用 Personal Workspace。为避免误切企业或其他工作区，停止自动切换。'
        }

        $script:Phase = 'workspace-switch'
        Say '检测到工作区未绑定：唯一 Personal Workspace 没有被选中。正在修复...' Cyan
        $sw = Invoke-WorkspaceRpc 3 'accountSession/switch' @{
            sessionId=$active.sessionId
            accountId=$personal[0].accountId
            allowBrowserLogin=$false
        } 120000
        $selected = @($sw.sessions | Where-Object {
            $_.isActive -eq $true -and $_.sessionId -eq $active.sessionId -and
            $_.selectedWorkspaceAccountId -eq $personal[0].accountId
        })
        if ($selected.Count -ne 1) { throw 'SELECTION_NOT_CONFIRMED' }

        $script:Phase = 'workspace-verify'
        $account = Invoke-WorkspaceRpc 4 'account/read' @{refreshToken=$false}
        Say 'Workspace 已选中：True' Green
        Say "账户信息可用：$($null -ne $account.account)"
        Say "Workspace 路由可用：$($null -ne $account.workspaceRouting)"
        if ($null -eq $account.account -or $null -eq $account.workspaceRouting) {
            throw '已选择 Workspace，但账户或路由尚未恢复；不要自动重复切换。'
        }
        Say '账户和路由验证通过。' Green
    }
    finally {
        if ($rp) {
            try {
                try { $rp.StandardInput.Close() } catch {}
                if (-not $rp.WaitForExit(3000)) {
                    $rp.Kill()
                    $null = $rp.WaitForExit(3000)
                }
            } finally { $rp.Dispose() }
        }
    }
}

function Install-Cli {
    if ($SkipCli -or $RepairOnly) { return }
    $script:Phase = 'install-cli'
    $npm = Get-Command npm.cmd -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $npm) {
        Say '桌面端修复不依赖独立 CLI；npm 不存在，因此未安装独立 CLI。' Yellow
        $script:CliWarning = $true
        return
    }
    if (Get-Command codex -All -ErrorAction SilentlyContinue) {
        Say '已有 codex 命令；为避免覆盖由其他工具安装的 CLI，跳过 npm 重装。' Yellow
        $script:CliWarning = $true
        return
    }
    & $npm.Source install -g '@openai/codex@latest'
    if ($LASTEXITCODE -ne 0) {
        Say "npm CLI 安装失败（$LASTEXITCODE），桌面端修复结果不受此步骤影响。" Yellow
        $script:CliWarning = $true
        return
    }
    $cmd = Get-Command codex.cmd -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) {
        & $cmd.Source --version
        if ($LASTEXITCODE -ne 0) { throw "CLI 已安装但版本检查失败。" }
        Say 'npm Codex CLI 已安装。' Green
    } else {
        Say 'npm 安装已完成，但当前终端尚未找到 codex.cmd；重新打开 CMD 检查 codex --version。' Yellow
        $script:CliWarning = $true
    }
}

try {
    if ($env:OS -ne 'Windows_NT' -or $PSVersionTable.PSEdition -ne 'Desktop') {
        throw '请使用 Windows PowerShell 5.1，而非 Linux 或 PowerShell 7。'
    }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $admin = ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $admin) { throw '请使用本人 Windows 账户，以管理员身份打开 PowerShell 5.1 再运行。' }

    Say '========== GPT / Codex 自动修复 ==========' Cyan
    Say "当前 Windows 账户：$($identity.Name)"
    Say "安全日志：$LogFile"
    $mode = if ($Preview) {'预览（只读）'} elseif ($RepairOnly) {'仅修复认证'} elseif ($Resume) {'继续安装与修复'} else {'完全清理并重新安装'}
    Say "模式：$mode" Cyan

    if ($MsixPath) {
        $MsixPath = (Resolve-Path -LiteralPath $MsixPath).ProviderPath
        if (-not (Test-Path -LiteralPath $MsixPath -PathType Leaf) -or
            [IO.Path]::GetExtension($MsixPath) -notmatch '^\.(?:msix|msixbundle|appx|appxbundle)$') {
            throw 'MSIX 安装包路径无效。'
        }
        if (-not $Resume) {
            foreach ($target in @(Get-DataTargets)) {
                if ($MsixPath.StartsWith($target.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
                    throw '安装包位于待清理目录，请先把安装包移到 Downloads 等安全位置。'
                }
            }
        }
        Say '仅允许本人从 OpenAI/Microsoft 官方来源下载的 MSIX；不会自动搜索或下载第三方包。' Yellow
    }
    if (-not $RepairOnly -and -not $Resume) {
        Assert-CleanupRoots
        Check-DefaultCodexHome
        Say '将移除以下已知 OpenAI 应用包（所有用户）：' Yellow
        foreach ($pkg in @(Get-OpenAIPackages)) { Say ('  ' + $pkg.PackageFullName) }
        Say '当前 Windows 用户的以下存在的本地目录将永久删除：' Yellow
        foreach ($target in @(Get-DataTargets | Where-Object { Test-Path -LiteralPath $_ })) { Say "  $target" }
        Say '还会卸载 npm 全局 @openai/codex（如存在）。上述目录中的项目文件也会永久删除。' Yellow
        if ($Preview) {
            Say '预览完成；没有卸载、删除或安装操作。' Green
        } else {
            Say '注意：本地聊天、凭据、配置、技能、缓存及旧备份可能永久丢失。云端聊天不会因本地清理自动删除。' Yellow
            Say '请保存任务并退出独立 CLI。仅在本人使用的电脑上执行，其他用户的应用数据也可能丢失。' Yellow
            $confirm = Read-Host '输入 DELETE 确认清理、允许安装官方软件并自动选择唯一未选中的个人 Workspace'
            if ($confirm -cne 'DELETE') { Say '已取消，未清理或安装。'; return }
            foreach ($target in @(Get-DataTargets)) {
                if ($PSCommandPath -and $PSCommandPath.StartsWith($target.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
                    throw '脚本位于待清理目录，请先移动到 Downloads 或其他安全目录。'
                }
            }
            if (-not $MsixPath) {
                $winget = Get-Command winget.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
                if (-not $winget) { throw '找不到 WinGet，已取消卸载。可指定可信的本地 -MsixPath。' }
                & $winget.Source show --id $StoreId --exact --source msstore --accept-source-agreements
                if ($LASTEXITCODE -ne 0) { throw '无法查询 Microsoft Store 安装源，已取消卸载。可改用 -MsixPath。' }
            }
            Assert-CleanupRoots
            Clean-OpenAI
        }
    } else {
        Say '此模式不卸载或清空本地数据。会关闭 GPT/Codex 进程，并在必要时选择唯一未选中的个人 Workspace。' Yellow
        $confirm = Read-Host '请保存任务；输入 Y 继续'
        if ($confirm -ine 'Y') { Say '已取消。'; return }
        Stop-OpenAIProcesses
    }
    if ($Preview) { return }

    if (-not $RepairOnly) { Install-Desktop }
    $exe = Get-BundledExe
    # 安装可能触发自动启动，先再次关闭，避免与手动 app-server 并行。
    Stop-OpenAIProcesses
    Say '【5/5】恢复登录并验证 Workspace...' Cyan
    Ensure-Login -Exe $exe
    Repair-Workspace -Exe $exe
    Install-Cli

    if ($script:CliWarning) { $script:ExitCode = 2 }
    $script:Phase = 'complete'
    Say '桌面端账户和 Workspace 路由已验证。现在从开始菜单打开 ChatGPT，测试发送消息与历史聊天。' Green
    if ($script:CliWarning) { Say '独立 CLI 尚有提示，请看上方结果；桌面验证已通过。' Yellow }
    Say '远程控制、Passkey/MFA 单独验证；本脚本不会绕过安全要求。'
}
catch {
    $script:ExitCode = 1
    if ($script:Phase -eq 'login') {
        # 避免意外记录原生活动返回的 OAuth 链接或认证数据。
        Say '停止：阶段=login；登录未完成或内置引擎无法执行。请检查终端上一条错误。' Red
    } else {
        Say "停止：阶段=$script:Phase；原因=$($_.Exception.Message)" Red
    }
    if ($script:Phase -eq 'workspace-switch' -or $script:Phase -eq 'workspace-verify') {
        Say '账户选择可能已生效，请勿重复执行完整清理；先关闭应用，使用 -RepairOnly 检查状态。' Yellow
    } elseif ($script:Phase -match '^(workspace|login)') {
        Say '安装无需重做；检查登录或版本后使用 -RepairOnly。若接口不支持，请联系 OpenAI 支持。' Yellow
    } elseif ($script:Phase -eq 'install') {
        Say '清理若已完成，重启后使用 -Resume 继续。安装报错时优先运行 Get-AppxLog。' Yellow
    } else {
        Say '请保留日志；不要强行修改 WindowsApps 权限或删除系统目录。' Yellow
    }
}
finally {
    Write-Host "日志：$LogFile" -ForegroundColor Cyan
}
if ($script:ExitCode -ne 0) { exit $script:ExitCode }
