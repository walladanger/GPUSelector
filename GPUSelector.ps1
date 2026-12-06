# GPUSelector.ps1 - per-app GPU assignment + live telemetry panel.
# Session-scoped (resets at relaunch). Serves a local web UI on 127.0.0.1:10300.
# Apply restarts server apps with CUDA_VISIBLE_DEVICES set to the chosen GPU UUID(s);
# launcher entries start a new instance with that env (propagates to servers they start).
param([switch]$NoBrowser)
$ErrorActionPreference = 'Stop'
$Port = 10300
$Root = $PSScriptRoot

# ---- GPU discovery ----
function Get-GpuMap {
    $map = @{ '3090-0' = $null; '3090-1' = $null; '4070' = $null }
    $n = 0
    foreach ($line in (& nvidia-smi -L)) {
        if ($line -match 'GPU \d+: (.+?) \(UUID: (GPU-[0-9a-f-]+)\)') {
            $name = $Matches[1]; $uuid = $Matches[2]
            if ($name -match '3090') { if ($n -lt 2) { $map["3090-$n"] = @{ name = $name; uuid = $uuid }; $n++ } }
            elseif ($name -match '4070' -and -not $map['4070']) { $map['4070'] = @{ name = $name; uuid = $uuid } }
        }
    }
    return $map
}
$GpuMap = Get-GpuMap
function Get-ModeUuids([string]$mode) {
    switch ($mode) {
        '3090-0' { $GpuMap['3090-0'].uuid }
        '3090-1' { $GpuMap['3090-1'].uuid }
        '4070'   { $GpuMap['4070'].uuid }
        'dual'   { ($GpuMap['3090-0'].uuid + ',' + $GpuMap['3090-1'].uuid) }
    }
}
$ModeLabels = [ordered]@{ '3090-0' = '3090 #0'; '3090-1' = '3090 #1'; '4070' = '4070'; 'dual' = 'Dual 3090' }

# ---- App catalog (only installed entries shown; extend freely) ----
$la = $env:LOCALAPPDATA
$Apps = @(
    @{ id='ollama';      name='Ollama';                    group='Model servers'; kind='exe'; target="$la\Programs\Ollama\ollama app.exe"; procs=@('ollama','ollama app'); pathmatch='\\Ollama\\'; restart=$true;  default='3090-1' },
    @{ id='lmstudio';    name='LM Studio';                 group='Model servers'; kind='exe'; target="$la\Programs\LM Studio\LM Studio.exe"; procs=@('LM Studio'); pathmatch='\.lmstudio\\|\\LM Studio\\'; restart=$true;  default='3090-0' },
    @{ id='deepseek';    name='DeepSeek Harness';          group='AI apps';       kind='exe'; target="$la\Programs\DeepSeek Harness\DeepSeek Harness.exe"; procs=@('DeepSeek Harness'); restart=$true; default='dual' },
    @{ id='comfydesk';   name='Comfy Desktop';             group='AI apps';       kind='exe'; target="$la\Programs\Comfy Desktop\Comfy Desktop.exe"; procs=@('Comfy Desktop'); pathmatch='Comfy-Desktop'; restart=$true; default='dual' },
    @{ id='comfydual';   name='ComfyUI Dual 3090';         group='AI apps';       kind='bat'; target='C:\Tools\ComfyDual\Start ComfyUI Dual 3090.bat'; stopbat='C:\Tools\ComfyDual\Stop ComfyUI Dual 3090.bat'; cmdmatch='ComfyDual'; pathmatch='ComfyDual'; restart=$true; default='dual' },
    @{ id='invoke';      name='Invoke Community Edition';  group='AI apps';       kind='exe'; target="$la\Programs\invoke-community-edition\Invoke Community Edition.exe"; procs=@('Invoke Community Edition'); restart=$true; default='dual' },
    @{ id='unsloth';     name='Unsloth Studio';            group='AI apps';       kind='exe'; target="$la\Unsloth Studio (Desktop)\unsloth-studio.exe"; procs=@('unsloth-studio'); restart=$true; default='dual' },
    @{ id='rife';        name='RIFE Smooth Video';         group='AI apps';       kind='bat'; target='C:\Tools\RIFE\RIFE_drop_2x.bat'; cmdmatch='RIFE_drop|Tools\\RIFE'; pathmatch='Tools\\RIFE'; restart=$false; default='dual' },
    @{ id='cc-local';    name='Claude Code - LOCAL';       group='LOCAL launchers'; kind='exe'; target='C:\Tools\OpenCodeLaunch\bin\ClaudeCode-LOCAL.exe'; cmdmatch='ClaudeCode-LOCAL\.ps1'; restart=$false; default='dual' },
    @{ id='ccd-local';   name='Claude Code Desktop - LOCAL'; group='LOCAL launchers'; kind='exe'; target='C:\Tools\OpenCodeLaunch\bin\ClaudeCodeDesktop-LOCAL.exe'; cmdmatch='ClaudeCodeDesktop-LOCAL\.ps1'; restart=$false; default='dual' },
    @{ id='cd-local';    name='Claude Desktop - LOCAL';    group='LOCAL launchers'; kind='exe'; target='C:\Tools\OpenCodeLaunch\bin\ClaudeDesktop-LOCAL.exe'; cmdmatch='ClaudeDesktop-LOCAL\.ps1'; restart=$false; default='dual' },
    @{ id='codex-local'; name='Codex CLI - LOCAL';         group='LOCAL launchers'; kind='exe'; target='C:\Tools\OpenCodeLaunch\bin\Codex-LOCAL.exe'; cmdmatch='Codex-LOCAL\.ps1'; restart=$false; default='dual' },
    @{ id='gpt-local';   name='ChatGPT App - LOCAL';       group='LOCAL launchers'; kind='exe'; target='C:\Tools\OpenCodeLaunch\bin\ChatGPT-LOCAL.exe'; cmdmatch='ChatGPT-LOCAL\.ps1'; restart=$false; default='dual' }
)
$Installed = @($Apps | Where-Object { Test-Path -LiteralPath $_.target })
# GPU compute attribution: only model/backend processes count (not app UIs rendering on another card)
$GpuMatch = @{ ollama='\\Ollama\\'; lmstudio='extensions\\backends'; comfydesk='Comfy-Desktop'; comfydual='ComfyDual'; rife='Tools\\RIFE' }
$Session = @{}   # id -> last applied mode (this session only)
$Denied  = @{}   # id -> $true when GPU access is denied for that app
$Probes  = @{}   # id -> last speed-test result
$LogRing = New-Object System.Collections.Generic.List[object]
$LogFile = Join-Path $Root ('logs\selector-' + (Get-Date -Format 'yyyyMMdd') + '.log')
New-Item -ItemType Directory -Force -Path (Join-Path $Root 'logs') | Out-Null
function Write-Log([string]$msg) {
    $e = @{ at = (Get-Date -Format 'HH:mm:ss'); msg = $msg }
    $script:LogRing.Add($e); if ($script:LogRing.Count -gt 400) { $script:LogRing.RemoveAt(0) }
    Add-Content -LiteralPath $script:LogFile -Value ("[{0}] {1}" -f $e.at, $msg) -Encoding utf8
}
Write-Log 'session start'

