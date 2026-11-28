# Real tests of the batch E cleaners on dummy folders under %TEMP%\cleanamax-dummy (nothing else is touched; dummies sent to the Recycle Bin stay there).
# Usage: powershell -NoProfile -ExecutionPolicy Bypass -File tools\test-dummies.ps1
$ErrorActionPreference = 'Stop'
$src = Join-Path $PSScriptRoot '..\src-tauri'
$env:CM_SRC = Get-Content -Raw (Join-Path $src 'cm.cs')
$Drives = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object { $_.DeviceID + '\' })
. (Join-Path $src 'prelude.ps1')
$fails = 0
function Check([string]$Name, $Ok) { if ($Ok) { "ok    $Name" } else { "FAIL  $Name"; $script:fails++ } }
function New-File([string]$P, [int]$Kb = 4, [int]$HoursOld = 0) { New-Item -ItemType Directory -Force -Path (Split-Path $P) | Out-Null; [IO.File]::WriteAllBytes($P, (New-Object byte[] ($Kb * 1KB))); $old = (Get-Date).AddHours(-$HoursOld); (Get-Item -LiteralPath $P).LastWriteTime = $old; (Get-Item -LiteralPath (Split-Path $P)).LastWriteTime = $old }
$root = "$env:TEMP\cleanamax-dummy"
if (Test-Path $root) { Remove-Item -LiteralPath $root -Recurse -Force }
New-Item -ItemType Directory -Path $root | Out-Null
$json = { param($s) $s | ConvertFrom-Json }

# 1. Temp rule on a dummy folder: old file and cold folder go, a folder with a fresh file stays; detect and apply agree.
$t = "$root\temp"
New-File "$t\old.tmp" 10 48; New-File "$t\cold\a.bin" 10 48; New-File "$t\busy\a.bin" 10 48; New-File "$t\busy\fresh.bin" 10 0; New-File "$t\new.tmp" 10 0
$d = & $json (Invoke-TempClean $false $t); $a = & $json (Invoke-TempClean $true $t)
Check 'temp: detect = apply bytes' ($d.bytes -eq $a.bytes -and $a.bytes -eq 20KB)
Check 'temp: cold gone, busy and fresh kept' ((-not (Test-Path "$t\old.tmp")) -and (-not (Test-Path "$t\cold")) -and (Test-Path "$t\busy\a.bin") -and (Test-Path "$t\new.tmp"))

# 2. File cleaner: a locked file stays, the rest goes, empty subfolders go, the root stays.
$f = "$root\files"
New-File "$f\a.dmp" 8; New-File "$f\sub\b.dmp" 8; New-File "$f\locked.dmp" 8
$lock = [IO.File]::Open("$f\locked.dmp", 'Open', 'Read', 'None')
$files = { Get-FilesUnder @($f) }
$d = & $json (Invoke-FileClean (& $files) $false); $a = & $json (Invoke-FileClean (& $files) $true @($f))
$lock.Close()
Check 'files: detect = apply bytes, locked ignored' ($d.bytes -eq 16KB -and $a.bytes -eq 16KB -and $a.ignored -eq 1 -and $d.note)
Check 'files: locked kept, empty subfolder removed, root kept' ((Test-Path "$f\locked.dmp") -and -not (Test-Path "$f\a.dmp") -and -not (Test-Path "$f\sub") -and (Test-Path $f))
Check 'files: older-than filter' (@(Get-FilesUnder @($f) 7).Count -eq 0)

# 3. Steam: installed vs uninstalled apps over two libraries, and a missing library.
$s = "$root\steam"; $lib2 = "$root\lib2"
New-File "$s\steamapps\appmanifest_111.acf" 1; New-File "$lib2\steamapps\appmanifest_333.acf" 1
New-File "$s\steamapps\shadercache\111\x.bin"; New-File "$s\steamapps\shadercache\222\x.bin"; New-File "$lib2\steamapps\shadercache\333\x.bin"; New-File "$lib2\steamapps\shadercache\444\x.bin"
New-File "$s\steamapps\workshop\content\222\x.bin"; New-File "$s\steamapps\workshop\content\241100\x.bin"; New-File "$s\steamapps\compatdata\222\x.bin"
New-File "$s\userdata\1\222\save.dat"; New-File "$s\userdata\1\111\save.dat"; New-File "$s\userdata\1\760\shot.dat"
$esc = $lib2 -replace '\\', '\\'
Set-Content "$s\steamapps\libraryfolders.vdf" "`"libraryfolders`"`n{`n `"0`" { `"path`" `"$esc`" }`n}"
$i = Get-SteamInfo $s
Check 'steam: ids from both libraries' ($i -and $i.ids['111'] -and $i.ids['333'] -and -not $i.ids['222'])
$names = { param($sub, $inst) @(Get-SteamAppDirs $sub $inst $i | ForEach-Object { Split-Path $_ -Leaf }) -join ',' }
Check 'steam: shadercache of installed' ((& $names 'shadercache' $true) -eq '111,333')
Check 'steam: leftovers are uninstalled only, Steam own id kept' (((& $names 'shadercache' $false) -eq '222,444') -and ((& $names 'workshop\content' $false) -eq '222') -and ((& $names 'compatdata' $false) -eq '222'))
Remove-Item -LiteralPath $lib2 -Recurse -Force
$script:Note = ''
Check 'steam: a missing library gives nothing and says why' ((-not (Get-SteamInfo $s)) -and $script:Note)
New-File "$lib2\steamapps\appmanifest_333.acf" 1
# the leftovers go to the Recycle Bin (real), the installed game's folder stays
$gone = @(Get-SteamAppDirs 'shadercache' $false (Get-SteamInfo $s)); foreach ($p in $gone) { Remove-ToBin $p }
Check 'steam: uninstalled shadercache binned, installed kept' (-not (Test-Path "$s\steamapps\shadercache\222") -and (Test-Path "$s\steamapps\shadercache\111"))
# a game save path outside the real Steam folder is refused by the apply
$AnalysedHex = ([Text.Encoding]::UTF8.GetBytes("$s\userdata\1\222") | ForEach-Object { $_.ToString('x2') }) -join ''
$r = & $json (Remove-PickedToBin 'gamesave')
Check 'saves: a path that is not in the real Steam folder is refused' ($r.moved -eq 0 -and $r.failed.Count -eq 1 -and (Test-Path "$s\userdata\1\222"))
$AnalysedHex = $null

# 4. Browsers: only the listed files, a running browser is skipped.
$b = "$root\browser\User Data"
New-File "$b\Default\Cache\c1" 4; New-File "$b\Default\Network\Cookies" 4; New-File "$b\Default\History" 4; New-File "$b\Default\Login Data" 4; New-File "$b\Default\Bookmarks" 4
$me = (Get-Process -Id $PID).Name.ToLower()
$Browsers = @(@{ n = 'Dummy'; p = 'nothing-runs-under-this-name'; kind = 'chromium'; root = $b }, @{ n = 'Busy'; p = $me; kind = 'chromium'; root = $b })
$c = @(Get-BrowserPaths 'cache'); $k = @(Get-BrowserPaths 'cookies'); $h = @(Get-BrowserPaths 'history')
Check 'browsers: right files, never Login Data / Bookmarks' (($c -contains "$b\Default\Cache") -and ($k -contains "$b\Default\Network\Cookies") -and ($h -contains "$b\Default\History") -and -not (@($c + $k + $h) -match 'Login Data|Bookmarks'))
Check 'browsers: the running one is skipped and named' ($script:Skipped -contains 'Busy' -and -not ($script:Skipped -contains 'Dummy'))
Check 'browsers: stats count files and folders' ((& $json (Write-Stats $k)).bytes -eq 4KB)

# 5. Old app versions: newest by number (1.0.10 > 1.0.9), the one in use is kept.
$v = "$root\versions"
foreach ($n in '1.0.9', '1.0.10', '1.0.2') { New-File "$v\app-$n\x.bin" }
$dirs = @(Get-ChildItem $v -Directory)
$script:Skipped = @()
$stale = @(Get-StaleVersions $dirs @("$v\app-1.0.2\run.exe") | ForEach-Object { Split-Path $_ -Leaf })
Check 'versions: only app-1.0.9 offered, 1.0.10 newest, 1.0.2 in use' (($stale -join ',') -eq 'app-1.0.9' -and $script:Skipped -contains 'app-1.0.2')

# 6. VS Code orphans (USERPROFILE pointed at a dummy for the call).
$u = "$root\profile"; $ext = "$u\.vscode\extensions"
New-File "$ext\good.ext-1.0.0\a" 1; New-File "$ext\old.ext-0.9.0\a" 1; New-File "$ext\gone.ext-2.0.0\a" 1
Set-Content "$ext\extensions.json" '[{"identifier":{"id":"good.ext"},"version":"1.0.0","relativeLocation":"good.ext-1.0.0"},{"identifier":{"id":"old.ext"},"version":"1.0.1","relativeLocation":"old.ext-1.0.1"}]'
$real = $env:USERPROFILE; $env:USERPROFILE = $u
try { $o = @(Get-VscodeOrphans | ForEach-Object { Split-Path $_ -Leaf }); $codeRuns = [bool](Get-Process -Name Code -ErrorAction SilentlyContinue) } finally { $env:USERPROFILE = $real }
if ($codeRuns) { Check 'vscode: skipped while VS Code runs' (-not $o -and $script:Skipped -contains 'VS Code') }
else { Check 'vscode: only unlisted folders' (($o | Sort-Object) -join ',' -eq 'gone.ext-2.0.0,old.ext-0.9.0') }

Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
if ($fails) { "$fails FAILED"; exit 1 } else { 'all ok' }
