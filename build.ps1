#Requires -Version 5.1
<#
.SYNOPSIS
    BatteryHub 一键编译脚本（MSVC x64）。

.DESCRIPTION
    1. 定位 MSVC（默认 F:\ESP\software\VS）并载入 vcvars64 环境；
    2. 定位 Rust（默认 F:\ESP\software\rust），缺失时自动安装 rustup + stable-msvc；
    3. cargo build --release --locked；
    4. 把 batteryhub-taskbar.exe / batteryhub-json.exe 复制到 dist\。

    可用环境变量覆盖路径：BH_MSVC_ROOT、BH_RUST_ROOT。

.PARAMETER Test
    编译后运行 cargo test --release --locked。

.PARAMETER Clean
    编译前先 cargo clean。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\build.ps1
    powershell -ExecutionPolicy Bypass -File .\build.ps1 -Test
#>
[CmdletBinding()]
param(
    [switch]$Test,
    [switch]$Clean,
    [string]$MsvcRoot,
    [string]$RustRoot,
    [string]$TargetDir
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path

if (-not $MsvcRoot) {
    if ($env:BH_MSVC_ROOT) { $MsvcRoot = $env:BH_MSVC_ROOT } else { $MsvcRoot = 'F:\ESP\software\VS' }
}
if (-not $RustRoot) {
    if ($env:BH_RUST_ROOT) { $RustRoot = $env:BH_RUST_ROOT } else { $RustRoot = 'F:\ESP\software\rust' }
}
if (-not $TargetDir) {
    if ($env:BH_TARGET_DIR) { $TargetDir = $env:BH_TARGET_DIR } else { $TargetDir = Join-Path $env:TEMP 'batteryhub-target' }
}

function Step([string]$Message) {
    Write-Host ''
    Write-Host "==> $Message" -ForegroundColor Cyan
}

function Fail([string]$Message) {
    Write-Host ''
    Write-Host "ERROR: $Message" -ForegroundColor Red
    exit 1
}

# 这个工作区被打了 Low 完整性标签；Low 进程无法在 explorer 的 Medium 任务栏里创建挂件
# （CreateWindowExW 返回 ERROR_ACCESS_DENIED=5），表现为程序在跑但没有任何图标。
# 构建后把 exe 重新标记为 Medium，和普通用户程序一致。
function Set-MediumIntegrity([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return }
    & icacls.exe $Path /setintegritylevel Medium 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Host "WARNING: 无法把 $Path 的完整性级别设为 Medium；如果挂件不显示，请把 exe 复制到 %LOCALAPPDATA% 后再运行。" -ForegroundColor Yellow
    }
}

# link.exe / rc.exe are still Low on this machine, so the whole target tree has to be Low for them
# to replace their outputs; cargo/rustc are Medium and may write down into it.
function Set-LowIntegrity([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return }
    & icacls.exe $Path /setintegritylevel Low /T /C /Q 2>&1 | Out-Null
    & icacls.exe $Path /setintegritylevel "(OI)(CI)Low" 2>&1 | Out-Null
}

function Find-VcVars([string]$RootDir) {
    $candidates = @(
        (Join-Path $RootDir 'industry\VC\Auxiliary\Build\vcvars64.bat'),
        (Join-Path $RootDir 'VC\Auxiliary\Build\vcvars64.bat'),
        (Join-Path $RootDir 'BuildTools\VC\Auxiliary\Build\vcvars64.bat')
    )
    if ($env:VSINSTALLDIR) {
        $candidates += (Join-Path $env:VSINSTALLDIR 'VC\Auxiliary\Build\vcvars64.bat')
    }
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) { return $candidate }
    }
    if (Test-Path -LiteralPath $RootDir) {
        $found = Get-ChildItem -LiteralPath $RootDir -Recurse -Filter 'vcvars64.bat' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($found) { return $found.FullName }
    }
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (Test-Path -LiteralPath $vswhere) {
        $install = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
        if ($install) {
            $candidate = Join-Path $install.Trim() 'VC\Auxiliary\Build\vcvars64.bat'
            if (Test-Path -LiteralPath $candidate) { return $candidate }
        }
    }
    return $null
}

