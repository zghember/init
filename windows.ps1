#Requires -Version 5.1
<#
Windows 初始化脚本（Windows 11）。

要装的软件写在 .\apps\ 下的纯文本清单里，增删软件只改清单：
    apps/scoop-buckets.txt   scoop bucket，格式 "<name> [<git url>]"，官方 bucket 不用写 url
    apps/scoop.txt           scoop 应用
    apps/npm-windows.txt     npm 全局包（apps/npm.txt 是 mac.sh 用的）
    apps/winget.txt          winget 包，格式 "<id> [--pin] [其他 winget install 参数]"
                             --pin：装完后 winget pin add，让 topgrade 的 winget upgrade --all 跳过它
    apps/msstore.txt         微软商店应用（通过 winget --source msstore），格式 "<store id> <name>"
    apps/installers.txt      只有官网安装包的软件，格式 "<appx 包名> <url> <name>"
    apps/manual.txt          没有包、只能手动装的软件备忘；脚本不会碰它
清单里 `#` 到行尾是注释，空行忽略，临时不想装的软件注释掉即可。

用法（新机器上用自带的 Windows PowerShell 5.1 跑就行）：
    Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser
    .\windows.ps1            # 加 -DryRun 只列出缺什么、将要执行哪些步骤，不改任何东西
单个软件装失败不会中断脚本，结尾统一汇总失败项。

可以重复运行：每一步先看现状，已经到位的跳过，只补缺的和上次失败的。
    - 已装的软件不会重装，也不会升级；从清单里删掉的软件不会被卸载
    - PowerShell profile 和 Windows Terminal 设置以仓库为准，和仓库不一致时先备份成 *.bak-<时间> 再改

不在这里管的东西：
    - Windows 11 24H2 起自带 sudo（设置 > 系统 > 开发者选项），所以不再装 gsudo
    - Clash Verge、QQ、微信这类自更新软件，脚本只负责首装，之后由它们自己升级
    - 日常升级统一跑 topgrade（scoop、winget、rustup、npm、pip、Claude Code、JetBrains 插件）
#>
[CmdletBinding()]
param(
    [switch]$DryRun
)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
$root = if ($PSScriptRoot) { $PSScriptRoot } else { $PWD.Path }
$appsDir = Join-Path $root 'apps'
$stamp = Get-Date -Format 'yyyyMMddHHmmss'
$script:failed = New-Object System.Collections.Generic.List[string]
$script:skipped = 0
$script:changed = 0
$script:completed = $false

# 这两个退出码都表示"已经装好了"，视为成功：
#   0x8A15002B 已安装且没有新版本；0x8A150061 已安装（带 --no-upgrade 时）
$wingetOk = @(0, -1978335189, -1978335135)

function Log([string]$Message) {
    Write-Host "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $Message"
}

# 读清单：去掉 # 注释和首尾空白，跳过空行
function Read-List([string]$File) {
    if (-not (Test-Path $File)) {
        Log "Warning: list file not found: $File"
        return
    }
    Get-Content $File -Encoding UTF8 | ForEach-Object { ($_ -replace '#.*$', '').Trim() } | Where-Object { $_ }
}

# 记录已经到位、不用做的步骤
function Skip-Step([string]$What, [string[]]$Items) {
    if ($PSBoundParameters.ContainsKey('Items')) {
        if (-not $Items) { return }
        $script:skipped += $Items.Count
        Log "[ok] $What ($($Items.Count)): $($Items -join ', ')"
    } else {
        $script:skipped++
        Log "[ok] $What"
    }
}

# 执行一步并记录失败：退出码不在 OkExitCodes 里、或抛异常，都记进 $failed；-DryRun 时只打印
function Invoke-Tracked {
    param(
        [string]$Label,
        [scriptblock]$Command,
        [int[]]$OkExitCodes = @(0)
    )
    if ($DryRun) {
        $script:changed++
        Log "[dry-run] $Label"
        return
    }
    Log $Label
    $global:LASTEXITCODE = 0
    $ok = $true
    try {
        & $Command
        if ($OkExitCodes -notcontains $LASTEXITCODE) { $ok = $false }
    } catch {
        Log "  $($_.Exception.Message)"
        $ok = $false
    }
    if ($ok) {
        $script:changed++
    } else {
        Log "Warning: failed: $Label"
        $script:failed.Add($Label)
    }
}

