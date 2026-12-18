param(
	[ValidateSet('Instrument', 'Train', 'Merge', 'Build')][string[]]$Stages = @('Instrument', 'Train', 'Merge', 'Build'),
	[string]$March = 'x86-64-v3',
	[string]$Scenes = '',
	[string[]]$Raw = @(),
	[string]$Profile = '',
	[string]$LlvmProfdata = '',
	[string]$OutName = '',
	[switch]$CleanGen, [switch]$NoInstall, [switch]$DryRun)
# The PGO cycle of tools/local/PGO.md in one run, for a portable target (README.de.md). UNTESTED on a real PC when it
# was written: try -DryRun first. Takes hours; nothing else may run on the PC meanwhile (no benchmarks, no builds).
#
#   Instrument  an instrumented build (-DKYTY_PGO_GENERATE=ON -DKYTY_MARCH=<March>) in _Build\windows-pgogen
#   Train       tools\local\windows\pgo-multi.ps1: the training scenes, one raw profile each (_Build\pgo\windows)
#   Merge       llvm-profdata merge of this run's raw profiles -> _Build\pgo\windows\<OutName>.profdata (+ a sanity check)
#   Build       the profile installed as _Build\pgo\windows\kyty.profdata (the old one kept as kyty-before-<stamp>),
#               then an optimized build with -march=<March> in _Build\windows-pgo (a folder of its own; the running or
#               released executable is not touched) and its executable copied to _Build\ab\pgo-<stamp>\
#
#   .\tools\bench\pgo-cycle.ps1                          the whole cycle, x86-64-v3, pgo-multi's default scenes
#   .\tools\bench\pgo-cycle.ps1 -Stages Merge,Build -Raw a.profraw,b.profraw
#   .\tools\bench\pgo-cycle.ps1 -Stages Build -Profile _Build\pgo\windows\kyty-x.profdata
#   -Scenes: pgo-multi's scene list (comma separated string, <save>[+KYTY_X=1]); default: pgo-multi's own five.
#   -CleanGen: delete an existing _Build\windows-pgogen / _Build\windows-pgo built for another -March (its configure
#   cannot change later). -NoInstall: do not copy the profile to _Build\pgo\windows\kyty.profdata (build-windows.cmd reads
#   only that file, else tools\pgo\kyty.profdata): Build then stops unless that file already is the profile.
$ErrorActionPreference = 'Stop'
$S = (Resolve-Path "$PSScriptRoot\..\local\windows").Path
$root = (Resolve-Path "$PSScriptRoot\..\..").Path
Set-Location $root
$stamp = Get-Date -Format 'yyyyMMdd-HHmm'
$date = Get-Date -Format 'yyyyMMdd'
$pgoDir = "$root\_Build\pgo\windows"
$logDir = "$root\_Build\pgo-cycle\$stamp"
$gen = "$root\_Build\windows-pgogen"
$opt = "$root\_Build\windows-pgo"
if (!$OutName) { $OutName = "kyty-$($March -replace '[^\w.-]', '_')-$stamp" }
$merged = "$pgoDir\$OutName.profdata"
$started = Get-Date