# One cached process snapshot per few seconds: avoids 12 WMI enumerations per poll.
$ProcSnap = $null; $ProcSnapAt = [datetime]::MinValue
function Get-ProcSnapshot {
    if ($script:ProcSnap -and ((Get-Date) - $script:ProcSnapAt).TotalSeconds -lt 3) { return $script:ProcSnap }
    $script:ProcSnap = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
    $script:ProcSnapAt = Get-Date
    return $script:ProcSnap
}

function Test-AppRunning($a, $snap) {
    if ($a.procs) { foreach ($p in $a.procs) { if (Get-Process -Name $p -ErrorAction SilentlyContinue) { return $true } } }
    if ($a.cmdmatch) {
        foreach ($x in $snap) { if ($x.CommandLine -and $x.CommandLine -match $a.cmdmatch) { return $true } }
    }
    if ($a.pathmatch) {
        foreach ($x in $snap) { if ($x.ExecutablePath -and $x.ExecutablePath -match $a.pathmatch) { return $true } }
    }
    return $false
}

function Stop-App($a) {
    $victims = @()
    if ($a.procs) { $victims += Get-Process -Name $a.procs -ErrorAction SilentlyContinue }
    if ($a.cmdmatch) {
        $victims += Get-CimInstance Win32_Process -Filter "Name='python.exe' OR Name='powershell.exe' OR Name='cmd.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -match $a.cmdmatch } |
            ForEach-Object { Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue }
    }
    $victims = @($victims | Where-Object { $_ -and $_.Id -ne $PID } | Sort-Object Id -Unique)
    foreach ($v in $victims) { $v.CloseMainWindow() | Out-Null }
    if ($victims) {
        $victims | Wait-Process -Timeout 6 -ErrorAction SilentlyContinue
        Get-Process -Id $victims.Id -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 800
    }
}