function Show-Summary {
    Write-Host ''
    Write-Host '============================================================'
    if (-not $script:completed) { Log 'Script exited early due to a fatal error.' }
    $verb = if ($DryRun) { 'to do' } else { 'done' }
    Log "$($script:skipped) already in place, $($script:changed) $verb, $($script:failed.Count) failed."
    if ($script:failed.Count -gt 0) {
        Log 'The following steps failed (re-run this script to retry just these):'
        Write-Host ''
        foreach ($f in $script:failed) { Write-Host "  $f" }
        Write-Host ''
    }
    Write-Host '============================================================'
}

# 已装好的 scoop 应用；上次装到一半失败的不算，这样重跑时会再装一次
function Get-ScoopApp {
    if (-not (Get-Command scoop -ErrorAction SilentlyContinue)) { return }
    scoop list 6>$null | Where-Object { $_.Name -and "$($_.Info)" -notmatch 'Install failed' } | ForEach-Object { $_.Name }
}

# winget 认得的已装软件 id（含商店应用）。用 export 而不是 list：输出是 JSON，不受语言和列宽影响，一次拿全。
# 拿不到就返回空，后面的 --no-upgrade 仍能保证已装的不被动到
function Get-WingetId {
    $file = Join-Path ([IO.Path]::GetTempPath()) "winget-export-$PID.json"
    try {
        winget export -o $file --accept-source-agreements --disable-interactivity | Out-Null
        $export = Get-Content $file -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        foreach ($source in $export.Sources) { foreach ($package in $source.Packages) { $package.PackageIdentifier } }
    } catch {
        Log "Warning: cannot list winget packages: $($_.Exception.Message)"
    } finally {
        Remove-Item $file -ErrorAction SilentlyContinue
    }
}

function Get-NpmPackage {
    if (-not (Get-Command npm -ErrorAction SilentlyContinue)) { return }
    $json = npm ls -g --depth=0 --json 2>$null | Out-String
    if ($json.Trim()) { ($json | ConvertFrom-Json).dependencies.PSObject.Properties | ForEach-Object { $_.Name } }
}

