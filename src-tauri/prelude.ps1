# Shared PowerShell helpers, prepended by Rust to every catalog script (after $Drives). No here-strings: the script is fed through stdin.
# C# part: cm.cs, passed in $env:CM_SRC and compiled only when a script calls Use-Cm.
function Use-Cm { if (-not ('Cm' -as [type])) { Add-Type -TypeDefinition $env:CM_SRC } }

# Rust passes lists as hex (no quote or syntax character can get into the script).
function ConvertFrom-Hex([string]$Hex) { [Text.Encoding]::UTF8.GetString([byte[]]@($Hex -split '(..)' | Where-Object { $_ } | ForEach-Object { [Convert]::ToByte($_, 16) })) }

# Send one file or folder to the Recycle Bin (never a permanent delete). Throws if it is still there afterwards.
function Remove-ToBin([string]$Path) {
  if ($Path -notmatch '^[A-Za-z]:\\[^\\]') { throw "refusing a relative path or drive root: $Path" } # "C:" alone would mean the current folder
  $p = [IO.Path]::GetFullPath($Path)
  if (-not (Test-Path -LiteralPath $p)) { return }
  Use-Cm
  $r = [Cm]::Trash($p)
  if (Test-Path -LiteralPath $p) { throw "not moved to the Recycle Bin (code $r)" }
}

# detect output: {bytes,count,paths[,skipped]} for a list of folders (only existing ones are kept).
function Write-Stats($Paths) {
  Use-Cm
  $Paths = @($Paths | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -Unique)
  $b = 0; $n = 0
  foreach ($p in $Paths) { $s = [Cm]::Size($p); $b += $s[0]; $n += $s[1] }
  $o = @{ bytes = [int64]$b; count = [int64]$n; paths = $Paths }
  if ($script:Skipped) { $o.skipped = @($script:Skipped) }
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
    try { $sz = if (Test-Path -LiteralPath $p) { [Cm]::Size($p)[0] } else { 0 }; Remove-ToBin $p; $moved++; $bytes += $sz } catch { $failed += @{ path = $p; reason = $_.Exception.Message } }
  }
  @{ moved = $moved; bytes = [int64]$bytes; failed = $failed } | ConvertTo-Json -Compress -Depth 3
}

# detect output for list items: {rows:[{path,bytes}],bytes,count}, biggest first.
function Write-Rows($Rows) {
  $Rows = @($Rows)
  $sum = 0; foreach ($r in $Rows) { $sum += $r.bytes }
  @{ rows = $Rows; bytes = [int64]$sum; count = $Rows.Count } | ConvertTo-Json -Compress -Depth 4
}

