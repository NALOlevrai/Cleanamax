# Shared PowerShell helpers, prepended by Rust to every catalog script (after $Drives). No here-strings: the script is fed through stdin.
# C# part: cm.cs, passed in $env:CM_SRC and compiled only when a script calls Use-Cm.
function Use-Cm { if (-not ('Cm' -as [type])) { Add-Type -TypeDefinition $env:CM_SRC } }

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
  $text = [Text.Encoding]::UTF8.GetString([byte[]]@($AnalysedHex -split '(..)' | Where-Object { $_ } | ForEach-Object { [Convert]::ToByte($_, 16) }))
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
