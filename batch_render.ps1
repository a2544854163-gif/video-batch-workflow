param(
    [string]$ConfigPath = "",
    [string]$CreatorInitials = "",
    [string]$FridayCode = "",
    [switch]$NoPrompt
)

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Inv = [System.Globalization.CultureInfo]::InvariantCulture

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $ScriptDir "config.json"
}

if (-not (Test-Path $ConfigPath)) {
    Write-Host "[错误] 找不到配置文件: $ConfigPath" -ForegroundColor Red
    exit 1
}

$Config = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
$VideoExts = @(".mp4", ".mov", ".mkv", ".avi", ".m4v", ".webm")

function Resolve-Tool {
    param([string]$ConfiguredPath, [string]$ExeName)

    if (-not [string]::IsNullOrWhiteSpace($ConfiguredPath) -and (Test-Path $ConfiguredPath)) {
        return (Resolve-Path $ConfiguredPath).Path
    }
    $localBin = Join-Path $ScriptDir ("bin\" + $ExeName)
    if (Test-Path $localBin) {
        return (Resolve-Path $localBin).Path
    }
    $cmd = Get-Command $ExeName -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    $wingetLinks = Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Links\$ExeName"
    if (Test-Path $wingetLinks) { return $wingetLinks }

    $wingetPackages = Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Packages"
    if (Test-Path $wingetPackages) {
        $found = Get-ChildItem -Path $wingetPackages -Filter $ExeName -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($found) { return $found.FullName }
    }
    return $null
}

$FFmpeg  = Resolve-Tool -ConfiguredPath $Config.ffmpegPath  -ExeName "ffmpeg.exe"
$FFprobe = Resolve-Tool -ConfiguredPath $Config.ffprobePath -ExeName "ffprobe.exe"

if (-not $FFmpeg -or -not $FFprobe) {
    Write-Host "[错误] 未找到 ffmpeg.exe 或 ffprobe.exe！" -ForegroundColor Red
    Write-Host "请先双击运行 安装FFmpeg.bat，或在 config.json 中填写 ffmpegPath / ffprobePath。" -ForegroundColor Yellow
    exit 1
}

Write-Host "==================================================================" -ForegroundColor Cyan
Write-Host "  批量多比例视频工作流 (PR剪辑逻辑 | 右上角LOGO | <60s变速 | 25-30MB)" -ForegroundColor Cyan
Write-Host "==================================================================" -ForegroundColor Cyan
Write-Host "FFmpeg : $FFmpeg" -ForegroundColor DarkGray

# Detect NVENC GPU support
$UseNvenc = $false
if ($Config.useGpuIfAvailable) {
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $encOut = & $FFmpeg -hide_banner -encoders 2>&1 | Out-String
        if ($encOut -match "h264_nvenc") {
            $null = & $FFmpeg -hide_banner -loglevel error -f lavfi -i color=c=black:s=256x256:d=0.1 -c:v h264_nvenc -f null - 2>&1
            if ($LASTEXITCODE -eq 0) { $UseNvenc = $true }
        }
    } catch {
        $UseNvenc = $false
    } finally {
        $ErrorActionPreference = $prevEap
    }
}
Write-Host ("编码器 : " + $(if ($UseNvenc) { "NVIDIA GPU (h264_nvenc)" } else { "CPU (libx264)" })) -ForegroundColor DarkGray

function Ensure-Dir {
    param([string]$DirPath)
    if (-not (Test-Path $DirPath)) {
        New-Item -ItemType Directory -Path $DirPath -Force | Out-Null
    }
}

$HooksDir  = Join-Path $ScriptDir $Config.hooksDir
$AssetsDir = Join-Path $ScriptDir $Config.assetsDir
$OutputDir = Join-Path $ScriptDir $Config.outputDir
$CacheDir  = Join-Path $ScriptDir $Config.cacheDir

Ensure-Dir $HooksDir
Ensure-Dir $AssetsDir
Ensure-Dir $OutputDir
Ensure-Dir $CacheDir
foreach ($r in $Config.ratios) { Ensure-Dir (Join-Path $AssetsDir $r.folder) }
foreach ($hs in $Config.hookSources) { Ensure-Dir (Join-Path $HooksDir $hs.folder) }