# --- MSVC -------------------------------------------------------------------
$vcvars = Find-VcVars $MsvcRoot
if (-not $vcvars) {
    Fail "未找到 vcvars64.bat。请安装 Visual Studio Build Tools（C++ x64），或用 -MsvcRoot 指定安装目录。当前查找根目录: $MsvcRoot"
}

Step "载入 MSVC 环境: $vcvars"
$cmdLine = 'call "' + $vcvars + '" >nul 2>&1 && set'
$envLines = & cmd.exe /d /c $cmdLine
# vcvars64.bat 末尾会加载 DevShell 遥测模块，在部分机器上会报错并返回非 0；
# 只要下面的 link.exe / rc.exe 能找到，环境就是可用的，不因此中断。
foreach ($line in $envLines) {
    $line = $line.TrimEnd([char]13)
    if ($line -match '^([^=]+)=(.*)$') {
        Set-Item -Path ('Env:' + $matches[1]) -Value $matches[2]
    }
}
if (-not (Get-Command link.exe -ErrorAction SilentlyContinue)) { Fail 'MSVC 环境已载入，但找不到 link.exe。' }
if (-not (Get-Command rc.exe -ErrorAction SilentlyContinue)) {
    Write-Host 'WARNING: 找不到 rc.exe（Windows SDK），build.rs 的资源嵌入可能失败。' -ForegroundColor Yellow
}

# --- Rust -------------------------------------------------------------------
$localCargo = Join-Path $RustRoot 'cargo\bin\cargo.exe'
$cargo = $localCargo
if (-not (Test-Path -LiteralPath $cargo)) {
    $onPath = Get-Command cargo.exe -ErrorAction SilentlyContinue
    if ($onPath) { $cargo = $onPath.Source }
}

if (-not (Test-Path -LiteralPath $cargo)) {
    Step "未找到 Rust，安装到 $RustRoot"
    New-Item -ItemType Directory -Force -Path $RustRoot | Out-Null
    $rustupInit = Join-Path $RustRoot 'rustup-init.exe'
    if (-not (Test-Path -LiteralPath $rustupInit)) {
        $urls = @(
            'https://mirror.nju.edu.cn/rustup/rustup/dist/x86_64-pc-windows-msvc/rustup-init.exe',
            'https://static.rust-lang.org/rustup/dist/x86_64-pc-windows-msvc/rustup-init.exe'
        )
        $ok = $false
        foreach ($url in $urls) {
            try {
                Write-Host "    下载 $url"
                Invoke-WebRequest -Uri $url -OutFile $rustupInit -UseBasicParsing -TimeoutSec 300
                $ok = $true
                break
            } catch {
                Write-Host "    失败: $($_.Exception.Message)" -ForegroundColor Yellow
            }
        }
        if (-not $ok) { Fail 'rustup-init.exe 下载失败，请检查网络。' }
    }
    $env:RUSTUP_HOME = Join-Path $RustRoot 'rustup'
    $env:CARGO_HOME = Join-Path $RustRoot 'cargo'
    $env:RUSTUP_DIST_SERVER = 'https://mirror.nju.edu.cn/rustup'
    $env:RUSTUP_UPDATE_ROOT = 'https://mirror.nju.edu.cn/rustup/rustup'
    & $rustupInit -y --no-modify-path --profile minimal --default-toolchain stable-x86_64-pc-windows-msvc --default-host x86_64-pc-windows-msvc
    if ($LASTEXITCODE -ne 0) { Fail 'Rust 安装失败。' }
    $cargo = Join-Path $RustRoot 'cargo\bin\cargo.exe'
}

if (Test-Path -LiteralPath $localCargo) {
    $cargo = $localCargo
    $env:RUSTUP_HOME = Join-Path $RustRoot 'rustup'
    $env:CARGO_HOME = Join-Path $RustRoot 'cargo'
}