# User temp: a top-level file goes if not written for 24 h; a top-level folder goes whole only if nothing inside was written for 24 h
# (apps using temp live stay intact). Folders named like a running process are also kept. $Delete = $false: detect
# {bytes,count,skipped}; $true: apply {moved,ignored,failed}. Same walk, same numbers.
function Invoke-TempClean([bool]$Delete) {
  Use-Cm
  $running = @(Get-Process | ForEach-Object { $_.Name.ToLower() })
  $skip = @(); $skipped = @()
  foreach ($d in Get-ChildItem -LiteralPath $env:TEMP -Directory -Force -ErrorAction SilentlyContinue) {
    $key = ($d.Name -replace '\s', '').ToLower()
    if ($key.Length -ge 4 -and @($running | Where-Object { $_.StartsWith($key) })) { $skip += $d.Name; $skipped += $d.Name }
  }
  $failed = New-Object 'System.Collections.Generic.List[string]'
  $t = [Cm]::Old($env:TEMP, (Get-Date).AddHours(-24), [string[]]$skip, $Delete, $failed)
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
  Use-Cm
  $roots = @($env:USERPROFILE) + @($Drives | Where-Object { $_ -ne "$env:SystemDrive\" })
  $v = foreach ($r in $roots) { [Cm]::Videos($r, 500MB) }
  $v | ForEach-Object { $b, $p = $_ -split '\|', 2; @{ path = $p; bytes = [int64]$b } } | Sort-Object { $_.bytes } -Descending | Select-Object -First 20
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
    if ($null -eq $V) { Remove-ItemProperty -LiteralPath $P -Name $N -ErrorAction SilentlyContinue }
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
function Write-ListRows($Rows) { @{ rows = @($Rows); count = @($Rows).Count } | ConvertTo-Json -Compress -Depth 5 }
function Get-PickedKeys { if ($null -ne $AnalysedHex) { @((ConvertFrom-Hex $AnalysedHex) -split "`n" | Where-Object { $_ }) } else { $null } }
# Keys to work on: the picked rows, else (undo from the "Annuler" toast) the ones the last apply recorded in $Prev.
function Get-Targets { $k = Get-PickedKeys; if ($null -ne $k) { $k } elseif ($Prev -and $Prev.prev) { @(@($Prev.prev) | ForEach-Object { $_.key }) } else { @() } }
function Get-PrevFor([string]$Key) { if ($Prev -and $Prev.prev) { @($Prev.prev) | Where-Object { $_.key -eq $Key } | Select-Object -First 1 } }
function Invoke-Row([string]$What, [scriptblock]$Do) { if ($DryRun) { [Console]::Error.WriteLine("[dry] $What") } else { $ErrorActionPreference = 'Stop'; & $Do } }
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
  }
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
function Get-SvcRows {
  $memo = Get-SvcMemo
  foreach ($s in Get-CimInstance Win32_Service | Where-Object { $_.StartMode -eq 'Auto' -or ($memo.ContainsKey($_.Name) -and $_.StartMode -eq 'Manual') }) {
    if (-not (Test-SvcEligible $s)) { continue }
    $co = Get-Company (Get-ExePath $s.PathName)
    @{ key = "svc`t$($s.Name)"; label = $s.DisplayName; sub = "$($s.Name)$(if ($co) { " $Dot $co" })"; state = ($s.StartMode -eq 'Auto') }
  }
}
# Disable = manual start (no auto-start, but anything that needs it can still start it).
function Set-SvcKey([string]$Key, [bool]$Enable) {
  $f = $Key -split "`t"; $name = $f[1]
  $s = Get-CimInstance Win32_Service | Where-Object { $f[0] -eq 'svc' -and $_.Name -eq $name } | Select-Object -First 1
  if (-not $s -or -not (Test-SvcEligible $s)) { throw 'service not found or not eligible' }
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
    Invoke-Row "OneDrive: $($o.setup) /uninstall" { Get-Process OneDrive -ErrorAction SilentlyContinue | Stop-Process -Force; $p = Start-Process -FilePath $o.setup -ArgumentList '/uninstall' -Wait -PassThru; if ($p.ExitCode -ne 0) { throw "uninstaller exit $($p.ExitCode)" } }
    return
  }
  $pkg = Get-BloatPackages | Where-Object { $f[0] -eq 'appx' -and $_.PackageFullName -eq $f[1] } | Select-Object -First 1
  if (-not $pkg) { throw 'package not found or not in the list' }
  Invoke-Row "Remove-AppxPackage $($pkg.PackageFullName)" { Remove-AppxPackage -Package $pkg.PackageFullName }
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
          @{ key = "uninstall`t$path"; label = $name; sub = (T 'Introuvable : ' 'Missing: ') + $miss[0][0]; checked = $true }
        }
      } else {
        $exe = Get-ExePath ([string]$k.GetValue(''))
        if ($exe -and (Test-Missing $exe) -and -not (Test-Critical $exe $k.PSChildName)) { @{ key = "apppath`t$path"; label = $k.PSChildName; sub = (T 'Introuvable : ' 'Missing: ') + $exe; checked = $true } }
      }
    }
  }
}
function Get-RunRows {
  foreach ($root in $RegRoots.Run) {
    $k = Get-Item -LiteralPath $root -ErrorAction SilentlyContinue; if (-not $k) { continue }
    foreach ($n in $k.GetValueNames()) {
      $exe = Get-ExePath ([string]$k.GetValue($n, $null, 'DoNotExpandEnvironmentNames'))
      if ($n -and $exe -and (Test-Missing $exe) -and -not (Test-Critical $exe $n)) { @{ key = "runval`t$root`t$n"; label = $n; sub = (T 'Introuvable : ' 'Missing: ') + $exe; checked = $true } }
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
      if ($t -and (Test-Missing $t) -and -not (Test-Critical $t $f.BaseName)) { @{ key = $f.FullName; label = $f.BaseName; sub = (T 'Cible introuvable : ' 'Target missing: ') + $t; checked = $true } }
    }
  }
}
function ConvertTo-RegExe([string]$P) { $P -replace '^HKLM:\\', 'HKLM\' -replace '^HKCU:\\', 'HKCU\' }
# apply: export, then remove. Nothing is removed unless its export worked. prev = the backup folder, for undo.
function Remove-RegPicked {
  $dir = Join-Path $RegBackups (Get-Date -Format 'yyyy-MM-dd_HHmmss'); $st = @{ n = 0; done = @{} }
  $r = Invoke-Each (Get-PickedKeys) {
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
    Invoke-Row "remove $path $(if ($isVal) { $f[2] })" { if ($isVal) { Remove-ItemProperty -LiteralPath $path -Name $f[2] } else { Remove-Item -LiteralPath $path -Recurse -Force } }
  }
  $r.prev = @{ dir = $dir }
  Write-Each $r
}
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

# Times every server (3 rounds x 5 domains, one background job per server so a blocked one cannot hold the others, 20 s at most).
# Returns hashtables {label, ip, prov, auto, primary, n (answers of 15), avg, min, max, verdict}.
function Get-DnsBench {
  $t = @(); $known = @()
  foreach ($p in $DnsProv) {
    $known += $p.ips
    for ($k = 0; $k -lt $p.bench; $k++) { $t += @{ label = "$($p.n) $($p.ips[$k])"; ip = $p.ips[$k]; prov = $p.n; auto = $p.auto; primary = ($k -eq 0) } }
  }
  foreach ($nic in Get-Nics) { foreach ($ip in Get-NicDns $nic) {
    $x = $t | Where-Object { $_.ip -eq $ip } | Select-Object -First 1
    if ($x) { if ($x.label -notlike '*(*') { $x.label += T ' (actuel)' ' (current)' } } else { $t += @{ label = (T 'Actuel ' 'Current ') + $ip; ip = $ip; prov = ''; auto = $false; primary = $false } }
  } }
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
    if ($ok.Count) { $m = $ok | Measure-Object -Average -Minimum -Maximum; $x.avg = $m.Average; $x.min = $m.Minimum; $x.max = $m.Maximum }
  }
  $live = @($t | Where-Object { $_.n -ge 8 })
  $best = if ($live) { ($live | Sort-Object { $_.avg } | Select-Object -First 1).avg }
  foreach ($x in $t) {
    $x.verdict = if ($x.n -lt 8) { T 'Bloqu\u00e9' 'Blocked' } elseif ($x.avg -le $best) { T 'Le plus rapide' 'Fastest' } elseif ($x.avg -gt [math]::Max(2 * $best, $best + 30)) { T 'Lent ici' 'Slow here' } else { 'Stable' }
  }
  $t
}
# dns-benchmark detect (list, read-only).
function Write-DnsBench {
  $rows = @(Get-DnsBench | ForEach-Object {
    $v = if ($_.n -ge 1) { '{0:N0} ms ({1:N0}-{2:N0})' -f $_.avg, $_.min, $_.max } else { '-' }
    if ($_.n -lt 15) { $v += " $Dot " + ((T '{0} r\u00e9ponses sur 15' '{0} answers out of 15') -f $_.n) }
    @{ label = $_.label; value = "$v $Dot $($_.verdict)"; ok = $(if ($_.verdict -in 'Stable', 'Fastest', 'Le plus rapide') { $true } else { $false }) }
  })
  Write-Info (T 'Test sur 15 requ\u00eates par serveur' '15 queries per server') $null $null $rows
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
# dns-fastest apply: time the servers, give the best provider's pair to every active adapter (IPv4). prev = what each adapter had.
function Set-FastestDns {
  $nics = @(Get-Nics); if (-not $nics) { [Console]::Error.WriteLine('no active adapter'); exit 1 }
  $best = Get-DnsBench | Where-Object { $_.auto -and $_.primary -and $_.n -ge 12 } | Sort-Object { $_.avg } | Select-Object -First 1
  if (-not $best) { [Console]::Error.WriteLine('no DNS answered well enough'); exit 1 }
  $pair = ($DnsProv | Where-Object { $_.n -eq $best.prov }).ips
  $prev = @()
  foreach ($n in $nics) {
    $prev += @{ guid = [string]$n.NetAdapter.InterfaceGuid; alias = $n.InterfaceAlias; servers = @(Get-NicStatic $n) }
    Invoke-Change "DNS of $($n.InterfaceAlias): $($pair -join ', ')" { Set-DnsClientServerAddress -InterfaceIndex $n.InterfaceIndex -ServerAddresses $pair -ErrorAction Stop }
  }
  Invoke-Change 'flush DNS cache' { Clear-DnsClientCache }
  Write-Json @{ prev = $prev }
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
    Invoke-Row "pnputil /remove-device $k" { $o = & pnputil.exe /remove-device $k 2>&1 | Out-String; if ($LASTEXITCODE -ne 0) { throw $o.Trim() } }
  })
}