$LogoPath = $null
if (-not [string]::IsNullOrWhiteSpace($Config.logoFile)) {
    $candidateLogo = if ([System.IO.Path]::IsPathRooted($Config.logoFile)) { $Config.logoFile } else { Join-Path $ScriptDir $Config.logoFile }
    if (Test-Path $candidateLogo) {
        $LogoPath = (Resolve-Path $candidateLogo).Path
        Write-Host "LOGO   : $LogoPath" -ForegroundColor DarkGray
    } else {
        Write-Host "[错误] 找不到右上角 LOGO 文件: $candidateLogo" -ForegroundColor Red
        exit 1
    }
}

function Find-AssetFile {
    param([string]$FolderPath, [string[]]$Prefixes)
    if (-not (Test-Path $FolderPath)) { return $null }
    $files = Get-ChildItem -Path $FolderPath -File | Where-Object { $VideoExts -contains $_.Extension.ToLower() }
    foreach ($prefix in $Prefixes) {
        $exact = $files | Where-Object { $_.BaseName -ieq $prefix } | Select-Object -First 1
        if ($exact) { return $exact.FullName }
    }
    foreach ($prefix in $Prefixes) {
        $starts = $files | Where-Object { $_.BaseName -ilike "$prefix*" } | Select-Object -First 1
        if ($starts) { return $starts.FullName }
    }
    return $null
}

function Test-HasAudio {
    param([string]$VideoPath)
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $out = & $FFprobe -v error -select_streams a -show_entries stream=index -of csv=p=0 $VideoPath 2>$null
        return (-not [string]::IsNullOrWhiteSpace(($out | Out-String).Trim()))
    } finally {
        $ErrorActionPreference = $prevEap
    }
}

function Get-MediaDuration {
    param([string]$Path)
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $d = & $FFprobe -v error -show_entries format=duration -of csv=p=0 $Path 2>$null
        return [double]::Parse((($d | Out-String).Trim()), $Inv)
    } finally {
        $ErrorActionPreference = $prevEap
    }
}

function Get-WeekFridayInfo {
    $now = Get-Date
    $today = $now.Date
    $dow = [int]$today.DayOfWeek
    $cnWeekdays = @("星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六")
    $todayCn = $cnWeekdays[$dow]
    $isoDow = if ($dow -eq 0) { 7 } else { $dow }
    $friday = $today.AddDays(5 - $isoDow)
    return @{
        todayStr   = $today.ToString("yyyy-MM-dd", $Inv)
        todayWeek  = $todayCn
        fridayStr  = $friday.ToString("yyyy-MM-dd", $Inv)
        fridayCode = $friday.ToString("yyMMdd", $Inv)
    }
}

function Normalize-DateCode {
    param([string]$RawInput)
    $clean = ($RawInput -replace "[^0-9]", "")
    if ($clean.Length -eq 8) {
        return $clean.Substring(2, 6)
    }
    return $clean
}

