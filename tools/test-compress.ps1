# Real compressor run on dummy videos in %TEMP%\cleanamax-dummy, with APPDATA pointed there too (progress, stop flag, log, settings).
# Usage: powershell -NoProfile -ExecutionPolicy Bypass -File tools\test-compress.ps1 (needs ffmpeg). The dummy originals it compresses go to the Recycle Bin.
$Repo = Split-Path $PSScriptRoot
$ErrorActionPreference = 'Stop'
$root = Join-Path $env:TEMP 'cleanamax-dummy\compress'
if (Test-Path $root) { Remove-Item -LiteralPath $root -Recurse -Force }
New-Item -ItemType Directory -Force -Path "$root\appdata\Cleanamax" | Out-Null
$env:APPDATA = "$root\appdata"
$env:CM_SRC = Get-Content -Raw (Join-Path $Repo 'src-tauri\cm.cs')
$Drives = @('C:\')
. (Join-Path $Repo 'src-tauri\prelude.ps1')
$fails = 0
function Check([string]$Name, $Ok) { if ($Ok) { "ok    $Name" } else { "FAIL  $Name"; $script:fails++ } }
$ff = Get-Tool 'ffmpeg'
foreach ($n in 1..2) { & $ff -v error -f lavfi -i "testsrc2=size=1920x1080:rate=60:duration=60" -c:v libx264 -preset ultrafast -qp 0 -t 60 "$root\dummy-$n.mp4" }
$keys = "$root\dummy-1.mp4`n$root\dummy-2.mp4"
$hex = ([Text.Encoding]::UTF8.GetBytes($keys) | ForEach-Object { $_.ToString('x2') }) -join ''
# a watcher job samples progress.json while the real apply runs in a second PowerShell
$child = "$root\run.ps1"
Set-Content -LiteralPath $child -Encoding UTF8 -Value "`$env:APPDATA='$root\appdata'; `$env:CM_SRC=Get-Content -Raw '$Repo\src-tauri\cm.cs'; `$Drives=@('C:\'); `$AnalysedHex='$hex'; `$ItemId='video-compress'; . '$Repo\src-tauri\prelude.ps1'; Compress-Picked 'video'"
function Start-Apply([string]$Out) { Start-Process powershell -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$child`"" -PassThru -WindowStyle Hidden -RedirectStandardOutput "$root\$Out.out" -RedirectStandardError "$root\$Out.err" }
function Watch($P, [scriptblock]$At) {
  $seen = @(); $did = $false
  while (-not $P.HasExited) {
    try { $j = Get-Content -Raw -LiteralPath "$root\appdata\Cleanamax\progress.json" -ErrorAction Stop | ConvertFrom-Json; if ($j) { $seen += $j; if (-not $did -and (& $At $j)) { $did = $true } } } catch { }
    Start-Sleep -Milliseconds 400
  }
  $seen
}
function Get-Mine { @(Get-CimInstance Win32_Process -Filter "Name='ffmpeg.exe'" | Where-Object { $_.CommandLine -like '*cleanamax-dummy*' }) }
$len = (Get-Item "$root\dummy-1.mp4").Length

# 1. Stop in the middle of file 1: original untouched, own temp removed, file 2 not started, no ffmpeg left.
$p = Start-Apply 'stop'; [void]$p.Handle
$seen = Watch $p { param($j) if ($j.filePct -ge 5) { Set-Content "$root\appdata\Cleanamax\stop" ''; $true } }
$r = Get-Content -Raw "$root\stop.out" | ConvertFrom-Json
"      stop result: $(Get-Content -Raw "$root\stop.out")"
Check 'stop: reported, nothing failed or moved' ($r.stopped -and $r.moved -eq 0 -and @($r.failed).Count -eq 0)
Check 'stop: originals untouched, no temp, no progress, no ffmpeg' ((Get-Item "$root\dummy-1.mp4").Length -eq $len -and (Test-Path "$root\dummy-2.mp4") -and -not (Get-ChildItem $root -Filter '*.cleanamax.tmp.*') -and -not (Test-Path "$root\appdata\Cleanamax\progress.json") -and -not (Get-Mine))
Remove-Item "$root\appdata\Cleanamax\stop"

# 2. Second run while one works: refused. Locked progress.json: the encode goes on.
$a = Start-Apply 'a'; [void]$a.Handle
while (-not (Test-Path "$root\appdata\Cleanamax\progress.json") -and -not $a.HasExited) { Start-Sleep -Milliseconds 200 }
$b = Start-Apply 'b'; [void]$b.Handle; $b.WaitForExit()
Check 'second run refused' ($b.ExitCode -eq 1 -and (Get-Content -Raw "$root\b.err") -match 'already running')
$script:locked = $false
$seen = Watch $a { param($j) $l = [IO.File]::Open("$root\appdata\Cleanamax\progress.json", 'Open', 'Read', 'None'); Start-Sleep -Seconds 3; $l.Close(); $script:locked = $true; $true }
$r = Get-Content -Raw "$root\a.out" | ConvertFrom-Json
"      run result: $(Get-Content -Raw "$root\a.out")"
Check 'locked progress file: both files still processed, nothing broke' ($script:locked -and ($r.moved + @($r.failed).Count) -eq 2 -and -not (@($r.failed.reason) -match 'progress'))
$pcts = @($seen | ForEach-Object { $_.pct }); $mid = @($seen | Where-Object { $_.filePct -gt 0 -and $_.filePct -lt 50 })
Check 'progress: overall never goes back' (-not (0..($pcts.Count - 2) | Where-Object { $pcts[$_ + 1] -lt $pcts[$_] }))
Check 'progress: file percent below 50 is reported (was stuck at 0)' ($mid.Count -gt 0)
"      samples: " + (($seen | ForEach-Object { "$($_.n)/$($_.of):$($_.filePct)/$($_.pct)" } | Select-Object -Unique) -join ' ')

# 3. A temp file another process is writing: refused, nothing overwritten.
& $ff -v error -y -f lavfi -i "testsrc2=size=1920x1080:rate=60:duration=20" -c:v libx264 -preset ultrafast -qp 0 "$root\dummy-3.mp4"
$tmp = "$root\dummy-3.cleanamax.tmp.mp4"
$other = Start-Process $ff -ArgumentList "-v error -y -nostdin -re -f lavfi -i testsrc2=duration=30 `"$tmp`"" -PassThru -WindowStyle Hidden
while (-not (Test-Path $tmp)) { Start-Sleep -Milliseconds 100 }
$err = ''; try { Convert-Media "$root\dummy-3.mp4" "$root\dummy-3.mp4" $tmp @('-c:v', 'libx264') 'v' 0.1 1 1 1 } catch { $err = $_.Exception.Message }
Check 'busy temp file refused, other writer alive, original kept' ($err -match 'temp file in use' -and -not $other.HasExited -and (Test-Path "$root\dummy-3.mp4") -and (Test-Path $tmp))
Stop-Process -Id $other.Id; $other.WaitForExit()
"failures: $fails"
exit $fails