# 国内 crates 镜像（仅当本脚本管理的 Rust 还没有 cargo 配置时写入）。
$cargoConfig = Join-Path $RustRoot 'cargo\config.toml'
if ((Test-Path -LiteralPath $localCargo) -and -not (Test-Path -LiteralPath $cargoConfig)) {
    $mirror = @"
[source.crates-io]
replace-with = "tuna"

[source.tuna]
registry = "sparse+https://mirrors.tuna.tsinghua.edu.cn/crates.io-index/"
"@
    Set-Content -LiteralPath $cargoConfig -Value $mirror -Encoding Ascii
}

Step "Rust: $cargo"
& $cargo --version
if ($LASTEXITCODE -ne 0) { Fail 'cargo 无法运行。' }

# --- Build ------------------------------------------------------------------
# The DSH workspace and F:\ESP\software both carry inherited DENY delete-child ACEs, so an
# incremental link cannot replace target\release\*.exe (LNK1104). Keep Cargo's target directory
# in %TEMP%, which has a normal user ACL.
New-Item -ItemType Directory -Force -Path $TargetDir | Out-Null
# link.exe and rc.exe are still Low-integrity on this machine (their toolchain folders cannot be
# relabeled without admin), so make the whole target tree Low as well; cargo/rustc are Medium and
# may write down into it, while link/rc can replace their own Low outputs.
Set-LowIntegrity $TargetDir
$env:CARGO_TARGET_DIR = $TargetDir
$tmp = Join-Path $TargetDir 'tmp'
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
$env:TMP = $tmp
$env:TEMP = $tmp
Step "构建目录: $TargetDir"

Push-Location $Root
try {
    if ($Clean) {
        Step 'cargo clean'
        & $cargo clean
        if ($LASTEXITCODE -ne 0) { Fail 'cargo clean 失败。' }
    }

    $built = $false
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        Step "cargo build --release --locked (尝试 $attempt/3)"
        & $cargo build --release --locked
        if ($LASTEXITCODE -eq 0) {
            $built = $true
            break
        }
        if ($attempt -lt 3) {
            Write-Host '  链接被拒绝，重设 target 完整性后重试...' -ForegroundColor Yellow
            Set-LowIntegrity $TargetDir
        }
    }
    if (-not $built) { Fail 'cargo build 失败。' }

    if ($Test) {
        $tested = $false
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            Step "cargo test --release --locked (尝试 $attempt/3)"
            & $cargo test --release --locked
            if ($LASTEXITCODE -eq 0) {
                $tested = $true
                break
            }
            if ($attempt -lt 3) {
                Write-Host '  测试链接被拒绝，重设 target 完整性后重试...' -ForegroundColor Yellow
                Set-LowIntegrity $TargetDir
            }
        }
        if (-not $tested) { Fail 'cargo test 失败。' }
    }
} finally {
    Pop-Location
}

# --- Collect ----------------------------------------------------------------
$release = Join-Path $TargetDir 'release'
$dist = Join-Path $Root 'dist'
New-Item -ItemType Directory -Force -Path $dist | Out-Null
$copied = @()
foreach ($name in @('batteryhub-taskbar.exe', 'batteryhub-json.exe')) {
    $src = Join-Path $release $name
    if (Test-Path -LiteralPath $src) {
        $dst = Join-Path $dist $name
        try {
            Copy-Item -LiteralPath $src -Destination $dst -Force -ErrorAction Stop
        } catch {
            Fail "无法写入 $dst。请先在托盘右键退出正在运行的 BatteryHub，再重新编译。"
        }
        Set-MediumIntegrity $src
        Set-MediumIntegrity $dst
        $copied += $dst
    }
}
if ($copied.Count -eq 0) { Fail '没有找到生成的 exe，请检查上面的编译输出。' }

Step '编译完成'
foreach ($file in $copied) {
    $item = Get-Item -LiteralPath $file
    Write-Host ('    {0}  ({1:N0} KB)' -f $file, ($item.Length / 1KB))
}
Write-Host ''
Write-Host '可直接运行 dist\batteryhub-taskbar.exe；配置与历史在 %LOCALAPPDATA%\BatteryHub。' -ForegroundColor Green
exit 0