function Resolve-InteractiveNaming {
    $naming = $Config.naming
    $defaultCreator = if ($naming -and -not [string]::IsNullOrWhiteSpace($naming.defaultCreatorInitials)) {
        $naming.defaultCreatorInitials.Trim().ToUpperInvariant()
    } elseif ($naming -and -not [string]::IsNullOrWhiteSpace($naming.creatorInitials)) {
        $naming.creatorInitials.Trim().ToUpperInvariant()
    } else {
        ""
    }

    # 1. Producer initials (询问制作人名字首字母)
    $finalCreator = ""
    if (-not [string]::IsNullOrWhiteSpace($CreatorInitials)) {
        $finalCreator = ($CreatorInitials.Trim() -replace "\s+", "").ToUpperInvariant()
    } elseif ($NoPrompt -or ($naming -and ($naming.promptCreatorInitials -eq $false))) {
        $finalCreator = if ($defaultCreator) { $defaultCreator } else { "SKP" }
    } else {
        Write-Host ""
        while ([string]::IsNullOrWhiteSpace($finalCreator)) {
            $hint = if ($defaultCreator) { "（直接回车默认 $defaultCreator）" } else { "（例如 SKP）" }
            $inp = Read-Host "请输入制作人名字首字母${hint}"
            if ([string]::IsNullOrWhiteSpace($inp)) {
                if ($defaultCreator) { $finalCreator = $defaultCreator }
            } else {
                $finalCreator = ($inp.Trim() -replace "[^A-Za-z0-9]", "").ToUpperInvariant()
            }
            if ([string]::IsNullOrWhiteSpace($finalCreator)) {
                Write-Host "  [提示] 制作人首字母不能为空，请重新输入。" -ForegroundColor Yellow
            }
        }
    }

    # 2. Query current date & week's Friday first, then ask user to confirm (日期先查询后询问确定)
    $wk = Get-WeekFridayInfo
    $suggestedCode = if ($naming -and -not [string]::IsNullOrWhiteSpace($naming.fridayDateOverride)) {
        Normalize-DateCode -RawInput $naming.fridayDateOverride
    } else {
        $wk.fridayCode
    }

    $finalFriday = ""
    if (-not [string]::IsNullOrWhiteSpace($FridayCode)) {
        $finalFriday = Normalize-DateCode -RawInput $FridayCode
    } elseif ($NoPrompt -or ($naming -and ($naming.promptFridayConfirm -eq $false))) {
        $finalFriday = $suggestedCode
    } else {
        Write-Host ""
        Write-Host ("  [日期查询] 当前日期: {0} ({1}) -> 计算当周周五为: {2} (日期码: {3})" -f $wk.todayStr, $wk.todayWeek, $wk.fridayStr, $suggestedCode) -ForegroundColor Cyan
        while ([string]::IsNullOrWhiteSpace($finalFriday)) {
            $inpDate = Read-Host "请确认提交当周周五日期码（直接回车确认使用 $suggestedCode，或输入自定义日期如 261204）"
            if ([string]::IsNullOrWhiteSpace($inpDate) -or ($inpDate.Trim() -match '^(?i)(y|yes|ok)$')) {
                $finalFriday = $suggestedCode
            } else {
                $cand = Normalize-DateCode -RawInput $inpDate
                if ($cand -match '^\d{6}$') {
                    $finalFriday = $cand
                } else {
                    Write-Host "  [提示] 日期格式请输入 6 位数字（yyMMdd，例如 261204 或 2026-12-04）。" -ForegroundColor Yellow
                }
            }
        }
    }

    return @{
        creator = $finalCreator
        friday  = $finalFriday
    }
}

function Build-OutputFileName {
    param(
        [string]$HookBaseName,
        [string]$GameplayName,
        [object]$RatioCfg,
        [string]$ResolvedFriday,
        [string]$ResolvedCreator
    )

    $naming = $Config.naming
    $product = if ($naming -and -not [string]::IsNullOrWhiteSpace($naming.productName)) { $naming.productName.Trim() } else { "KlondikeTruck" }
    $creator = $ResolvedCreator.Trim().ToUpperInvariant()

    $scriptBase = $HookBaseName.Trim()
    if ($naming -and $naming.autoPrefixAI -and ($scriptBase -notmatch '^(?i)AI')) {
        $scriptBase = "AI" + $scriptBase
    }

    $connector = if ($naming -and $null -ne $naming.scriptGameplayConnector) { [string]$naming.scriptGameplayConnector } else { "接" }
    $scriptFull = $scriptBase
    if ((-not $naming) -or $naming.appendGameplayToScript) {
        $suffix = "${connector}${GameplayName}"
        if (-not $scriptFull.EndsWith($suffix)) {
            $scriptFull = "${scriptBase}${suffix}"
        }
    }

    $sizeCode = if ($RatioCfg.sizeCode) { [string]$RatioCfg.sizeCode } else { ($RatioCfg.name -replace "x", "") }

    $outName = [string]$Config.outputNamePattern
    $outName = $outName.Replace("{script}", $scriptFull)
    $outName = $outName.Replace("{hook}", $HookBaseName)
    $outName = $outName.Replace("{gameplay}", $GameplayName)
    $outName = $outName.Replace("{product}", $product)
    $outName = $outName.Replace("{friday}", $ResolvedFriday)
    $outName = $outName.Replace("{size}", $sizeCode)
    $outName = $outName.Replace("{ratio}", [string]$RatioCfg.name)
    $outName = $outName.Replace("{creator}", $creator)
    return $outName
}

