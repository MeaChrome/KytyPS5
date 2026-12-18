param(
	[string]$ExeA = '', [string]$ExeB = '',
	[string[]]$SetA = @(), [string[]]$SetB = @(), [string[]]$Common = @(),
	[string]$NameA = 'A', [string]$NameB = 'B',
	[int]$Rounds = 4, [int]$Windows = 2, [double]$Seconds = 30,
	[string]$Plan = 'w:down:0,w:up:10000', [int]$SettleSeconds = 5,
	[string]$Baseline = '', [int]$Vblank = 0, [int]$StartupSeconds = 240,
	[string]$OutDir = '', [string]$Label = 'ab', [string]$Delimiter = ',',
	[switch]$SkipSwitchCheck, [switch]$SkipPrepare, [switch]$DryRun)
# Reproducible A/B benchmark (README.de.md). UNTESTED on a real PC when it was written: try -DryRun first.
#
# Every launch is its own PowerShell process whose environment is built explicitly: every KYTY_* variable (and
# LLVM_PROFILE_FILE) of this session and of the Windows user/system environment is removed, then only -Common and the
# variant's own switches are set. Nothing a launch sets (run-windows.ps1 leaves its switches in the environment of the
# process it runs in) can reach the next launch. Launch, HUD detection, the fixed baseline save and the measuring are
# the repository's own (tools/local/windows/bench-run.ps1, keys.ps1, tools/local/bench-windows.py live).
#
#   .\tools\bench\bench-ab.ps1 -SetB KYTY_MIMALLOC=1 -Rounds 4 -Label mimalloc
#   .\tools\bench\bench-ab.ps1 -ExeA _Build\ab\old\kyty_emulator.exe -ExeB _Build\windows\kyty_emulator.exe -Vblank 120
#
# -SetA/-SetB/-Common: KEY=VALUE (several: -SetB A=1,B=2). As in run-windows.ps1 -Set, "KEY=" drops a switch of the
# launch config (for the emulator's own defaults it sets 0). Launch order: A B, B A, A B ... (ABBA drift balance).
# -Seconds: one measure window; -Windows: windows per launch (after the walk -Plan and -SettleSeconds).
# -Baseline: a folder name in _Build\bench-baselines (else the bench save of bench-windows.py).
# -SkipPrepare: the baseline save is already installed (bench-windows.py prepare) and stays so afterwards.
$ErrorActionPreference = 'Stop'
[Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture
$S = (Resolve-Path "$PSScriptRoot\..\local\windows").Path
$root = (Resolve-Path "$PSScriptRoot\..\..").Path
Set-Location $root
$py = 'python'

function Parse-Switches([string[]]$items, [string]$what) {
	$result = [ordered]@{}
	foreach ($pair in ($items | ForEach-Object { $_ -split ',(?=[A-Za-z_][A-Za-z0-9_]*=)' } | Where-Object { $_ })) {
		$key, $value = $pair -split '=', 2
		if ($key -notmatch '^KYTY_[A-Z0-9_]+$' -or $pair -notmatch '=') { throw "$what`: '$pair' is not KYTY_NAME=value" }
		if ($result.Contains($key)) { throw "$what`: $key given twice" }
		$result[$key] = "$value"
	}
	$result
}
function Merge-Switches($common, $own) {
	$merged = [ordered]@{}
	foreach ($k in $common.Keys) { $merged[$k] = $common[$k] }
	foreach ($k in $own.Keys) { $merged[$k] = $own[$k] }
	$merged
}
function Resolve-Exe([string]$path) {
	if (!$path) { $path = "$root\_Build\windows\kyty_emulator.exe" }
	if (!(Test-Path $path)) { throw "no executable: $path" }
	(Resolve-Path $path).Path
}
function Emulators { Get-Process kyty_emulator -ErrorAction SilentlyContinue | Where-Object { $_.Threads.Count -gt 1 } }
function Stop-Ours {
	# (Only the executables of this benchmark; another checkout's or the user's own game is left alone.)
	for ($i = 0; $i -lt 60; $i++) {
		$ours = @(Emulators | Where-Object { $exes -contains $_.Path })
		if (!$ours.Count) { return }
		$ours | Stop-Process -Force -ErrorAction SilentlyContinue
		Start-Sleep 1
	}
}
function Quote([string]$text) { "'" + $text.Replace("'", "''") + "'" }

# --- statistics, defined as the emulator's LIVE_MEASURE does (src/local/live-control.h) ---------------------------
function Get-Stats([double[]]$ms) {
	$n = $ms.Count
	if ($n -eq 0) { return [pscustomobject]@{ Frames = 0; MedianMs = 0; Low1Fps = 0; P99Ms = 0; MaxMs = 0; Over50 = 0; Over100 = 0; Fps = 0 } }
	$desc = @($ms | Sort-Object -Descending)
	$worst = [int][Math]::Ceiling($n / 100.0)
	$sum = 0.0
	for ($i = 0; $i -lt $worst; $i++) { $sum += $desc[$i] }
	$asc = @($ms | Sort-Object)
	$median = if ($n % 2) { $asc[($n - 1) / 2] } else { ($asc[$n / 2 - 1] + $asc[$n / 2]) / 2 }
	$total = 0.0
	foreach ($t in $ms) { $total += $t }
	[pscustomobject]@{
		Frames = $n; MedianMs = $median; Low1Fps = 1000.0 * $worst / $sum
		P99Ms = $desc[[Math]::Min($n - 1, [int][Math]::Floor($n / 100.0))]; MaxMs = $desc[0]
		Over50 = @($ms | Where-Object { $_ -ge 50 }).Count; Over100 = @($ms | Where-Object { $_ -ge 100 }).Count
		Fps = 1000.0 * $n / $total
	}
}
function Fmt([double]$v, [int]$d = 2) { $v.ToString("F$d", [Globalization.CultureInfo]::InvariantCulture) }

# --- plan ---------------------------------------------------------------------------------------------------------
$exeA = Resolve-Exe $ExeA
$exeB = Resolve-Exe $ExeB
$exes = @($exeA, $exeB)
$common = Parse-Switches $Common '-Common'
$switches = @{
	$NameA = Merge-Switches $common (Parse-Switches $SetA '-SetA')
	$NameB = Merge-Switches $common (Parse-Switches $SetB '-SetB')
}
if ($NameA -eq $NameB) { throw '-NameA and -NameB must differ' }
$exeOf = @{ $NameA = $exeA; $NameB = $exeB }
# Two different executables taking turns would each rebuild the shader prefetch cache (tools/local/windows/ab-exe.ps1).
if ($exeA -ne $exeB) { foreach ($n in $NameA, $NameB) { if (!$switches[$n].Contains('KYTY_PREFETCH_CACHE')) { $switches[$n]['KYTY_PREFETCH_CACHE'] = '0' } } }
# A switch the source does not know is ignored silently by the emulator: refuse it (a checkout only; a release package has no src).
if (!$SkipSwitchCheck -and (Test-Path "$root\src") -and (Get-Command git -ErrorAction SilentlyContinue)) {
	foreach ($n in $NameA, $NameB) {
		foreach ($k in $switches[$n].Keys) {
			git -C $root grep -q -F -e "$k" -- src
			if ($LASTEXITCODE -ne 0) { throw "$k is in no source file of src/ (typo? -SkipSwitchCheck to run anyway)" }
		}
	}
}
$order = @()
for ($r = 1; $r -le $Rounds; $r++) { $order += if ($r % 2) { @($NameA, $NameB) } else { @($NameB, $NameA) } }
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
if (!$OutDir) { $OutDir = "$root\_Build\bench-ab\$Label-$stamp" }
$baselineDir = ''
if ($Baseline) {
	$baselineDir = "$root\_Build\bench-baselines\$Baseline"
	if (!(Test-Path "$baselineDir\PPSA01341")) { throw "no baseline save at $baselineDir (its PPSA01341 folder is missing)" }
}

"benchmark '$Label': $($order.Count) launches x $Windows windows x $Seconds s, order $($order -join ' ')"
foreach ($n in $NameA, $NameB) {
	"  $n`: $($exeOf[$n])"
	"     KYTY_* set: " + $(if ($switches[$n].Count) { ($switches[$n].GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' ' } else { '(none: the emulator''s own defaults)' })
}
"  every other KYTY_* variable is removed from each launch's environment"
$stale = @(Get-ChildItem env: | Where-Object { $_.Name -like 'KYTY_*' } | ForEach-Object { $_.Name })
if ($stale.Count) { "  (this session had: $($stale -join ', '); the launches do not get them)" }
"  results: $OutDir"
if ($DryRun) { 'dry run: nothing started'; return }

if (Emulators) { throw 'an emulator is running; close it first' }
New-Item -ItemType Directory -Force $OutDir | Out-Null
foreach ($n in $NameA, $NameB) {
	@("exe=$($exeOf[$n])", 'all other KYTY_* variables removed from the launch environment') + @($switches[$n].GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) |
		Set-Content "$OutDir\env-$n.txt" -Encoding ascii
}
# Flip files go where the live command can name them (its arguments end at a space).
$flipDir = Join-Path ([IO.Path]::GetTempPath()) 'kyty-bench'
if ($flipDir -match '\s') { $flipDir = "$env:SystemDrive\kyty-bench" }
New-Item -ItemType Directory -Force $flipDir | Out-Null

function Start-Launch([string]$name, [string]$tag) {
	$log = "$OutDir\launch-$tag.log"
	$command = "& $(Quote "$S\bench-run.ps1") -Label $(Quote $tag) -Exe $(Quote $exeOf[$name]) -KeepRunning -NoWalk -ShotOnly -StartupSeconds $StartupSeconds"
	if ($Vblank -gt 0) { $command += " -Vblank $Vblank" }
	if ($switches[$name].Count) { $command += " -Set $(Quote (($switches[$name].GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ','))" }
	$command += " *> $(Quote $log); exit `$LASTEXITCODE"
	$psi = New-Object System.Diagnostics.ProcessStartInfo
	$psi.FileName = (Get-Process -Id $PID).Path
	$psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -Command `"$command`""
	$psi.UseShellExecute = $false
	$psi.WorkingDirectory = $root
	foreach ($key in @($psi.EnvironmentVariables.Keys)) {
		if ($key -like 'KYTY_*' -or $key -eq 'LLVM_PROFILE_FILE') { $psi.EnvironmentVariables.Remove($key) }
	}
	if ($baselineDir) { $psi.EnvironmentVariables['KYTY_BENCH_BASELINE'] = $baselineDir } # (bench-windows.py's own variable, not a switch)
	$process = [Diagnostics.Process]::Start($psi)
	if (!$process.WaitForExit((($StartupSeconds + 120) * 3 + 300) * 1000)) { $process.Kill(); return "timeout (see $log)" }
	$text = if (Test-Path $log) { Get-Content $log -Raw } else { '' }
	if ($process.ExitCode -ne 0 -or $text -notmatch 'HUD after') { return "no HUD (see $log)" }
	''
}

# One column set for every row (Export-Csv takes its columns from the first one).
function New-Row([hashtable]$values) {
	$row = [ordered]@{}
	foreach ($c in 'launch', 'variant', 'tag', 'window', 'status', 'frames', 'seconds', 'fps', 'median_ms', 'low1_fps', 'p99_ms', 'max_ms',
	               'over50', 'over100', 'render_ms', 'render_busy', 'emu_fps', 'emu_low1', 'exe') { $row[$c] = $values[$c] }
	[pscustomobject]$row
}
$rows = New-Object System.Collections.Generic.List[object]
$pool = @{ $NameA = New-Object System.Collections.Generic.List[double]; $NameB = New-Object System.Collections.Generic.List[double] }
$launchNo = 0
$counts = @{ $NameA = 0; $NameB = 0 }
$prepared = $false
try {
	if (!$SkipPrepare) {
		& $py "$root\tools\local\bench-windows.py" prepare
		if ($LASTEXITCODE -ne 0) { throw 'bench-windows.py prepare failed (a baseline is already installed? then use -SkipPrepare)' }
		$prepared = $true
	}
	foreach ($name in $order) {
		$launchNo++
		$counts[$name]++
		$tag = "$Label-$name$($counts[$name])"
		"== launch $launchNo/$($order.Count): $name ($tag) $(Get-Date -Format HH:mm:ss)"
		Stop-Ours
		$problem = Start-Launch $name $tag
		if (!$problem -and !(Emulators | Where-Object { $_.Path -eq $exeOf[$name] })) { $problem = 'emulator not running after start-up' }
		if ($problem) {
			"   FAILED: $problem"
			$rows.Add((New-Row @{ launch = $launchNo; variant = $name; tag = $tag; window = 0; status = $problem; exe = $exeOf[$name] }))
			Stop-Ours
			continue
		}
		$walk = Start-Process powershell -ArgumentList '-NoProfile', '-File', "$S\keys.ps1", '-Plan', $Plan -PassThru -WindowStyle Hidden
		$walk.WaitForExit()
		Start-Sleep -Seconds $SettleSeconds
		for ($w = 1; $w -le $Windows; $w++) {
			$id = "$tag-w$w"
			$flips = "$flipDir\$id.txt"
			$lines = & $py "$root\tools\local\bench-windows.py" live "measure $Seconds $id ; flips 8191 $($flips -replace '\\', '/')" | ForEach-Object { "$_" }
			$measure = $lines | Where-Object { $_ -like 'LIVE_MEASURE*' } | Select-Object -First 1
			if (!$measure -or !(Test-Path $flips)) {
				"   window $w`: no measurement (emulator gone?)"
				$rows.Add((New-Row @{ launch = $launchNo; variant = $name; tag = $tag; window = $w; status = 'no measurement'; exe = $exeOf[$name] }))
				break
			}
			$m = @{}
			foreach ($hit in [regex]::Matches($measure, '(\w+)=(\S+)')) { $m[$hit.Groups[1].Value] = $hit.Groups[2].Value }
			$all = @(Get-Content $flips | Where-Object { $_ } | ForEach-Object { [double]$_ / 1000.0 })
			$need = [Math]::Max(0, [int]$m['frames'] - 1)
			$use = if ($need -le 0) { @() } elseif ($all.Count -gt $need) { $all[($all.Count - $need)..($all.Count - 1)] } else { $all }
			Move-Item $flips "$OutDir\frames-$id.txt" -Force
			$st = Get-Stats $use
			foreach ($t in $use) { $pool[$name].Add($t) }
			$status = if ($need -gt $all.Count) { "truncated: $($all.Count) of $need frames (shorter -Seconds)" } else { 'ok' }
			$rows.Add((New-Row @{
				launch = $launchNo; variant = $name; tag = $tag; window = $w; status = $status
				frames = $st.Frames; seconds = $m['seconds']; fps = Fmt $st.Fps; median_ms = Fmt $st.MedianMs
				low1_fps = Fmt $st.Low1Fps; p99_ms = Fmt $st.P99Ms; max_ms = Fmt $st.MaxMs
				over50 = $st.Over50; over100 = $st.Over100
				render_ms = $m['render_ms']; render_busy = $m['render_busy']; emu_fps = $m['fps']; emu_low1 = $m['low1']
				exe = $exeOf[$name]
			}))
			"   window $w`: $($st.Frames) frames, median $(Fmt $st.MedianMs) ms, 1% low $(Fmt $st.Low1Fps) fps, max $(Fmt $st.MaxMs) ms, >50 ms: $($st.Over50)"
		}
		Stop-Ours
	}
} finally {
	Stop-Ours
	if ($prepared) {
		for ($r = 0; $r -lt 6; $r++) {
			$line = "$(& $py "$root\tools\local\bench-windows.py" restore 2>&1 | Select-Object -Last 1)"
			if ($line -notmatch 'emulator process is running') { break }
			Start-Sleep 5
		}
		"save restore: $line"
	}
}

# --- outputs ------------------------------------------------------------------------------------------------------
$rows | Export-Csv "$OutDir\runs.csv" -NoTypeInformation -Delimiter $Delimiter -Encoding UTF8
$good = @($rows | Where-Object { $_.frames })
$summary = foreach ($n in $NameA, $NameB) {
	$mine = @($good | Where-Object { $_.variant -eq $n })
	$st = Get-Stats $pool[$n].ToArray()
	$fpsList = @($mine | ForEach-Object { [double]$_.fps })
	[pscustomobject][ordered]@{
		Variant = $n; Launches = @($mine | Select-Object -ExpandProperty launch -Unique).Count; Frames = $st.Frames
		'Median ms' = Fmt $st.MedianMs; 'Median fps' = $(if ($st.MedianMs -gt 0) { Fmt (1000.0 / $st.MedianMs) 1 } else { '-' })
		'1% low fps' = Fmt $st.Low1Fps 1; 'p99 ms' = Fmt $st.P99Ms 1; 'Max ms' = Fmt $st.MaxMs 1
		'>50 ms' = $st.Over50; '>100 ms' = $st.Over100
		'fps range of windows' = $(if ($fpsList.Count) { "$(Fmt (($fpsList | Measure-Object -Minimum).Minimum) 1)-$(Fmt (($fpsList | Measure-Object -Maximum).Maximum) 1)" } else { '-' })
	}
}
$text = @("Benchmark $Label ($stamp): $($order -join ' '), $Windows window(s) of $Seconds s per launch.",
	'Statistics over the pooled frames of all windows of a variant (1% low = mean of the worst 1% of frames, as LIVE_MEASURE).', '',
	($summary | Format-Table -AutoSize | Out-String).TrimEnd())
$a = $summary[0]; $b = $summary[1]
if ($a.Frames -gt 0 -and $b.Frames -gt 0) {
	$sa = Get-Stats $pool[$NameA].ToArray(); $sb = Get-Stats $pool[$NameB].ToArray()
	$text += ''
	$text += "$NameB vs $NameA`: median frame time $(Fmt (100.0 * ($sb.MedianMs / $sa.MedianMs - 1)) 1) %, 1% low $(Fmt (100.0 * ($sb.Low1Fps / $sa.Low1Fps - 1)) 1) %, frames over 50 ms $($sb.Over50) vs $($sa.Over50)"
}
$failed = @($rows | Where-Object { !$_.frames })
if ($failed.Count) { $text += ''; $text += "Failed launches/windows: $(($failed | ForEach-Object { "$($_.tag) w$($_.window) ($($_.status))" }) -join '; ')" }
$text += ''; $text += "Switches: see env-$NameA.txt / env-$NameB.txt; per window: runs.csv; frame times (ms): frames-*.txt"
$text | Set-Content "$OutDir\summary.txt" -Encoding UTF8
''; $text