function Set-AppDenied($a, [bool]$deny) {
    if ($deny) {
        $script:Denied[$a.id] = $true
        if ($a.stopbat -and (Test-Path -LiteralPath $a.stopbat)) {
            try { Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', "`"$($a.stopbat)`"" -WindowStyle Hidden -Wait } catch { }
        }
        try { Stop-App $a } catch { }
        $script:Session.Remove($a.id)
    } else {
        $script:Denied.Remove($a.id)
    }
}

function Start-App($a, [string]$mode) {
    $uuids = Get-ModeUuids $mode
    if (-not $uuids) { throw "GPU mode $mode not available on this machine" }
    $saved = $env:CUDA_VISIBLE_DEVICES
    $env:CUDA_VISIBLE_DEVICES = $uuids
    try {
        $wd = Split-Path -Path $a.target -Parent
        if ($a.kind -eq 'bat') { Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', "`"$($a.target)`"" -WorkingDirectory $wd }
        else { Start-Process -FilePath $a.target -WorkingDirectory $wd }
    } finally { $env:CUDA_VISIBLE_DEVICES = $saved }
    $script:Session[$a.id] = $mode
}

function Apply-Selection($a, [string]$mode) {
    if ($script:Denied[$a.id]) { throw 'GPU access is denied for this app - allow it first' }
    $uuids = Get-ModeUuids $mode
    if (-not $uuids) { throw "GPU mode $mode not available on this machine" }
    if ($a.restart) {
        if ($a.stopbat -and (Test-Path -LiteralPath $a.stopbat)) {
            Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', "`"$($a.stopbat)`"" -WindowStyle Hidden -Wait
            Start-Sleep -Seconds 1
        }
        Stop-App $a
    }
    Start-App $a $mode
}

function Launch-App($a) {
    if ($script:Denied[$a.id]) { throw 'GPU access is denied for this app - allow it first' }
    $running = Test-AppRunning $a (Get-ProcSnapshot)
    if ($running) {
        $m = $(if ($script:Session.ContainsKey($a.id)) { $script:Session[$a.id] } else { $a.default })
        return @{ already=$true; mode=$m; running=$true }
    }
    $mode = $(if ($script:Session.ContainsKey($a.id)) { $script:Session[$a.id] } else { $a.default })
    Start-App $a $mode
    return @{ already=$false; mode=$mode; running=$true }
}

# ---- Telemetry ----
function ToNum($v) {
    if ($null -eq $v) { return $null }
    $s = ([string]$v).Trim()
    if ($s -eq '' -or $s -match 'N/A|Not Supported|Unknown|\[N/A\]') { return $null }
    $d = 0.0
    if ([double]::TryParse($s, [System.Globalization.NumberStyles]::Any, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { return $d }
    return $null
}

function Get-GpuStats {
    $q = 'index,name,uuid,memory.used,memory.total,utilization.gpu,temperature.gpu,power.draw,clocks.sm,fan.speed,power.limit,pcie.link.gen.current,pcie.link.width.current,driver_version'
    $stats = @()
    foreach ($line in (& nvidia-smi --query-gpu=$q --format=csv,noheader,nounits)) {
        if (-not $line -or $line -notmatch ',') { continue }
        $f = $line -split ',\s*'
        if ($f.Count -lt 9) { continue }
        $stats += @{
            index=[int]$f[0]; name=$f[1]; uuid=$f[2]
            used=[int](ToNum $f[3]); total=[int](ToNum $f[4])
            util=[int](ToNum $f[5]); temp=[int](ToNum $f[6])
            power=[int](ToNum $f[7]); clocks=[int](ToNum $f[8])
            fan=$(if ($f.Count -gt 9) { ToNum $f[9] } else { $null })
            powerLimit=$(if ($f.Count -gt 10) { ToNum $f[10] } else { $null })
            pcieGen=$(if ($f.Count -gt 11) { $f[11] } else { $null })
            pcieWidth=$(if ($f.Count -gt 12) { $f[12] } else { $null })
            driver=$(if ($f.Count -gt 13) { $f[13] } else { $null })
            apps=@(); procs=@(); models=@()
        }
    }
    return $stats
}

function Get-ComputeApps {
    $list = @()
    foreach ($line in (& nvidia-smi --query-compute-apps=pid,gpu_uuid,process_name,used_memory --format=csv,noheader,nounits)) {
        if (-not $line -or $line -notmatch ',') { continue }
        $f = $line -split ',\s*'
        if ($f.Count -lt 3) { continue }
        $list += @{ pid=[int]$f[0]; uuid=$f[1]; path=$f[2]; memMB=$(if ($f.Count -gt 3) { ToNum $f[3] } else { $null }) }
    }
    return $list
}

# ---- Per-process VRAM (Windows GPU Process Memory counter; slow, so cached + on demand) ----
$ProcCache = @{ at = [datetime]::MinValue; data = $null }
function Get-ProcMemory {
    if ($script:ProcCache.data -and ((Get-Date) - $script:ProcCache.at).TotalSeconds -lt 3) { return $script:ProcCache.data }
    $gpus = @(Get-GpuStats)
    $capps = @(Get-ComputeApps)
    $pidApp = @{}
    foreach ($ca in $capps) {
        foreach ($a in $Installed) { if ($GpuMatch.ContainsKey($a.id) -and $ca.path -match $GpuMatch[$a.id]) { $pidApp[$ca.pid] = $a.id; break } }
    }
    $byLuid = @{}
    try {
        $c = Get-CimInstance -ClassName Win32_PerfFormattedData_GPUPerformanceCounters_GPUProcessMemory -ErrorAction Stop
        foreach ($s in @($c)) {
            if ($s.Name -notmatch 'pid_(\d+)_luid_0x[0-9a-fA-F]+_0x([0-9a-fA-F]+)') { continue }
            $p = [int]$Matches[1]; $luid = $Matches[2]
            if (-not $byLuid.ContainsKey($luid)) { $byLuid[$luid] = @{} }
            if (-not $byLuid[$luid].ContainsKey($p)) { $byLuid[$luid][$p] = [double]0 }
            $byLuid[$luid][$p] += [double]$s.DedicatedUsage
        }
    } catch { Write-Log ("procmem CIM failed: {0}" -f $_) }
    $totals = @{}
    foreach ($l in $byLuid.Keys) {
        $sum = [double]0
        foreach ($v in $byLuid[$l].Values) { $sum += $v }
        $totals[$l] = $sum
    }
    # map LUID groups onto GPU indexes by matching the driver's used-memory totals
    $luidToGpu = @{}
    $free = @($gpus | ForEach-Object { $_.index })
    foreach ($l in ($totals.Keys | Sort-Object { -$totals[$_] })) {
        $best = -1; $bestDiff = [double]::MaxValue
        foreach ($idx in $free) {
            $gg = $gpus | Where-Object { $_.index -eq $idx } | Select-Object -First 1
            $d = [math]::Abs(($gg.used * 1MB) - $totals[$l])
            if ($d -lt $bestDiff) { $bestDiff = $d; $best = $idx }
        }
        if ($best -ge 0) { $luidToGpu[$l] = $best; $free = @($free | Where-Object { $_ -ne $best }) }
    }
    $out = @{}
    foreach ($g in $gpus) { $out[[string]$g.index] = @() }
    foreach ($l in $byLuid.Keys) {
        if (-not $luidToGpu.ContainsKey($l)) { continue }
        $idx = [string]$luidToGpu[$l]
        $rows = @()
        foreach ($p in $byLuid[$l].Keys) {
            $gb = [math]::Round($byLuid[$l][$p] / 1GB, 2)
            if ($gb -lt 0.01) { continue }
            $nm = 'pid ' + $p
            try { $nm = (Get-Process -Id $p -ErrorAction Stop).ProcessName + '.exe' } catch { }
            $rows += @{ pid=$p; name=$nm; gb=$gb; app=$(if ($pidApp.ContainsKey($p)) { $pidApp[$p] } else { $null }) }
        }
        $rows = @($rows | Sort-Object { -$_.gb })
        if ($rows.Count -gt 14) { $rows = @($rows[0..13]) }
        $out[$idx] = $rows
    }
    $script:ProcCache = @{ at = (Get-Date); data = $out }
    return $out
}

# ---- History (ring buffer of per-GPU samples for the line charts) ----
# sample = [ seconds-since-start, util%, vramGiB, tempC, watts, clockMHz, fanPct ]
$HistoryMax = 3600
$History = @{}
$HistStart = Get-Date
function Add-History($gpus) {
    $t = [int]((Get-Date) - $script:HistStart).TotalSeconds
    foreach ($g in $gpus) {
        if (-not $script:History.ContainsKey($g.index)) { $script:History[$g.index] = New-Object System.Collections.Generic.List[object] }
        $h = $script:History[$g.index]
        if ($h.Count -gt 0) {
            $last = $h[$h.Count - 1]
            if (($t - [int]$last[0]) -lt 1) { $h.RemoveAt($h.Count - 1) }
        }
        $gb = [math]::Round($g.used / 1024, 2)
        $fan = $(if ($null -ne $g.fan) { [int]$g.fan } else { 0 })
        $h.Add(@($t, [int]$g.util, [double]$gb, [int]$g.temp, [int]$g.power, [int]$g.clocks, $fan))
        while ($h.Count -gt $script:HistoryMax) { $h.RemoveAt(0) }
    }
}

function Get-HistoryWindow([int]$Window) {
    $out = @{}
    $nowT = [int]((Get-Date) - $script:HistStart).TotalSeconds
    foreach ($k in $script:History.Keys) {
        $list = $script:History[$k]
        $from = $nowT - $Window
        $arr = @()
        foreach ($s in $list) { if ([int]$s[0] -ge $from) { $arr += ,$s } }
        if ($arr.Count -gt 600) {
            $step = [math]::Ceiling($arr.Count / 600)
            $ds = @()
            for ($i = 0; $i -lt $arr.Count; $i += $step) { $ds += ,$arr[$i] }
            if ($ds.Count -gt 0 -and $ds[$ds.Count - 1][0] -ne $arr[$arr.Count - 1][0]) { $ds += ,$arr[$arr.Count - 1] }
            $arr = $ds
        }
        $out[[string]$k] = $arr
    }
    return @{ hist = $out; uptime = $nowT }
}

# ---- Always-on-top (acts on the frameless GPUSelector host window) ----
function Set-TopMost([bool]$on) {
    if (-not ('GpuSel.Win32Top' -as [type])) {
        Add-Type -Namespace GpuSel -Name Win32Top -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("user32.dll")]
public static extern bool SetWindowPos(System.IntPtr hWnd, System.IntPtr after, int x, int y, int cx, int cy, uint flags);
'@
    }
    $p = Get-Process -Name 'GPUSelector' -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
    if (-not $p) { return $false }
    $after = [System.IntPtr]::new($(if ($on) { -1 } else { -2 }))
    [GpuSel.Win32Top]::SetWindowPos($p.MainWindowHandle, $after, 0, 0, 0, 0, 0x0013) | Out-Null
    return $true
}

function Get-LoadedModels {
    $models = @()
    try {
        $ps = (Invoke-WebRequest -Uri 'http://127.0.0.1:11434/api/ps' -TimeoutSec 3 -UseBasicParsing).Content | ConvertFrom-Json
        foreach ($m in $ps.models) {
            $models += @{ server='ollama'; name=$m.name; quant=$m.details.quantization_level; params=$m.details.parameter_size;
                          sizeGB=[math]::Round($m.size_vram/1GB,1); ctx=$m.context_length; expires=$m.expires_at }
        }
    } catch { }
    try {
        $lm = (Invoke-WebRequest -Uri 'http://127.0.0.1:1234/api/v0/models' -TimeoutSec 3 -UseBasicParsing).Content | ConvertFrom-Json
        foreach ($m in ($lm.data | Where-Object { $_.state -eq 'loaded' -and $_.type -eq 'llm' })) {
            $models += @{ server='lmstudio'; name=$m.id; quant=$m.quantization; params=$m.arch;
                          sizeGB=$null; ctx=$m.loaded_context_length; expires=$null }
        }
    } catch { }
    return $models
}

function Get-OllamaTelemetry {
    $t = @{ evalTps=$null; promptTps=$null; acceptance=$null; busy=$false; lastAt=$null; gpus=@(); vram=$null }
    $log = Join-Path $env:LOCALAPPDATA 'Ollama\server.log'
    if (-not (Test-Path $log)) { return $t }
    try {
        $tail = Get-Content -LiteralPath $log -Tail 250 -ErrorAction Stop
        foreach ($l in $tail) {
            if ($l -match 'print_timing' -and $l -match '([\d.]+) tokens per second') {
                if ($l -match 'prompt eval') { $t.promptTps = [double]$Matches[1] } else { $t.evalTps = [double]$Matches[1] }
            }
            if ($l -match 'draft acceptance = ([\d.]+)') { $t.acceptance = [math]::Round([double]$Matches[1] * 100) }
            if ($l -match 'runner\.inference="\[(.*?)\]"') {
                $ids = @(); foreach ($mm in [regex]::Matches($Matches[1], 'ID:(\d+)')) { $ids += [int]$mm.Groups[1].Value }
                $t.gpus = $ids
            }
            if ($l -match 'runner\.vram="([^"]+)"') { $t.vram = $Matches[1] }
            if ($l -match '\[GIN\] (\d{4}/\d{2}/\d{2} - \d{2}:\d{2}:\d{2})') { $t.lastAt = $Matches[1] }
        }
        if ($t.lastAt) {
            $ts = [datetime]::ParseExact($t.lastAt, 'yyyy/MM/dd - HH:mm:ss', $null)
            $t.busy = ((Get-Date) - $ts).TotalSeconds -lt 4
        }
    } catch { }
    return $t
}

function Invoke-SpeedProbe($a, [string]$kind, [int]$tokens, [int]$runs) {
    if ($kind -eq 'quick') { $tokens = 64 }
    elseif ($kind -eq 'sustained') { $tokens = 1536 }
    elseif ($kind -eq 'prompt') { $tokens = 1 }
    if ($tokens -lt 1) { $tokens = 64 }
    if ($runs -lt 1) { $runs = 1 }
    $longPrompt = ('The quick brown fox jumps over the lazy dog. ' * 700)
    $samples = @(); $promptSamples = @(); $totalMs = 0; $model = $null
    for ($i = 0; $i -lt $runs; $i++) {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        if ($a.id -eq 'ollama') {
            if (-not $model) {
                try { $model = ((Invoke-WebRequest -Uri 'http://127.0.0.1:11434/api/ps' -TimeoutSec 3 -UseBasicParsing).Content | ConvertFrom-Json).models[0].name } catch { }
                if (-not $model) { $model = 'qwen3.8:27b' }
            }
            $prompt = $(if ($kind -eq 'prompt') { $longPrompt } else { 'Count from 1 to 30, comma separated.' })
            $body = @{ model=$model; prompt=$prompt; stream=$false; options=@{ num_predict=$tokens } } | ConvertTo-Json -Depth 4
            $r = (Invoke-WebRequest -Uri 'http://127.0.0.1:11434/api/generate' -Method POST -Body $body -ContentType 'application/json' -TimeoutSec 300 -UseBasicParsing).Content | ConvertFrom-Json
            $sw.Stop()
            if ($r.eval_duration -gt 0) { $samples += [math]::Round($r.eval_count / ($r.eval_duration / 1e9), 1) }
            if ($r.prompt_eval_duration -gt 0) { $promptSamples += [math]::Round($r.prompt_eval_count / ($r.prompt_eval_duration / 1e9), 1) }
            $totalMs += $sw.ElapsedMilliseconds
        }
        elseif ($a.id -eq 'lmstudio') {
            if (-not $model) {
                try { $model = ((Invoke-WebRequest -Uri 'http://127.0.0.1:1234/api/v0/models' -TimeoutSec 3 -UseBasicParsing).Content | ConvertFrom-Json).data | Where-Object { $_.state -eq 'loaded' -and $_.type -eq 'llm' } | Select-Object -First 1 -ExpandProperty id } catch { }
                if (-not $model) { throw 'no LM Studio model loaded' }
            }
            $content = $(if ($kind -eq 'prompt') { $longPrompt } else { 'Count from 1 to 30, comma separated.' })
            $body = @{ model=$model; messages=@(@{ role='user'; content=$content }); max_tokens=$tokens; stream=$false } | ConvertTo-Json -Depth 4
            $r = (Invoke-WebRequest -Uri 'http://127.0.0.1:1234/v1/chat/completions' -Method POST -Body $body -ContentType 'application/json' -TimeoutSec 300 -UseBasicParsing).Content | ConvertFrom-Json
            $sw.Stop()
            $n = $r.usage.completion_tokens
            if ($sw.Elapsed.TotalSeconds -gt 0 -and $n) { $samples += [math]::Round($n / $sw.Elapsed.TotalSeconds, 1) }
            $totalMs += $sw.ElapsedMilliseconds
        }
        else { throw 'speed test only available for Ollama / LM Studio' }
    }
    $avg = $(if ($samples.Count) { [math]::Round(($samples | Measure-Object -Average).Average, 1) } else { $null })
    $pavg = $(if ($promptSamples.Count) { [math]::Round(($promptSamples | Measure-Object -Average).Average, 1) } else { $null })
    return @{ tps=$avg; promptTps=$pavg; tokens=$tokens; ms=$totalMs; model=$model; kind=$kind; runs=$runs; samples=$samples }
}

$ProvCache = @{ at = [datetime]::MinValue; map = @{} }
function Get-ProviderMap {
    if (((Get-Date) - $ProvCache.at).TotalSeconds -lt 30) { return $ProvCache.map }
    $m = @{
        'ollama'='Ollama - local server'; 'lmstudio'='LM Studio - local server';
        'cc-local'='OpenCodex -> deepseek-v4-pro'; 'codex-local'='OpenCodex -> deepseek/deepseek-flash'; 'gpt-local'='OpenCodex -> deepseek/deepseek-flash'
    }
    try {
        $p = Get-Content -LiteralPath (Join-Path $Root 'profiles\ClaudeCodeDesktop-LOCAL.json') -Raw -ErrorAction Stop | ConvertFrom-Json
        $m['ccd-local'] = 'OpenCodex -> ' + $p.defaults.opus
    } catch { $m['ccd-local'] = 'OpenCodex -> local profile' }
    try {
        $exp = (& 'C:\Program Files\OpenCodex\ocx.exe' claude desktop export - 2>$null | Out-String) | ConvertFrom-Json
        if ($exp.defaults.opus) { $m['cd-local'] = 'OpenCodex -> ' + $exp.defaults.opus }
    } catch { }
    $script:ProvCache = @{ at = (Get-Date); map = $m }
    return $m
}

function Get-StateJson([int]$Window = 300) {
    $gpus = @(Get-GpuStats)
    $capps = @(Get-ComputeApps)
    $uuidToIndex = @{}; foreach ($g in $gpus) { $uuidToIndex[$g.uuid] = $g.index }
    $cmap = @{}
    foreach ($ca in $capps) {
        $appId = $null
        foreach ($a in $Installed) { if ($GpuMatch.ContainsKey($a.id) -and $ca.path -match $GpuMatch[$a.id]) { $appId = $a.id; break } }
        $idx = $uuidToIndex[$ca.uuid]
        if ($null -eq $idx) { continue }
        $g = $gpus | Where-Object { $_.index -eq $idx } | Select-Object -First 1
        if (-not $g) { continue }
        $leaf = Split-Path -Leaf $ca.path
        $g.procs += @{ pid=$ca.pid; name=$leaf; app=$appId; memMB=$ca.memMB }
        if ($appId) {
            if ($g.apps -notcontains $appId) { $g.apps += $appId }
            if (-not $cmap.ContainsKey($appId)) { $cmap[$appId] = @{} }
            $cmap[$appId][$ca.uuid] = $true
        }
    }
    $models = @(Get-LoadedModels)
    foreach ($g in $gpus) {
        $gm = @()
        foreach ($a in $Installed) {
            if (-not $cmap.ContainsKey($a.id)) { continue }
            if (@($cmap[$a.id].Keys) -contains $g.uuid) { $gm += @($models | Where-Object { $_.server -eq $a.id }) }
        }
        $g.models = $gm
        foreach ($pr in $g.procs) {
            if ($pr.app -and -not $pr.model) {
                $am = @($models | Where-Object { $_.server -eq $pr.app })
                if ($am.Count -eq 1) { $pr.model = $am[0].name }
            }
        }
    }
    $otel = Get-OllamaTelemetry
    $prov = Get-ProviderMap
    $snap = Get-ProcSnapshot
    $rows = @()
    foreach ($a in $Installed) {
        $gpuIds = @()
        if ($cmap.ContainsKey($a.id)) { foreach ($uuid in $cmap[$a.id].Keys) { $gpuIds += $uuidToIndex[$uuid] } }
        $myModels = @($models | Where-Object { $_.server -eq $a.id })
        $speed = $null
        if ($a.id -eq 'ollama' -and ($otel.evalTps -or $otel.busy)) { $speed = @{ tps=$otel.evalTps; promptTps=$otel.promptTps; acceptance=$otel.acceptance; busy=$otel.busy; source='live' } }
        if ($Probes.ContainsKey($a.id)) { $speed = $Probes[$a.id] }
        $rows += @{
            id=$a.id; name=$a.name; group=$a.group; default=$a.default; restart=[bool]$a.restart
            running=(Test-AppRunning $a $snap); onGpu=($gpuIds.Count -gt 0); gpuIds=$gpuIds
            models=$myModels; speed=$speed
            provider=$(if ($prov.ContainsKey($a.id)) { $prov[$a.id] } else { $null })
            applied=$(if ($Session.ContainsKey($a.id)) { $Session[$a.id] } else { $null })
            denied=[bool]$script:Denied[$a.id]
        }
    }
    Add-History $gpus
    $h = Get-HistoryWindow $Window
    $modes = @(); foreach ($k in $ModeLabels.Keys) { $modes += @{ id=$k; label=$ModeLabels[$k]; available=[bool](Get-ModeUuids $k) } }
    return (@{ gpus=$gpus; apps=$rows; modes=$modes; hist=$h.hist; uptime=$h.uptime; window=$Window } | ConvertTo-Json -Depth 8 -Compress)
}

# ---- Tiny HTTP server (TcpListener: no URL ACL / admin needed) ----
$old = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
if ($old) { Stop-Process -Id $old.OwningProcess -Force -ErrorAction SilentlyContinue; Start-Sleep -Milliseconds 600; Write-Log 'reset: previous session stopped' }
$HtmlPath = Join-Path $Root 'ui.html'
$listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Port)
$listener.Start()
$script:Running = $true
if (-not $NoBrowser) { Start-Process "http://127.0.0.1:$Port" }

function Read-Request($client) {
    $stream = $client.GetStream()
    $stream.ReadTimeout = 5000
    $buf = New-Object byte[] 65536
    $text = ''
    while ($true) {
        $n = $stream.Read($buf, 0, $buf.Length)
        if ($n -le 0) { break }
        $text += [System.Text.Encoding]::UTF8.GetString($buf, 0, $n)
        if ($text -match "`r`n`r`n") { break }
    }
    if (-not $text) { return $null }
    $head, $rest = $text -split "`r`n`r`n", 2
    $lines = $head -split "`r`n"
    $method, $path, $_ = $lines[0] -split ' '
    $len = 0
    foreach ($l in $lines) { if ($l -match '^Content-Length:\s*(\d+)') { $len = [int]$Matches[1] } }
    $body = $rest
    while ($body.Length -lt $len) {
        $n = $stream.Read($buf, 0, $buf.Length)
        if ($n -le 0) { break }
        $body += [System.Text.Encoding]::UTF8.GetString($buf, 0, $n)
    }
    return @{ method=$method; path=$path; body=$body; stream=$stream }
}

function Send-Response($stream, [int]$code, [string]$type, [string]$body) {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
    $reason = $(if ($code -eq 200) { 'OK' } elseif ($code -eq 404) { 'Not Found' } else { 'Error' })
    $head = "HTTP/1.1 $code $reason`r`nContent-Type: $type`r`nContent-Length: $($bytes.Length)`r`nCache-Control: no-store`r`nConnection: close`r`n`r`n"
    $hb = [System.Text.Encoding]::ASCII.GetBytes($head)
    $stream.Write($hb, 0, $hb.Length); $stream.Write($bytes, 0, $bytes.Length); $stream.Flush()
}

while ($script:Running) {
    $client = $listener.AcceptTcpClient()
    try {
        $req = Read-Request $client
        if (-not $req) { $client.Close(); continue }
        $reqPath = $req.path; $reqQuery = ''
        $qi = $req.path.IndexOf('?')
        if ($qi -ge 0) { $reqPath = $req.path.Substring(0, $qi); $reqQuery = $req.path.Substring($qi + 1) }
        if ($req.method -eq 'GET' -and ($reqPath -eq '/' -or $reqPath -eq '/index.html')) {
            Send-Response $req.stream 200 'text/html; charset=utf-8' (Get-Content -LiteralPath $HtmlPath -Raw)
        }
        elseif ($req.method -eq 'GET' -and $req.path -eq '/api/ping') {
            Send-Response $req.stream 200 'application/json' '{"ok":true}'
        }
        elseif ($req.method -eq 'GET' -and $reqPath -eq '/api/state') {
            $win = 300
            if ($reqQuery -match 'window=(\d+)') { $win = [int]$Matches[1] }
            if ($win -lt 10) { $win = 10 }
            if ($win -gt 3600) { $win = 3600 }
            Send-Response $req.stream 200 'application/json' (Get-StateJson $win)
        }
        elseif ($req.method -eq 'GET' -and $reqPath -eq '/api/procs') {
            $pm = Get-ProcMemory
            Send-Response $req.stream 200 'application/json' ($pm | ConvertTo-Json -Depth 5 -Compress)
        }
        elseif ($req.method -eq 'POST' -and $reqPath -eq '/api/topmost') {
            $payload = $req.body | ConvertFrom-Json
            $ok = $false
            try { $ok = Set-TopMost ([bool]$payload.on) } catch { Write-Log ("topmost FAILED: {0}" -f $_) }
            Write-Log ("topmost -> {0}" -f $payload.on)
            Send-Response $req.stream 200 'application/json' (@{ ok=$ok; on=[bool]$payload.on } | ConvertTo-Json -Compress)
        }
        elseif ($req.method -eq 'POST' -and $req.path -eq '/api/apply') {
            $payload = $req.body | ConvertFrom-Json
            $a = $Installed | Where-Object { $_.id -eq $payload.id } | Select-Object -First 1
            if (-not $a) { Send-Response $req.stream 404 'application/json' '{"ok":false,"error":"unknown app"}' }
            else {
                try {
                    Apply-Selection $a $payload.mode
                    Write-Log ("apply {0} -> {1}" -f $a.id, $payload.mode)
                    Send-Response $req.stream 200 'application/json' (@{ ok=$true; id=$a.id; mode=$payload.mode } | ConvertTo-Json -Compress)
                } catch {
                    Write-Log ("apply FAILED {0}: {1}" -f $a.id, $_)
                    Send-Response $req.stream 200 'application/json' (@{ ok=$false; error="$_" } | ConvertTo-Json -Compress)
                }
            }
        }
        elseif ($req.method -eq 'POST' -and $reqPath -eq '/api/deny') {
            $payload = $req.body | ConvertFrom-Json
            $a = $Installed | Where-Object { $_.id -eq $payload.id } | Select-Object -First 1
            if (-not $a) { Send-Response $req.stream 404 'application/json' '{"ok":false,"error":"unknown app"}' }
            else {
                try {
                    $deny = [bool]$payload.deny
                    Set-AppDenied $a $deny
                    Write-Log ("deny {0} -> {1}" -f $a.id, $deny)
                    Send-Response $req.stream 200 'application/json' (@{ ok=$true; id=$a.id; denied=$deny } | ConvertTo-Json -Compress)
                } catch {
                    Write-Log ("deny FAILED {0}: {1}" -f $a.id, $_)
                    Send-Response $req.stream 200 'application/json' (@{ ok=$false; error="$_" } | ConvertTo-Json -Compress)
                }
            }
        }
        elseif ($req.method -eq 'POST' -and $reqPath -eq '/api/launch') {
            $payload = $req.body | ConvertFrom-Json
            $a = $Installed | Where-Object { $_.id -eq $payload.id } | Select-Object -First 1
            if (-not $a) { Send-Response $req.stream 404 'application/json' '{"ok":false,"error":"unknown app"}' }
            else {
                try {
                    $r = Launch-App $a
                    Write-Log ("launch {0} mode={1} already={2}" -f $a.id, $r.mode, $r.already)
                    $res = @{ ok=$true; id=$a.id; mode=$r.mode; already=$r.already }
                    Send-Response $req.stream 200 'application/json' ($res | ConvertTo-Json -Compress)
                } catch {
                    Write-Log ("launch FAILED {0}: {1}" -f $a.id, $_)
                    Send-Response $req.stream 200 'application/json' (@{ ok=$false; error="$_" } | ConvertTo-Json -Compress)
                }
            }
        }
        elseif ($req.method -eq 'POST' -and $req.path -eq '/api/probe') {
            $payload = $req.body | ConvertFrom-Json
            $a = $Installed | Where-Object { $_.id -eq $payload.id } | Select-Object -First 1
            if (-not $a) { Send-Response $req.stream 404 'application/json' '{"ok":false,"error":"unknown app"}' }
            else {
                try {
                    $kind = $(if ($payload.kind) { $payload.kind } else { 'quick' })
                    $tok = $(if ($payload.tokens) { [int]$payload.tokens } else { 64 })
                    $runs = $(if ($payload.runs) { [int]$payload.runs } else { 1 })
                    Write-Log ("probe {0} kind={1} tokens={2} runs={3}" -f $a.id, $kind, $tok, $runs)
                    $res = Invoke-SpeedProbe $a $kind $tok $runs
                    $res['source'] = 'probe'; $res['busy'] = $false
                    $script:Probes[$a.id] = $res
                    Write-Log ("probe {0} done: {1} tok/s" -f $a.id, $res.tps)
                    Send-Response $req.stream 200 'application/json' (@{ ok=$true; result=$res } | ConvertTo-Json -Depth 4 -Compress)
                } catch {
                    Write-Log ("probe FAILED {0}: {1}" -f $a.id, $_)
                    Send-Response $req.stream 200 'application/json' (@{ ok=$false; error="$_" } | ConvertTo-Json -Compress)
                }
            }
        }
        elseif ($req.method -eq 'GET' -and $req.path -eq '/api/log') {
            Send-Response $req.stream 200 'application/json' (@{ file=$LogFile; entries=$LogRing.ToArray() } | ConvertTo-Json -Depth 4 -Compress)
        }
        elseif ($req.method -eq 'POST' -and $req.path -eq '/api/quit') {
            Write-Log 'session quit'
            Send-Response $req.stream 200 'application/json' '{"ok":true}'
            $script:Running = $false
        }
        else { Send-Response $req.stream 404 'text/plain' 'not found' }
    } catch { }
    finally { $client.Close() }
}
$listener.Stop()