function Build-AtempoChain {
    param([double]$Speed)
    if ([Math]::Abs($Speed - 1.0) -lt 0.0005) { return "anull" }
    $stages = @()
    $rem = $Speed
    while ($rem -gt 2.0) {
        $stages += "atempo=2.0"
        $rem = $rem / 2.0
    }
    while ($rem -lt 0.5) {
        $stages += "atempo=0.5"
        $rem = $rem / 0.5
    }
    $stages += ("atempo=" + $rem.ToString("0.######", $Inv))
    return ($stages -join ",")
}

function Invoke-FFmpeg {
    param([string[]]$ArgsList, [string]$ErrorContext)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FFmpeg
    $escaped = $ArgsList | ForEach-Object {
        if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
    }
    $psi.Arguments = ($escaped -join " ")
    $psi.UseShellExecute = $false
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardOutput = $true
    $psi.CreateNoWindow = $true

    $proc = [System.Diagnostics.Process]::Start($psi)
    $stderr = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()

    if ($proc.ExitCode -ne 0) {
        Write-Host "[FFmpeg 失败] $ErrorContext" -ForegroundColor Red
        Write-Host $stderr -ForegroundColor DarkRed
        throw "FFmpeg exited with code $($proc.ExitCode): $ErrorContext"
    }
}

function Get-BitrateEncodeArgs {
    param([int]$Fps, [int]$VideoKbps)
    $timescale = $Fps * 512
    $maxKbps = [int][Math]::Round($VideoKbps * 1.08)
    $bufKbps = [int][Math]::Round($VideoKbps * 2.0)

    if ($UseNvenc) {
        return @(
            "-c:v", "h264_nvenc",
            "-preset", "p5",
            "-multipass", "fullres",
            "-rc", "vbr",
            "-b:v", "${VideoKbps}k",
            "-maxrate", "${maxKbps}k",
            "-bufsize", "${bufKbps}k",
            "-profile:v", "high",
            "-pix_fmt", "yuv420p",
            "-r", "$Fps",
            "-fps_mode", "cfr",
            "-g", "$Fps",
            "-video_track_timescale", "$timescale"
        )
    } else {
        return @(
            "-c:v", "libx264",
            "-preset", "medium",
            "-b:v", "${VideoKbps}k",
            "-maxrate", "${maxKbps}k",
            "-bufsize", "${bufKbps}k",
            "-profile:v", "high",
            "-level", "4.1",
            "-pix_fmt", "yuv420p",
            "-r", "$Fps",
            "-fps_mode", "cfr",
            "-g", "$Fps",
            "-video_track_timescale", "$timescale"
        )
    }
}