function Say([string]$text) { "[$(Get-Date -Format HH:mm:ss)] $text" }
function Run-Build([string]$dir, [string]$cmakeArgs, [string]$target = '') {
	# build-windows.cmd with its own build folder; KYTY_CMAKE_ARGS only counts at a folder's first configure.
	$env:KYTY_BUILD_DIR = $dir
	$env:KYTY_CMAKE_ARGS = $cmakeArgs
	try {
		$log = "$logDir\build-$(Split-Path $dir -Leaf)$(if ($target) { "-$target" }).log"
		cmd /c "`"$root\build-windows.cmd`" $target > `"$log`" 2>&1"
		if ($LASTEXITCODE -ne 0) { throw "build-windows.cmd $target failed ($LASTEXITCODE); log: $log`n$((Get-Content $log -Tail 15) -join "`n")" }
	} finally { Remove-Item env:KYTY_BUILD_DIR, env:KYTY_CMAKE_ARGS -ErrorAction SilentlyContinue }
}
function Cached([string]$dir, [string]$name) {
	$hit = Select-String -Path "$dir\CMakeCache.txt" -Pattern "^$name`:\w+=(.*)$" -ErrorAction SilentlyContinue | Select-Object -First 1
	if ($hit) { $hit.Matches[0].Groups[1].Value } else { $null }
}
function Prepare-Dir([string]$dir) {
	# A folder configured with another -march keeps it (and its object files): rebuilt from scratch only with -CleanGen.
	if (!(Test-Path "$dir\CMakeCache.txt")) { return }
	$have = Cached $dir 'KYTY_MARCH'
	if ($have -eq $March) { return }
	if (!$CleanGen) { throw "$dir was configured with KYTY_MARCH=$have, not ${March}: delete it or run with -CleanGen" }
	Say "deleting $dir (KYTY_MARCH=$have)"
	Remove-Item $dir -Recurse -Force
}
function Find-Llvm {
	$candidates = @()
	if ($LlvmProfdata) { $candidates += $LlvmProfdata }
	$candidates += "$env:ProgramFiles\LLVM\bin\llvm-profdata.exe"
	$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
	if (Test-Path $vswhere) {
		$vs = & $vswhere -latest -products * -property installationPath
		if ($vs) { $candidates += "$vs\VC\Tools\Llvm\x64\bin\llvm-profdata.exe" }
	}
	$onPath = Get-Command llvm-profdata -ErrorAction SilentlyContinue
	if ($onPath) { $candidates += $onPath.Source }
	foreach ($c in $candidates) { if ($c -and (Test-Path $c)) { return (Resolve-Path $c).Path } }
	throw 'llvm-profdata.exe not found (LLVM 19.1.7 as build-windows.cmd uses it; or -LlvmProfdata <path>)'
}

"PGO cycle ${stamp}: stages $($Stages -join ', '), -march=${March}"
"  logs: $logDir"
if ('Train' -in $Stages) {
	$sceneList = if ($Scenes) { @($Scenes -split ',') } else { @('world-prologue', 'rec-m02_00_00_00-c0000_0001', 'world-latria', 'rec-m02_00_00_00-c0000_0006', 'rec-m02_00_00_00-c0000_0001+KYTY_SCOUT=0') }
	"  scenes: $($sceneList -join ' | ')"
	$missing = @($sceneList | ForEach-Object { $_.Split('+')[0] } | Where-Object { !(Test-Path "$root\_Build\bench-baselines\$_\PPSA01341") })
	if ($missing.Count) { "  WARNING: no baseline save for: $($missing -join ', ') (pgo-multi skips them; _Build\bench-baselines\<name>\PPSA01341 needed)" }
	if ($missing.Count -eq @($sceneList).Count -and !$DryRun) { throw 'no training scene has its baseline save' }
}
if ($DryRun) { 'dry run: nothing started'; return }
New-Item -ItemType Directory -Force $logDir, $pgoDir | Out-Null
if (Get-Process kyty_emulator -ErrorAction SilentlyContinue | Where-Object { $_.Threads.Count -gt 1 }) { throw 'an emulator is running; close it first' }

if ('Instrument' -in $Stages) {
	Say "instrumented build ($March) in $gen"
	Prepare-Dir $gen
	# pgo-train.ps1 builds the same folder again (a no-op) and then refuses a folder of the wrong profile kind.
	Run-Build $gen "-DKYTY_PGO_GENERATE=ON -DKYTY_PGO_KIND=fe -DKYTY_MARCH=$March"
	$kind = Cached $gen 'KYTY_PGO_KIND'
	if ($kind -and $kind -ne 'fe') { throw "$gen holds $kind counters, not fe" }
	if ((Cached $gen 'KYTY_PGO_GENERATE') -ne 'ON') { throw "$gen is not an instrumented build (KYTY_PGO_GENERATE is not ON)" }
	Say "instrumented build done (KYTY_MARCH=$(Cached $gen 'KYTY_MARCH'))"
}

if ('Train' -in $Stages) {
	Say 'training (pgo-multi.ps1): hours; do not touch the PC'
	if ((Cached $gen 'KYTY_MARCH') -ne $March) { throw "$gen is not built for ${March}: run the Instrument stage first" }
	$trainArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "$S\pgo-multi.ps1")
	if ($Scenes) { $trainArgs += @('-Scenes', $Scenes) }
	# (pgo-multi.ps1 removes every KYTY_* variable of its own process, installs the baseline save and restores the user's.)
	& powershell @trainArgs 2>&1 | Tee-Object "$logDir\train.log"
	Say 'training finished'
}

if ('Merge' -in $Stages) {
	$tool = Find-Llvm
	if (!$Raw.Count) {
		if ('Train' -notin $Stages) { throw 'Merge without Train needs -Raw <files>' }
		# (This run's raw profiles only: the ones of pgo-multi written since the start, not an earlier training of the day.)
		$Raw = @(Get-ChildItem "$pgoDir\kyty-*.profraw" | Where-Object { $_.LastWriteTime -ge $started } | ForEach-Object { $_.FullName })
	}
	if (!$Raw.Count) { throw "no raw profile written since $started in $pgoDir (training failed? see $logDir\train.log)" }
	foreach ($r in $Raw) { if (!(Test-Path $r) -or (Get-Item $r).Length -eq 0) { throw "raw profile missing or empty: $r" } }
	Say "merging $($Raw.Count) raw profiles with $tool"
	$Raw | ForEach-Object { "  $_ ($((Get-Item $_).Length) bytes)" }
	& $tool merge -o $merged @Raw
	if ($LASTEXITCODE -ne 0 -or !(Test-Path $merged)) { throw 'llvm-profdata merge failed' }
	$info = & $tool show $merged | Out-String
	$functions = [regex]::Match($info, 'Total functions:\s*(\d+)').Groups[1].Value
	if (!$functions -or [int]$functions -lt 100) { throw "the merged profile has $functions functions: something is wrong ($merged)" }
	$info | Set-Content "$logDir\profdata-show.txt"
	Say "profile: $merged ($functions functions, $((Get-Item $merged).Length) bytes)"
	$Profile = $merged
}

if ('Build' -in $Stages) {
	if (!$Profile) { throw 'Build needs a profile: run Merge before it or give -Profile <file>' }
	$Profile = (Resolve-Path $Profile).Path
	Prepare-Dir $opt
	$installed = "$pgoDir\kyty.profdata"
	if ($NoInstall) {
		if ((Test-Path $installed) -and (Get-FileHash $installed).Hash -ne (Get-FileHash $Profile).Hash) {
			throw "-NoInstall: build-windows.cmd would use $installed, not $Profile; install it yourself first or drop -NoInstall"
		}
	} elseif (!(Test-Path $installed) -or (Get-FileHash $installed).Hash -ne (Get-FileHash $Profile).Hash) {
		# tools/local/PGO.md step 2: the old profile kept, the new one copied to the name build-windows.cmd reads.
		if (Test-Path $installed) { Copy-Item $installed "$pgoDir\kyty-before-$stamp.profdata"; Say "old profile kept as kyty-before-$stamp.profdata" }
		Copy-Item $Profile $installed -Force
		Say "installed as $installed"
	}
	# (The profile's path is unchanged between trainings, so Ninja would not rebuild: clean first.)
	if (Test-Path "$opt\build.ninja") { Say 'cleaning the previous optimized build'; Run-Build $opt '' 'clean' }
	Say "optimized build (-march=$March, profile $installed) in $opt"
	Run-Build $opt "-DKYTY_MARCH=$March"
	if ((Cached $opt 'KYTY_MARCH') -ne $March) { throw "$opt was not configured with KYTY_MARCH=$March" }
	if ((Cached $opt 'KYTY_PGO_GENERATE') -eq 'ON') { throw "$opt is an instrumented build" }
	$dest = "$root\_Build\ab\pgo-$stamp"
	New-Item -ItemType Directory -Force $dest | Out-Null
	Copy-Item "$opt\kyty_emulator.exe", "$opt\libwinpthread-1.dll" $dest -Force
	Say "executable: $dest\kyty_emulator.exe"
	"Compare with: .\tools\bench\bench-ab.ps1 -ExeA <old kyty_emulator.exe> -ExeB $dest\kyty_emulator.exe -Label pgo"
	"The repository's tools\pgo\kyty.profdata was NOT changed (commit a new profile yourself if it is wanted)."
}
Say 'done'
