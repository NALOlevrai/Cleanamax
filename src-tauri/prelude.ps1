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
# One failure never stops the others. Output: {moved:N, failed:[{path,reason}]}
function Remove-AllToBin {
  if ($null -eq $AnalysedHex) { throw 'scan first' }
  $text = ConvertFrom-Hex $AnalysedHex
  $moved = 0; $failed = @()
  foreach ($p in ($text -split "`n" | Where-Object { $_ })) {
    try { Remove-ToBin $p; $moved++ } catch { $failed += @{ path = $p; reason = $_.Exception.Message } }
  }
  @{ moved = $moved; failed = $failed } | ConvertTo-Json -Compress -Depth 3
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
  if ($Delete) { @{ moved = $t[1]; ignored = $t[2]; failed = @($failed | ForEach-Object { @{ path = $_; reason = 'in use' } }) } | ConvertTo-Json -Compress -Depth 3 }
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