function Render-FullAdVideo {
    param(
        [string]$HookPath,
        [double]$HookDur,
        [bool]$HookHasAudio,
        [object]$GameplayInfo,
        [object]$EndcardInfo,
        [object]$RatioCfg,
        [string]$OutputMp4
    )

    $w    = [int]$RatioCfg.width
    $h    = [int]$RatioCfg.height
    $mode = [string]$RatioCfg.mode
    $fps  = [int]$Config.fps
    $sr   = [int]$Config.audioSampleRate
    $aKbps = [int]$Config.audioBitrateKbps

    $xfade = [double]$Config.transitionDuration
    if ($HookDur -le ($xfade * 2.0)) {
        $xfade = [Math]::Max(0.05, $HookDur * 0.2)
    }

    $dGpRaw = [double]$GameplayInfo.effectiveDuration
    $dEnd   = [double]$EndcardInfo.duration

    # 1. Calculate gameplay speedup if total duration > 1 minute
    $gpSpeed = 1.0
    $rawTotal = $HookDur + $dGpRaw - $xfade
    if ($Config.durationLimit.enabled -and ($rawTotal -gt [double]$Config.durationLimit.triggerAboveSeconds)) {
        $targetMax = [double]$Config.durationLimit.targetMaxSeconds
        $minAllowedGpDur = $dEnd + 1.5
        $targetGpDur = [Math]::Max($minAllowedGpDur, ($targetMax - ($HookDur - $xfade)))
        if ($targetGpDur -lt $dGpRaw) {
            $gpSpeed = $dGpRaw / $targetGpDur
        }
    }

    $effGpDur    = $dGpRaw / $gpSpeed
    $totalDur    = $HookDur + $effGpDur - $xfade
    $xfadeOffset = $HookDur - $xfade
    $endStart    = [Math]::Max(0.0, ($totalDur - $dEnd))
    $endDelayMs  = [int][Math]::Round($endStart * 1000)

    # 2. Build Hook video filter
    if ($mode -eq "blur_bg_center_9x16") {
        $sideSigma  = [double]$Config.hookSideBlurSigma
        $sideBright = [double]$Config.hookSideBrightness
        $bgChain = "scale=${w}:${h}:force_original_aspect_ratio=increase,crop=${w}:${h}"
        if ($sideSigma -gt 0.1) {
            $bgChain += ",gblur=sigma=" + $sideSigma.ToString("0.##", $Inv)
        }
        if ([Math]::Abs($sideBright) -gt 0.0001) {
            $bgChain += ",eq=brightness=" + $sideBright.ToString("0.###", $Inv)
        }
        $hookV = "[0:v]fps=${fps},format=yuv420p,setsar=1,split=2[hbg][hfg];" +
                 "[hbg]${bgChain}[hbg_o];" +
                 "[hfg]scale=${w}:${h}:force_original_aspect_ratio=decrease[hfg_o];" +
                 "[hbg_o][hfg_o]overlay=(W-w)/2:(H-h)/2,setsar=1,format=yuv420p[vh];"
    } else {
        $hookV = "[0:v]fps=${fps},scale=${w}:${h}:force_original_aspect_ratio=increase,crop=${w}:${h},setsar=1,format=yuv420p[vh];"
    }

    # 3. Build Gameplay video filter (with speed adjustment)
    $spdStr   = $gpSpeed.ToString("0.######", $Inv)
    $xfStr    = $xfade.ToString("0.###", $Inv)
    $xfOffStr = $xfadeOffset.ToString("0.###", $Inv)
    $endStStr = $endStart.ToString("0.###", $Inv)
    $blurSig  = ([double]$Config.endcardBlurSigma).ToString("0.##", $Inv)
    $blurRamp = ([double]$Config.endcardBlurRampSeconds).ToString("0.###", $Inv)

    $gpSetPts = if ([Math]::Abs($gpSpeed - 1.0) -gt 0.0005) { "setpts=(PTS-STARTPTS)/${spdStr}," } else { "" }
    $gpV = "[1:v]${gpSetPts}fps=${fps},scale=${w}:${h}:force_original_aspect_ratio=increase,crop=${w}:${h},setsar=1,format=yuv420p[vg];"

    # 4. Hook -> Gameplay 0.3s dissolve + Top-Right Logo + 1.0s progressive Camera Blur on (Gameplay + Logo) + sharp Endcard overlay
    $xfadeV = "[vh][vg]xfade=transition=fade:duration=${xfStr}:offset=${xfOffStr}[vmain];"

    if ($LogoPath) {
        $lw = [int]$RatioCfg.logoWidth
        $mr = [int]$RatioCfg.logoMarginRight
        $mt = [int]$RatioCfg.logoMarginTop
        $logoV = "[3:v]format=rgba,scale=${lw}:-2[vlogo];" +
                 "[vmain][vlogo]overlay=W-w-${mr}:${mt}:format=auto,format=yuv420p[vwithlogo];"
    } else {
        $logoV = "[vmain]null[vwithlogo];"
    }

    $endV = "[vwithlogo]split=2[vbase][vforblur];" +
            "[vforblur]trim=start=${endStStr},gblur=sigma=${blurSig},format=rgba,fade=t=in:st=${endStStr}:d=${blurRamp}:alpha=1[vblurov];" +
            "[vbase][vblurov]overlay=0:0:eof_action=pass:enable='gte(t,${endStStr})',format=yuv420p[vbg];" +
            "[2:v]fps=${fps},format=rgba,scale=${w}:-2,setsar=1,setpts=PTS-STARTPTS+${endStStr}/TB[vend];" +
            "[vbg][vend]overlay=(W-w)/2:(H-h)/2:eof_action=pass:enable='gte(t,${endStStr})':format=auto,format=yuv420p[vout];"

    # 5. Audio pipeline: Hook -> 0.3s acrossfade -> sped-up Gameplay + mixed Endcard tail
    $aFmt = "aformat=sample_fmts=fltp:sample_rates=${sr}:channel_layouts=stereo"
    $hookDurStr = $HookDur.ToString("0.###", $Inv)
    $effGpDurStr = $effGpDur.ToString("0.###", $Inv)

    if ($HookHasAudio) {
        $hookA = "[0:a]aresample=${sr},${aFmt}[ah];"
    } else {
        $hookA = "anullsrc=channel_layout=stereo:sample_rate=${sr},atrim=duration=${hookDurStr},${aFmt}[ah];"
    }

    $atempoChain = Build-AtempoChain -Speed $gpSpeed
    if ($GameplayInfo.hasAudio) {
        $gpA = "[1:a]${atempoChain},aresample=${sr},${aFmt}[ag];"
    } else {
        $gpA = "anullsrc=channel_layout=stereo:sample_rate=${sr},atrim=duration=${effGpDurStr},${aFmt}[ag];"
    }

    $mainA = "[ah][ag]acrossfade=d=${xfStr}:c1=tri:c2=tri[amain];"

    if ($Config.endcardMixAudio -and $EndcardInfo.hasAudio) {
        $endA = "[2:a]aresample=${sr},${aFmt},adelay=${endDelayMs}:all=1[aend];" +
                "[amain][aend]amix=inputs=2:duration=first:dropout_transition=0:normalize=0,alimiter=limit=0.98:level=0,${aFmt}[aout]"
    } else {
        $endA = "[amain]anull[aout]"
    }

    $fullFilter = $hookV + $gpV + $xfadeV + $logoV + $endV + $hookA + $gpA + $mainA + $endA

    # 6. Dynamic target bitrate calculation for 25-30 MB window (with automatic retry safeguard)
    $targetMB = [double]$Config.fileSizeControl.targetMB
    $minMB    = [double]$Config.fileSizeControl.minMB
    $maxMB    = [double]$Config.fileSizeControl.maxMB
    $maxRetries = if ($Config.fileSizeControl.enabled) { [int]$Config.fileSizeControl.maxRetries } else { 0 }

    # Account for ~4% NVENC VBR conservatism so first pass lands right around targetMB (~27.8 MB)
    $targetBytes = $targetMB * 1024.0 * 1024.0 * 1.035
    $vKbps = [int][Math]::Max(800, [Math]::Floor((($targetBytes * 8.0 / $totalDur) * 0.985 - ($aKbps * 1000.0)) / 1000.0))

    $attempt = 0
    while ($true) {
        $attempt++
        $inputArgs = @("-y", "-hide_banner", "-loglevel", "error", "-i", $HookPath)
        if ($GameplayInfo.trimmed) {
            $inputArgs += @("-t", $dGpRaw.ToString("0.###", $Inv), "-i", $GameplayInfo.path)
        } else {
            $inputArgs += @("-i", $GameplayInfo.path)
        }
        $inputArgs += @("-i", $EndcardInfo.path)
        if ($LogoPath) {
            $inputArgs += @("-i", $LogoPath)
        }

        $allArgs = $inputArgs + @(
            "-filter_complex", $fullFilter,
            "-map", "[vout]",
            "-map", "[aout]"
        ) + (Get-BitrateEncodeArgs -Fps $fps -VideoKbps $vKbps) + @(
            "-c:a", "aac",
            "-ar", "$sr",
            "-ac", "2",
            "-b:a", "${aKbps}k",
            "-movflags", "+faststart",
            $OutputMp4
        )

        Invoke-FFmpeg -ArgsList $allArgs -ErrorContext "合成输出: $OutputMp4"

        $actualMB = (Get-Item $OutputMp4).Length / 1MB
        if (-not $Config.fileSizeControl.enabled) { break }

        # Keep a 0.15 MB safety margin inside [minMB, maxMB]
        if (($actualMB -ge ($minMB + 0.15)) -and ($actualMB -le ($maxMB - 0.15))) {
            break
        }
        if ($attempt -gt $maxRetries) {
            break
        }

        $ratioAdjust = $targetMB / [Math]::Max(0.5, $actualMB)
        $newKbps = [int][Math]::Max(500, [Math]::Round($vKbps * $ratioAdjust))
        Write-Host ("      [体积微调] 第 $attempt 次输出 {0:N2} MB，自动调整码率 {1}k -> {2}k 重编..." -f $actualMB, $vKbps, $newKbps) -ForegroundColor Yellow
        $vKbps = $newKbps
    }

    return @{
        duration = $totalDur
        sizeMB   = ((Get-Item $OutputMp4).Length / 1MB)
        gpSpeed  = $gpSpeed
        attempts = $attempt
    }
}