# Measures with a baseline: the first value is kept in %APPDATA%\Cleanamax\baseline.json, later runs show the gap.
function Write-Measure([string]$Key, [double]$Now, [string]$Unit, [int]$Dec) {
  $file = "$env:APPDATA\Cleanamax\baseline.json"
  $b = @{}
  try { foreach ($p in (Get-Content -Raw -LiteralPath $file -ErrorAction Stop | ConvertFrom-Json).PSObject.Properties) { $b[$p.Name] = $p.Value } } catch { }
  $o = @{ text = "{0} {1}" -f [math]::Round($Now, $Dec), $Unit }
  if ($b.ContainsKey($Key)) {
    $v = [double]$b[$Key].v; $d = $Now - $v
    $o.note = (T 'Au d\u00e9part : {0} {1} (le {2}) {3} \u00e9cart {4}{5}' 'At the start: {0} {1} ({2}) {3} change {4}{5}') -f [math]::Round($v, $Dec), $Unit, $b[$Key].d, $Dot, $(if ($d -gt 0) { '+' } else { '' }), [math]::Round($d, $Dec)
    $o.ok = ($Now -le $v * 1.1)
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
  Write-Measure 'ram' (($o.TotalVisibleMemorySize - $o.FreePhysicalMemory) / 1MB) (T 'Go' 'GB') 1
}
function Get-TimerMeasure { Use-Cm; Write-Measure 'timer' (([Hw]::Timer())[2] / 10000) 'ms' 2 }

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
  $lines = @(winget upgrade --accept-source-agreements 2>&1 | Out-String -Stream | ForEach-Object { ($_ -split "`r")[-1] })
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
function Write-WingetRows { $r = Get-WingetRows; if ($null -eq $r) { Write-Hidden } else { Write-ListRows $r } }
function Update-WingetPicked {
  Write-Each (Invoke-Each (Get-PickedKeys) { param($k)
    $id, $src = $k -split "`t"
    if ($id -notmatch '^[A-Za-z0-9][A-Za-z0-9._+-]*$' -or ($src -and $src -notin 'winget', 'msstore')) { throw 'bad package id' }
    $a = @('upgrade', '--id', $id, '--exact', '--silent', '--accept-package-agreements', '--accept-source-agreements'); if ($src) { $a += '--source', $src }
    Invoke-Row "winget $($a -join ' ')" { $o = & winget @a 2>&1 | Out-String; if ($LASTEXITCODE -ne 0) { throw ($o -split '[\r\n]+' | Where-Object { $_.Trim() } | Select-Object -Last 1) } }
  })
}

# ----- Home -----
function Write-Freed { $b = 0; try { $b = [int64](Get-Content -Raw -LiteralPath "$env:APPDATA\Cleanamax\freed.json" -ErrorAction Stop | ConvertFrom-Json).bytes } catch { }; @{ bytes = $b } | ConvertTo-Json -Compress }