function Test-PathEntry([string]$Dir) {
    $entries = foreach ($scope in 'User', 'Machine') { [Environment]::GetEnvironmentVariable('Path', $scope) -split ';' }
    @($entries | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') }) -contains $Dir.TrimEnd('\')
}

# 追加到用户 PATH 末尾。直接写注册表，是为了保留 PATH 里原有的 %VAR% 写法
function Add-UserPath([string]$Dir) {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
    try {
        $old = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $new = (@($old.TrimEnd(';'), $Dir) | Where-Object { $_ }) -join ';'
        $key.SetValue('Path', $new, [Microsoft.Win32.RegistryValueKind]::ExpandString)
    } finally {
        $key.Close()
    }
    $env:Path = "$($env:Path.TrimEnd(';'));$Dir"
    # 删一个不存在的变量，只为让系统广播环境变量变更，新开的终端才看得到新 PATH
    [Environment]::SetEnvironmentVariable('INIT_ENV_BROADCAST', [NullString]::Value, 'User')
}

# 读全文用来比较内容：换行符统一成 LF，git 检出成 CRLF 还是 LF 不算差异
function Read-Text([string]$File) {
    [IO.File]::ReadAllText($File).Replace("`r`n", "`n")
}

# 覆盖文件前留一份备份
function Backup-File([string]$File) {
    if (Test-Path $File) {
        Copy-Item $File "$File.bak-$stamp" -ErrorAction Stop
        Log "  backed up to $File.bak-$stamp"
    }
}

try {
    Log 'Starting Windows initialization script...'
    if ($DryRun) { Log 'Dry run: nothing will be installed or changed.' }

    if ((Get-ExecutionPolicy -Scope CurrentUser) -eq 'RemoteSigned') {
        Skip-Step 'Execution policy is RemoteSigned (CurrentUser)'
    } else {
        Invoke-Tracked 'Set execution policy RemoteSigned (CurrentUser)' {
            try {
                Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser -Force -ErrorAction Stop
            } catch {
                # 用 -ExecutionPolicy Bypass 启动时，设置成功也会抛"被更具体的作用域覆盖"
                if ((Get-ExecutionPolicy -Scope CurrentUser) -ne 'RemoteSigned') { throw }
            }
        }
    }

    # ---- scoop ----
    if (Get-Command scoop -ErrorAction SilentlyContinue) {
        Skip-Step 'scoop installed'
    } elseif ($DryRun) {
        Invoke-Tracked 'Install scoop' {}
    } else {
        Log 'Installing scoop...'
        Invoke-RestMethod -Uri https://get.scoop.sh | Invoke-Expression
        if (-not (Get-Command scoop -ErrorAction SilentlyContinue)) { throw 'scoop installation failed' }
        $script:changed++
    }
    $scoopApps = @(Get-ScoopApp)

    # git 要先于 bucket 装好，scoop 靠它拉 bucket；Claude Code 也要靠它的 git-bash
    if ($scoopApps -contains 'git') { Skip-Step 'git installed' }
    else { Invoke-Tracked 'scoop install git' { scoop install git } }

    $gitDir = if ($scoopApps -contains 'git') { scoop prefix git }
    $bashVar = [Environment]::GetEnvironmentVariable('CLAUDE_CODE_GIT_BASH_PATH', 'User')
    if ($gitDir -and $bashVar -eq (Join-Path $gitDir 'bin\bash.exe')) {
        Skip-Step 'CLAUDE_CODE_GIT_BASH_PATH set'
    } else {
        Invoke-Tracked 'Set CLAUDE_CODE_GIT_BASH_PATH to scoop git-bash' {
            $bash = Join-Path (scoop prefix git) 'bin\bash.exe'
            if (-not (Test-Path $bash)) { throw "bash.exe not found at $bash" }
            [Environment]::SetEnvironmentVariable('CLAUDE_CODE_GIT_BASH_PATH', $bash, 'User')
        }
    }

    $buckets = @()
    if (Get-Command scoop -ErrorAction SilentlyContinue) {
        $buckets = @(scoop bucket list 6>$null | ForEach-Object { if ($_.Name) { $_.Name } else { "$_" } })
    }
    $bucketLines = @(Read-List (Join-Path $appsDir 'scoop-buckets.txt'))
    Skip-Step 'scoop buckets added' @($bucketLines | ForEach-Object { ($_ -split '\s+', 2)[0] } | Where-Object { $buckets -contains $_ })
    foreach ($line in $bucketLines) {
        $parts = @($line -split '\s+', 2)
        $name = $parts[0]
        $url = if ($parts.Count -gt 1) { $parts[1] } else { $null }
        if ($buckets -contains $name) { continue }
        if ($url) { Invoke-Tracked "scoop bucket add $name $url" { scoop bucket add $name $url } }
        else      { Invoke-Tracked "scoop bucket add $name"      { scoop bucket add $name } }
    }

    $scoopList = @(Read-List (Join-Path $appsDir 'scoop.txt'))
    $scoopTodo = @($scoopList | Where-Object { $scoopApps -notcontains $_ })
    Skip-Step 'scoop apps installed' @($scoopList | Where-Object { $scoopApps -contains $_ })
    if ($scoopTodo) {
        Invoke-Tracked 'scoop update' { scoop update }   # 只刷新 bucket，不升级已装的应用
        foreach ($app in $scoopTodo) {
            Invoke-Tracked "scoop install $app" { scoop install $app }
        }
    }

    # ---- npm 全局包（node 来自 apps/scoop.txt 的 nodejs-lts）----
    $npmApps = @(Get-NpmPackage)
    $npmList = @(Read-List (Join-Path $appsDir 'npm-windows.txt'))
    Skip-Step 'npm packages installed' @($npmList | Where-Object { $npmApps -contains $_ })
    foreach ($package in $npmList | Where-Object { $npmApps -notcontains $_ }) {
        Invoke-Tracked "npm install -g $package" { npm install -g $package }
    }

    # ---- winget ----
    if (Get-Command winget -ErrorAction SilentlyContinue) {
        Log 'Listing installed winget packages...'
        $wingetIds = @(Get-WingetId)
        $pins = winget pin list --accept-source-agreements --disable-interactivity | Out-String

        $wingetLines = @(Read-List (Join-Path $appsDir 'winget.txt'))
        Skip-Step 'winget packages installed' @($wingetLines | ForEach-Object { ($_ -split '\s+')[0] } | Where-Object { $wingetIds -contains $_ })
        foreach ($line in $wingetLines) {
            $parts = @($line -split '\s+')
            $id = $parts[0]
            $pin = $parts -contains '--pin'
            $extra = ($parts | Select-Object -Skip 1 | Where-Object { $_ -ne '--pin' }) -join ' '
            if ($wingetIds -notcontains $id) {
                # --no-upgrade：winget install 遇到已装的软件默认会升级它
                Invoke-Tracked "winget install $id" {
                    Invoke-Expression "winget install -e --id $id --source winget --no-upgrade --accept-package-agreements --accept-source-agreements $extra"
                } $wingetOk
            }
            if ($pin) {
                if ($pins -match "(?m)(^|\s)$([regex]::Escape($id))(\s|$)") { Skip-Step "winget pin $id" }
                else { Invoke-Tracked "winget pin add $id" { winget pin add -e --id $id --source winget --accept-source-agreements } }
            }
        }

        $storeLines = @(Read-List (Join-Path $appsDir 'msstore.txt'))
        Skip-Step 'Store apps installed' @($storeLines | Where-Object { $wingetIds -contains ($_ -split '\s+')[0] })
        foreach ($line in $storeLines) {
            $parts = @($line -split '\s+', 2)
            $id = $parts[0]
            $name = if ($parts.Count -gt 1) { $parts[1] } else { $id }
            if ($wingetIds -contains $id) { continue }
            Invoke-Tracked "winget install (msstore) $name [$id]" {
                winget install -e --id $id --source msstore --no-upgrade --accept-package-agreements --accept-source-agreements
            } $wingetOk
        }
    } else {
        Log 'Warning: winget not found, skipping apps/winget.txt and apps/msstore.txt'
        $script:failed.Add('winget not found: apps/winget.txt and apps/msstore.txt skipped')
    }

    # ---- 官网安装包：下载后校验签名再启动，安装界面要自己点完 ----
    foreach ($line in Read-List (Join-Path $appsDir 'installers.txt')) {
        $appx, $url, $name = $line -split '\s+', 3
        if (Get-AppxPackage -Name $appx) { Skip-Step "$name installed"; continue }
        Invoke-Tracked "Download and start the $name installer ($url)" {
            $exe = Join-Path ([IO.Path]::GetTempPath()) ([IO.Path]::GetFileName(([uri]$url).AbsolutePath))
            Invoke-WebRequest -Uri $url -OutFile $exe -UseBasicParsing -ErrorAction Stop
            $signature = Get-AuthenticodeSignature $exe
            if ($signature.Status -ne 'Valid') { throw "invalid signature on ${exe}: $($signature.Status)" }
            Start-Process $exe -ErrorAction Stop
        }
    }

    # ---- PSReadLine：profile 用到的预测功能要 2.2 以上。pwsh 自带的够新，Windows PowerShell 自带的是 2.0 ----
    $moduleSetup = @'
$ProgressPreference = 'SilentlyContinue'
if ($PSVersionTable.PSVersion.Major -lt 6) {
    # Windows PowerShell 自带的 PowerShellGet 1.0 不支持 -AllowPrerelease，先升级它
    Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Scope CurrentUser | Out-Null
    Install-Module PowerShellGet -Force -Scope CurrentUser -AllowClobber
    Import-Module PowerShellGet -MinimumVersion 2.2 -Force
}
Install-Module PSReadLine -AllowPrerelease -Force -Scope CurrentUser
'@
    $moduleSetupEncoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($moduleSetup))
    $moduleCheck = 'Get-Module PSReadLine -ListAvailable | Sort-Object Version -Descending | Select-Object -First 1 | ForEach-Object { $_.Version.ToString() }'
    foreach ($shell in 'powershell', 'pwsh') {
        if (-not (Get-Command $shell -ErrorAction SilentlyContinue)) { continue }
        $version = "$(& $shell -NoProfile -NonInteractive -Command $moduleCheck)".Trim()
        if ($version -and [version]$version -ge [version]'2.2.0') {
            Skip-Step "PSReadLine $version ($shell)"
        } else {
            Invoke-Tracked "Install PSReadLine ($shell)" { & $shell -NoProfile -NonInteractive -EncodedCommand $moduleSetupEncoded }
        }
    }

    # ---- PowerShell profile：pwsh 和 Windows PowerShell 各放一份，内容在仓库的 Microsoft.PowerShell_profile.ps1 ----
    $profileSource = Join-Path $root 'Microsoft.PowerShell_profile.ps1'
    $docs = [Environment]::GetFolderPath('MyDocuments')
    foreach ($dir in "$docs\PowerShell", "$docs\WindowsPowerShell") {
        $target = Join-Path $dir 'Microsoft.PowerShell_profile.ps1'
        if ((Test-Path $target) -and (Read-Text $target) -ceq (Read-Text $profileSource)) {
            Skip-Step "PowerShell profile up to date: $target"
            continue
        }
        Invoke-Tracked "Copy PowerShell profile to $target" {
            New-Item -ItemType Directory -Force $dir -ErrorAction Stop | Out-Null
            Backup-File $target
            Copy-Item $profileSource $target -Force -ErrorAction Stop
        }
    }

    # ---- Windows Terminal：默认 shell 改成 pwsh，默认字体改成 Nerd Font（否则 oh-my-posh 的图标显示成方块）----
    # 默认 shell：{574e775e-...} 是 Terminal 给自动检测到的 PowerShell 7 固定分配的 GUID（source = Windows.Terminal.PowershellCore），
    # scoop 装的 pwsh 也会被检测到，所以不用手写 profile；Terminal 下次启动生成该 profile 后即生效
    $wt = "$env:LOCALAPPDATA\Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState\settings.json"
    $wtShell = '{574e775e-4f2a-5b96-ac1e-a2962a402336}'
    $wtFont = 'Maple Mono NF CN'
    $json = $null
    $wtError = $null
    if (Test-Path $wt) {
        try {
            $json = ((Get-Content $wt -Raw -Encoding UTF8 -ErrorAction Stop) -replace '(?m)^\s*//.*$', '') | ConvertFrom-Json -ErrorAction Stop
        } catch { $wtError = $_.Exception.Message }
    }
    if ($json -and $json.defaultProfile -eq $wtShell -and $json.profiles.defaults.font.face -eq $wtFont) {
        Skip-Step 'Windows Terminal configured'
    } else {
        Invoke-Tracked 'Configure Windows Terminal (default profile + Nerd Font)' {
            # 读不懂现有设置时不能当成空文件覆盖掉
            if ($wtError) { throw "cannot parse ${wt}: $wtError" }
            if (-not $json) {
                New-Item -ItemType Directory -Force (Split-Path $wt) -ErrorAction Stop | Out-Null
                $json = [pscustomobject]@{ '$schema' = 'https://aka.ms/terminal-profiles-schema'; profiles = [pscustomobject]@{ defaults = [pscustomobject]@{} } }
            }
            if (-not $json.profiles) { $json | Add-Member -NotePropertyName profiles -NotePropertyValue ([pscustomobject]@{ defaults = [pscustomobject]@{} }) -Force }
            if (-not $json.profiles.defaults) { $json.profiles | Add-Member -NotePropertyName defaults -NotePropertyValue ([pscustomobject]@{}) -Force }
            if ($json.profiles.defaults.font) { $json.profiles.defaults.font | Add-Member -NotePropertyName face -NotePropertyValue $wtFont -Force }
            else { $json.profiles.defaults | Add-Member -NotePropertyName font -NotePropertyValue ([pscustomobject]@{ face = $wtFont }) -Force }
            $json | Add-Member -NotePropertyName defaultProfile -NotePropertyValue $wtShell -Force
            Backup-File $wt
            [IO.File]::WriteAllText($wt, ($json | ConvertTo-Json -Depth 32), (New-Object Text.UTF8Encoding $false))
        }
    }

    # ---- Claude Code：官方原生安装器，装到 ~\.local\bin，之后靠 claude update 自升级 ----
    # 安装器不改 PATH，所以既要看文件在不在，也要自己把目录加进 PATH
    $claudeDir = Join-Path $HOME '.local\bin'
    if (Get-Command claude -ErrorAction SilentlyContinue) {
        Skip-Step 'Claude Code installed'
    } else {
        if (Test-Path (Join-Path $claudeDir 'claude.exe')) {
            Skip-Step 'Claude Code installed'
        } else {
            Invoke-Tracked 'Install Claude Code (https://claude.ai/install.ps1)' {
                & powershell -NoProfile -NonInteractive -Command 'Invoke-RestMethod https://claude.ai/install.ps1 | Invoke-Expression'
            }
        }
        if (Test-PathEntry $claudeDir) { Skip-Step "$claudeDir in PATH" }
        else { Invoke-Tracked "Add $claudeDir to user PATH" { Add-UserPath $claudeDir } }
    }

    $script:completed = $true
    Log 'Windows initialization script completed!'
} finally {
    Show-Summary
}