# 1. Collect hooks grouped by base name across hookSources (9x16, 16x9)
$HookGroups = [ordered]@{}
foreach ($hs in $Config.hookSources) {
    $hsDir = Join-Path $HooksDir $hs.folder
    $files = Get-ChildItem -Path $hsDir -File -ErrorAction SilentlyContinue | Where-Object { $VideoExts -contains $_.Extension.ToLower() } | Sort-Object Name
    foreach ($f in $files) {
        if (-not $HookGroups.Contains($f.BaseName)) { $HookGroups[$f.BaseName] = @{} }
        $HookGroups[$f.BaseName][$hs.name] = $f.FullName
    }
}

if ($HookGroups.Count -eq 0) {
    Write-Host ""
    Write-Host "[提示] 请先放入前贴视频：" -ForegroundColor Yellow
    foreach ($hs in $Config.hookSources) {
        Write-Host "  - $($hs.name) 前贴 -> $(Join-Path $HooksDir $hs.folder)" -ForegroundColor Yellow
    }
    Write-Host "同一组前贴的不同比例版本请使用相同文件名（如 9x16/前贴A.mp4 与 16x9/前贴A.mp4）。" -ForegroundColor Yellow
    exit 0
}

# 2. Validate & probe fixed assets once
Write-Host ""
Write-Host "[1/2] 检查固定素材库（4比例 x 2玩法 + 落版 + 右上角LOGO）..." -ForegroundColor Green

