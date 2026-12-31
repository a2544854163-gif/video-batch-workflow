$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$AssetsDir = Join-Path $ScriptDir "02_固定素材库"
$TmpZipDir = Join-Path $ScriptDir "_cache\release_dl"
$Repo      = "a2544854163-gif/video-batch-workflow"
$Tag       = "v1.0.0"
$ZipNames  = @("assets_1x1.zip", "assets_4x5.zip", "assets_9x16.zip", "assets_16x9.zip")

New-Item -ItemType Directory -Path $AssetsDir -Force | Out-Null
New-Item -ItemType Directory -Path $TmpZipDir -Force | Out-Null

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "  拉取并还原固定素材库 ($Repo @ $Tag)" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan

# Check if user manually placed assets_*.zip in project root
$ManualZips = $ZipNames | Where-Object { Test-Path (Join-Path $ScriptDir $_) }
$SourceZipDir = $TmpZipDir

if ($ManualZips.Count -eq $ZipNames.Count) {
    Write-Host "检测到当前目录已存在全部 4 个素材压缩包，直接开始解压..." -ForegroundColor Green
    $SourceZipDir = $ScriptDir
} else {
    # Locate gh CLI (Antigravity plugin gh.cmd or system gh)
    $GhCmd = $null
    $PluginGh = Join-Path $env:USERPROFILE ".gemini\config\plugins\github\skills\github\scripts\gh.cmd"
    if (Test-Path $PluginGh) {
        $GhCmd = $PluginGh
    } else {
        $SysGh = Get-Command gh -ErrorAction SilentlyContinue
        if ($SysGh) { $GhCmd = $SysGh.Source }
    }

    if (-not $GhCmd) {
        Write-Host "[提示] 未检测到 GitHub CLI (gh)。你可以任选一种方式：" -ForegroundColor Yellow
        Write-Host "  1. 打开 https://github.com/$Repo/releases/tag/$Tag 手动下载 4 个 assets_*.zip 放到本目录，再双击本脚本自动解压归位；" -ForegroundColor Yellow
        Write-Host "  2. 或运行 winget install --id GitHub.cli 登录 gh auth login 后再双击本脚本自动下载。" -ForegroundColor Yellow
        exit 1
    }

    Write-Host "正在从 GitHub Release ($Tag) 下载 4 套比例固定素材包..." -ForegroundColor Green
    & $GhCmd release download $Tag -R $Repo --pattern "assets_*.zip" --dir $TmpZipDir --clobber
    if ($LASTEXITCODE -ne 0) {
        Write-Host "[错误] 下载失败，请确认当前账号拥有仓库 $Repo 的访问权限。" -ForegroundColor Red
        exit 1
    }
}

foreach ($zName in $ZipNames) {
    $zPath = Join-Path $SourceZipDir $zName
    if (-not (Test-Path $zPath)) {
        Write-Host "[警告] 未找到 $zName，跳过。" -ForegroundColor Yellow
        continue
    }
    Write-Host "正在解压 $zName -> 02_固定素材库\ ..." -ForegroundColor Cyan
    $fs = [System.IO.File]::OpenRead($zPath)
    $za = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Read, $false, [System.Text.Encoding]::UTF8)
    try {
        foreach ($entry in $za.Entries) {
            if ([string]::IsNullOrWhiteSpace($entry.Name)) { continue }
            $destPath = Join-Path $AssetsDir ($entry.FullName -replace "/", "\")
            $destDir  = Split-Path -Parent $destPath
            if (-not (Test-Path $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $destPath, $true)
            Write-Host "  [已还原] $($entry.FullName)" -ForegroundColor White
        }
    } finally {
        $za.Dispose()
        $fs.Dispose()
    }
}

if ($SourceZipDir -eq $TmpZipDir) {
    Remove-Item $TmpZipDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host "全部 4 套比例固定素材已还原完毕！现在放入前贴双击 一键批量生成.bat 即可使用。" -ForegroundColor Green
