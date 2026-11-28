# Shared PowerShell helpers, prepended by Rust to every catalog script (after $Drives). No here-strings: the script is fed through stdin.
# C# part: cm.cs, passed in $env:CM_SRC and compiled only when a script calls Use-Cm.
# Compiling costs ~1 s per process, so the result is cached as a DLL in %LOCALAPPDATA%\Cleanamax\cache (named by the hash of the source, with the DLL's own SHA-256 next to it).
# The DLL is loaded only if its SHA-256 matches; otherwise it is rebuilt, and if it cannot be written the source is compiled in memory as before.
# The exe runs as admin, so when elevated a cache folder not owned by Administrators/SYSTEM (anyone could have planted a DLL there) is ignored; the folder we create ourselves is locked to them.
function Use-Cm {
  if ('Cm' -as [type]) { return }
  try {
    $admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $sha = [Security.Cryptography.SHA256]::Create()
    $hex = { param([byte[]]$b) [BitConverter]::ToString($sha.ComputeHash($b)).Replace('-', '') }
    $dir = "$env:LOCALAPPDATA\Cleanamax\cache"
    $dll = "$dir\cm-$((& $hex ([Text.Encoding]::UTF8.GetBytes($env:CM_SRC))).Substring(0, 24)).dll"
    $new = -not (Test-Path -LiteralPath $dir)
    if ($new) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    if ($admin -and $new) { & icacls.exe $dir /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' | Out-Null }
    if ($admin -and (Get-Acl -LiteralPath $dir).Owner -notmatch '^(BUILTIN\Administrators|NT AUTHORITY\SYSTEM)$') { throw 'cache folder not trusted' }
    $ok = (Test-Path -LiteralPath $dll) -and (Test-Path -LiteralPath "$dll.sha256") -and ((& $hex ([IO.File]::ReadAllBytes($dll))) -eq (Get-Content -LiteralPath "$dll.sha256" -Raw).Trim())
    if (-not $ok) {
      $tmp = "$dll.$PID.tmp"
      Add-Type -TypeDefinition $env:CM_SRC -OutputAssembly $tmp -OutputType Library
      Move-Item -LiteralPath $tmp -Destination $dll -Force
      [IO.File]::WriteAllText("$dll.sha256", (& $hex ([IO.File]::ReadAllBytes($dll))))
    }
    Add-Type -LiteralPath $dll
  } catch { if (-not ('Cm' -as [type])) { Add-Type -TypeDefinition $env:CM_SRC } } # no cache: compile in memory
}

# Rust passes lists as hex (no quote or syntax character can get into the script).
function ConvertFrom-Hex([string]$Hex) { [Text.Encoding]::UTF8.GetString([byte[]]@($Hex -split '(..)' | Where-Object { $_ } | ForEach-Object { [Convert]::ToByte($_, 16) })) }

# $null if $Path fits in the Recycle Bin of its drive, else why not. Trash never asks and would delete for good what does not fit.
# shortcut: when the drive has no size set in Windows settings, 5 % of the drive is assumed; revisit if Windows changes its default.
function Test-BinFits([string]$Path) {
  $bb = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\BitBucket'
  $k = Get-ItemProperty -LiteralPath "$bb\Volume\$([Cm]::VolumeGuid([IO.Path]::GetPathRoot($Path)))" -ErrorAction SilentlyContinue
  $g = Get-ItemProperty -LiteralPath $bb -ErrorAction SilentlyContinue
  if ($k.NukeOnDelete -eq 1 -or ($null -eq $k.NukeOnDelete -and $g.NukeOnDelete -eq 1)) { return (T 'La corbeille est d\u00e9sactiv\u00e9e sur ce disque' 'The Recycle Bin is turned off on this drive') }
  $limit = if ($k.MaxCapacity) { [int64]$k.MaxCapacity * 1MB } else { [IO.DriveInfo]::new([IO.Path]::GetPathRoot($Path)).TotalSize / 20 }
  $size = if (Test-Path -LiteralPath $Path -PathType Leaf) { (Get-Item -LiteralPath $Path -Force).Length } else { [Cm]::Size($Path)[0] }
  if ($size -gt $limit) { return (T 'Trop gros pour la corbeille' 'Too big for the Recycle Bin') }
}

# ---------- Deletion log: one line per thing removed (date, item, how, path or name, note; tab separated), next to the journal. ----------
# Two files of 5 MB at most. The mutex keeps parallel scripts from mixing lines or rotating twice. A logging error never breaks a cleaning.
$DelLog = "$env:APPDATA\Cleanamax\deletions.log"
$DelLogMax = 5MB
function Write-DelLog([string]$How, [string]$What, [string]$Note) {
  if ($DryRun) { return }
  try {
    $line = (@((Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $ItemId, $How, $What, $Note) | ForEach-Object { $_ -replace '[\r\n\t]+', ' ' }) -join "`t"
    $m = New-Object Threading.Mutex($false, 'Local\Cleanamax-deletions'); $got = $false
    try {
      try { $got = $m.WaitOne(2000) } catch [Threading.AbandonedMutexException] { $got = $true } # a killed script held it
      [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($DelLog))
      if (([IO.FileInfo]$DelLog).Exists -and ([IO.FileInfo]$DelLog).Length -gt $DelLogMax) { Move-Item -LiteralPath $DelLog -Destination ($DelLog -replace '\.log$', '.old.log') -Force -ErrorAction SilentlyContinue }
      [IO.File]::AppendAllText($DelLog, "$line`r`n")
    } finally { if ($got) { $m.ReleaseMutex() }; $m.Dispose() }
  } catch { }
}
# The Journal screen's button: the UI shows this path with its "reveal" command (nothing while nothing was logged).
function Write-DelLogPath { $p = $null; if (Test-Path -LiteralPath $DelLog) { $p = $DelLog }; Write-Json @{ path = $p } }

# Send one file or folder to the Recycle Bin (never a permanent delete). Throws if it is still there afterwards.
function Remove-ToBin([string]$Path) {
  if ($Path -notmatch '^[A-Za-z]:\\[^\\]') { throw "refusing a relative path or drive root: $Path" } # "C:" alone would mean the current folder
  $p = [IO.Path]::GetFullPath($Path)
  if (-not (Test-Path -LiteralPath $p)) { return }
  Use-Cm
  $why = Test-BinFits $p
  if ($why) { Write-DelLog 'failed' $p $why; throw $why }
  if ($DryRun) { [Console]::Error.WriteLine("[dry] Recycle Bin: $p"); return }
  $r = [Cm]::Trash($p)
  if (Test-Path -LiteralPath $p) { $why = "not moved to the Recycle Bin (code $r)"; Write-DelLog 'failed' $p $why; throw $why }
  Write-DelLog 'recycled' $p
}

# @(bytes, files) of a folder or a single file.
function Get-SizeOf([string]$P) {
  Use-Cm
  if (Test-Path -LiteralPath $P -PathType Leaf) { @((Get-Item -LiteralPath $P -Force).Length, 1) } else { [Cm]::Size($P) }
}
# detect output: {bytes,count,paths[,skipped]} for a list of folders or files (only existing ones are kept).
function Write-Stats($Paths) {
  Use-Cm
  $Paths = @($Paths | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Group-Object | ForEach-Object { $_.Group[0] }) # same path in another case counts once
  $b = 0; $n = 0
  foreach ($p in $Paths) { $s = Get-SizeOf $p; $b += $s[0]; $n += $s[1] }
  $o = @{ bytes = [int64]$b; count = [int64]$n; paths = $Paths }
  if ($script:Skipped) { $o.skipped = @($script:Skipped) }
  if ($script:Note) { $o.note = $script:Note }
  $o | ConvertTo-Json -Compress -Depth 3
}
# apply for "bin" items: send every analysed folder ($AnalysedHex, set by Rust from the last detect) to the Recycle Bin.
# One failure never stops the others. Output: {moved:N, bytes:N (size of what moved, for the freed counter), failed:[{path,reason}]}
function Remove-AllToBin {
  if ($null -eq $AnalysedHex) { throw 'scan first' }
  Use-Cm
  $text = ConvertFrom-Hex $AnalysedHex
  $moved = 0; $bytes = 0; $failed = @()
  foreach ($p in ($text -split "`n" | Where-Object { $_ })) {
    try { $sz = if (Test-Path -LiteralPath $p) { (Get-SizeOf $p)[0] } else { 0 }; Remove-ToBin $p; $moved++; $bytes += $sz } catch { $failed += @{ path = $p; reason = $_.Exception.Message } }
  }
  @{ moved = $moved; bytes = [int64]$bytes; failed = $failed } | ConvertTo-Json -Compress -Depth 3
}

# detect output for list items: {rows:[{path,bytes}],bytes,count}, biggest first.
function Write-Rows($Rows) {
  $Rows = @($Rows | Where-Object { $_ }) # nothing found must give [], not [null]
  $sum = 0; foreach ($r in $Rows) { $sum += $r.bytes }
  @{ rows = $Rows; bytes = [int64]$sum; count = $Rows.Count } | ConvertTo-Json -Compress -Depth 4
}

# User temp: a top-level file goes if not written for 24 h; a top-level folder goes whole only if nothing inside was written for 24 h
# (apps using temp live stay intact). Folders named like a running process are also kept. $Delete = $false: detect
# {bytes,count,skipped}; $true: apply {moved,ignored,failed}. Same walk, same numbers.
function Invoke-TempClean([bool]$Delete, [string]$Dir = $env:TEMP) {
  Use-Cm
  $running = @(Get-Process | ForEach-Object { $_.Name.ToLower() })
  $skip = @(); $skipped = @()
  foreach ($d in Get-ChildItem -LiteralPath $Dir -Directory -Force -ErrorAction SilentlyContinue) {
    $key = ($d.Name -replace '\s', '').ToLower()
    if ($key.Length -ge 4 -and @($running | Where-Object { $_.StartsWith($key) })) { $skip += $d.Name; $skipped += $d.Name }
  }
  $failed = New-Object 'System.Collections.Generic.List[string]'
  $t = [Cm]::Old($Dir, (Get-Date).AddHours(-24), [string[]]$skip, ($Delete -and -not $DryRun), $failed, { param($how, $p, $note) Write-DelLog $how $p $note })
  if ($Delete) { @{ moved = $t[1]; bytes = $t[0]; ignored = $t[2]; failed = @($failed | ForEach-Object { @{ path = $_; reason = 'in use' } }) } | ConvertTo-Json -Compress -Depth 3 }
  else { @{ bytes = $t[0]; count = $t[1]; skipped = $skipped } | ConvertTo-Json -Compress }
}

function Get-DevCaches {
  $h = $HOME; $l = $env:LOCALAPPDATA
  "$h\.gradle\caches", "$l\npm-cache", "$h\.npm\_cacache", "$l\pip\Cache", "$l\uv\cache",
  "$h\.cargo\registry\cache", "$l\NuGet\v3-cache", "$l\pnpm\store"
}
function Get-UpdaterFolders { Get-ChildItem -LiteralPath $env:LOCALAPPDATA -Directory -Filter '*-updater' -Force -ErrorAction SilentlyContinue | ForEach-Object FullName }
function Get-GpuCaches { $l = $env:LOCALAPPDATA; "$l\NVIDIA\DXCache", "$l\NVIDIA\GLCache", "$env:USERPROFILE\AppData\LocalLow\NVIDIA\PerDriverVersion\DXCache" }

# Cache folders of Electron apps under %APPDATA%\<app>\. Apps that are running are left alone (names in $script:Skipped).
function Get-ElectronCaches {
  $running = @(Get-Process | ForEach-Object { $_.Name.ToLower() })
  $script:Skipped = @(); $out = @()
  foreach ($a in Get-ChildItem -LiteralPath $env:APPDATA -Directory -Force -ErrorAction SilentlyContinue) {
    $c = @('Cache', 'Code Cache', 'GPUCache' | ForEach-Object { Join-Path $a.FullName $_ } | Where-Object { Test-Path -LiteralPath $_ })
    if (-not $c) { continue }
    $key = ($a.Name -replace '\s', '').ToLower()
    if (@($running | Where-Object { $_.StartsWith($key) })) { $script:Skipped += $a.Name } else { $out += $c }
  }
  $out
}

# Build leftovers of projects found under the profile and the non-system drives (depth 4). $Kind = godot | gradle | unreal.
function Get-ProjectLeftovers([string]$Kind) {
  Use-Cm
  $roots = @($env:USERPROFILE) + @($Drives | Where-Object { $_ -ne "$env:SystemDrive\" })
  $sub = @{ godot = '.godot\imported', '.godot\shader_cache'; gradle = 'build', 'app\build'; unreal = 'Intermediate', 'Saved', 'DerivedDataCache' }[$Kind]
  foreach ($r in $roots) {
    foreach ($hit in [Cm]::Projects($r, 4)) {
      $k, $dir = $hit -split '\|', 2
      if ($k -eq $Kind) { foreach ($s in $sub) { Join-Path $dir $s } }
    }
  }
}

# Biggest folders: drive roots at depth 1, the user profile at depth 2. One pass per drive.
function Get-BigFolders {
  Use-Cm
  [Cm]::Tree([string[]]$Drives, $env:USERPROFILE).GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 20 | ForEach-Object { @{ path = $_.Key; bytes = [int64]$_.Value } }
}

# Video files over 500 MB: user folders (not AppData) + every non-system drive.
function Get-BigVideos {
  Get-FileList (Get-UserRoots) 500MB ".mp4", ".mkv", ".mov", ".avi" $null | Sort-Object Bytes -Descending | Select-Object -First 20 | ForEach-Object { @{ path = $_.Path; bytes = $_.Bytes } }
}

function Get-DevCacheSizes {
  Use-Cm
  Get-DevCaches | Where-Object { Test-Path -LiteralPath $_ } | ForEach-Object { @{ path = $_; bytes = [int64][Cm]::Size($_)[0] } } | Sort-Object { $_.bytes } -Descending
}

# ---------- Settings helpers (performance module) ----------
# $DryRun (env CM_DRYRUN=1, set only by tools/run-item.mjs --dry): every change goes through Invoke-Change and is printed to stderr instead of done.
$DryRun = ($env:CM_DRYRUN -eq '1')
function Invoke-Change([string]$What, [scriptblock]$Do) {
  if ($DryRun) { [Console]::Error.WriteLine("[dry] $What"); return }
  try { $ErrorActionPreference = 'Stop'; & $Do } catch { [Console]::Error.WriteLine("failed: $What : $($_.Exception.Message)"); exit 1 }
}
# $Prev = what the last apply of this item replaced (Rust reads it from the journal and passes it as hex). $null if none.
$Prev = if ($PrevHex) { ConvertFrom-Hex $PrevHex | ConvertFrom-Json } else { $null }

# Registry value helpers. A "reg" is @(path, name, value, type); a $null value means "remove it".
function Get-RegVal([string]$P, [string]$N) {
  $k = Get-Item -LiteralPath $P -ErrorAction SilentlyContinue
  if ($k -and ($k.GetValueNames() -contains $N)) { @{ v = $k.GetValue($N); t = [string]$k.GetValueKind($N) } }
}
function Write-Reg($P, $N, $V, $T) {
  Invoke-Change "$P  $N = $V" {
    if ($null -eq $V) { $had = Get-RegVal $P $N; Remove-ItemProperty -LiteralPath $P -Name $N -ErrorAction SilentlyContinue; if ($had -and -not (Get-RegVal $P $N)) { Write-DelLog 'removed' "registry $P [$N]" "was $($had.v)" } }
    else { if (-not (Test-Path -LiteralPath $P)) { New-Item -Path $P -Force | Out-Null }; Set-ItemProperty -LiteralPath $P -Name $N -Value $V -Type $T }
  }
}
# apply: write the regs, print {prev:[...]} = what they held before (null = did not exist).
function Set-Regs($List) {
  if ($List[0] -is [string]) { $List = , $List }
  $old = @()
  foreach ($e in $List) { $o = Get-RegVal $e[0] $e[1]; $old += @{ path = $e[0]; name = $e[1]; v = $(if ($o) { $o.v } else { $null }); t = $(if ($o) { $o.t } else { $null }) } }
  foreach ($e in $List) { Write-Reg $e[0] $e[1] $e[2] $e[3] }
  @{ prev = $old } | ConvertTo-Json -Compress -Depth 4
}
# undo: put back the journal's previous values, but only for the keys this item owns (the journal is a user-writable file and the app runs as admin).
# Without a journal entry: write $Fallback (the regs for the "off" state). $AllowPath: also accept any value under that key (per-app list).
function Restore-Regs($Fallback, [string]$AllowPath) {
  if ($Fallback[0] -is [string]) { $Fallback = , $Fallback }
  if ($Prev -and $Prev.prev) {
    $own = @{}; foreach ($e in $Fallback) { $own["$($e[0])|$($e[1])".ToLower()] = $true }
    foreach ($e in @($Prev.prev)) { if ($own["$($e.path)|$($e.name)".ToLower()] -or ($AllowPath -and $e.path -eq $AllowPath)) { Write-Reg $e.path $e.name $e.v $e.t } }
  } else { foreach ($e in $Fallback) { Write-Reg $e[0] $e[1] $e[2] $e[3] } }
}

# DirectX per-user graphics settings (windowed optimizations, per-app GPU).
$DxKey = 'HKCU:\Software\Microsoft\DirectX\UserGpuPreferences'
# DirectXUserGlobalSettings is a string like "A=1;B=0;": returns it with one token set to $Val ($null removes the token; $null result = value removed).
function Get-DxSettings([string]$Token, $Val) {
  $parts = @(([string](Get-RegVal $DxKey 'DirectXUserGlobalSettings').v) -split ';' | Where-Object { $_ -and $_ -notlike "$Token=*" })
  if ($null -ne $Val) { $parts += "$Token=$Val" }
  if ($parts) { ($parts -join ';') + ';' } else { $null }
}
# Game executables from the Steam libraries and the Epic launcher manifests (exe over 2 MB, installers/crash handlers left out).
function Get-GameExes {
  $skip = '(?i)unins|crash|redist|setup|install|dxsetup|helper|handler|report|updater|cef|anticheat|beservice|dotnet|vc_|prereq'
  $roots = @(); $sp = (Get-ItemProperty 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamPath
  if ($sp) {
    $roots += "$sp/steamapps/common"; $vdf = "$sp/steamapps/libraryfolders.vdf"
    if (Test-Path -LiteralPath $vdf) { foreach ($m in [regex]::Matches((Get-Content -Raw -LiteralPath $vdf), '"path"\s+"([^"]+)"')) { $roots += ($m.Groups[1].Value -replace '\\\\', '/') + '/steamapps/common' } }
  }
  $exes = @(foreach ($r in ($roots | ForEach-Object { $_ -replace '/', '\' } | Select-Object -Unique | Where-Object { Test-Path -LiteralPath $_ })) {
    Get-ChildItem -LiteralPath $r -Directory -ErrorAction SilentlyContinue | ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Filter *.exe -File -Recurse -Depth 3 -ErrorAction SilentlyContinue } |
      Where-Object { $_.Length -gt 2MB -and $_.Name -notmatch $skip } | ForEach-Object FullName
  })
  $epic = "$env:ProgramData\Epic\EpicGamesLauncher\Data\Manifests"
  if (Test-Path -LiteralPath $epic) {
    $exes += @(Get-ChildItem -LiteralPath $epic -Filter *.item -ErrorAction SilentlyContinue | ForEach-Object {
      $j = Get-Content -Raw -LiteralPath $_.FullName | ConvertFrom-Json
      if ($j.InstallLocation -and $j.LaunchExecutable) { Join-Path $j.InstallLocation $j.LaunchExecutable }
    } | Where-Object { Test-Path -LiteralPath $_ })
  }
  @($exes | Select-Object -Unique | Select-Object -First 200)
}

# Services: @{name; mode} with mode in auto | delayed-auto | demand | disabled (the words sc.exe uses).
$UpdaterSvcs = 'gupdate', 'gupdatem', 'edgeupdate', 'edgeupdatem', 'brave', 'bravem', 'BraveElevationService'
function Get-Svcs([string[]]$Names) {
  Get-CimInstance Win32_Service | Where-Object { $Names -contains $_.Name } | ForEach-Object {
    @{ name = $_.Name; mode = $(switch ($_.StartMode) { 'Auto' { if ($_.DelayedAutoStart) { 'delayed-auto' } else { 'auto' } } 'Manual' { 'demand' } default { $_.ToLower() } }) }
  }
}
function Set-SvcMode([string]$Name, [string]$Mode) {
  Invoke-Change "service $Name start= $Mode" { & sc.exe config $Name start= $Mode | Out-Null; if ($LASTEXITCODE -ne 0) { throw "sc config exit $LASTEXITCODE" } }
}

# Power plans. Windows hides some built-in plans on modern laptops: then we make our own copy of the template under a fixed GUID.
$PlanHigh = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c', '8c5e7fda-e8bf-4a96-9a85-cafe00000001'
$PlanUltimate = 'e9a42b02-d5df-448d-aa00-03f14749eb61', 'e9a42b02-d5df-448d-aa00-cafe00000002'
$PlanBalanced = '381b4222-f694-41f0-9685-ff5bb260df2e'
$GuidRe = '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$'
function Get-ActivePlan { if ((powercfg /getactivescheme | Out-String) -match '([0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})') { $matches[1].ToLower() } }
function Test-Plan([string]$G) { [bool]((powercfg /list | Out-String) -match $G) }
function Test-PlanActive($Plan) { $Plan -contains (Get-ActivePlan) }
function Use-Plan($Plan) {
  $g = $Plan[0]
  if (-not (Test-Plan $g)) {
    $g = $Plan[1]
    if (-not (Test-Plan $g)) { Invoke-Change "powercfg -duplicatescheme $($Plan[0]) $g" { powercfg -duplicatescheme $Plan[0] $g | Out-Null; if ($LASTEXITCODE) { throw "duplicatescheme exit $LASTEXITCODE" } } }
  }
  Invoke-Change "powercfg /setactive $g" { powercfg /setactive $g; if ($LASTEXITCODE) { throw "setactive exit $LASTEXITCODE" } }
}
# apply helper: print the previous plan.
function Write-PlanPrev { @{ prev = @{ guid = (Get-ActivePlan) } } | ConvertTo-Json -Compress -Depth 3 }
# undo: the plan that was active before (if it still exists), else Balanced.
function Restore-Plan {
  $g = if ($Prev -and "$($Prev.prev.guid)" -match $GuidRe -and (Test-Plan $Prev.prev.guid)) { $Prev.prev.guid } else { $PlanBalanced }
  Invoke-Change "powercfg /setactive $g" { powercfg /setactive $g; if ($LASTEXITCODE) { throw "setactive exit $LASTEXITCODE" } }
}
# AC and DC value of one power setting on a plan: @{ac;dc}, $null if the setting does not exist. (Last two 0x........ of the output, whatever the Windows language.)
$UsbSub = '2a737441-1930-4402-8d77-b2bebba308a3'; $UsbSet = '48e6b7a6-50f5-4782-a5d4-53bb8f07e226'
function Get-PowerIdx([string]$Plan, [string]$Sub, [string]$Set) {
  $out = powercfg /query $Plan $Sub $Set 2>$null | Out-String
  if ($LASTEXITCODE -ne 0) { $global:LASTEXITCODE = 0; return } # a missing setting is an answer, not a failed script
  $h = @([regex]::Matches($out, '0x[0-9a-fA-F]{8}') | ForEach-Object { [Convert]::ToInt64($_.Value, 16) })
  if ($h.Count -ge 2) { @{ ac = $h[-2]; dc = $h[-1] } }
}
function Set-PowerIdx([string]$Plan, [string]$Sub, [string]$Set, [int]$Ac, [int]$Dc) {
  Invoke-Change "powercfg $Plan $Sub $Set ac=$Ac dc=$Dc" {
    powercfg /setacvalueindex $Plan $Sub $Set $Ac; if ($LASTEXITCODE) { throw "setacvalueindex exit $LASTEXITCODE" }
    powercfg /setdcvalueindex $Plan $Sub $Set $Dc; if ($LASTEXITCODE) { throw "setdcvalueindex exit $LASTEXITCODE" }
    if ((Get-ActivePlan) -eq $Plan) { powercfg /setactive $Plan } # re-load the plan so the change counts now
  }
}

# Accessibility shortcut popups: bit 4 of Flags = "hotkey active" (5x Shift, 8 s Shift, 5 s NumLock). Defaults are 510 / 126 / 62.
$A11y = @('StickyKeys', '510'), @('Keyboard Response', '126'), @('ToggleKeys', '62')
function Get-A11yRegs([bool]$Clear) {
  foreach ($x in $A11y) {
    $p = "HKCU:\Control Panel\Accessibility\$($x[0])"; $c = (Get-RegVal $p 'Flags').v; if ($null -eq $c) { $c = $x[1] }
    , @($p, 'Flags', $(if ($Clear) { [string]([int]$c -band -5) } else { $x[1] }), 'String')
  }
}

# Displays attached to the desktop: objects {dev; cur; max} (refresh rate now / highest at the current resolution, in Hz).
function Get-Displays {
  Use-Cm
  [Hw]::Displays() | ForEach-Object { $a = $_ -split '[|]'; @{ dev = $a[0]; cur = [int]$a[1]; max = [int]$a[2] } }
}
function Set-DisplayRate($Dev, $Hz) {
  Invoke-Change "refresh rate $Dev -> $Hz Hz" { $r = [Hw]::SetRate($Dev, [uint32]$Hz); if ($r -ne 0) { throw "ChangeDisplaySettingsEx code $r" } }
}

# ---------- Privacy, apps and registry helpers ----------
$WinBuild = [int](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').CurrentBuild
$FrUi = (Get-UICulture).Name -like 'fr*'
$Dot = [string][char]0xB7
# French strings use \uXXXX escapes: scripts arrive on stdin and must stay ASCII.
function T([string]$Fr, [string]$En) { if ($FrUi) { [regex]::Unescape($Fr) } else { $En } }

# true when every reg of the list holds its target value (toggle detect).
function Test-Regs($List) {
  if ($List[0] -is [string]) { $List = , $List }
  foreach ($e in $List) { $o = Get-RegVal $e[0] $e[1]; if (-not $o -or "$($o.v)" -ne "$($e[2])") { return $false } }
  $true
}

# Scheduled tasks as @(folder, name) pairs: the telemetry ones (Privacy module). Present ones only.
$TelTasks = @('\Microsoft\Windows\Application Experience\', 'Microsoft Compatibility Appraiser'), @('\Microsoft\Windows\Application Experience\', 'ProgramDataUpdater'),
  @('\Microsoft\Windows\Customer Experience Improvement Program\', 'Consolidator'), @('\Microsoft\Windows\Customer Experience Improvement Program\', 'UsbCeip'),
  @('\Microsoft\Windows\Power Efficiency Diagnostics\', 'AnalyzeSystem')
function Get-TelTasks { foreach ($t in $TelTasks) { Get-ScheduledTask -TaskPath $t[0] -TaskName $t[1] -ErrorAction SilentlyContinue } }
$TelSvcs = 'DiagTrack', 'dmwappushservice'

# ---------- list items with row actions ----------
# A list item with "pick" returns {rows:[{key,label,sub,state|checked}]}. key = fields joined by a tab. The UI sends row numbers, Rust hands back the keys of
# the picked rows as $AnalysedHex (from its own memory of the last detect). apply/undo then work on those keys and print {moved,failed,prev}.
function Write-ListRows($Rows, $Note) { $Rows = @($Rows | Where-Object { $_ }); $o = @{ rows = $Rows; count = $Rows.Count }; if ($Note) { $o.note = $Note }; $o | ConvertTo-Json -Compress -Depth 5 }
function Get-PickedKeys { if ($null -ne $AnalysedHex) { @((ConvertFrom-Hex $AnalysedHex) -split "`n" | Where-Object { $_ }) } else { $null } }
# Keys to work on: the picked rows, else (undo from the "Annuler" toast) the ones the last apply recorded in $Prev.
function Get-Targets { $k = Get-PickedKeys; if ($null -ne $k) { $k } elseif ($Prev -and $Prev.prev) { @(@($Prev.prev) | ForEach-Object { $_.key }) } else { @() } }
function Get-PrevFor([string]$Key) { if ($Prev -and $Prev.prev) { @($Prev.prev) | Where-Object { $_.key -eq $Key } | Select-Object -First 1 } }
# $Removes = what this row removes (program, driver, registry key...): goes to the deletion log, done or failed. Remove-ToBin logs itself.
function Invoke-Row([string]$What, [scriptblock]$Do, [string]$Removes) {
  if ($DryRun) { [Console]::Error.WriteLine("[dry] $What"); return }
  $ErrorActionPreference = 'Stop'
  try { & $Do } catch { if ($Removes) { Write-DelLog 'failed' $Removes $_.Exception.Message }; throw }
  if ($Removes) { Write-DelLog 'removed' $Removes }
}
# Run $Do (param($key), returns the prev record or nothing) on every key. One failure never stops the others.
function Invoke-Each($Keys, [scriptblock]$Do) {
  $moved = 0; $failed = @(); $prev = @()
  foreach ($k in $Keys) {
    try { $p = & $Do $k; if ($p) { $prev += $p }; $moved++ } catch { $failed += @{ path = ($k -split "`t")[-1]; reason = $_.Exception.Message } }
  }
  @{ moved = $moved; failed = $failed; prev = $prev }
}
function Write-Each($R) { $R | ConvertTo-Json -Compress -Depth 6 }

# Parsing and "is it gone" checks used by the startup and registry items.
function Get-ExePath([string]$Cmd) {
  if (-not $Cmd) { return }
  $c = [Environment]::ExpandEnvironmentVariables($Cmd.Trim())
  $p = if ($c -match '^"([^"]+)"') { $matches[1] } elseif ($c -match '^(.+?\.(exe|bat|cmd|com|msi|lnk|scr))(\s|$)') { $matches[1] } else { ($c -split '\s+')[0] }
  if ($p -match '^[A-Za-z]:\\') { $p }
}
# $true only when the drive is there and the path is not (a missing drive or network share proves nothing).
function Test-Missing([string]$P) {
  if ($P -notmatch '^[A-Za-z]:\\') { return $false }
  (Test-Path -LiteralPath $P.Substring(0, 3)) -and -not (Test-Path -LiteralPath $P)
}
$SecRe = '(?i)antivirus|anti-virus|defender|firewall|malware|endpoint|norton|mcafee|kaspersky|avast|\bavg\b|\beset\b|bitdefender|sophos|webroot|trend micro|crowdstrike|windows security|securityhealth'
# Windows-critical or security software: never listed, never touched.
function Test-Critical([string]$Path, [string]$Text) {
  ($Path -and ($Path.StartsWith($env:SystemRoot, 'OrdinalIgnoreCase') -or $Path -match '(?i)\\WindowsApps\\|\\Windows Defender\\|\\Windows Security\\')) -or ("$Text $Path" -match $SecRe)
}
function Test-MsExe([string]$P) { $P -and (Test-Path -LiteralPath $P -PathType Leaf) -and ([Diagnostics.FileVersionInfo]::GetVersionInfo($P).CompanyName -like 'Microsoft*') }
function Get-Company([string]$P) { if ($P -and (Test-Path -LiteralPath $P -PathType Leaf)) { [Diagnostics.FileVersionInfo]::GetVersionInfo($P).CompanyName } }
function Get-Short([string]$S) { $S = $S.Trim(); if ($S.Length -gt 90) { $S.Substring(0, 90) + '...' } else { $S } }

# ----- Startup apps: Run keys + Startup folders, on/off through Windows' own StartupApproved (what Task Manager uses) -----
$SaBase = 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved'
$StartupSrc = @{
  HKCU = @{ run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'; sa = "HKCU:\$SaBase\Run"; dir = "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\Startup"; fsa = "HKCU:\$SaBase\StartupFolder" }
  HKLM = @{ run = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run'; sa = "HKLM:\$SaBase\Run"; dir = "$env:ProgramData\Microsoft\Windows\Start Menu\Programs\StartUp"; fsa = "HKLM:\$SaBase\StartupFolder" }
  HKLM32 = @{ run = 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'; sa = "HKLM:\$SaBase\Run32" }
}
# Task Manager's format: 12 bytes, first byte odd = disabled (03 + the time), even = enabled.
function Test-StartupOn([string]$Sa, [string]$Name) { $o = Get-RegVal $Sa $Name; (-not $o) -or (($o.v[0] -band 1) -eq 0) }
function Get-StartupRows {
  foreach ($s in 'HKCU', 'HKLM', 'HKLM32') {
    $src = $StartupSrc[$s]; $k = Get-Item -LiteralPath $src.run -ErrorAction SilentlyContinue
    if ($k) { foreach ($n in $k.GetValueNames()) {
      $cmd = [string]$k.GetValue($n, $null, 'DoNotExpandEnvironmentNames')
      if (-not $n -or (Test-Critical (Get-ExePath $cmd) $n)) { continue }
      @{ key = "run`t$s`t$n"; label = $n; sub = "$s Run $Dot $(Get-Short $cmd)"; state = (Test-StartupOn $src.sa $n) }
    } }
    if ($src.dir -and (Test-Path -LiteralPath $src.dir)) {
      foreach ($f in Get-ChildItem -LiteralPath $src.dir -File -Force | Where-Object { $_.Name -ne 'desktop.ini' }) {
        @{ key = "folder`t$s`t$($f.Name)"; label = $f.BaseName; sub = "$(T 'Dossier D\u00e9marrage' 'Startup folder') ($s)"; state = (Test-StartupOn $src.fsa $f.Name) }
      }
    }
  }
}
# One row on or off. Returns what StartupApproved held before (hex, $null = no value), so "Annuler" restores exactly that.
function Set-StartupKey([string]$Key, [bool]$Enable) {
  $f = $Key -split "`t"; $src = $StartupSrc[$f[1]]; $name = $f[2]
  if (-not $src -or -not $name) { throw 'unknown entry' }
  if ($f[0] -eq 'run') { $sa = $src.sa; $there = [bool](Get-RegVal $src.run $name) }
  elseif ($f[0] -eq 'folder' -and $src.dir) { $sa = $src.fsa; $there = Test-Path -LiteralPath (Join-Path $src.dir $name) }
  if (-not $sa -or -not $there) { throw 'entry not found' }
  $old = Get-RegVal $sa $name
  $oldHex = $null; if ($old) { $oldHex = -join ($old.v | ForEach-Object { '{0:x2}' -f $_ }) }
  $bytes = if (-not $Enable) { [byte[]](@(3, 0, 0, 0) + [BitConverter]::GetBytes([DateTime]::UtcNow.ToFileTimeUtc())) }
    else {
      $p = Get-PrevFor $Key
      if ($p -and $null -eq $p.v) { $null } # StartupApproved had no value: removing it = enabled
      elseif ($p -and "$($p.v)" -match '^[0-9a-f]{24}$') { [byte[]]@([regex]::Matches($p.v, '..') | ForEach-Object { [Convert]::ToByte($_.Value, 16) }) }
      else { [byte[]](2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0) }
    }
  Invoke-Row "$sa  $name = $(if ($Enable) { 'enabled' } else { 'disabled' })" {
    if ($null -eq $bytes) { Remove-ItemProperty -LiteralPath $sa -Name $name -ErrorAction SilentlyContinue }
    else { if (-not (Test-Path -LiteralPath $sa)) { New-Item -Path $sa -Force | Out-Null }; Set-ItemProperty -LiteralPath $sa -Name $name -Value $bytes -Type Binary }
  } $(if ($null -eq $bytes -and $old) { "registry $sa [$name]" })
  @{ key = $Key; v = $oldHex }
}

# ----- Scheduled tasks that run at logon (not Microsoft's) -----
function Get-LogonTasks {
  Get-ScheduledTask | Where-Object {
    $_.TaskPath -notlike '\Microsoft\*' -and @($_.Triggers | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger' })
  } | Where-Object {
    $exe = Get-ExePath ($_.Actions | Select-Object -First 1).Execute
    -not (Test-Critical $exe "$($_.TaskName)") -and -not (Test-MsExe $exe)
  }
}
function Get-TaskRows {
  foreach ($t in Get-LogonTasks) {
    $a = $t.Actions | Select-Object -First 1
    @{ key = "task`t$($t.TaskPath)`t$($t.TaskName)"; label = $t.TaskName; sub = "$($t.TaskPath) $Dot $(Get-Short ($a.Execute))"; state = ($t.State -ne 'Disabled') }
  }
}
function Set-TaskKey([string]$Key, [bool]$Enable) {
  $f = $Key -split "`t"
  $t = Get-LogonTasks | Where-Object { $f[0] -eq 'task' -and $_.TaskPath -eq $f[1] -and $_.TaskName -eq $f[2] } | Select-Object -First 1
  if (-not $t) { throw 'task not found or not eligible' }
  $was = ($t.State -ne 'Disabled')
  Invoke-Row "task $($f[1])$($f[2]) -> $(if ($Enable) { 'enabled' } else { 'disabled' })" {
    if ($Enable) { Enable-ScheduledTask -TaskPath $t.TaskPath -TaskName $t.TaskName | Out-Null } else { Disable-ScheduledTask -TaskPath $t.TaskPath -TaskName $t.TaskName | Out-Null }
  }
  @{ key = $Key; v = $was }
}

# ----- Auto-start services (not Microsoft's, not security software) -----
# A service we set to manual is remembered (name -> old mode) in %APPDATA%\Cleanamax\services-prev.json so it stays in the list and can go back.
$SvcMemo = "$env:APPDATA\Cleanamax\services-prev.json"
$SvcModes = 'auto', 'delayed-auto'
function Get-SvcMemo { $m = @{}; try { $j = Get-Content -Raw -LiteralPath $SvcMemo -ErrorAction Stop | ConvertFrom-Json; foreach ($p in $j.PSObject.Properties) { if ($SvcModes -contains $p.Value) { $m[$p.Name] = $p.Value } } } catch { }; $m }
function Save-SvcMemo($M) { New-Item -ItemType Directory -Force -Path (Split-Path $SvcMemo) | Out-Null; $M | ConvertTo-Json -Compress | Set-Content -LiteralPath $SvcMemo -Encoding UTF8 }
function Test-SvcEligible($S) { $e = Get-ExePath $S.PathName; $e -and -not (Test-Critical $e "$($S.Name) $($S.DisplayName)") -and -not (Test-MsExe $e) }
function Get-SvcMode($S) { if ($S.StartMode -eq 'Auto') { if ($S.DelayedAutoStart) { 'delayed-auto' } else { 'auto' } } else { $S.StartMode.ToLower() } }
# Graphics and audio services: switching them off breaks the driver panel or the sound, so they are not offered.
$DriverSvcRe = '(?i)nvidia|\bamd\b|advanced micro devices|radeon|igfx|intel.*(graphics|display|audio)|realtek|audio|dolby|nahimic|\bdts\b'
function Test-SvcOffered($S) { (Test-SvcEligible $S) -and "$($S.Name) $($S.DisplayName) $($S.PathName) $(Get-Company (Get-ExePath $S.PathName))" -notmatch $DriverSvcRe }
function Get-SvcRows {
  $memo = Get-SvcMemo
  foreach ($s in Get-CimInstance Win32_Service | Where-Object { $_.StartMode -eq 'Auto' -or ($memo.ContainsKey($_.Name) -and $_.StartMode -eq 'Manual') }) {
    # one we already switched off stays listed whatever it is, so it can be switched back on
    if (-not (Test-SvcEligible $s) -or (-not $memo.ContainsKey($s.Name) -and -not (Test-SvcOffered $s))) { continue }
    $co = Get-Company (Get-ExePath $s.PathName)
    @{ key = "svc`t$($s.Name)"; label = $s.DisplayName; sub = "$($s.Name)$(if ($co) { " $Dot $co" })"; state = ($s.StartMode -eq 'Auto') }
  }
}
# Disable = manual start (no auto-start, but anything that needs it can still start it).
function Set-SvcKey([string]$Key, [bool]$Enable) {
  $f = $Key -split "`t"; $name = $f[1]
  $s = Get-CimInstance Win32_Service | Where-Object { $f[0] -eq 'svc' -and $_.Name -eq $name } | Select-Object -First 1
  if (-not $s -or -not (Test-SvcEligible $s) -or (-not $Enable -and -not (Test-SvcOffered $s))) { throw 'service not found or not eligible' }
  $was = Get-SvcMode $s; $memo = Get-SvcMemo
  $mode = if ($Enable) { $p = Get-PrevFor $Key; if ($p -and $SvcModes -contains $p.mode) { $p.mode } elseif ($memo.ContainsKey($name)) { $memo[$name] } else { 'auto' } } else { 'demand' }
  Invoke-Row "service $name start= $mode" {
    & sc.exe config $name start= $mode | Out-Null; if ($LASTEXITCODE -ne 0) { throw "sc config exit $LASTEXITCODE" }
    if ($Enable) { [void]$memo.Remove($name) } elseif ($SvcModes -contains $was) { $memo[$name] = $was }
    Save-SvcMemo $memo
  }
  @{ key = $Key; mode = $was }
}

# ----- Bloatware: curated Appx packages, current user only -----
$Bloat = [ordered]@{
  'Clipchamp.Clipchamp' = 'Clipchamp'; 'Microsoft.BingNews' = 'Microsoft News'; 'Microsoft.BingWeather' = 'Weather'
  'Microsoft.MicrosoftSolitaireCollection' = 'Solitaire Collection'; 'Microsoft.XboxApp' = 'Xbox Console Companion'; 'Microsoft.XboxSpeechToTextOverlay' = 'Xbox speech overlay'
  'Microsoft.People' = 'People'; 'Microsoft.GetHelp' = 'Get Help'; 'Microsoft.Getstarted' = 'Tips'; 'Microsoft.WindowsMaps' = 'Maps'
  'Microsoft.WindowsFeedbackHub' = 'Feedback Hub'; 'MicrosoftTeams' = 'Microsoft Teams (personal)'; 'Microsoft.OutlookForWindows' = 'Outlook (new)'; 'Microsoft.Copilot' = 'Copilot'
}
function Get-BloatPackages { Get-AppxPackage | Where-Object { $Bloat.Contains($_.Name) -and -not $_.IsFramework -and -not $_.NonRemovable } }
$OneDriveSetup = "$env:SystemRoot\SysWOW64\OneDriveSetup.exe", "$env:SystemRoot\System32\OneDriveSetup.exe"
# OneDrive is only offered when none of the user's known folders live inside it (removing it would not move them back).
function Get-OneDriveState {
  $setup = $OneDriveSetup | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
  if (-not $setup -or -not ((Test-Path "$env:LOCALAPPDATA\Microsoft\OneDrive\OneDrive.exe") -or (Test-Path "$env:ProgramFiles\Microsoft OneDrive\OneDrive.exe"))) { return @{ present = $false } }
  $od = $env:OneDrive
  $inside = $od -and @('Desktop', 'MyDocuments', 'MyPictures' | Where-Object { ([Environment]::GetFolderPath($_)) -like "$od\*" })
  @{ present = $true; setup = $setup; blocked = [bool]$inside }
}
function Get-BloatRows {
  $rows = @(foreach ($p in Get-BloatPackages) { @{ key = "appx`t$($p.PackageFullName)"; label = $Bloat[$p.Name]; sub = "$($p.Name) $($p.Version)"; checked = $false } })
  $o = Get-OneDriveState
  if ($o.present -and -not $o.blocked) { $rows += @{ key = "onedrive"; label = 'OneDrive'; sub = T 'Programme Win32, tes fichiers synchronis\u00e9s restent sur le disque' 'Win32 program, your synced files stay on the disk'; checked = $false } }
  $out = @{ rows = @($rows | Sort-Object { $_.label }); count = $rows.Count }
  if ($o.present -and $o.blocked) { $out.note = T 'OneDrive non propos\u00e9 : des dossiers (Bureau, Documents, Images) y sont sauvegard\u00e9s.' 'OneDrive not offered: some folders (Desktop, Documents, Pictures) are backed up there.' }
  $out | ConvertTo-Json -Compress -Depth 5
}
function Remove-BloatKey([string]$Key) {
  $f = $Key -split "`t"
  if ($f[0] -eq 'onedrive') {
    $o = Get-OneDriveState; if (-not $o.present -or $o.blocked) { throw 'OneDrive not eligible' }
    Invoke-Row "OneDrive: $($o.setup) /uninstall" { Get-Process OneDrive -ErrorAction SilentlyContinue | Stop-Process -Force; $p = Start-Process -FilePath $o.setup -ArgumentList '/uninstall' -Wait -PassThru; if ($p.ExitCode -ne 0) { throw "uninstaller exit $($p.ExitCode)" } } "program OneDrive ($($o.setup))"
    return
  }
  $pkg = Get-BloatPackages | Where-Object { $f[0] -eq 'appx' -and $_.PackageFullName -eq $f[1] } | Select-Object -First 1
  if (-not $pkg) { throw 'package not found or not in the list' }
  Invoke-Row "Remove-AppxPackage $($pkg.PackageFullName)" { Remove-AppxPackage -Package $pkg.PackageFullName } "app $($pkg.PackageFullName)"
}

# ----- Registry leftovers (safe version): every key is exported to a .reg before it is removed -----
$RegBackups = "$env:APPDATA\Cleanamax\backups"
$RegRoots = @{ Uninstall = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall', 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
  AppPaths = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\App Paths', 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths'
  Run = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run', 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' }
# What a .reg of ours may touch (also checked before an import, since the backup folder is user-writable and the app runs as admin).
$RegHeadRe = '(?i)^\[HKEY_(LOCAL_MACHINE|CURRENT_USER)\\SOFTWARE\\(WOW6432Node\\)?Microsoft\\Windows\\CurrentVersion\\(Uninstall|App Paths|Run)(\\[^\]]+)?\]$'
function Get-KeyRows([string]$Kind) {
  foreach ($root in $RegRoots[$Kind]) {
    if (-not (Test-Path -LiteralPath $root)) { continue }
    foreach ($k in Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue) {
      $path = "$root\$($k.PSChildName)"
      if ($Kind -eq 'Uninstall') {
        $name = [string]$k.GetValue('DisplayName')
        if (-not $name -or $k.GetValue('SystemComponent') -eq 1 -or $k.GetValue('ParentKeyName')) { continue }
        $loc = ([string]$k.GetValue('InstallLocation')).Trim('"', ' ').TrimEnd('\')
        $exe = Get-ExePath ([string]$k.GetValue('UninstallString'))
        $miss = @(); if ($loc -match '^[A-Za-z]:\\') { $miss += , @($loc, (Test-Missing $loc)) }; if ($exe) { $miss += , @($exe, (Test-Missing $exe)) }
        if ($miss.Count -and -not @($miss | Where-Object { -not $_[1] }) -and -not (Test-Critical $exe $name)) {
          @{ key = "uninstall`t$path"; label = $name; sub = (T 'Introuvable : ' 'Missing: ') + $miss[0][0]; checked = $false }
        }
      } else {
        $exe = Get-ExePath ([string]$k.GetValue(''))
        if ($exe -and (Test-Missing $exe) -and -not (Test-Critical $exe $k.PSChildName)) { @{ key = "apppath`t$path"; label = $k.PSChildName; sub = (T 'Introuvable : ' 'Missing: ') + $exe; checked = $false } }
      }
    }
  }
}
function Get-RunRows {
  foreach ($root in $RegRoots.Run) {
    $k = Get-Item -LiteralPath $root -ErrorAction SilentlyContinue; if (-not $k) { continue }
    foreach ($n in $k.GetValueNames()) {
      $exe = Get-ExePath ([string]$k.GetValue($n, $null, 'DoNotExpandEnvironmentNames'))
      if ($n -and $exe -and (Test-Missing $exe) -and -not (Test-Critical $exe $n)) { @{ key = "runval`t$root`t$n"; label = $n; sub = (T 'Introuvable : ' 'Missing: ') + $exe; checked = $false } }
    }
  }
}
function Get-ShortcutRoots { "$env:APPDATA\Microsoft\Windows\Start Menu", "$env:ProgramData\Microsoft\Windows\Start Menu", [Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('CommonDesktopDirectory') | Select-Object -Unique }
function Get-DeadShortcuts {
  $sh = New-Object -ComObject WScript.Shell
  foreach ($r in Get-ShortcutRoots) {
    if (-not (Test-Path -LiteralPath $r)) { continue }
    $deep = $r -like '*Start Menu'
    foreach ($f in Get-ChildItem -LiteralPath $r -Filter *.lnk -File -Force -Recurse:$deep -ErrorAction SilentlyContinue) {
      $t = $sh.CreateShortcut($f.FullName).TargetPath
      if ($t -and (Test-Missing $t) -and -not (Test-Critical $t $f.BaseName)) { @{ key = $f.FullName; label = $f.BaseName; sub = (T 'Cible introuvable : ' 'Target missing: ') + $t; checked = $false } }
    }
  }
}
function ConvertTo-RegExe([string]$P) { $P -replace '^HKLM:\\', 'HKLM\' -replace '^HKCU:\\', 'HKCU\' }
# apply: export, then remove. Nothing is removed unless its export worked. prev = the backup folder, for undo.
function Remove-RegKeys($Keys) {
  $dir = Join-Path $RegBackups (Get-Date -Format 'yyyy-MM-dd_HHmmss'); $st = @{ n = 0; done = @{} }
  $r = Invoke-Each $Keys {
    param($k)
    $f = $k -split "`t"; $isVal = $f[0] -eq 'runval'
    $path = $f[1]
    $okPath = switch ($f[0]) { 'uninstall' { $path -match '(?i)^HK(LM|CU):\\SOFTWARE\\(WOW6432Node\\)?Microsoft\\Windows\\CurrentVersion\\Uninstall\\[^\\]+$' }
      'apppath' { $path -match '(?i)^HK(LM|CU):\\SOFTWARE\\(WOW6432Node\\)?Microsoft\\Windows\\CurrentVersion\\App Paths\\[^\\]+$' }
      'runval' { $RegRoots.Run -contains $path -and $f[2] } default { $false } }
    if (-not $okPath) { throw 'key not allowed' }
    if (-not $isVal -and -not (Test-Path -LiteralPath $path)) { throw 'key already gone' }
    if ($isVal -and -not (Get-RegVal $path $f[2])) { throw 'value already gone' }
    if (-not $st.done[$path]) {
      $st.n++; $file = Join-Path $dir ('{0:000}-{1}.reg' -f $st.n, (($path -replace '[^A-Za-z0-9._-]', '_') -replace '_+', '_'))
      Invoke-Row "reg export $path -> $file" {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        reg export (ConvertTo-RegExe $path) $file /y | Out-Null; if ($LASTEXITCODE -ne 0) { throw "reg export exit $LASTEXITCODE" }
      }
      $st.done[$path] = $true
    }
    Invoke-Row "remove $path $(if ($isVal) { $f[2] })" { if ($isVal) { Remove-ItemProperty -LiteralPath $path -Name $f[2] } else { Remove-Item -LiteralPath $path -Recurse -Force } } "registry $path$(if ($isVal) { " [$($f[2])]" }) (backup in $dir)"
  }
  $r.prev = @{ dir = $dir }
  $r
}
function Remove-RegPicked { Write-Each (Remove-RegKeys (Get-PickedKeys)) }
# undo: re-import the .reg files of one backup folder (only those that touch Uninstall / App Paths / Run).
function Restore-RegBackup([string]$Dir) {
  $root = [IO.Path]::GetFullPath($RegBackups) + '\'; $d = [IO.Path]::GetFullPath($Dir) + '\'
  if (-not $d.StartsWith($root, 'OrdinalIgnoreCase') -or -not (Test-Path -LiteralPath $d)) { [Console]::Error.WriteLine("no backup folder: $Dir"); exit 1 }
  $moved = 0; $failed = @()
  foreach ($f in Get-ChildItem -LiteralPath $d -Filter *.reg -File) {
    try {
      $bad = @(Get-Content -LiteralPath $f.FullName -Encoding Unicode | Where-Object { $_ -match '^\[' -and $_ -notmatch $RegHeadRe })
      if ($bad) { throw 'unexpected key in the file' }
      Invoke-Row "reg import $($f.FullName)" { reg import $f.FullName | Out-Null; if ($LASTEXITCODE -ne 0) { throw "reg import exit $LASTEXITCODE" } }
      $moved++
    } catch { $failed += @{ path = $f.Name; reason = $_.Exception.Message } }
  }
  $global:LASTEXITCODE = 0
  Write-Each @{ moved = $moved; failed = $failed }
}
function Remove-ShortcutsPicked {
  $roots = @(Get-ShortcutRoots)
  Write-Each (Invoke-Each (Get-PickedKeys) {
    param($k)
    if ($k -notlike '*.lnk' -or -not @($roots | Where-Object { $k.StartsWith($_ + '\', 'OrdinalIgnoreCase') })) { throw 'not a shortcut of the Start menu or Desktop' }
    Invoke-Row "Recycle Bin: $k" { Remove-ToBin $k }
  })
}

# ---------- Connection, health, repair, home ----------
function Write-Json($O) { $O | ConvertTo-Json -Compress -Depth 6 }
function Test-Admin { ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
function Test-Ip4([string]$S) { $ip = $null; [ipaddress]::TryParse($S, [ref]$ip) -and $ip.AddressFamily -eq 'InterNetwork' }
# Check/list detect output. $Ok = $null: neutral colour.
function Write-Info([string]$Text, $Ok, $Note, $Rows) {
  $o = @{ text = $Text }
  if ($null -ne $Ok) { $o.ok = [bool]$Ok }
  if ($Note) { $o.note = $Note }
  if ($null -ne $Rows) { $o.rows = @($Rows) }
  Write-Json $o
}
function Write-Hidden { '{"hidden":true}' }

# ----- DNS -----
# ips = primary + secondary of the provider (what "use the fastest" sets); bench = how many of them are timed; auto = may be picked automatically
# (AdGuard filters sites, so it is only timed).
$DnsProv = @(
  @{ n = 'Cloudflare'; ips = @('1.1.1.1', '1.0.0.1'); bench = 2; auto = $true },
  @{ n = 'Google'; ips = @('8.8.8.8', '8.8.4.4'); bench = 2; auto = $true },
  @{ n = 'Quad9'; ips = @('9.9.9.9', '149.112.112.112'); bench = 1; auto = $true },
  @{ n = 'AdGuard'; ips = @('94.140.14.14', '94.140.15.15'); bench = 1; auto = $false }
)
# Physical adapters that are up and have an IPv4 default gateway (the "active" ones).
function Get-Nics {
  $phys = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' } | ForEach-Object { $_.ifIndex })
  @(Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object { $_.IPv4DefaultGateway -and ($phys -contains $_.InterfaceIndex) })
}
function Get-NicDns($Nic) { @(Get-DnsClientServerAddress -InterfaceIndex $Nic.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object { $_.ServerAddresses }) }
# Servers set by hand on the adapter (empty = automatic, from the router).
function Get-NicStatic($Nic) {
  $v = (Get-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$($Nic.NetAdapter.InterfaceGuid)" -ErrorAction SilentlyContinue).NameServer
  @($v -split '[,\s]+' | Where-Object { $_ })
}

# The servers to time: the providers, the router (each adapter's gateway) and whatever the adapters use now ($Used = one list of addresses per adapter).
# Returns hashtables {label, ip, prov, auto, primary (the provider's first address), router, used}.
function Get-DnsTargets($Gateways, $Used) {
  $t = @()
  foreach ($p in $DnsProv) { for ($k = 0; $k -lt $p.bench; $k++) { $t += @{ label = "$($p.n) $($p.ips[$k])"; ip = $p.ips[$k]; prov = $p.n; auto = $p.auto; primary = ($k -eq 0) } } }
  foreach ($ip in @($Gateways) + @($Used | ForEach-Object { $_ })) {
    if ((Test-Ip4 $ip) -and -not ($t | Where-Object { $_.ip -eq $ip })) { $t += @{ label = (T 'Autre ' 'Other ') + $ip; ip = $ip; prov = ''; auto = $false; primary = $false } }
  }
  foreach ($x in $t) {
    $x.router = @($Gateways) -contains $x.ip
    if ($x.router) { $x.label = (T 'Ta box ' 'Your router ') + $x.ip }
    $x.used = $false; $main = $false
    foreach ($list in $Used) { if (@($list) -contains $x.ip) { $x.used = $true; if (@($list)[0] -eq $x.ip) { $main = $true } } }
    if ($x.used) { $x.label += if ($main) { T ' (utilis\u00e9)' ' (in use)' } else { T ' (utilis\u00e9, secours)' ' (in use, backup)' } }
  }
  $t
}
# The median, not the average: one answer arriving after 1500 ms must not decide.
function Get-Median([double[]]$V) { $s = @($V | Sort-Object); $m = [int][math]::Floor($s.Count / 2); if ($s.Count % 2) { $s[$m] } else { ($s[$m - 1] + $s[$m]) / 2 } }
function Set-DnsVerdicts($T) {
  $best = $T | Where-Object { $_.n -ge 8 } | ForEach-Object { $_.med } | Sort-Object | Select-Object -First 1
  foreach ($x in $T) {
    $x.verdict = if ($x.n -lt 8) { T 'Bloqu\u00e9' 'Blocked' } elseif ($x.med -le $best) { T 'Le plus rapide' 'Fastest' } elseif ($x.med -gt [math]::Max(2 * $best, $best + 30)) { T 'Lent ici' 'Slow here' } else { 'Stable' }
  }
}
# Times every server (3 rounds x 5 domains, one background job per server so a blocked one cannot hold the others, 20 s at most).
# Returns the targets with n (answers of 15), med, min, max, verdict.
function Get-DnsBench {
  $nics = @(Get-Nics)
  $t = @(Get-DnsTargets @($nics | ForEach-Object { $_.IPv4DefaultGateway.NextHop }) @($nics | ForEach-Object { , @(Get-NicDns $_) }))
  $doms = 'google.com', 'wikipedia.org', 'amazon.com', 'github.com', 'microsoft.com'
  $jobs = @{}
  foreach ($x in $t) {
    $jobs[$x.ip] = Start-Job -ArgumentList $x.ip, $doms -ScriptBlock { param($ip, $doms)
      foreach ($r in 1..3) { foreach ($d in $doms) {
        $sw = [Diagnostics.Stopwatch]::StartNew(); $ok = $true
        try { Resolve-DnsName $d -Server $ip -Type A -DnsOnly -NoHostsFile -ErrorAction Stop | Out-Null } catch { $ok = $false }
        if ($ok) { [double]$sw.Elapsed.TotalMilliseconds } else { [double]-1 }
      } } }
  }
  Wait-Job @($jobs.Values) -Timeout 20 | Out-Null
  foreach ($x in $t) {
    $j = $jobs[$x.ip]
    $ok = @(Receive-Job $j -ErrorAction SilentlyContinue | Where-Object { $_ -ge 0 }) # a job still running gives what it measured so far
    Stop-Job $j; Remove-Job $j -Force
    $x.n = $ok.Count
    if ($ok.Count) { $m = $ok | Measure-Object -Minimum -Maximum; $x.med = Get-Median $ok; $x.min = $m.Minimum; $x.max = $m.Maximum }
  }
  Set-DnsVerdicts $t
  $t
}
# dns-benchmark detect (list, read-only).
function Write-DnsBench {
  $rows = @(Get-DnsBench | ForEach-Object {
    $v = if ($_.n -ge 1) { '{0:N0} ms ({1:N0}-{2:N0})' -f $_.med, $_.min, $_.max } else { '-' }
    if ($_.n -lt 15) { $v += " $Dot " + ((T '{0} r\u00e9ponses sur 15' '{0} answers out of 15') -f $_.n) }
    @{ label = $_.label; value = "$v $Dot $($_.verdict)"; ok = $(if ($_.verdict -in 'Stable', 'Fastest', 'Le plus rapide') { $true } else { $false }) }
  })
  Write-Info (T 'Temps m\u00e9dian sur 15 requ\u00eates par serveur' 'Median time over 15 queries per server') $null $null $rows
}
# What "use the fastest" should do, by the same median: set a provider's pair ('set'), go back to the router ('auto') or leave things as they are ('keep').
# The router and the DNS in use compete too, and win a tie: never switch to something slower.
function Select-Dns($Bench) {
  $c = @($Bench | Where-Object { $_.n -ge 12 -and ($_.router -or $_.used -or ($_.auto -and $_.primary)) })
  if (-not $c) { return }
  $best = $c | Sort-Object { $_.med }, { if ($_.router) { 0 } elseif ($_.used) { 1 } else { 2 } } | Select-Object -First 1
  $other = $c | Where-Object { $_.auto -and $_.primary -and $_.ip -ne $best.ip } | Sort-Object { $_.med } | Select-Object -First 1
  @{ best = $best; other = $other; action = $(if ($best.router) { 'auto' } elseif ($best.auto) { 'set' } else { 'keep' }) }
}

# doh-check detect: is the DNS the PC uses registered for encryption in Windows, and can Cloudflare's DoH be reached.
function Get-DohCheck {
  $doh = @(Get-DnsClientDohServerAddress -ErrorAction SilentlyContinue | ForEach-Object { $_.ServerAddress })
  $used = $false
  foreach ($n in Get-Nics) { foreach ($ip in Get-NicDns $n) { if ($doh -contains $ip) { $used = $true } } }
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  $sw = [Diagnostics.Stopwatch]::StartNew()
  try {
    $r = Invoke-RestMethod 'https://cloudflare-dns.com/dns-query?name=example.com&type=A' -Headers @{ accept = 'application/dns-json' } -TimeoutSec 8
    $reach = if ($r.Status -eq 0 -and $r.Answer) { (T 'DoH Cloudflare joignable ({0:N0} ms)' 'Cloudflare DoH reachable ({0:N0} ms)') -f $sw.Elapsed.TotalMilliseconds } else { T 'DoH Cloudflare : r\u00e9ponse vide' 'Cloudflare DoH: empty answer' }
  } catch { $reach = T 'DoH Cloudflare injoignable (bloqu\u00e9 ici ?)' 'Cloudflare DoH unreachable (blocked here?)' }
  Write-Info $(if ($used) { T 'Chiffr\u00e9' 'Encrypted' } else { T 'Non chiffr\u00e9' 'Not encrypted' }) $used $reach
}

# dns-fastest detect: on = every active adapter uses servers set by hand that all belong to Cloudflare / Google / Quad9.
function Get-FastestState {
  $nics = @(Get-Nics); if (-not $nics) { return (Write-Hidden) }
  $mine = @($DnsProv | Where-Object { $_.auto } | ForEach-Object { $_.ips })
  $on = $true; $txt = @()
  foreach ($n in $nics) {
    $s = @(Get-NicStatic $n)
    $txt += "$($n.InterfaceAlias): $((Get-NicDns $n) -join ', ') ($(if ($s) { T 'fixe' 'set by hand' } else { T 'automatique, via la box' 'automatic, from the router' }))"
    if (-not $s -or @($s | Where-Object { $mine -notcontains $_ }).Count) { $on = $false }
  }
  Write-Json @{ state = $on; note = (T 'DNS actuel : ' 'Current DNS: ') + ($txt -join " $Dot ") }
}
# dns-fastest apply: time the servers, then do what Select-Dns says on every active adapter (IPv4). prev = what each adapter had.
function Set-FastestDns {
  $nics = @(Get-Nics); if (-not $nics) { [Console]::Error.WriteLine('no active adapter'); exit 1 }
  $pick = Select-Dns (Get-DnsBench)
  if (-not $pick) { [Console]::Error.WriteLine('no DNS answered well enough'); exit 1 }
  $b = $pick.best
  $pair = if ($pick.action -eq 'set') { ($DnsProv | Where-Object { $_.n -eq $b.prov }).ips }
  $prev = @()
  foreach ($n in $nics) {
    $had = @(Get-NicStatic $n)
    $change = ($pick.action -eq 'set' -and ($had -join ',') -ne ($pair -join ',')) -or ($pick.action -eq 'auto' -and ($had -or @(Get-NicDns $n) -notcontains $b.ip))
    if (-not $change) { continue }
    $prev += @{ guid = [string]$n.NetAdapter.InterfaceGuid; alias = $n.InterfaceAlias; servers = $had }
    if ($pick.action -eq 'set') { Invoke-Change "DNS of $($n.InterfaceAlias): $($pair -join ', ')" { Set-DnsClientServerAddress -InterfaceIndex $n.InterfaceIndex -ServerAddresses $pair -ErrorAction Stop } }
    else {
      Invoke-Change "DNS of $($n.InterfaceAlias): automatic (router)" {
        Set-DnsClientServerAddress -InterfaceIndex $n.InterfaceIndex -ResetServerAddresses -ErrorAction Stop
        if (@(Get-NicDns $n) -notcontains $b.ip) { Set-DnsClientServerAddress -InterfaceIndex $n.InterfaceIndex -ServerAddresses $b.ip -ErrorAction Stop } # the router hands out other servers
      }
    }
  }
  Invoke-Change 'flush DNS cache' { Clear-DnsClientCache }
  $vs = if ($pick.other) { (T ', contre {0:N0} ms pour {1}' ', against {0:N0} ms for {1}') -f $pick.other.med, $pick.other.prov } else { '' }
  $note = switch ($pick.action) {
    'set' { (T '{0} est le plus rapide ici ({1:N0} ms).' '{0} is the fastest here ({1:N0} ms).') -f $b.prov, $b.med }
    'auto' { (T 'Ta box est la plus rapide ici ({0:N0} ms{1}) : DNS automatique, via la box.' 'Your router is the fastest here ({0:N0} ms{1}): automatic DNS, from the router.') -f $b.med, $vs }
    'keep' { (T 'Ton DNS actuel {0} est le plus rapide ({1:N0} ms{2}) : rien n''a \u00e9t\u00e9 chang\u00e9.' 'Your current DNS {0} is the fastest ({1:N0} ms{2}): nothing was changed.') -f $b.ip, $b.med, $vs }
  }
  # nothing changed: no journal entry, so "Annuler" keeps pointing at the last real change
  if (-not $prev) { return (Write-Json @{ unchanged = $true; note = $note }) }
  Write-Json @{ prev = $prev; note = $note }
}
# undo: back to what each adapter had (empty list = automatic). Only physical adapters, only valid IPv4 addresses (the journal is user-writable).
# Without a journal entry: automatic on every active adapter.
function Restore-Dns {
  $todo = @()
  if ($Prev -and $Prev.prev) {
    $phys = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue)
    foreach ($e in @($Prev.prev)) {
      $a = $phys | Where-Object { [string]$_.InterfaceGuid -eq [string]$e.guid } | Select-Object -First 1
      if ($a) { $todo += @{ idx = $a.ifIndex; servers = @(@($e.servers) | Where-Object { Test-Ip4 $_ }) } }
    }
  } else { foreach ($n in Get-Nics) { $todo += @{ idx = $n.InterfaceIndex; servers = @() } } }
  foreach ($t in $todo) {
    Invoke-Change "DNS of adapter $($t.idx): $(if ($t.servers.Count) { $t.servers -join ', ' } else { 'automatic' })" {
      if ($t.servers.Count) { Set-DnsClientServerAddress -InterfaceIndex $t.idx -ServerAddresses $t.servers -ErrorAction Stop } else { Set-DnsClientServerAddress -InterfaceIndex $t.idx -ResetServerAddresses -ErrorAction Stop }
    }
  }
  Invoke-Change 'flush DNS cache' { Clear-DnsClientCache }
}

# ----- Network repair, ping and speed -----
function Repair-Network {
  foreach ($c in @(@('ipconfig', '/flushdns'), @('netsh', 'winsock', 'reset'), @('netsh', 'int', 'ip', 'reset'))) {
    Invoke-Change ($c -join ' ') { & $c[0] $c[1..($c.Count - 1)] | Out-Null; if ($LASTEXITCODE -ne 0) { throw "exit $LASTEXITCODE" } }
  }
  Write-Json @{ note = T 'R\u00e9seau r\u00e9initialis\u00e9 : red\u00e9marre pour finir.' 'Network reset: restart to finish.' }
}
function Get-PingStat([string]$Ip) {
  $r = @(Test-Connection -ComputerName $Ip -Count 6 -ErrorAction SilentlyContinue | ForEach-Object { [double]$_.ResponseTime })
  if (-not $r) { return (T 'pas de r\u00e9ponse' 'no answer') }
  $j = 0; if ($r.Count -gt 1) { $d = @(); for ($i = 1; $i -lt $r.Count; $i++) { $d += [math]::Abs($r[$i] - $r[$i - 1]) }; $j = ($d | Measure-Object -Average).Average }
  '{0:N0} ms ({1} {2:N0} ms, {3:N0} % {4})' -f ($r | Measure-Object -Average).Average, (T 'gigue' 'jitter'), $j, (100 * (6 - $r.Count) / 6), (T 'perdus' 'lost')
}
# Download speed from Cloudflare's speed endpoint (fixed URL), 12 s at most.
function Get-DownSpeed {
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  try {
    $rq = [Net.HttpWebRequest]::Create('https://speed.cloudflare.com/__down?bytes=25000000'); $rq.Timeout = 10000; $rq.UserAgent = 'Cleanamax'
    $sw = [Diagnostics.Stopwatch]::StartNew(); $rs = $rq.GetResponse(); $st = $rs.GetResponseStream()
    $buf = New-Object byte[] 65536; $tot = 0
    while ($sw.Elapsed.TotalSeconds -lt 12 -and ($n = $st.Read($buf, 0, $buf.Length)) -gt 0) { $tot += $n }
    $rs.Close()
    '{0:N0} Mbit/s' -f ($tot * 8 / 1e6 / $sw.Elapsed.TotalSeconds)
  } catch { T '\u00e9chec' 'failed' }
}
function Invoke-SpeedTest {
  $gw = (Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Sort-Object RouteMetric | Select-Object -First 1).NextHop
  $parts = @("Internet (1.1.1.1) : $(Get-PingStat '1.1.1.1')")
  if ($gw) { $parts += (T 'Box' 'Router') + " ($gw) : $(Get-PingStat $gw)" }
  $parts += (T 'D\u00e9bit : ' 'Download: ') + (Get-DownSpeed)
  Write-Json @{ note = $parts -join " $Dot " }
}

# ----- Network card power saving (the "allow the computer to turn off this device" box = PnPCapabilities bit 0x10) -----
function Get-NicKeys {
  $g = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.InterfaceGuid })
  @(Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}' -ErrorAction SilentlyContinue |
    Where-Object { $g -contains [string](Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction SilentlyContinue).NetCfgInstanceId } | ForEach-Object { $_.PSPath -replace '^.*::HKEY_LOCAL_MACHINE', 'HKLM:' })
}
function Get-NicPm { foreach ($k in Get-NicKeys) { $o = Get-RegVal $k 'PnPCapabilities'; [pscustomobject]@{ Key = $k; Val = $(if ($o) { [int]$o.v } else { 0 }) } } }
# Regs of every adapter with the bit set ($Off) or cleared (the fallback of undo: Windows' default is "allowed").
function Get-NicRegs([bool]$Off) {
  foreach ($p in Get-NicPm) {
    $v = if ($Off) { $p.Val -bor 0x18 } else { $p.Val -band (-bnot 0x18) }
    , @($p.Key, 'PnPCapabilities', $(if ($v -eq 0) { $null } else { $v }), 'DWord')
  }
}
function Get-NicPmState {
  $p = @(Get-NicPm); if (-not $p) { return (Write-Hidden) }
  Write-Json @{ state = (@($p | Where-Object { ($_.Val -band 0x10) -eq 0 }).Count -eq 0) }
}

# ----- Health -----
function Get-DiskHealth {
  $rows = @(); $bad = $false
  foreach ($d in Get-PhysicalDisk -ErrorAction SilentlyContinue) {
    $c = $d | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue
    $type = if ($d.MediaType -in 'SSD', 'HDD') { $d.MediaType } else { [string]$d.BusType }
    $ok = ($d.HealthStatus -eq 'Healthy')
    $v = @(switch ([string]$d.HealthStatus) { 'Healthy' { T 'Sain' 'Healthy' } 'Warning' { T '\u00c0 surveiller' 'Warning' } default { T 'Mauvais \u00e9tat' 'Unhealthy' } })
    if ($c -and $null -ne $c.Wear) { $v += (T 'usure {0} %' '{0}% worn') -f $c.Wear; if ($c.Wear -ge 80) { $ok = $false } }
    if ($c -and $null -ne $c.Temperature -and $c.Temperature -gt 0) { $v += "$($c.Temperature) $([char]0xB0)C"; if ($c.Temperature -ge 70) { $ok = $false } }
    if ($c -and $null -ne $c.PowerOnHours) { $v += '{0:N0} h' -f $c.PowerOnHours }
    if (-not $ok) { $bad = $true }
    $rows += @{ label = "$($d.FriendlyName) ($type, $([math]::Round($d.Size / 1e9)) $(T 'Go' 'GB'))"; value = $v -join " $Dot "; ok = $ok }
  }
  if (-not $rows) { return (Write-Hidden) }
  Write-Info $(if ($bad) { T '\u00c0 surveiller' 'Needs a look' } else { T 'Tout est sain' 'All healthy' }) (-not $bad) $null $rows
}
function Get-BatteryWear {
  if (-not (Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue)) { return (Write-Hidden) }
  $f = Join-Path $env:TEMP "cleanamax-battery-$PID.xml"
  try {
    powercfg /batteryreport /xml /output $f | Out-Null
    $b = @(([xml](Get-Content -LiteralPath $f -Raw)).BatteryReport.Batteries.Battery)[0]
  } catch { return (Write-Hidden) } finally { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
  $d = [double]$b.DesignCapacity; $full = [double]$b.FullChargeCapacity
  if ($d -le 0 -or $full -le 0) { return (Write-Hidden) }
  $w = [math]::Max(0, [math]::Round(100 - 100 * $full / $d))
  Write-Info ((T 'Usure {0} % ({1:N0} / {2:N0} mWh)' '{0}% worn ({1:N0} / {2:N0} mWh)') -f $w, $full, $d) ($w -lt 30)
}
function Get-NvSmi { $c = Get-Command nvidia-smi -ErrorAction SilentlyContinue; if ($c) { $c.Source } }
function Get-Temps {
  $parts = @(); $ok = $true
  # Motherboard thermal zone: many PCs report nothing or a fixed fake value, so only a plausible reading is shown.
  $z = @(Get-CimInstance -Namespace root/wmi -ClassName MSAcpi_ThermalZoneTemperature -ErrorAction SilentlyContinue | ForEach-Object { [math]::Round($_.CurrentTemperature / 10 - 273.15) } | Where-Object { $_ -ge 20 -and $_ -le 110 } | Select-Object -Unique)
  if ($z.Count -gt 1 -or ($z.Count -eq 1 -and $z[0] -ne 27 -and $z[0] -ne 28)) { $parts += "$(T 'Carte m\u00e8re' 'Motherboard') $(($z | Measure-Object -Maximum).Maximum) $([char]0xB0)C"; if (($z | Measure-Object -Maximum).Maximum -ge 85) { $ok = $false } }
  $nv = Get-NvSmi
  if ($nv) {
    $l = @(& $nv '--query-gpu=temperature.gpu,clocks_throttle_reasons.hw_thermal_slowdown,clocks_throttle_reasons.sw_thermal_slowdown' '--format=csv,noheader,nounits' 2>$null)[0]
    $f = @("$l" -split ',\s*'); $t = 0.0
    if ($f.Count -ge 3 -and [double]::TryParse($f[0], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$t)) {
      $hot = ($f[1] -eq 'Active' -or $f[2] -eq 'Active')
      $parts += "GPU $([math]::Round($t)) $([char]0xB0)C" + $(if ($hot) { ' ' + (T '(bridage thermique)' '(thermal throttling)') } else { '' })
      if ($hot -or $t -ge 85) { $ok = $false }
    }
  }
  if (-not $parts) { return (Write-Hidden) }
  Write-Info ($parts -join " $Dot ") $ok
}
function Get-DevicesInError {
  $rows = @(Get-CimInstance Win32_PnPEntity -Filter 'ConfigManagerErrorCode <> 0' -ErrorAction SilentlyContinue | ForEach-Object { @{ label = [string]$_.Name; value = (T 'Code {0}' 'Code {0}') -f $_.ConfigManagerErrorCode; ok = $false } })
  Write-Info $(if ($rows) { (T '{0} en erreur' '{0} in error') -f $rows.Count } else { T 'Aucun probl\u00e8me' 'No problem' }) (-not $rows) $null $rows
}
function Get-RebarState {
  $nv = Get-NvSmi; if (-not $nv) { return (Write-Hidden) }
  $out = (& $nv -q -d MEMORY 2>$null | Out-String)
  if ($out -notmatch '(?s)BAR1 Memory Usage\s*Total\s*:\s*(\d+)\s*MiB') { return (Write-Hidden) }
  $mib = [int]$matches[1] # 256 MiB = the old small window; anything bigger means Resizable BAR is on
  if ($mib -gt 256) { Write-Info (T 'Activ\u00e9' 'On') $true }
  else { Write-Info (T 'D\u00e9sactiv\u00e9' 'Off') $false (T 'Dans le BIOS : active Above 4G Decoding puis Resizable BAR (Re-Size BAR Support).' 'In the BIOS: turn on Above 4G Decoding, then Resizable BAR (Re-Size BAR Support).') }
}
function Get-RamSpeed {
  $m = Get-CimInstance Win32_PhysicalMemory | Select-Object -First 1
  $ok = ($m.ConfiguredClockSpeed -ge $m.Speed)
  Write-Info ('{0} / {1} MT/s' -f $m.ConfiguredClockSpeed, $m.Speed) $ok $(if (-not $ok) { T 'Dans le BIOS : active XMP (Intel) ou EXPO (AMD) pour atteindre la vitesse annonc\u00e9e.' 'In the BIOS: turn on XMP (Intel) or EXPO (AMD) to reach the rated speed.' })
}
function Get-HddSystem {
  $l = $env:SystemDrive.Substring(0, 1)
  $m = try { (Get-Partition -DriveLetter $l -ErrorAction Stop | Get-Disk | Get-PhysicalDisk -ErrorAction Stop).MediaType } catch { $null }
  if ($m -ne 'HDD') { return (Write-Hidden) }
  Write-Info (T 'Oui : Windows est sur un disque dur' 'Yes: Windows is on a hard disk') $false
}

# Devices Windows still remembers but that are not plugged in. Only plain hardware classes, never software/root devices.
$InactiveClasses = 'USB', 'WPD', 'DiskDrive', 'HIDClass', 'Net', 'Monitor', 'MEDIA', 'Bluetooth', 'CDROM', 'Keyboard', 'Mouse', 'Image', 'Ports'
function Test-InactiveOk($D) { $D -and -not $D.Present -and ($InactiveClasses -contains $D.Class) -and $D.InstanceId -notlike 'ROOT\*' }
function Get-InactiveRows {
  $rows = @(Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object { Test-InactiveOk $_ } | Sort-Object Class, FriendlyName | Select-Object -First 300 | ForEach-Object {
    @{ key = [string]$_.InstanceId; label = $(if ($_.FriendlyName) { [string]$_.FriendlyName } else { [string]$_.InstanceId }); sub = "$($_.Class) $Dot $($_.InstanceId)"; checked = $false } })
  Write-ListRows $rows
}
function Remove-InactivePicked {
  Write-Each (Invoke-Each (Get-PickedKeys) { param($k)
    $d = Get-PnpDevice -InstanceId $k -ErrorAction SilentlyContinue
    if (-not (Test-InactiveOk $d)) { throw (T 'plus inactif ou pas dans la liste s\u00fbre' 'no longer inactive, or not in the safe list') }
    Invoke-Row "pnputil /remove-device $k" { $o = & pnputil.exe /remove-device $k 2>&1 | Out-String; if ($LASTEXITCODE -ne 0) { throw $o.Trim() } } "device $($d.FriendlyName) [$k]"
  })
}

# Measures with a baseline: the first value is kept in %APPDATA%\Cleanamax\baseline.json, later runs show the gap.
# $Neutral: a value that moves with the apps that are open is never shown as a problem.
function Write-Measure([string]$Key, [double]$Now, [string]$Unit, [int]$Dec, [switch]$Neutral) {
  $file = "$env:APPDATA\Cleanamax\baseline.json"
  $b = @{}
  try { foreach ($p in (Get-Content -Raw -LiteralPath $file -ErrorAction Stop | ConvertFrom-Json).PSObject.Properties) { $b[$p.Name] = $p.Value } } catch { }
  $o = @{ text = "{0} {1}" -f [math]::Round($Now, $Dec), $Unit }
  if ($b.ContainsKey($Key)) {
    $v = [double]$b[$Key].v; $d = $Now - $v
    $o.note = (T 'Au d\u00e9part : {0} {1} (le {2}) {3} \u00e9cart {4}{5}' 'At the start: {0} {1} ({2}) {3} change {4}{5}') -f [math]::Round($v, $Dec), $Unit, $b[$Key].d, $Dot, $(if ($d -gt 0) { '+' } else { '' }), [math]::Round($d, $Dec)
    if (-not $Neutral) { $o.ok = ($Now -le $v * 1.1) }
  } else {
    $b[$Key] = @{ v = $Now; d = (Get-Date -Format 'yyyy-MM-dd') }
    New-Item -ItemType Directory -Force -Path (Split-Path $file) | Out-Null
    $b | ConvertTo-Json -Compress -Depth 3 | Set-Content -LiteralPath $file -Encoding UTF8
    $o.note = T 'Mesure de d\u00e9part enregistr\u00e9e : elle servira de comparaison.' 'Starting value saved: it will be the comparison.'
  }
  Write-Json $o
}
function Get-BootMeasure {
  $e = Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-Diagnostics-Performance/Operational'; Id = 100 } -MaxEvents 1 -ErrorAction SilentlyContinue
  if (-not $e) { return (Write-Hidden) }
  $ms = ([xml]$e.ToXml()).Event.EventData.Data | Where-Object { $_.Name -eq 'BootTime' } | ForEach-Object { $_.'#text' }
  if (-not $ms) { return (Write-Hidden) }
  Write-Measure 'boot' ([double]$ms / 1000) 's' 1
}
function Get-RamMeasure {
  $o = Get-CimInstance Win32_OperatingSystem
  Write-Measure 'ram' (($o.TotalVisibleMemorySize - $o.FreePhysicalMemory) / 1MB) (T 'Go' 'GB') 1 -Neutral
}
function Get-TimerMeasure { Use-Cm; Write-Measure 'timer' (([Hw]::Timer())[2] / 10000) 'ms' 2 -Neutral }

# ----- Repair -----
# Run a native tool, print {note} = the last lines it wrote. $Utf16: sfc writes UTF-16. $Strict: a non-zero exit (except 3010 = restart needed) fails.
function Invoke-Tool([string]$Exe, [string[]]$A, [switch]$Utf16, [switch]$Strict) {
  if (-not $DryRun -and -not (Test-Admin)) { [Console]::Error.WriteLine('needs administrator'); exit 1 }
  $script:ToolNote = ''
  Invoke-Change "$Exe $($A -join ' ')" {
    $old = [Console]::OutputEncoding
    if ($Utf16) { [Console]::OutputEncoding = [Text.Encoding]::Unicode }
    $o = (& $Exe @A 2>&1 | Out-String) -replace "`0", ''
    $script:ToolCode = $LASTEXITCODE
    [Console]::OutputEncoding = $old
    $script:ToolNote = (@($o -split '[\r\n]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch '^\[?[=\s]*[\d.]+%' }) | Select-Object -Last 3) -join ' '
    if ($Strict -and $script:ToolCode -notin 0, 3010) { throw "exit $($script:ToolCode) $($script:ToolNote)" }
  }
  Write-Json @{ note = $(if ($DryRun) { '(dry run)' } else { $script:ToolNote }) }
}

# winget: the upgrades available, parsed with the column starts of the header line (works in any language).
function Get-WingetRows {
  if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { return $null }
  # Never accepts anything here: an analysis must not agree to terms for the user. If winget asks, the UI offers a button.
  $lines = @(winget upgrade --disable-interactivity 2>&1 | Out-String -Stream | ForEach-Object { ($_ -split "`r")[-1] })
  $code = $LASTEXITCODE; $global:LASTEXITCODE = 0
  $script:WingetAsks = ($code -eq -1978335162) -or ($code -ne 0 -and ($lines -join ' ') -match 'accept-source-agreements') # 0x8A150046: source agreements not accepted
  if ($script:WingetAsks) { return @() }
  if (-not $lines.Count) { return @() }
  $dash = 0..($lines.Count - 1) | Where-Object { $lines[$_] -match '^-{5,}\s*$' } | Select-Object -First 1
  if ($null -eq $dash -or $dash -lt 1) { return @() }
  $cols = @([regex]::Matches($lines[$dash - 1], '\S+') | ForEach-Object { $_.Index })
  if ($cols.Count -lt 4 -or $dash + 1 -ge $lines.Count) { return @() }
  $cell = { param($l, $n) $a = $cols[$n]; $b = if ($n + 1 -lt $cols.Count) { $cols[$n + 1] } else { $l.Length }; if ($l.Length -le $a) { '' } else { $l.Substring($a, [math]::Min($b, $l.Length) - $a).Trim() } }
  $rows = @()
  foreach ($l in $lines[($dash + 1)..($lines.Count - 1)]) {
    if (-not $l.Trim()) { break }
    $id = & $cell $l 1
    if ($id -notmatch '^[A-Za-z0-9][A-Za-z0-9._+-]*$') { continue } # footer lines
    $src = if ($cols.Count -ge 5) { & $cell $l 4 } else { '' }
    $rows += @{ key = "$id`t$src"; label = (& $cell $l 0); sub = "$(& $cell $l 2) -> $(& $cell $l 3) $Dot $id"; checked = $false }
  }
  $rows
}
function Write-WingetRows {
  if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { return (Write-Hidden) }
  $r = @(Get-WingetRows)
  if ($script:WingetAsks) { return (Write-Json @{ rows = @(); accept = 'winget-accept'; note = (T 'winget demande d''accepter les conditions de ses sources avant de lister les mises \u00e0 jour.' 'winget asks you to accept the terms of its sources before it lists updates.') }) }
  Write-ListRows $r
}
# Only after the user clicked "accept".
function Approve-Winget {
  Invoke-Row 'winget: accept the source agreements' { & winget list --accept-source-agreements --disable-interactivity | Out-Null }
  $global:LASTEXITCODE = 0
  Write-Json @{ note = T 'Conditions accept\u00e9es.' 'Terms accepted.' }
}
function Update-WingetPicked {
  Write-Each (Invoke-Each (Get-PickedKeys) { param($k)
    $id, $src = $k -split "`t"
    if ($id -notmatch '^[A-Za-z0-9][A-Za-z0-9._+-]*$' -or ($src -and $src -notin 'winget', 'msstore')) { throw 'bad package id' }
    $a = @('upgrade', '--id', $id, '--exact', '--silent', '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity'); if ($src) { $a += '--source', $src }
    Invoke-Row "winget $($a -join ' ')" { $o = & winget @a 2>&1 | Out-String; if ($LASTEXITCODE -ne 0) { throw ($o -split '[\r\n]+' | Where-Object { $_.Trim() } | Select-Object -Last 1) } }
  })
}

# ----- Home -----
function Write-Freed { $b = 0; try { $b = [int64](Get-Content -Raw -LiteralPath "$env:APPDATA\Cleanamax\freed.json" -ErrorAction Stop | ConvertFrom-Json).bytes } catch { }; @{ bytes = $b } | ConvertTo-Json -Compress }

# ---------- Compressor, disk-space extras, uninstaller ----------
$AppDir = "$env:APPDATA\Cleanamax"
$ProjSkip = [string[]]('.git', '.godot', '.gradle', 'build', 'Intermediate', 'Saved', 'DerivedDataCache', 'OneDrive*') # engine/project folders and cloud folders: never scanned by the compressor, duplicates, empty folders
function Get-UserRoots { @($env:USERPROFILE) + @($Drives | Where-Object { $_ -ne "$env:SystemDrive\" }) }
# Files of at least $Min bytes under the roots: {Bytes, Time (local), Path}.
function Get-FileList($Roots, [long]$Min, [string[]]$Exts, [string[]]$Skip) {
  Use-Cm
  foreach ($r in $Roots) { foreach ($l in [Cm]::Files($r, $Min, $Exts, $Skip)) { $b, $t, $p = $l -split '\|', 3; [pscustomobject]@{ Bytes = [int64]$b; Time = ([datetime]::new([int64]$t, 'Utc')).ToLocalTime(); Path = $p } } }
}
function Get-Gb([double]$B) { if ($B -ge 1GB) { '{0:N1} {1}' -f ($B / 1GB), (T 'Go' 'GB') } elseif ($B -ge 1MB) { '{0:N0} {1}' -f ($B / 1MB), (T 'Mo' 'MB') } else { '{0:N0} {1}' -f ($B / 1KB), (T 'Ko' 'KB') } }

# Small settings file (toggles that are not a Windows setting): %APPDATA%\Cleanamax\settings.json = {"item-id": true/false}.
$SettingsFile = "$AppDir\settings.json"
function Read-Settings { $h = @{}; try { $j = Get-Content -Raw -LiteralPath $SettingsFile -ErrorAction Stop | ConvertFrom-Json; foreach ($p in $j.PSObject.Properties) { $h[$p.Name] = [bool]$p.Value } } catch { }; $h }
function Get-Setting([string]$Id) { $h = Read-Settings; [bool]$h[$Id] }
function Set-Setting([string]$Id, [bool]$V) {
  Invoke-Change "setting $Id = $V" { $h = Read-Settings; $h[$Id] = $V; New-Item -ItemType Directory -Force -Path $AppDir | Out-Null; $h | ConvertTo-Json -Compress | Set-Content -LiteralPath $SettingsFile -Encoding UTF8 }
}
function Write-Setting([string]$Id) { Write-Json @{ state = (Get-Setting $Id) } }

# Progress of a long apply: the app reads this file once a second and shows it in the bottom bar.
# $Idx of $N = which file, $Part = how much of it is done (0..1). A failed write (the file is being read) never stops the work.
function Write-Prog([string]$File, [int]$Idx, [int]$N, [double]$Part) {
  if ($DryRun) { return }
  $Part = [math]::Max(0.0, [math]::Min(1.0, $Part)) # 1.0, not 1: [math]::Min(1, 0.4) picks the int overload and gives 0
  try {
    New-Item -ItemType Directory -Force -Path $AppDir | Out-Null
    [IO.File]::WriteAllText("$AppDir\progress.json", (@{ file = $File; n = $Idx; of = $N; filePct = [int][math]::Floor(100 * $Part); pct = [int][math]::Floor(100 * ($Idx - 1 + $Part) / $N) } | ConvertTo-Json -Compress)) # UTF-8 without BOM: the app parses it
  } catch { }
}
# The Stop button: main.rs writes the file, and removes it when a compression starts.
function Test-StopAsked { Test-Path -LiteralPath "$AppDir\stop" }
function Clear-Prog { Remove-Item -LiteralPath "$AppDir\progress.json" -Force -ErrorAction SilentlyContinue }

# Run a native tool, return {code, out}. stderr is folded into out and never throws.
function Invoke-Native([string]$Exe, [string[]]$A) {
  $ErrorActionPreference = 'Continue'
  $o = (& $Exe @A 2>&1 | Out-String)
  @{ code = $LASTEXITCODE; out = $o.Trim() }
}
function Join-Args([string[]]$A) { ($A | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '') + '"' } else { $_ } }) -join ' ' }

# ----- ffmpeg: from PATH, else the copy Cleanamax downloaded -----
$FfDir = "$env:LOCALAPPDATA\Cleanamax\ffmpeg"
$FfUrl = 'https://www.gyan.dev/ffmpeg/builds/packages/ffmpeg-9.1-essentials_build.zip' # fixed official build (the one the ffmpeg site links for Windows), never a user-given URL
$FfSha = 'B9BBBB3ACECE000CBEEC994F856649354E52C773807841E78908374B24D658FD'
function Get-Tool([string]$Name) {
  $c = Get-Command "$Name.exe" -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($c) { return $c.Source }
  $p = Join-Path $FfDir "$Name.exe"; if (Test-Path -LiteralPath $p) { $p }
}
function Write-FfmpegState { if ((Get-Tool 'ffmpeg') -and (Get-Tool 'ffprobe')) { Write-Hidden } else { Write-Json @{ note = T 'ffmpeg est absent : t\u00e9l\u00e9charge-le (environ 120 Mo) pour compresser.' 'ffmpeg is missing: download it (about 120 MB) to compress.' } } }
function Install-Ffmpeg {
  $tmp = Join-Path ([IO.Path]::GetTempPath()) ('cleanamax-ffmpeg-' + [guid]::NewGuid().ToString('N'))
  Invoke-Change "download $FfUrl (SHA-256 $FfSha) to $FfDir" {
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    try {
      [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
      $ProgressPreference = 'SilentlyContinue'
      $zip = Join-Path $tmp 'ffmpeg.zip'
      Invoke-WebRequest -Uri $FfUrl -OutFile $zip -UseBasicParsing
      if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $FfSha) { throw 'the download does not match the pinned SHA-256: nothing was extracted' }
      Expand-Archive -LiteralPath $zip -DestinationPath "$tmp\x" -Force
      New-Item -ItemType Directory -Force -Path $FfDir | Out-Null
      foreach ($n in 'ffmpeg', 'ffprobe') {
        $f = Get-ChildItem -LiteralPath "$tmp\x" -Recurse -Filter "$n.exe" | Select-Object -First 1
        if (-not $f) { throw "$n.exe is not in the archive" }
        Copy-Item -LiteralPath $f.FullName -Destination $FfDir -Force
      }
    } finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue } # our own temp download
  }
  Write-Json @{ note = $(if ($DryRun) { '(dry run)' } else { T 'ffmpeg install\u00e9 et v\u00e9rifi\u00e9 (SHA-256).' 'ffmpeg installed and checked (SHA-256).' }) }
}

# ----- Encoders, best first: GPU AV1, GPU HEVC, then CPU. A 1-second test encode decides, not the encoder list. -----
$Encoders = @(
  @{ n = 'av1_nvenc'; av1 = $true; gpu = $true; a = '-preset', 'p5', '-rc', 'vbr', '-cq', '30', '-b:v', '0' },
  @{ n = 'hevc_nvenc'; av1 = $false; gpu = $true; a = '-preset', 'p5', '-rc', 'vbr', '-cq', '28', '-b:v', '0' },
  @{ n = 'av1_amf'; av1 = $true; gpu = $true; a = '-quality', 'quality', '-rc', 'cqp', '-qp_i', '30', '-qp_p', '30', '-qp_b', '30' },
  @{ n = 'hevc_amf'; av1 = $false; gpu = $true; a = '-quality', 'quality', '-rc', 'cqp', '-qp_i', '27', '-qp_p', '27', '-qp_b', '27' },
  @{ n = 'av1_qsv'; av1 = $true; gpu = $true; a = '-global_quality', '30', '-preset', 'slow' },
  @{ n = 'hevc_qsv'; av1 = $false; gpu = $true; a = '-global_quality', '27', '-preset', 'slow' },
  @{ n = 'libsvtav1'; av1 = $true; gpu = $false; a = '-crf', '32', '-preset', '6' },
  @{ n = 'libx265'; av1 = $false; gpu = $false; a = '-crf', '26', '-preset', 'medium' }
)
function Get-Encoder([string]$Ff) {
  $have = (Invoke-Native $Ff @('-hide_banner', '-encoders')).out
  foreach ($e in $Encoders) {
    if ($have -notmatch "(?m)^\s*V\S*\s+$($e.n)\s") { continue }
    $t = Invoke-Native $Ff (@('-hide_banner', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=1280x720:rate=30:duration=1', '-c:v', $e.n) + $e.a + @('-frames:v', '30', '-f', 'null', '-'))
    if ($t.code -eq 0) { return $e }
  }
}
function Get-VideoInfo([string]$Fp, [string]$Path) {
  $o = Invoke-Native $Fp @('-v', 'error', '-select_streams', 'v:0', '-show_entries', 'stream=codec_name:format=duration', '-of', 'json', $Path)
  try { $j = $o.out | ConvertFrom-Json; @{ codec = [string]$j.streams[0].codec_name; dur = [double]::Parse([string]$j.format.duration, [Globalization.CultureInfo]::InvariantCulture) } } catch { @{ codec = ''; dur = 0 } }
}

# Video list: > 300 MB, .mp4/.mkv, user folders + non-system drives, never inside project folders. Gain = a rough estimate from the codec (the real gain is checked at apply).
function Get-VideoRows {
  $ff = Get-Tool 'ffmpeg'; $fp = Get-Tool 'ffprobe'
  $enc = $null; if ($ff -and $fp) { $enc = Get-Encoder $ff }
  $files = Get-FileList (Get-UserRoots) 300MB ('.mp4', '.mkv') $ProjSkip | Where-Object { $_.Path -notlike '*.cleanamax.tmp.*' } | Sort-Object Bytes -Descending | Select-Object -First 60
  $rows = @(); $total = 0
  foreach ($f in $files) {
    $info = if ($fp) { Get-VideoInfo $fp $f.Path } else { @{ codec = ''; dur = 0 } }
    $c = $info.codec
    $gain = if (-not $enc) { 0 } elseif ($c -in 'hevc', 'av1') { if ($enc.av1 -and $c -ne 'av1') { 0.25 } else { 0.05 } } else { if ($enc.av1) { 0.55 } else { 0.45 } }
    $sub = '{0} {1} {2} {3} ' -f (Get-Gb $f.Bytes), $Dot, $(if ($c) { $c.ToUpper() } else { '?' }), $Dot
    $sub += if (-not $enc) { T 'ffmpeg manquant' 'ffmpeg missing' } elseif ($gain -lt 0.1) { T 'd\u00e9j\u00e0 compress\u00e9e, gain faible' 'already compressed, small gain' } else { (T 'gain estim\u00e9 ~' 'estimated gain ~') + ('{0:N0} % ({1})' -f ($gain * 100), (Get-Gb ($f.Bytes * $gain))) }
    $sub += " $Dot $($f.Path)"
    if ($gain -ge 0.25) { $total += $f.Bytes * $gain }
    $rows += @{ key = $f.Path; label = [IO.Path]::GetFileName($f.Path); sub = $sub; checked = $false }
  }
  $note = if ($enc) {
    $t = (T "Encodeur : " "Encoder: ") + $enc.n + $(if ($enc.gpu) { T " (carte graphique)" " (graphics card)" } else { T " (processeur : lent)" " (CPU: slow)" })
    if ($total) { $t += " $Dot " + (T "gain estim\u00e9 " "estimated gain ") + (Get-Gb $total) }
    $t
  } elseif ($ff) { T "Aucun encodeur utilisable" "No usable encoder" } else { T "ffmpeg absent" "ffmpeg missing" }
  Write-ListRows $rows $note
}
function Get-WavRows {
  $files = Get-FileList (Get-UserRoots) 20MB ('.wav') $ProjSkip | Sort-Object Bytes -Descending | Select-Object -First 60
  Write-ListRows @($files | ForEach-Object { @{ key = $_.Path; label = [IO.Path]::GetFileName($_.Path); sub = "$(Get-Gb $_.Bytes) $Dot $($_.Path)"; checked = $false } }) $null
}

# Read the last out_time_us ffmpeg wrote in its -progress file (-1 if none yet).
function Read-OutTime([string]$Path) {
  try {
    $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite'); $r = New-Object IO.StreamReader $fs
    try { $m = [regex]::Matches($r.ReadToEnd(), 'out_time_us=(\d+)'); if ($m.Count) { [double]$m[$m.Count - 1].Groups[1].Value / 1e6 } else { -1 } } finally { $r.Dispose() }
  } catch { -1 }
}
function Invoke-Encode([string]$Ff, [string[]]$A, [double]$Dur, [string]$Label, [int]$Idx, [int]$N) {
  $tag = [guid]::NewGuid().ToString('N'); $prog = Join-Path ([IO.Path]::GetTempPath()) "cleanamax-$tag.prog"; $err = Join-Path ([IO.Path]::GetTempPath()) "cleanamax-$tag.err"
  $p = $null # else the finally below could see a caller's $p
  try {
    $p = Start-Process -FilePath $Ff -ArgumentList (Join-Args (@('-progress', $prog) + $A)) -NoNewWindow -PassThru -RedirectStandardError $err
    [void]$p.Handle
    $part = 0.0
    while (-not $p.HasExited) {
      if ($Dur -gt 0) { $part = [math]::Max($part, (Read-OutTime $prog) / $Dur) } # never goes back
      Write-Prog $Label $Idx $N $part
      Start-Sleep -Milliseconds 800
      if (Test-StopAsked) { throw 'stopped by you' }
    }
    $p.WaitForExit()
    if ($p.ExitCode -ne 0) { throw ('ffmpeg failed: ' + ((Get-Content -LiteralPath $err -ErrorAction SilentlyContinue | Select-Object -Last 1))) }
  } finally {
    if ($p -and -not $p.HasExited) { $p.Kill(); $p.WaitForExit() } # never leave an encoder writing behind our back
    Remove-Item -LiteralPath $prog, $err -Force -ErrorAction SilentlyContinue
  }
}
# Encode $Src to $Tmp, check the result, and only then: original to the Recycle Bin, $Tmp renamed to $Out. Any failure leaves the original and removes $Tmp.
# Checks: the new file has the stream, its duration is within $Tol s of the original, and it is smaller by at least $MinGain.
function Convert-Media([string]$Src, [string]$Out, [string]$Tmp, [string[]]$A, [string]$Stream, [double]$MinGain, [double]$Tol, [int]$Idx, [int]$N) {
  $ff = Get-Tool 'ffmpeg'; $fp = Get-Tool 'ffprobe'
  Use-Cm; $why = Test-BinFits $Src; if ($why) { throw $why } # before encoding: it can take hours
  $old = (Get-Item -LiteralPath $Src).Length
  $dur = (Get-VideoInfo $fp $Src).dur
  if ($Stream -eq 'a') { $dur = [double]::Parse((Invoke-Native $fp @('-v', 'error', '-show_entries', 'format=duration', '-of', 'default=nw=1:nk=1', $Src)).out, [Globalization.CultureInfo]::InvariantCulture) }
  if ($dur -le 0) { throw 'cannot read the duration' }
  if ((Test-Path -LiteralPath $Out) -and $Out -ne $Src) { throw 'a file with the new name already exists' }
  Invoke-Row "encode $Src -> $Tmp, then check, Recycle Bin, rename to $Out" {
    # A leftover of an earlier run. If it cannot be removed, someone is still writing it: two encoders on one file would corrupt the result.
    if (Test-Path -LiteralPath $Tmp) { try { Remove-Item -LiteralPath $Tmp -Force -ErrorAction Stop } catch { throw "temp file in use by another compression: $Tmp" } }
    try {
      Invoke-Encode $ff (@('-hide_banner', '-y', '-nostdin', '-v', 'error', '-stats_period', '1', '-i', $Src) + $A + @($Tmp)) $dur ([IO.Path]::GetFileName($Src)) $Idx $N
      $new = (Get-Item -LiteralPath $Tmp).Length
      $ty = (Invoke-Native $fp @('-v', 'error', '-select_streams', "${Stream}:0", '-show_entries', 'stream=codec_type', '-of', 'default=nw=1:nk=1', $Tmp)).out
      if (-not $ty) { throw 'the new file has no stream to play' }
      $nd = [double]::Parse((Invoke-Native $fp @('-v', 'error', '-show_entries', 'format=duration', '-of', 'default=nw=1:nk=1', $Tmp)).out, [Globalization.CultureInfo]::InvariantCulture)
      if ([math]::Abs($nd - $dur) -gt $Tol) { throw ('the new file does not last as long ({0:N1} s instead of {1:N1} s)' -f $nd, $dur) }
      if ($new -gt $old * (1 - $MinGain) -or $new -ge $old) { throw ('not smaller by {0:N0} % or more: original kept' -f ($MinGain * 100)) }
    } catch { Remove-Item -LiteralPath $Tmp -Force -ErrorAction SilentlyContinue; throw }
    try { Remove-ToBin $Src } catch { Remove-Item -LiteralPath $Tmp -Force -ErrorAction SilentlyContinue; throw }
    Move-Item -LiteralPath $Tmp -Destination $Out
    $script:Freed += $old - $new
  }
}
# apply of the video / audio lists: one file after the other, progress in the bar, {moved,failed,bytes (saved),note}.
function Compress-Picked([string]$Kind) {
  $ff = Get-Tool 'ffmpeg'
  if (-not $ff -or -not (Get-Tool 'ffprobe')) { [Console]::Error.WriteLine('ffmpeg is missing'); exit 1 }
  $keys = @(Get-PickedKeys); $script:Freed = 0; $script:Idx = 0
  $enc = $null
  if ($Kind -eq 'video') { $enc = Get-Encoder $ff; if (-not $enc) { [Console]::Error.WriteLine('no usable encoder'); exit 1 } }
  $lock = New-Object Threading.Mutex($false, 'Global\CleanamaxCompress') # one compression at a time on this PC; Windows frees it if the script dies
  $mine = $false; try { $mine = $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $mine = $true }
  if (-not $mine) { [Console]::Error.WriteLine('a compression is already running'); exit 1 }
  Clear-Prog
  try {
    $r = Invoke-Each $keys { param($k)
      $script:Idx++
      if (Test-StopAsked) { throw 'stopped by you' }
      $ext = [IO.Path]::GetExtension($k).ToLower(); $base = $k.Substring(0, $k.Length - $ext.Length)
      if ($k -notmatch '^[A-Za-z]:\\' -or $k.StartsWith($env:SystemRoot, 'OrdinalIgnoreCase') -or $k -like '*.cleanamax.tmp.*' -or -not (Test-Path -LiteralPath $k -PathType Leaf)) { throw 'not a file to compress' }
      if ($Kind -eq 'video') {
        if ($ext -notin '.mp4', '.mkv') { throw 'only .mp4 and .mkv' }
        $a = @('-map', '0:v:0', '-map', '0:a?')
        if ($ext -eq '.mkv') { $a += '-map', '0:s?', '-c:s', 'copy' }
        $a += @('-c:v', $enc.n) + $enc.a + @('-c:a', 'copy', '-map_metadata', '0')
        if ($ext -eq '.mp4') { $a += '-movflags', '+faststart'; if ($enc.n -match 'hevc|265') { $a += '-tag:v', 'hvc1' } }
        Convert-Media $k $k "$base.cleanamax.tmp$ext" $a 'v' 0.10 1 $script:Idx $keys.Count
      } else {
        if ($ext -ne '.wav') { throw 'only .wav' }
        Convert-Media $k "$base.flac" "$base.cleanamax.tmp.flac" @('-map', '0:a:0', '-c:a', 'flac', '-compression_level', '8', '-map_metadata', '0') 'a' 0 0.5 $script:Idx $keys.Count
      }
    }
  } finally { Clear-Prog; $lock.ReleaseMutex() }
  $r.bytes = [int64]$script:Freed
  $r.stopped = @($r.failed | Where-Object { $_.reason -eq 'stopped by you' }).Count -gt 0
  $r.failed = @($r.failed | Where-Object { $_.reason -ne 'stopped by you' }) # not failures: left untouched
  # The app asks for the shutdown (Start-Shutdown) once its whole run is over. Stop on the last file cancels it too.
  if ($Kind -eq 'video' -and -not (Test-StopAsked) -and (Get-Setting 'shutdown-when-done')) { $r.shutdown = $true }
  Write-Each $r
}
function Start-Shutdown {
  Invoke-Change 'shutdown /s /t 60' { shutdown /s /t 60 /c 'Cleanamax: compression finished' | Out-Null; if ($LASTEXITCODE -ne 0) { throw "shutdown exit $LASTEXITCODE" } }
  Set-Setting 'shutdown-when-done' $false # one shot, so a forgotten switch never shuts the PC down later
}
function Stop-Shutdown {
  Invoke-Change 'shutdown /a' { shutdown /a 2>&1 | Out-Null }
  $global:LASTEXITCODE = 0
  Write-Json @{ note = T 'Extinction annul\u00e9e (si elle \u00e9tait programm\u00e9e).' 'Shutdown cancelled (if one was scheduled).' }
}

# ----- Disk space extras -----
function Get-BigFiles {
  Get-FileList (Get-UserRoots) 500MB $null $null | Sort-Object Bytes -Descending | Select-Object -First 50 | ForEach-Object { @{ path = $_.Path; bytes = $_.Bytes } }
}
# Duplicates only in the user's own content folders (Desktop, Documents, Downloads, Pictures, Videos, Music; not OneDrive), never in tool/dependency folders
# or among programs and scripts: identical files there are often copies a tool needs (rustup proxies, venv launchers).
# >= 4 MB: same size, then SHA-256 of first+last MB, then of the whole file. Kept in each group: the newest copy outside Downloads (else the newest). Nothing is ticked.
$DupSkip = [string[]]($ProjSkip + '.*', 'venv', 'env', 'site-packages', 'target', 'bin', 'obj', 'Packages', 'Library')
$DupCodeRe = '(?i)\.(exe|dll|sys|so|dylib|jar|pyd|pyc|py|bat|cmd|ps1|lib|a|o|node)$'
function Get-DupRoots {
  @([Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('MyDocuments'), [Environment]::GetFolderPath('MyPictures'), [Environment]::GetFolderPath('MyVideos'), [Environment]::GetFolderPath('MyMusic'), "$env:USERPROFILE\Downloads") |
    Where-Object { $_ -and $_ -notmatch '(?i)\\OneDrive' -and (Test-Path -LiteralPath $_) } | Select-Object -Unique
}
# key = hash <tab> kept copy <tab> path: apply re-hashes both and refuses anything that changed.
function Get-DupRows {
  Use-Cm
  $g = @{}
  foreach ($l in [Cm]::Dups([string[]]@(Get-DupRoots), 4MB, $DupSkip)) { $h, $b, $t, $p = $l -split '\|', 4; if ($p -match $DupCodeRe) { continue }; if (-not $g[$h]) { $g[$h] = @() }; $g[$h] += [pscustomobject]@{ B = [int64]$b; T = [int64]$t; P = $p } }
  $rows = @(); $waste = 0; $n = 0
  foreach ($h in ($g.Keys | Sort-Object { ($g[$_].Count - 1) * $g[$_][0].B } -Descending | Select-Object -First 40)) {
    $n++; $files = @($g[$h] | Sort-Object @{ e = { $_.P.StartsWith("$env:USERPROFILE\Downloads\", 'OrdinalIgnoreCase') } }, @{ e = 'T'; Descending = $true }); $keep = $files[0].P; $waste += ($files.Count - 1) * $files[0].B
    foreach ($f in $files) { $rows += @{ key = "$h`t$keep`t$($f.P)"; label = "[$n] $([IO.Path]::GetFileName($f.P))"; sub = "$(Get-Gb $f.B) $Dot $(if ($f.P -eq $keep) { T 'copie gard\u00e9e' 'kept copy' } else { T 'copie' 'copy' }) $Dot $($f.P)"; checked = $false } }
  }
  Write-ListRows $rows $(if ($n) { T "$n groupe(s), $(Get-Gb $waste) en double" "$n group(s), $(Get-Gb $waste) duplicated" })
}
function Remove-DupsPicked {
  Use-Cm; $script:Freed = 0; $script:HashMemo = @{}
  $hash = { param($p) if (-not $script:HashMemo[$p]) { $script:HashMemo[$p] = [Cm]::Hash($p, $false) }; $script:HashMemo[$p] }
  $r = Invoke-Each (Get-PickedKeys) { param($k)
    $h, $keep, $p = $k -split "`t", 3
    if ($p -ieq $keep) { throw (T 'copie gard\u00e9e expr\u00e8s' 'this copy is kept on purpose') }
    if (-not (Get-DupRoots | Where-Object { $p.StartsWith($_ + '\', 'OrdinalIgnoreCase') }) -or $p -match $DupCodeRe -or -not (Test-Path -LiteralPath $p -PathType Leaf)) { throw 'not a file of your content folders' }
    if (-not (Test-Path -LiteralPath $keep -PathType Leaf)) { throw 'the copy to keep is gone' }
    if ((& $hash $p) -ne $h -or (& $hash $keep) -ne $h) { throw 'the file changed since the analysis' }
    $sz = (Get-Item -LiteralPath $p).Length
    Invoke-Row "Recycle Bin: $p (twin of $keep)" { Remove-ToBin $p }
    $script:Freed += $sz
  }
  $r.bytes = [int64]$script:Freed
  Write-Each $r
}

# ----- Installers already used (Downloads) -----
function Get-InstalledNames { foreach ($root in $RegRoots.Uninstall) { if (Test-Path -LiteralPath $root) { foreach ($k in Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue) { $n = [string]$k.GetValue('DisplayName'); if ($n) { @{ n = $n; v = [string]$k.GetValue('DisplayVersion') } } } } } }
function Get-Ver([string]$S) { if ($S -match '\d+(\.\d+)+') { try { [version]$matches[0] } catch { } } }
function ConvertTo-Norm([string]$S) { $S.ToLower() -replace '[^a-z0-9]', '' }
function Get-MsiProductName([string]$Path) {
  try {
    $wi = New-Object -ComObject WindowsInstaller.Installer; $im = [Reflection.BindingFlags]::InvokeMethod
    $db = $wi.GetType().InvokeMember('OpenDatabase', $im, $null, $wi, @($Path, 0))
    $v = $db.GetType().InvokeMember('OpenView', $im, $null, $db, @("SELECT Value FROM Property WHERE Property='ProductName'"))
    [void]$v.GetType().InvokeMember('Execute', $im, $null, $v, $null)
    $rec = $v.GetType().InvokeMember('Fetch', $im, $null, $v, $null)
    if ($rec) { $rec.GetType().InvokeMember('StringData', [Reflection.BindingFlags]::GetProperty, $null, $rec, @(1)) }
  } catch { }
}
# Names an installer goes by: product name, description, and its file name without version/arch words.
function Get-InstallerNames([IO.FileInfo]$F) {
  $n = @()
  if ($F.Extension -eq '.exe') { try { $v = [Diagnostics.FileVersionInfo]::GetVersionInfo($F.FullName); $n += $v.ProductName, $v.FileDescription } catch { } } else { $n += Get-MsiProductName $F.FullName }
  $n += $F.BaseName -replace '(?i)(setup|install(er)?|x64|x86|amd64|win(32|64|dows)?|64bit|32bit|stable|latest|offline|\d+([._-]\d+)*)', ''
  $n | Where-Object { $_ -and (ConvertTo-Norm $_).Length -ge 4 -and (ConvertTo-Norm $_) -notin 'setup', 'installer', 'install', 'update', 'launcher' }
}
# .exe/.msi in Downloads: recognised as an installed program (checked), or older than 30 days and not recognised (unchecked). Matching is by name, so it is shown on every row.
function Get-InstallerRows {
  $dir = "$env:USERPROFILE\Downloads"
  if (-not (Test-Path -LiteralPath $dir)) { return (Write-ListRows @() $null) }
  $inst = @(Get-InstalledNames | ForEach-Object { @{ n = $_.n; v = $_.v; k = (ConvertTo-Norm $_.n) } } | Where-Object { $_.k.Length -ge 4 })
  $rows = @()
  foreach ($f in Get-ChildItem -LiteralPath $dir -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in '.exe', '.msi' } | Sort-Object Length -Descending) {
    $hit = $null
    foreach ($c in @(Get-InstallerNames $f)) { $ck = ConvertTo-Norm $c; $hit = $inst | Where-Object { $_.k.Contains($ck) -or $ck.Contains($_.k) } | Select-Object -First 1; if ($hit) { break } }
    $old = $f.LastWriteTime -lt (Get-Date).AddDays(-30)
    if (-not $hit -and -not $old) { continue }
    # "already used" needs the installed version to be the same or newer than the installer's; a newer installer is not used yet.
    $fv = Get-Ver $(if ($f.Extension -eq '.exe') { try { [Diagnostics.FileVersionInfo]::GetVersionInfo($f.FullName).ProductVersion } catch { } }); if (-not $fv) { $fv = Get-Ver $f.BaseName }
    $iv = if ($hit) { Get-Ver $hit.v }
    $used = $hit -and $fv -and $iv -and $fv -le $iv
    $why = if ($used) { (T 'D\u00e9j\u00e0 install\u00e9 : ' 'Already installed: ') + $hit.n + ' ' + $hit.v }
      elseif ($hit -and $fv -and $iv) { (T 'Plus r\u00e9cent que l''install\u00e9 : ' 'Newer than the installed ') + $hit.n + ' ' + $hit.v }
      elseif ($hit) { (T 'Nom reconnu (' 'Name matches (') + $hit.n + (T ') mais version non v\u00e9rifiable' ') but version cannot be checked') }
      else { T 'Plus de 30 jours, pas reconnu comme install\u00e9' 'Older than 30 days, not recognised as installed' }
    $rows += @{ key = $f.FullName; label = $f.Name; sub = "$(Get-Gb $f.Length) $Dot $why"; checked = [bool]$used }
  }
  Write-ListRows $rows (T 'Reconnu par le nom et la version : v\u00e9rifie chaque ligne. Coch\u00e9 = d\u00e9j\u00e0 install\u00e9 (version \u00e9gale ou plus r\u00e9cente).' 'Matched by name and version: check each line. Ticked = already installed (same or newer version).')
}

# ----- Empty folders (user profile, 6 levels deep; never AppData, .git, OneDrive...) -----
function Get-EmptyRows {
  Use-Cm
  Write-ListRows @([Cm]::Empty($env:USERPROFILE, 6, $ProjSkip) | Sort-Object | ForEach-Object { @{ key = $_; label = $_.Substring($env:USERPROFILE.Length + 1); sub = $_; checked = $false } }) $null
}

# ----- Full uninstaller -----
$AppBlockRe = '(?i)microsoft|windows|driver|chipset|firmware|\.net|visual c\+\+|webview2|directx|realtek|intel\(r\)|nvidia (graphics|hd audio|physx)|vulkan|\bKB\d{6,}'
$UninstallRe = '(?i)^HK(LM|CU):\\SOFTWARE\\(WOW6432Node\\)?Microsoft\\Windows\\CurrentVersion\\Uninstall\\[^\\]+$'
function Get-UninstallCmd($K) { $q = [string]$K.GetValue('QuietUninstallString'); if ($q) { $q } else { [string]$K.GetValue('UninstallString') } }
# A program the uninstaller may offer: named, has an uninstall command, not a component/update, not Microsoft/Windows/driver/security.
function Test-AppListed($K) {
  $n = [string]$K.GetValue('DisplayName'); $pub = [string]$K.GetValue('Publisher')
  if (-not $n -or -not (Get-UninstallCmd $K)) { return $false }
  if ($K.GetValue('SystemComponent') -eq 1 -or $K.GetValue('ParentKeyName') -or [string]$K.GetValue('ReleaseType') -in 'Update', 'Hotfix', 'Security Update', 'Service Pack') { return $false }
  -not ("$n $pub" -match $AppBlockRe) -and -not (Test-Critical (Get-ExePath (Get-UninstallCmd $K)) "$n $pub")
}
function Get-AppRows {
  $rows = foreach ($root in $RegRoots.Uninstall) {
    if (-not (Test-Path -LiteralPath $root)) { continue }
    foreach ($k in Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue) {
      if (-not (Test-AppListed $k)) { continue }
      $sz = [int64]$k.GetValue('EstimatedSize')
      $sub = (@([string]$k.GetValue('Publisher'), [string]$k.GetValue('DisplayVersion'), $(if ($sz) { Get-Gb ($sz * 1KB) })) | Where-Object { $_ }) -join " $Dot "
      @{ key = "uninstall`t$root\$($k.PSChildName)"; label = [string]$k.GetValue('DisplayName'); sub = $sub; checked = $false }
    }
  }
  Write-ListRows @($rows | Sort-Object { $_.label.ToLower() }) $null
}
function Split-Command([string]$C) {
  $c = [Environment]::ExpandEnvironmentVariables($C.Trim())
  if ($c -match '^"([^"]+)"\s*(.*)$') { $e, $a = $matches[1], $matches[2] }
  elseif ($c -match '^(?i)(msiexec(\.exe)?)\s+(.*)$') { $e, $a = $matches[1], $matches[3] }
  elseif ($c -match '^(.+?\.(exe|bat|cmd|com))\s*(.*)$') { $e, $a = $matches[1], $matches[3] }
  else { $e, $a = $c, '' }
  if ($e -match 'msiexec') { $a = $a -replace '(?i)/I(\{)', '/X$1' } # "modify" entries become "remove"
  @($e, $a)
}
$UninstalledMemo = "$AppDir\uninstalled.json"
# PowerShell 5.1 hands a JSON array over as one object: it must go through the pipeline once more. Also unwraps the {"value":[..],"Count":n} files written before that was known.
function Expand-Memo($E) { foreach ($x in @($E)) { if ($x.key -is [string]) { $x } elseif ($x.value) { Expand-Memo $x.value } } }
function Read-Memo { try { $j = Get-Content -Raw -LiteralPath $UninstalledMemo -ErrorAction Stop | ConvertFrom-Json; @(Expand-Memo $j) } catch { @() } }
function Save-Memo($List) { Invoke-Change 'remember the uninstalled programs' { New-Item -ItemType Directory -Force -Path $AppDir | Out-Null; ConvertTo-Json -InputObject @($List) -Compress | Set-Content -LiteralPath $UninstalledMemo -Encoding UTF8 } }
# apply: run each program's own uninstaller (its window may show), wait, remember what to look for afterwards.
function Remove-AppsPicked {
  $memo = @(Read-Memo); $script:Memo = @() # an array from the start: += on a lone object fails from the 2nd program on
  $r = Invoke-Each (Get-PickedKeys) { param($k)
    $f = $k -split "`t", 2
    if ($f[0] -ne 'uninstall' -or $f[1] -notmatch $UninstallRe) { throw 'key not allowed' }
    $key = Get-Item -LiteralPath $f[1] -ErrorAction Stop
    if (-not (Test-AppListed $key)) { throw 'protected or not removable here' }
    # read now: the key is gone once the uninstaller has run
    $name = [string]$key.GetValue('DisplayName')
    $rec = [pscustomobject]@{ name = $name; publisher = [string]$key.GetValue('Publisher'); loc = ([string]$key.GetValue('InstallLocation')).Trim('"', ' ').TrimEnd('\'); key = $f[1] }
    $e, $a = Split-Command (Get-UninstallCmd $key)
    if ($e -match '^[A-Za-z]:\\' -and -not (Test-Path -LiteralPath $e)) { throw "uninstaller not found: $e" }
    Invoke-Row "uninstall ${name}: $e $a" {
      $sp = @{ FilePath = $e; PassThru = $true }; if ($a.Trim()) { $sp.ArgumentList = $a }
      $p = Start-Process @sp; [void]$p.Handle; $p.WaitForExit()
      for ($i = 0; $i -lt 20 -and (Test-Path -LiteralPath $f[1]); $i++) { Start-Sleep -Seconds 1 } # some uninstallers hand over to another process
      if ($p.ExitCode -notin 0, 3010, 1641 -and (Test-Path -LiteralPath $f[1])) { throw "uninstaller exit code $($p.ExitCode)" }
    } "program $name, folder '$($rec.loc)' ($e $a)"
    $script:Memo += $rec
  }
  if ($script:Memo) { Save-Memo @(($memo + $script:Memo) | Select-Object -Last 30) }
  Write-Each $r
}
function Get-ProtectedDirs { @($env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, $env:USERPROFILE, $env:APPDATA, $env:LOCALAPPDATA, "$env:SystemDrive\Users") | Where-Object { $_ } }
# The programs installed now: {name, dirs} (install folder and the uninstaller's folder).
function Get-InstalledPlaces {
  foreach ($root in $RegRoots.Uninstall) {
    if (-not (Test-Path -LiteralPath $root)) { continue }
    foreach ($k in Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue) {
      $exe = Get-ExePath (Get-UninstallCmd $k)
      if ($exe -and (Test-Missing $exe)) { continue } # a dead entry: not installed
      @{ name = [string]$k.GetValue('DisplayName'); dirs = @(([string]$k.GetValue('InstallLocation')).Trim('"', ' ').TrimEnd('\'); if ($exe) { Split-Path $exe }) }
    }
  }
}
# $true when a remembered program is back: same name, or an installed program lives in (or around) its folder.
function Test-Reinstalled($M, $Places) {
  $loc = "$($M.loc)".TrimEnd('\'); $prot = @(Get-ProtectedDirs)
  foreach ($p in $Places) {
    if ($p.name -and $p.name -ieq $M.name) { return $true }
    foreach ($d in $p.dirs) {
      if (-not $loc -or $d -notmatch '^[A-Za-z]:\\.' -or $prot -contains $d) { continue }
      if ($d -ieq $loc -or $d.StartsWith("$loc\", 'OrdinalIgnoreCase') -or $loc.StartsWith("$d\", 'OrdinalIgnoreCase')) { return $true }
    }
  }
  $false
}
# A folder the leftovers step may send to the Recycle Bin: absolute, not a system/profile/Program Files folder (or one that holds them), not security software.
function Test-LeftoverDir([string]$P) {
  if ($P -notmatch '^[A-Za-z]:\\[^\\]+\\[^\\]' -or -not (Test-Path -LiteralPath $P -PathType Container) -or $P -match '\.\.') { return $false }
  $p = $P.TrimEnd('\')
  if (Get-ProtectedDirs | Where-Object { $_ -ieq $p -or $_.StartsWith("$p\", 'OrdinalIgnoreCase') }) { return $false }
  -not $p.StartsWith("$env:SystemRoot\", 'OrdinalIgnoreCase') -and -not (Test-Critical $p '')
}
# What a removed program left: its install folder, a dead Uninstall key, and %APPDATA%/%LOCALAPPDATA% folders named exactly like it (the publisher's folder is offered unchecked).
function Get-LeftoverRows {
  $memo = @(Read-Memo)
  if (-not $memo.Count) { return (Write-Hidden) }
  Use-Cm
  $skipNames = 'microsoft', 'windows', 'temp', 'packages', 'programs', 'publishers', 'history', 'crashdumps', 'virtualstore', 'd3dscache', 'comms'
  $rows = @(); $seen = @{}; $kept = @(); $places = @(Get-InstalledPlaces)
  foreach ($m in $memo) {
    $key = if ($m.key -match $UninstallRe) { Get-Item -LiteralPath $m.key -ErrorAction SilentlyContinue }
    if ($key -and -not (Test-Missing (Get-ExePath (Get-UninstallCmd $key)))) { $kept += $m; continue } # still installed (uninstall cancelled or unfinished)
    if (Test-Reinstalled $m $places) { continue } # back on this PC: forgotten, its folder is not a leftover
    $add = { param($k, $label, $sub, $chk) if (-not $seen[$k]) { $seen[$k] = $true; $script:LeftRows += @{ key = $k; label = $label; sub = $sub; checked = $chk } } }
    $script:LeftRows = @()
    if ($key) { & $add "uninstall`t$($m.key)" "$($m.name)" (T 'Entr\u00e9e de registre morte (sauvegard\u00e9e en .reg)' 'Dead registry entry (backed up as .reg)') $true }
    if ($m.loc -and (Test-LeftoverDir $m.loc)) { & $add "dir`t$($m.loc)" $m.loc "$(Get-Gb ([Cm]::Size($m.loc)[0])) $Dot $(T 'Dossier d''installation' 'Install folder')" $true }
    foreach ($pair in @(@($m.name, $true), @($m.publisher, $false))) {
      $nm = [string]$pair[0]
      if ($nm.Length -lt 3 -or $nm -match '[\\/:*?"<>|]' -or $skipNames -contains $nm.ToLower()) { continue }
      foreach ($root in $env:APPDATA, $env:LOCALAPPDATA) {
        $d = Join-Path $root $nm
        if (Test-Path -LiteralPath $d -PathType Container) { & $add "dir`t$d" $d "$(Get-Gb ([Cm]::Size($d)[0])) $Dot $(if ($pair[1]) { T 'Donn\u00e9es du programme' 'Program data' } else { T 'Dossier de l''\u00e9diteur : peut servir \u00e0 d''autres applis' 'Publisher folder: may serve other apps' })" $pair[1] }
      }
    }
    $rows += $script:LeftRows
    if ($script:LeftRows.Count) { $kept += $m } # nothing left of it: forgotten
  }
  if ($kept.Count -ne $memo.Count) { Save-Memo $kept }
  Write-ListRows $rows (T 'Ce que les programmes d\u00e9sinstall\u00e9s ont laiss\u00e9.' 'What the uninstalled programs left behind.')
}
function Remove-LeftoversPicked {
  Use-Cm; $script:Freed = 0
  $keys = @(Get-PickedKeys)
  $r = Invoke-Each @($keys | Where-Object { $_ -like "dir`t*" }) { param($k)
    $p = ($k -split "`t", 2)[1]
    if (-not (Test-LeftoverDir $p)) { throw 'folder not allowed' }
    $sz = [Cm]::Size($p)[0]
    Invoke-Row "Recycle Bin: $p" { Remove-ToBin $p }
    $script:Freed += $sz
  }
  $reg = @($keys | Where-Object { $_ -like "uninstall`t*" })
  if ($reg.Count) { $r2 = Remove-RegKeys $reg; $r.moved += $r2.moved; $r.failed += $r2.failed; $r.prev = $r2.prev }
  else { $r.Remove('prev'); $r.noUndo = $true } # folders only: they come back from the Recycle Bin, there is nothing for "Annuler" to restore
  # A program whose picked leftovers all went is handled: forgotten (what the user left unticked is not offered again).
  $bad = @($r.failed | ForEach-Object { $_.path }); $done = @($keys | ForEach-Object { ($_ -split "`t", 2)[1] } | Where-Object { $bad -notcontains $_ })
  $memo = @(Read-Memo)
  $left = @($memo | Where-Object { $m = $_; $own = @(@($m.key, $m.loc, "$env:APPDATA\$($m.name)", "$env:LOCALAPPDATA\$($m.name)") | Where-Object { $_ }); -not (@($own | Where-Object { $done -contains $_ }).Count -and -not @($own | Where-Object { $bad -contains $_ }).Count) })
  if ($left.Count -ne $memo.Count) { Save-Memo $left }
  $r.bytes = [int64]$script:Freed
  Write-Each $r
}

# ----- Restore point (the confirm dialog's checkbox) -----
function New-RestorePoint {
  if (-not $DryRun -and -not (Test-Admin)) { [Console]::Error.WriteLine('needs administrator'); exit 1 }
  $last = Get-ComputerRestorePoint -ErrorAction SilentlyContinue | Sort-Object SequenceNumber -Descending | Select-Object -First 1
  if ($last -and ((Get-Date) - [Management.ManagementDateTimeConverter]::ToDateTime($last.CreationTime)).TotalHours -lt 24) {
    return (Write-Json @{ note = T 'Point de restauration non cr\u00e9\u00e9 : Windows n''en accepte qu''un toutes les 24 h (le dernier est r\u00e9cent).' 'Restore point skipped: Windows allows one every 24 h (the last one is recent).' })
  }
  Invoke-Change 'Checkpoint-Computer (restore point "Cleanamax")' { Checkpoint-Computer -Description 'Cleanamax' -RestorePointType MODIFY_SETTINGS -ErrorAction Stop }
  Write-Json @{ note = $(if ($DryRun) { '(dry run)' } else { T 'Point de restauration cr\u00e9\u00e9.' 'Restore point created.' }) }
}

# apply of the pick lists whose keys are plain paths (installers, empty folders): each goes to the Recycle Bin after a check of its kind. Dry-run aware.
function Remove-PickedToBin([string]$Kind) {
  Use-Cm; $script:Freed = 0
  $r = Invoke-Each (Get-PickedKeys) { param($k)
    $isDir = Test-Path -LiteralPath $k -PathType Container
    if ($Kind -eq 'installer' -and ($k -notlike "$env:USERPROFILE\Downloads\*" -or $k -notmatch '(?i)\.(exe|msi)$' -or $isDir)) { throw 'not an installer of your Downloads folder' }
    if ($Kind -eq 'empty' -and (-not $isDir -or -not $k.StartsWith("$env:USERPROFILE\", 'OrdinalIgnoreCase') -or [Cm]::Size($k)[1] -ne 0)) { throw 'not an empty folder of your profile' }
    if ($Kind -eq 'gamesave') {
      $i = Get-SteamInfo
      if (-not $isDir -or -not $i -or $k -notmatch '(?i)^(.+)\\userdata\\\d+\\(\d+)$' -or $matches[1] -ne $i.steam -or $i.ids[$matches[2]] -or $SteamKeep -contains $matches[2]) { throw 'not a save folder of an uninstalled Steam game' }
    }
    $sz = if ($isDir) { if ($Kind -eq 'gamesave') { (Get-SizeOf $k)[0] } else { 0 } } else { (Get-Item -LiteralPath $k).Length }
    Invoke-Row "Recycle Bin: $k" { Remove-ToBin $k }
    $script:Freed += $sz
  }
  $r.bytes = [int64]$script:Freed
  Write-Each $r
}

# ---------- Batch E: cleaning items, old drivers, game leftovers, disk map ----------
function Stop-Script([string]$Msg) { [Console]::Error.WriteLine($Msg); exit 1 }

# Files (FileInfo) these cleaners delete for good (system junk: dumps, logs, thumbnails). A locked file is left alone, never forced.
# Same list for detect and apply, so the sizes match. detect {bytes,count[,note]}, apply {moved,bytes,ignored,failed}.
function Test-Unlocked([string]$P) { try { $f = [IO.File]::Open($P, 'Open', 'Read', 'None'); $f.Close(); $true } catch { $false } }
function Get-FilesUnder($Roots, [double]$OlderDays = 0, [string[]]$Ext, [bool]$Recurse = $true) {
  $cut = (Get-Date).AddDays(-$OlderDays)
  foreach ($r in $Roots) {
    if (-not (Test-Path -LiteralPath $r -PathType Container)) { continue }
    Get-ChildItem -LiteralPath $r -File -Recurse:$Recurse -Force -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $cut -and (-not $Ext -or $Ext -contains $_.Extension.ToLower()) }
  }
}
function Invoke-FileClean($Files, [bool]$Delete, $Roots) {
  $b = 0; $n = 0; $locked = 0; $failed = @()
  foreach ($f in @($Files | Where-Object { $_ })) {
    if (-not (Test-Unlocked $f.FullName)) { $locked++; continue }
    if ($Delete) {
      if ($DryRun) { [Console]::Error.WriteLine("[dry] delete $($f.FullName)") }
      else {
        try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop } catch { $failed += @{ path = $f.FullName; reason = 'in use' }; Write-DelLog 'failed' $f.FullName $_.Exception.Message; continue }
        Write-DelLog 'deleted' $f.FullName
      }
    }
    $b += $f.Length; $n++
  }
  if ($Delete -and -not $DryRun) { # empty subfolders left behind (never the roots themselves)
    foreach ($r in @($Roots | Where-Object { $_ -and (Test-Path -LiteralPath $_) })) {
      foreach ($d in (Get-ChildItem -LiteralPath $r -Directory -Recurse -Force -ErrorAction SilentlyContinue | Sort-Object { $_.FullName.Length } -Descending)) {
        if (-not (Get-ChildItem -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue)) { Remove-Item -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue; if (-not (Test-Path -LiteralPath $d.FullName)) { Write-DelLog 'deleted' $d.FullName 'empty folder' } }
      }
    }
  }
  if ($Delete) { return (Write-Json @{ moved = $n; bytes = [int64]$b; ignored = $locked + $failed.Count; failed = $failed }) }
  $o = @{ bytes = [int64]$b; count = $n }
  if ($locked) { $o.note = T "$locked fichier(s) verrouill\u00e9(s) laiss\u00e9(s) en place" "$locked locked file(s) left alone" }
  Write-Json $o
}
function Get-ThumbFiles { Get-ChildItem -LiteralPath "$env:LOCALAPPDATA\Microsoft\Windows\Explorer" -File -Force -Filter 'thumbcache_*.db' -ErrorAction SilentlyContinue }
$CrashRoots = "$env:LOCALAPPDATA\CrashDumps", "$env:windir\Minidump", "$env:ProgramData\Microsoft\Windows\WER\ReportArchive", "$env:ProgramData\Microsoft\Windows\WER\ReportQueue", "$env:LOCALAPPDATA\Microsoft\Windows\WER\ReportArchive", "$env:LOCALAPPDATA\Microsoft\Windows\WER\ReportQueue"
function Get-CrashFiles { Get-FilesUnder $CrashRoots; Get-Item -LiteralPath "$env:windir\MEMORY.DMP" -Force -ErrorAction SilentlyContinue }
# CBS / DISM / Panther setup logs older than 7 days (the live logs are newer, and locked ones are skipped anyway). WER reports are in crash-dumps.
function Get-WinLogFiles {
  Get-FilesUnder "$env:windir\Logs\CBS" 7 @('.log', '.cab') $false
  Get-FilesUnder "$env:windir\Logs\DISM" 7 @('.log') $false
  Get-FilesUnder "$env:windir\Panther" 7 @('.log') $true
}

# Windows Update cache: only downloads untouched for 24 h; the two services are stopped around the delete and started again (also if it fails).
function Invoke-WuClean([bool]$Delete) {
  Use-Cm
  $dir = "$env:windir\SoftwareDistribution\Download"
  if (-not (Test-Path -LiteralPath $dir)) { return (Write-Json @{ bytes = 0; count = 0 }) }
  $cut = (Get-Date).AddHours(-24); $failed = New-Object 'System.Collections.Generic.List[string]'
  if (-not $Delete) { $t = [Cm]::Old($dir, $cut, [string[]]@(), $false, $failed); return (Write-Json @{ bytes = $t[0]; count = $t[1] }) }
  $stopped = @()
  try {
    foreach ($n in 'wuauserv', 'bits') {
      $s = Get-Service -Name $n -ErrorAction SilentlyContinue
      if ($s -and $s.Status -eq 'Running') {
        if ($DryRun) { [Console]::Error.WriteLine("[dry] stop service $n"); $stopped += $n }
        else { try { Stop-Service -Name $n -Force -ErrorAction Stop; $s.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30)); $stopped += $n } catch { } }
      }
    }
    $t = [Cm]::Old($dir, $cut, [string[]]@(), (-not $DryRun), $failed, { param($how, $p, $note) Write-DelLog $how $p $note })
  } finally {
    foreach ($n in $stopped) { if ($DryRun) { [Console]::Error.WriteLine("[dry] start service $n") } else { Start-Service -Name $n -ErrorAction SilentlyContinue } }
  }
  Write-Json @{ moved = $t[1]; bytes = $t[0]; ignored = $t[2]; failed = @($failed | ForEach-Object { @{ path = $_; reason = 'in use' } }) }
}

# Bytes gained, never negative. [int64]0: with a plain 0 PowerShell picks the 32-bit Max, which throws above 2.1 GB.
function Get-Gain($Before, $After) { [math]::Max([int64]0, [int64]($Before - $After)) }

# Recycle Bin (all drives): size from the Shell, apply = Clear-RecycleBin per drive. Real emptying: no undo.
function Get-BinTotals { $n = 0; $b = 0; try { foreach ($it in (New-Object -ComObject Shell.Application).NameSpace(10).Items()) { $b += [int64]$it.Size; $n++ } } catch { }; @($b, $n) }
# What the bin holds, by original path (the name Windows shows may hide the extension: taken back from the stored file).
function Get-BinEntries {
  try {
    foreach ($it in (New-Object -ComObject Shell.Application).NameSpace(10).Items()) {
      $n = [string]$it.Name; $x = [IO.Path]::GetExtension([string]$it.Path)
      if ($x -and -not $it.IsFolder -and -not $n.EndsWith($x, 'OrdinalIgnoreCase')) { $n += $x }
      @{ id = [string]$it.Path; path = "$($it.ExtendedProperty('System.Recycle.DeletedFrom'))\$n" }
    }
  } catch { }
}
function Invoke-BinClean([bool]$Delete) {
  $t = Get-BinTotals
  if (-not $Delete) { return (Write-Json @{ bytes = [int64]$t[0]; count = $t[1] }) }
  $held = @(if (-not $DryRun) { Get-BinEntries })
  foreach ($e in $held) { Write-DelLog 'deleting' $e.path 'emptying the Recycle Bin' } # before: still listed if the script is stopped halfway
  foreach ($d in $Drives) {
    if ($DryRun) { [Console]::Error.WriteLine("[dry] Clear-RecycleBin $d") } else { Clear-RecycleBin -DriveLetter $d.Substring(0, 1) -Force -ErrorAction SilentlyContinue }
  }
  $left = if ($DryRun) { @(0, 0) } else { Get-BinTotals }
  if ($held.Count) { $still = @{}; foreach ($e in Get-BinEntries) { $still[$e.id] = $true }; foreach ($e in $held) { if ($still[$e.id]) { Write-DelLog 'failed' $e.path 'still in the Recycle Bin' } } }
  Write-Json @{ moved = $t[1] - $left[1]; bytes = (Get-Gain $t[0] $left[0]); failed = @() }
}

# Restore point storage of the system drive. MaxSpace comes from WMI (any language); absent / unreadable = hidden row.
function Get-ShadowCap {
  Use-Cm
  $g = [Cm]::VolumeGuid("$env:SystemDrive\")
  try { $s = @(Get-CimInstance Win32_ShadowStorage -ErrorAction Stop | Where-Object { $g -and $_.Volume.DeviceID -like "*$g*" })[0] } catch { return $null }
  if (-not $s) { return $null }
  @{ max = $(if ($s.MaxSpace -ge 4611686018427387904 -or $s.MaxSpace -lt 0) { $null } else { [int64]$s.MaxSpace }); total = [int64][IO.DriveInfo]::new("$env:SystemDrive\").TotalSize }
}
function Write-ShadowCap {
  $c = Get-ShadowCap
  if (-not $c) { return (Write-Hidden) }
  $now = if ($c.max) { "$(Get-Gb $c.max) ($([math]::Round(100 * $c.max / $c.total, 1)) %)" } else { T 'aucun (illimit\u00e9)' 'none (unlimited)' }
  Write-Json @{ state = [bool]($c.max -and $c.max -le $c.total * 0.051); note = (T "Plafond actuel : $now" "Current cap: $now") }
}
function Set-ShadowCap([string]$Size) {
  $d = $env:SystemDrive
  Invoke-Change "vssadmin resize shadowstorage /for=$d /on=$d /maxsize=$Size" { & vssadmin.exe resize shadowstorage "/for=$d" "/on=$d" "/maxsize=$Size" | Out-Null; if ($LASTEXITCODE -ne 0) { throw "vssadmin exit $LASTEXITCODE" } }
}
function Invoke-ShadowCapApply {
  $c = Get-ShadowCap
  if (-not $c -and -not $DryRun) { Stop-Script 'System Protection has no storage on the system drive' }
  Set-ShadowCap '5%'
  Write-DelLog 'ran' 'vssadmin: restore point storage capped at 5%' 'Windows may delete old restore points'
  Write-Json @{ prev = @{ drive = $env:SystemDrive; size = $(if ($c -and $c.max) { [string]$c.max } else { 'UNBOUNDED' }) } }
}
# The journal is a user-writable file and this runs as admin: only this drive and a plain size are accepted.
function Invoke-ShadowCapUndo {
  $size = '10%'
  if ($Prev -and $Prev.prev -and $Prev.prev.drive -eq $env:SystemDrive -and [string]$Prev.prev.size -match '^(UNBOUNDED|\d{9,18})$') { $size = [string]$Prev.prev.size }
  Set-ShadowCap $size
}

# Storage Sense on/off (HKCU policy value 01).
$StorageSense = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\StorageSense\Parameters\StoragePolicy'

# Old versions of apps that keep app-x.y.z folders side by side (Squirrel: Discord, Slack...), and Claude Code's versions folder. Keeps the newest, never one in use.
function Get-StaleVersions($Dirs, $Running) {
  $v = @($Dirs | Where-Object { $_.Name -match '^(app-)?\d+(\.\d+){1,3}$' } | Sort-Object { [version]($_.Name -replace '^app-', '') } -Descending)
  foreach ($d in ($v | Select-Object -Skip 1)) {
    if (@($Running | Where-Object { $_ -like "$($d.FullName)\*" -or $_ -eq $d.FullName })) { $script:Skipped += $d.Name } else { $d.FullName }
  }
}
function Get-OldAppVersions {
  $script:Skipped = @(); $script:Note = ''
  $running = @(Get-Process -ErrorAction SilentlyContinue | ForEach-Object { try { $_.Path } catch { } } | Where-Object { $_ })
  foreach ($a in Get-ChildItem -LiteralPath $env:LOCALAPPDATA -Directory -Force -ErrorAction SilentlyContinue) {
    Get-StaleVersions @(Get-ChildItem -LiteralPath $a.FullName -Directory -Force -Filter 'app-*' -ErrorAction SilentlyContinue) $running
  }
  Get-StaleVersions @(Get-ChildItem -LiteralPath "$env:USERPROFILE\.local\share\claude\versions" -Force -ErrorAction SilentlyContinue) $running
}

# Driver extraction folders left at the root of the system drive by GPU installers; one written in the last 24 h (installer running) is kept.
function Get-GpuInstallerFolders {
  Use-Cm; $script:Skipped = @(); $script:Note = ''; $cut = (Get-Date).AddHours(-24)
  foreach ($n in 'NVIDIA', 'AMD', 'Intel') {
    $p = "$env:SystemDrive\$n"
    if (Test-Path -LiteralPath $p -PathType Container) { if ([Cm]::Recent($p, $cut)) { $script:Skipped += $n } else { $p } }
  }
}

# NVIDIA app: downloaded installers under ota-artifacts (the ones written in the last 24 h are kept).
function Get-NvidiaArtifacts {
  Use-Cm; $script:Skipped = @(); $script:Note = ''
  $dir = "$env:ProgramData\NVIDIA Corporation\NVIDIA App\UpdateFramework\ota-artifacts"
  if (-not (Test-Path -LiteralPath $dir)) { return }
  $cut = (Get-Date).AddHours(-24); $recent = 0
  foreach ($c in Get-ChildItem -LiteralPath $dir -Force -ErrorAction SilentlyContinue) {
    if ($(if ($c.PSIsContainer) { [Cm]::Recent($c.FullName, $cut) } else { $c.LastWriteTime -ge $cut })) { $recent++ } else { $c.FullName }
  }
  if ($recent) { $script:Note = T "$recent \u00e9l\u00e9ment(s) r\u00e9cent(s) gard\u00e9(s)" "$recent recent item(s) kept" }
}

# VS Code extension folders that extensions.json does not list. Skipped while VS Code runs (an install may be half done) or if the list looks empty.
function Get-VscodeOrphans {
  $script:Skipped = @(); $script:Note = ''; $dir = "$env:USERPROFILE\.vscode\extensions"; $js = "$dir\extensions.json"
  if (-not (Test-Path -LiteralPath $js)) { return }
  if (@(Get-Process -Name Code -ErrorAction SilentlyContinue)) { $script:Skipped = @('VS Code'); return }
  $known = @{}
  try { foreach ($e in (Get-Content -Raw -LiteralPath $js | ConvertFrom-Json)) { $r = if ($e.relativeLocation) { [string]$e.relativeLocation } else { Split-Path -Leaf ([string]$e.location.path) }; $known[$r.ToLower()] = $true } } catch { return }
  if (-not $known.Count) { return }
  Get-ChildItem -LiteralPath $dir -Directory -Force -ErrorAction SilentlyContinue | Where-Object { -not $_.Name.StartsWith('.') -and -not $known[$_.Name.ToLower()] } | ForEach-Object FullName
}

# ----- Browsers (running ones are skipped and named) -----
$Browsers = @(
  @{ n = 'Chrome'; p = 'chrome'; kind = 'chromium'; root = "$env:LOCALAPPDATA\Google\Chrome\User Data" },
  @{ n = 'Edge'; p = 'msedge'; kind = 'chromium'; root = "$env:LOCALAPPDATA\Microsoft\Edge\User Data" },
  @{ n = 'Brave'; p = 'brave'; kind = 'chromium'; root = "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data" },
  @{ n = 'Opera'; p = 'opera'; kind = 'single'; root = "$env:APPDATA\Opera Software\Opera Stable" },
  @{ n = 'Opera GX'; p = 'opera'; kind = 'single'; root = "$env:APPDATA\Opera Software\Opera GX Stable" },
  @{ n = 'Firefox'; p = 'firefox'; kind = 'firefox'; root = "$env:APPDATA\Mozilla\Firefox\Profiles"; local = "$env:LOCALAPPDATA\Mozilla\Firefox\Profiles" })
# Only these files / folders are ever touched. Never Login Data, Web Data, Bookmarks, Local State...
$BrowserParts = @{
  cache = @{ chromium = 'Cache', 'Code Cache', 'GPUCache', 'DawnGraphiteCache', 'DawnWebGPUCache'; firefox = @('cache2') }
  cookies = @{ chromium = 'Network\Cookies', 'Network\Cookies-journal', 'Cookies', 'Cookies-journal'; firefox = 'cookies.sqlite', 'cookies.sqlite-wal' }
  history = @{ chromium = 'History', 'History-journal' }
}
function Get-BrowserPaths([string]$What) {
  $running = @(Get-Process -ErrorAction SilentlyContinue | ForEach-Object { $_.Name.ToLower() })
  $script:Skipped = @(); $script:Note = ''; $out = @()
  foreach ($b in $Browsers) {
    $base = if ($What -eq 'cache' -and $b.local) { $b.local } else { $b.root }
    if (-not (Test-Path -LiteralPath $base)) { continue }
    $rel = $BrowserParts[$What][$(if ($b.kind -eq 'firefox') { 'firefox' } else { 'chromium' })]
    if (-not $rel) { continue }
    if ($running -contains $b.p) { $script:Skipped += $b.n; continue }
    $profiles = switch ($b.kind) {
      'single' { @($base) }
      'firefox' { @(Get-ChildItem -LiteralPath $base -Directory -ErrorAction SilentlyContinue | ForEach-Object FullName) }
      default { @(Get-ChildItem -LiteralPath $base -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'Default' -or $_.Name -like 'Profile *' } | ForEach-Object FullName) }
    }
    foreach ($p in $profiles) { foreach ($r in $rel) { $out += Join-Path $p $r } }
    if ($What -eq 'cache' -and $b.kind -eq 'chromium') { $out += Join-Path $base 'ShaderCache'; $out += Join-Path $base 'GrShaderCache' }
  }
  if ($What -eq 'history') { $script:Note = T 'Firefox ignor\u00e9 : son historique est dans le m\u00eame fichier que les marque-pages' 'Firefox skipped: its history is in the same file as the bookmarks' }
  $out
}

# ----- Games: Steam leftovers of uninstalled games, shader caches of installed ones -----
# $null when Steam is missing or a library folder is unreachable (a game on an unplugged drive must not look uninstalled); the reason goes to $script:Note.
$SteamKeep = '7', '760', '241100', '353370', '250820' # Steam's own userdata folders (client config, screenshots, controller configs): never game saves
function Get-SteamInfo([string]$Steam) {
  if (-not $Steam) { $Steam = (Get-ItemProperty 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamPath }
  if (-not $Steam) { return $null }
  $Steam = $Steam -replace '/', '\'
  $libs = @($Steam); $vdf = "$Steam\steamapps\libraryfolders.vdf"
  if (Test-Path -LiteralPath $vdf) { foreach ($m in [regex]::Matches((Get-Content -Raw -LiteralPath $vdf), '"path"\s+"([^"]+)"')) { $libs += ($m.Groups[1].Value -replace '\\\\', '\') } }
  $libs = @($libs | Group-Object | ForEach-Object { $_.Group[0] }) # registry and vdf may spell a path in different cases
  foreach ($l in $libs) { if (-not (Test-Path -LiteralPath "$l\steamapps")) { $script:Note = (T 'Steam ignor\u00e9 : biblioth\u00e8que introuvable (disque d\u00e9branch\u00e9 ?) ' 'Steam skipped: library not found (unplugged drive?) ') + $l; return $null } }
  $ids = @{}
  foreach ($l in $libs) { foreach ($f in Get-ChildItem -LiteralPath "$l\steamapps" -Filter 'appmanifest_*.acf' -File -ErrorAction SilentlyContinue) { if ($f.Name -match '^appmanifest_(\d+)\.acf$') { $ids[$matches[1]] = $true } } }
  @{ steam = $Steam; libs = $libs; ids = $ids }
}
# steamapps\<Sub>\<appid> folders whose game is (or is not) installed in any library.
function Get-SteamAppDirs([string]$Sub, [bool]$Installed, $Info) {
  if (-not $Info) { return }
  foreach ($l in $Info.libs) {
    foreach ($d in Get-ChildItem -LiteralPath "$l\steamapps\$Sub" -Directory -ErrorAction SilentlyContinue) { if ($d.Name -match '^\d+$' -and ([bool]$Info.ids[$d.Name] -eq $Installed) -and ($Installed -or $SteamKeep -notcontains $d.Name)) { $d.FullName } }
  }
}
# Installed games' shader caches (games rebuild them) + Windows' DirectX cache + AMD's. NVIDIA's own are in gpu-shader-caches. Uninstalled games' caches are in game-leftovers.
function Get-GameShaderCaches {
  $script:Skipped = @(); $script:Note = ''; $l = $env:LOCALAPPDATA
  Get-SteamAppDirs 'shadercache' $true (Get-SteamInfo)
  "$l\D3DSCache", "$l\AMD\DxCache", "$l\AMD\DxcCache", "$l\AMD\GLCache", "$l\AMD\VkCache"
}
function Get-GameLeftovers {
  $script:Skipped = @(); $script:Note = T 'Epic Games : pas g\u00e9r\u00e9 (aucun rep\u00e9rage fiable des restes)' 'Epic Games: not handled (no reliable way to spot leftovers)'
  $i = Get-SteamInfo
  foreach ($s in 'shadercache', 'workshop\content', 'compatdata') { Get-SteamAppDirs $s $false $i }
}
# Steam Cloud save folders (userdata\<user>\<appid>) of games no longer installed. Never ticked: they may be the only copy.
function Get-GameSaveRows {
  $script:Note = ''; $i = Get-SteamInfo
  if (-not $i) { return (Write-ListRows @() $script:Note) }
  $rows = @()
  foreach ($u in Get-ChildItem -LiteralPath "$($i.steam)\userdata" -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d+$' }) {
    foreach ($d in Get-ChildItem -LiteralPath $u.FullName -Directory -ErrorAction SilentlyContinue) {
      if ($d.Name -notmatch '^\d+$' -or $SteamKeep -contains $d.Name -or $i.ids[$d.Name]) { continue }
      $s = Get-SizeOf $d.FullName
      if ($s[1] -eq 0) { continue }
      $rows += @{ key = $d.FullName; label = "Steam $Dot AppID $($d.Name)"; sub = "$(T 'sauvegardes de jeu' 'game saves') $Dot $(Get-Gb $s[0]) $Dot $($d.FullName)"; checked = $false; b = $s[0] }
    }
  }
  Write-ListRows @($rows | Sort-Object { $_.b } -Descending) $(if ($rows) { T 'Seuls les jeux d\u00e9sinstall\u00e9s sont list\u00e9s. Rien n''est coch\u00e9 : une sauvegarde supprim\u00e9e est perdue si elle n''est pas dans le cloud Steam.' 'Only uninstalled games are listed. Nothing is ticked: a deleted save is lost unless Steam Cloud has it.' })
}

# ----- Windows.old and friends: removed by Windows' own Disk Cleanup handlers (sagerun), never by hand -----
function Get-WinOldFolders { foreach ($n in 'Windows.old', '$Windows.~BT', '$Windows.~WS') { $p = "$env:SystemDrive\$n"; if (Test-Path -LiteralPath $p) { $p } } }
function Get-WinOldBytes { Use-Cm; $b = 0; foreach ($p in Get-WinOldFolders) { $b += [Cm]::Size($p)[0] }; $b }
function Invoke-WinOldClean {
  if (-not $DryRun -and -not (Test-Admin)) { Stop-Script 'needs administrator' }
  $before = Get-WinOldBytes
  $vc = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VolumeCaches'
  $keys = @(@('Previous Installations', 'Temporary Setup Files') | Where-Object { Test-Path -LiteralPath "$vc\$_" })
  foreach ($k in $keys) { Write-Reg "$vc\$k" 'StateFlags0099' 2 'DWord' }
  $old = @(Get-WinOldFolders)
  Write-DelLog 'running' "cleanmgr /sagerun:99 ($($keys -join ', '))" ($old -join ', ')
  try {
    if ($DryRun) { [Console]::Error.WriteLine('[dry] cleanmgr /sagerun:99') } else { Start-Process -FilePath cleanmgr.exe -ArgumentList '/sagerun:99' -Wait -WindowStyle Hidden }
  } finally { foreach ($k in $keys) { Write-Reg "$vc\$k" 'StateFlags0099' $null $null } }
  $after = if ($DryRun) { $before } else { Get-WinOldBytes }
  foreach ($p in $old) { if (Test-Path -LiteralPath $p) { Write-DelLog 'failed' $p 'still there, entirely or partly' } else { Write-DelLog 'deleted' $p 'by Disk Cleanup' } }
  Write-Json @{ moved = $keys.Count; bytes = (Get-Gain $before $after); failed = @() }
}

# ----- Hibernation file -----
function Write-HibernateState {
  $v = Get-RegVal 'HKLM:\SYSTEM\CurrentControlSet\Control\Power' 'HibernateEnabled'
  $on = [bool]($v -and [int]$v.v -ne 0)
  $o = @{ state = (-not $on) }
  if ($on) {
    $f = [IO.FileInfo]"$env:SystemDrive\hiberfil.sys"
    $gb = if ($f.Exists) { Get-Gb $f.Length } else { '?' }
    $o.note = T "Lib\u00e8re ~$gb ; le PC ne pourra plus hiberner (D\u00e9marrage rapide d\u00e9sactiv\u00e9 aussi)" "Frees ~$gb; the PC will no longer hibernate (Fast Startup is turned off too)"
  }
  Write-Json $o
}

# ----- Old driver packages (the DriverStore Explorer idea) -----
# pnputil /enum-drivers parsed by line position (labels are translated): published name, original name, provider, class, then the "date version" line.
function Get-DriverPkgs {
  $pk = @(); $cur = @()
  foreach ($line in (@(& pnputil.exe /enum-drivers 2>$null) + '')) {
    if ($line.Trim() -eq '') {
      if ($cur.Count -ge 4 -and $cur[0] -match '^oem\d+\.inf$') {
        $dv = $cur | Where-Object { $_ -match '^(\d{2}/\d{2}/\d{4})\s+(\d+(\.\d+)+)' } | Select-Object -First 1
        if ($dv -and $dv -match '^(\d{2}/\d{2}/\d{4})\s+(\d+(\.\d+)+)') {
          $d = [datetime]::ParseExact($matches[1], 'MM/dd/yyyy', [Globalization.CultureInfo]::InvariantCulture); $vs = $matches[2]
          $pk += [pscustomobject]@{ Pub = $cur[0]; Orig = $cur[1]; Prov = $cur[2]; Class = $cur[3]; Date = $d; VerText = $vs; Ver = $(try { [version]$vs } catch { [version]'0.0' }) }
        }
      }
      $cur = @(); continue
    }
    if ($line -match ':') { $cur += ($line -split ':', 2)[1].Trim() }
  }
  $pk
}
# Packages older than the newest of their (original name, provider, class) group and not used by any device.
function Get-OldDrivers {
  $inUse = @{}
  foreach ($d in Get-CimInstance Win32_PnPSignedDriver -ErrorAction SilentlyContinue) { if ($d.InfName) { $inUse[([string]$d.InfName).ToLower()] = $true } }
  foreach ($g in (Get-DriverPkgs | Group-Object { "$($_.Orig)|$($_.Prov)|$($_.Class)".ToLower() })) {
    $s = @($g.Group | Sort-Object @{ e = 'Date'; Descending = $true }, @{ e = 'Ver'; Descending = $true })
    foreach ($p in ($s | Select-Object -Skip 1)) { if (-not $inUse[$p.Pub.ToLower()]) { $p | Add-Member -NotePropertyName Newest -NotePropertyValue $s[0] -PassThru } }
  }
}
function Get-DriverBytes([string]$Pub) {
  $k = Get-Item -LiteralPath "HKLM:\SYSTEM\DriverDatabase\DriverInfFiles\$Pub" -ErrorAction SilentlyContinue
  $pkg = if ($k) { @($k.GetValue(''))[0] }
  $dir = "$env:windir\System32\DriverStore\FileRepository\$pkg"
  if ($pkg -and (Test-Path -LiteralPath $dir)) { Use-Cm; [Cm]::Size($dir)[0] } else { 0 }
}
function Get-DriverRows {
  $rows = @(Get-OldDrivers | ForEach-Object {
    $b = Get-DriverBytes $_.Pub
    @{ key = "$($_.Pub)`t$($_.Orig)"; label = "$($_.Prov) $Dot $($_.Class) $Dot $($_.VerText)"; sub = "$($_.Pub) $Dot $(Get-Gb $b) $Dot $(T 'remplac\u00e9 par' 'replaced by') $($_.Newest.VerText) ($($_.Newest.Date.ToString('yyyy-MM-dd')))"; checked = $false; b = $b; disp = [int]($_.Class -match 'Display|Affichage') } })
  $total = 0; foreach ($r in $rows) { $total += $r.b }
  Write-ListRows @($rows | Sort-Object @{ e = { $_.disp }; Descending = $true }, @{ e = { $_.b }; Descending = $true } | Select-Object -First 300) $(if ($rows) { T "$(Get-Gb $total) r\u00e9cup\u00e9rables. Les pilotes utilis\u00e9s et la version la plus r\u00e9cente de chaque s\u00e9rie sont gard\u00e9s ; rien n'est coch\u00e9." "$(Get-Gb $total) recoverable. Drivers in use and the newest of each series are kept; nothing is ticked." })
}
function Remove-DriversPicked {
  $cur = @{}; foreach ($p in Get-OldDrivers) { $cur[$p.Pub.ToLower()] = $p } # re-checked now: what the scan listed may have changed
  $script:Freed = 0
  $r = Invoke-Each (Get-PickedKeys) { param($k)
    $pub = ($k -split "`t")[0]
    if ($pub -notmatch '^oem\d+\.inf$' -or -not $cur[$pub.ToLower()]) { throw (T 'plus un ancien pilote inutilis\u00e9' 'no longer an old unused driver') }
    $sz = Get-DriverBytes $pub
    Invoke-Row "pnputil /delete-driver $pub" { $o = & pnputil.exe /delete-driver $pub 2>&1 | Out-String; if ($LASTEXITCODE -ne 0) { throw $o.Trim() } } "driver $($k -replace "`t", ' ') $($cur[$pub.ToLower()].VerText)"
    $script:Freed += $sz
  }
  $r.bytes = [int64]$script:Freed
  Write-Each $r
}

# ----- Disk map: two levels under a drive or a folder, for the treemap -----
# No keys: the drives (instant). With a key (Rust hands over the folder of the row the user clicked): {root, bytes, rows:[{path,bytes,label,lvl,p?,drill}]}.
# lvl 1 = folder under the root, lvl 2 = folder under a lvl-1 one (p = its parent's row number); drill false = a remainder, not a folder.
function Get-DiskMap {
  Use-Cm
  $k = Get-PickedKeys
  if ($null -eq $k) {
    $rows = @(foreach ($d in $Drives) { $i = [IO.DriveInfo]$d; if ($i.IsReady) { @{ path = $d; bytes = [int64]($i.TotalSize - $i.AvailableFreeSpace); label = "$($d.Substring(0, 2)) $($i.VolumeLabel)".Trim(); lvl = 0; drill = $true } } })
    return (Write-Json @{ rows = $rows })
  }
  $root = [string]@($k)[0] # a single key comes back as a plain string, not a list
  if ($root -notmatch '^[A-Za-z]:\\' -or $root -match '\.\.' -or -not [IO.Directory]::Exists($root) -or $Drives -notcontains $root.Substring(0, 3)) { Stop-Script 'not a folder of a local drive' }
  $deep = $root.TrimEnd('\')
  $t = [Cm]::Tree([string[]]@(if ($root.Length -le 3) { $deep + '\' } else { $deep }), $deep)
  $l1 = @{}; $l2 = @{}
  foreach ($e in $t.GetEnumerator()) {
    $p = $e.Key.TrimEnd('\')
    if ($p -ieq $deep -or -not $p.StartsWith($deep + '\', 'OrdinalIgnoreCase')) { continue }
    $n = $p.Substring($deep.Length + 1).Split('\').Count
    if ($n -eq 1) { $l1[$p] = [int64]$e.Value } elseif ($n -eq 2) { $l2[$p] = [int64]$e.Value }
  }
  $kids = @{}
  foreach ($e in $l2.GetEnumerator()) { $par = [IO.Path]::GetDirectoryName($e.Key); if (-not $kids[$par]) { $kids[$par] = @() }; $kids[$par] += $e }
  $sorted = @($l1.GetEnumerator() | Sort-Object Value -Descending)
  $rows = @(); $total = 0
  foreach ($e in ($sorted | Select-Object -First 12)) {
    $g = $rows.Count
    $rows += @{ path = $e.Key; bytes = $e.Value; label = [IO.Path]::GetFileName($e.Key); lvl = 1; drill = $true }
    $sum = 0
    foreach ($c in @($kids[$e.Key] | Sort-Object Value -Descending | Select-Object -First 4)) { $rows += @{ path = $c.Key; bytes = $c.Value; label = [IO.Path]::GetFileName($c.Key); lvl = 2; p = $g; drill = $true }; $sum += $c.Value }
    if ($sum -gt 0 -and $e.Value - $sum -gt 0) { $rows += @{ path = $e.Key; bytes = [int64]($e.Value - $sum); label = (T 'reste' 'rest'); lvl = 2; p = $g; drill = $false } }
  }
  foreach ($e in $sorted) { $total += $e.Value }
  $other = 0; foreach ($e in ($sorted | Select-Object -Skip 12)) { $other += $e.Value }
  if ($other -gt 0) { $rows += @{ path = $root; bytes = [int64]$other; label = (T '(autres dossiers)' '(other folders)'); lvl = 1; drill = $false } }
  $loose = 0; try { foreach ($f in ([IO.DirectoryInfo]$root).EnumerateFiles()) { $loose += $f.Length } } catch { }
  if ($loose -gt 0) { $rows += @{ path = $root; bytes = [int64]$loose; label = (T '(fichiers ici)' '(files here)'); lvl = 1; drill = $false }; $total += $loose }
  Write-Json @{ root = $root; bytes = [int64]$total; rows = $rows }
}