$AssetsMeta = @{}
$MissingErrors = @()

foreach ($ratio in $Config.ratios) {
    $rName   = $ratio.name
    $rFolder = Join-Path $AssetsDir $ratio.folder

    $AssetsMeta[$rName] = @{
        "gameplays" = @{}
        "endcard"   = $null
    }

    $endSrc = Find-AssetFile -FolderPath $rFolder -Prefixes $Config.endcardPrefixes
    if (-not $endSrc) {
        $MissingErrors += "缺少 [$rName] 落版素材，请放到: $rFolder"
    } else {
        $AssetsMeta[$rName]["endcard"] = @{
            path     = $endSrc
            duration = (Get-MediaDuration -Path $endSrc)
            hasAudio = (Test-HasAudio -VideoPath $endSrc)
        }
    }

    foreach ($gp in $Config.gameplays) {
        $src = Find-AssetFile -FolderPath $rFolder -Prefixes $gp.prefixes
        if (-not $src) {
            $MissingErrors += "缺少 [$rName] 玩法素材 ($($gp.name))，请放到: $rFolder"
            continue
        }
        $rawDur = Get-MediaDuration -Path $src
        $maxSrc = if ($null -ne $gp.maxSourceDuration -and [double]$gp.maxSourceDuration -gt 0) { [double]$gp.maxSourceDuration } else { 0.0 }
        $effDur = if ($maxSrc -gt 0 -and $rawDur -gt $maxSrc) { $maxSrc } else { $rawDur }

        $AssetsMeta[$rName]["gameplays"][$gp.name] = @{
            path              = $src
            rawDuration       = $rawDur
            effectiveDuration = $effDur
            trimmed           = ($maxSrc -gt 0 -and $rawDur -gt $maxSrc)
            hasAudio          = (Test-HasAudio -VideoPath $src)
        }
    }
}

if ($MissingErrors.Count -gt 0) {
    Write-Host ""
    Write-Host "[错误] 固定素材库不完整，无法开始生成：" -ForegroundColor Red
    foreach ($err in $MissingErrors) { Write-Host "  - $err" -ForegroundColor Yellow }
    exit 1
}
Write-Host "  素材库校验通过。" -ForegroundColor DarkGray

