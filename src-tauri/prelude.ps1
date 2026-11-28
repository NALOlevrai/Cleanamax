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
    @{ name = $_.Name; mode = $(switch ($_.StartMode) { 'Auto' { if ($_.DelayedAutoStart) { 'delayed-auto' } else { 'auto' } } 'Manual' { 'demand' } default { $_.StartMode.ToLower() } }) }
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