# 3. Render each hook group -> 4 ratios x 2 gameplays = 8 videos
$TotalHooks = $HookGroups.Count
$TotalGenerated = 0
$Warnings = @()
$NamingSession = Resolve-InteractiveNaming
$ResolvedCreator = $NamingSession.creator
$ResolvedFriday  = $NamingSession.friday
$FirstHookSample = @($HookGroups.Keys)[0]
$SampleFileName  = Build-OutputFileName -HookBaseName $FirstHookSample -GameplayName $Config.gameplays[0].name -RatioCfg $Config.ratios[0] -ResolvedFriday $ResolvedFriday -ResolvedCreator $ResolvedCreator

$Stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
Write-Host ""
Write-Host "  [命名确认] 示例成片名: $SampleFileName" -ForegroundColor Green
Write-Host "[2/2] 开始批量合成 $TotalHooks 组前贴（周五日期码: $ResolvedFriday | 制作人: $ResolvedCreator）..." -ForegroundColor Green

$hookIndex = 0
foreach ($hookBase in @($HookGroups.Keys)) {
    $hookIndex++
    $group = $HookGroups[$hookBase]
    Write-Host ""
    Write-Host ">>> ($hookIndex/$TotalHooks) 前贴组: $hookBase  [已有前贴: $((@($group.Keys) | Sort-Object) -join ', ')]" -ForegroundColor Cyan

    $hookOutDir = if ($Config.groupByHookFolder) { Join-Path $OutputDir $hookBase } else { $OutputDir }
    Ensure-Dir $hookOutDir

    # Probe each hook source in this group once
    $hookMeta = @{}
    foreach ($k in $group.Keys) {
        $hp = $group[$k]
        $hookMeta[$k] = @{
            path     = $hp
            duration = (Get-MediaDuration -Path $hp)
            hasAudio = (Test-HasAudio -VideoPath $hp)
        }
    }

    foreach ($ratio in $Config.ratios) {
        $rName   = $ratio.name
        $srcName = [string]$ratio.hookSource

        if (-not $hookMeta.ContainsKey($srcName)) {
            $msg = "[$hookBase] 缺少 $srcName 前贴，已跳过 $rName 输出（请放入 $(Join-Path (Join-Path $HooksDir $srcName) ($hookBase + '.mp4'))）"
            $Warnings += $msg
            Write-Host "  [跳过] $msg" -ForegroundColor Yellow
            continue
        }

        $hm = $hookMeta[$srcName]
        $endInfo = $AssetsMeta[$rName]["endcard"]

        foreach ($gp in $Config.gameplays) {
            $gpName = $gp.name
            $gpInfo = $AssetsMeta[$rName]["gameplays"][$gpName]

            $outName = Build-OutputFileName -HookBaseName $hookBase -GameplayName $gpName -RatioCfg $ratio -ResolvedFriday $ResolvedFriday -ResolvedCreator $ResolvedCreator
            $outMp4  = Join-Path $hookOutDir $outName

            $res = Render-FullAdVideo -HookPath $hm.path -HookDur $hm.duration -HookHasAudio $hm.hasAudio `
                                      -GameplayInfo $gpInfo -EndcardInfo $endInfo -RatioCfg $ratio -OutputMp4 $outMp4

            $TotalGenerated++
            $spdNote = if ([Math]::Abs($res.gpSpeed - 1.0) -gt 0.001) { ("玩法加速 {0:N2}x" -f $res.gpSpeed) } else { "玩法原速 1.00x" }
            Write-Host ("  [完成] {0,-38} | 时长 {1,5:N2}s | 大小 {2,5:N2} MB | {3}" -f $outName, $res.duration, $res.sizeMB, $spdNote) -ForegroundColor White
        }
    }
}

$Stopwatch.Stop()
if ($Warnings.Count -gt 0) {
    Write-Host ""
    Write-Host "[注意] 以下输出因缺少对应前贴被跳过：" -ForegroundColor Yellow
    foreach ($wmsg in $Warnings) { Write-Host "  - $wmsg" -ForegroundColor Yellow }
}
Write-Host ""
Write-Host "全部完成！共生成 $TotalGenerated 条视频，总耗时 $([Math]::Round($Stopwatch.Elapsed.TotalSeconds, 1)) 秒。" -ForegroundColor Green
Write-Host "输出目录: $OutputDir" -ForegroundColor Cyan
