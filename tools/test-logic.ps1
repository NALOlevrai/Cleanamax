# Risky script logic on made-up data: every Windows change is mocked or dry, APPDATA and the profile point to %TEMP%\cleanamax-dummy\logic.
# Usage: powershell -NoProfile -ExecutionPolicy Bypass -File tools\test-logic.ps1
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot
$root = Join-Path $env:TEMP 'cleanamax-dummy\logic'
if (Test-Path $root) { Remove-Item -LiteralPath $root -Recurse -Force }
New-Item -ItemType Directory -Force -Path "$root\appdata\Cleanamax" | Out-Null
$env:APPDATA = "$root\appdata"
$env:CM_SRC = Get-Content -Raw (Join-Path $repo 'src-tauri\cm.cs')
$Drives = @('C:\')
. (Join-Path $repo 'src-tauri\prelude.ps1')
$DelLog = "$root\deletions.log"; $ItemId = 'logic-test'
$fails = 0
function Check([string]$Name, $Ok) { if ($Ok) { "ok    $Name" } else { "FAIL  $Name"; $script:fails++ } }
function Get-Hex([string[]]$Keys) { ([Text.Encoding]::UTF8.GetBytes($Keys -join "`n") | ForEach-Object { $_.ToString('x2') }) -join '' }
function New-File([string]$P, [int]$Kb = 4) { New-Item -ItemType Directory -Force -Path (Split-Path $P) | Out-Null; [IO.File]::WriteAllBytes($P, (New-Object byte[] ($Kb * 1KB))) }

# A1: nothing found gives an empty list, not [null]
Check 'empty lists have no row' ((Write-ListRows $null) -match '"rows":\[\]' -and (Write-ListRows @()) -match '"count":0' -and (Write-Rows $null) -match '"rows":\[\]' -and (Write-Rows $null) -match '"count":0')

# A3: sizes above 2.1 GB
$DryRun = $true
function Get-BinTotals { @([int64]4GB, 3) }
$r = Invoke-BinClean $true 2>$null | ConvertFrom-Json
Check 'a 4 GB Recycle Bin reports what it freed' ($r.bytes -eq 4GB -and (Get-Gain 3000000000 0) -eq 3000000000 -and (Get-Gain 0 5) -eq 0)

# A4: several programs in one run
function Get-Item { param([string]$LiteralPath, $ErrorAction)
  $o = [pscustomobject]@{ Name = ($LiteralPath -split '\\')[-1] }
  $o | Add-Member -MemberType ScriptMethod -Name GetValue -Value { param($n) switch ($n) { 'DisplayName' { "Dummy $($this.Name)" } 'UninstallString' { 'msiexec.exe /X{00000000-0000-0000-0000-000000000000}' } default { $null } } } -PassThru
}
$base = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
$AnalysedHex = Get-Hex "uninstall`t$base\A", "uninstall`t$base\B", "uninstall`t$base\C"
$r = Remove-AppsPicked 2>$null | ConvertFrom-Json
Check 'three programs uninstalled in one run, none reported failed' ($r.moved -eq 3 -and @($r.failed).Count -eq 0)
Remove-Item function:Get-Item
$DryRun = $false

# A5: the memory survives several round trips, and a file damaged by the old code is read back
Save-Memo @([pscustomobject]@{ name = 'One'; key = 'k1' }, [pscustomobject]@{ name = 'Two'; key = 'k2' })
Save-Memo @(@(Read-Memo) + [pscustomobject]@{ name = 'Three'; key = 'k3' })
$m = @(Read-Memo)
Check 'memory: 3 separate programs after two saves' ($m.Count -eq 3 -and ($m.name -join ',') -eq 'One,Two,Three' -and (Get-Content -Raw $UninstalledMemo) -notmatch '"Count"')
Set-Content -LiteralPath $UninstalledMemo -Value '[{"value":[{"name":"One","key":"k1"},{"name":"Two","key":"k2"}],"Count":2},{"name":"Three","key":"k3"}]'
Check 'memory: a damaged file is unwrapped' ((@(Read-Memo).name -join ',') -eq 'One,Two,Three')

# A6: a reinstalled program is not a leftover, handled ones are forgotten
$apps = "$root\Programs"
foreach ($n in 'Back', 'Gone') { New-File "$apps\$n\x.bin" }
function Get-InstalledPlaces { @{ name = 'Something else'; dirs = @("$apps\Back\bin") }; @{ name = 'Broad'; dirs = @($env:ProgramFiles, 'C:') } }
function New-Memo($n) { [pscustomobject]@{ name = "cm-dummy-$n"; publisher = ''; loc = "$apps\$n"; key = '' } }
Save-Memo @((New-Memo 'Back'), (New-Memo 'Gone'), (New-Memo 'Empty'))
$r = Get-LeftoverRows | ConvertFrom-Json
Check 'leftovers: only the program that is really gone is offered' (@($r.rows).Count -eq 1 -and $r.rows[0].label -eq "$apps\Gone")
Check 'leftovers: the reinstalled and the empty ones are forgotten' ((@(Read-Memo).name -join ',') -eq 'cm-dummy-Gone')
Check 'reinstalled by name, not by a broad folder' ((Test-Reinstalled ([pscustomobject]@{ name = 'Broad'; loc = '' }) @(Get-InstalledPlaces)) -and -not (Test-Reinstalled (New-Memo 'Gone') @(Get-InstalledPlaces)))
function Remove-ToBin([string]$Path) { Remove-Item -LiteralPath $Path -Recurse -Force } # dummy folder: no Recycle Bin here
$AnalysedHex = Get-Hex "dir`t$apps\Gone"
$r = Remove-LeftoversPicked | ConvertFrom-Json
Check 'leftovers: folders only = no undo offered, and handled = forgotten' ($r.moved -eq 1 -and $r.noUndo -and $null -eq $r.PSObject.Properties['prev'] -and @(Read-Memo).Count -eq 0)

# A16 + A17: duplicates keep the copy outside Downloads, nothing ticked
$realProfile = $env:USERPROFILE; $env:USERPROFILE = "$root\profile"
New-File "$env:USERPROFILE\Documents\original.bin" 5000; New-File "$env:USERPROFILE\Downloads\newer-copy.bin" 5000
(Microsoft.PowerShell.Management\Get-Item "$env:USERPROFILE\Documents\original.bin").LastWriteTime = (Get-Date).AddDays(-9)
function Get-DupRoots { "$env:USERPROFILE\Documents", "$env:USERPROFILE\Downloads", "$env:USERPROFILE\Documents" } # listed twice: still one file
$r = Get-DupRows | ConvertFrom-Json
$kept = @($r.rows | ForEach-Object { ($_.key -split "`t")[1] } | Select-Object -Unique)
Check 'duplicates: Documents kept although the Downloads copy is newer; nothing ticked' (@($r.rows).Count -eq 2 -and $kept[0] -eq "$env:USERPROFILE\Documents\original.bin" -and -not (@($r.rows) | Where-Object { $_.checked }))
New-File "$env:USERPROFILE\Projects\keep.txt"; New-Item -ItemType Directory -Force -Path "$env:USERPROFILE\Projects\new-project" | Out-Null
$r = Get-EmptyRows | ConvertFrom-Json
Check 'empty folders: listed, unticked' (@($r.rows).Count -ge 1 -and -not (@($r.rows) | Where-Object { $_.checked }))
$env:USERPROFILE = $realProfile

# A19: too big for the bin is said before any encoding
$script:encoded = $false
function Get-Tool([string]$Name) { "$Name.exe" }
function Test-BinFits([string]$Path) { 'Too big for the Recycle Bin' }
function Invoke-Encode { $script:encoded = $true }
New-File "$root\video\a.mp4"
$err = ''; try { Convert-Media "$root\video\a.mp4" "$root\video\a.mp4" "$root\video\a.cleanamax.tmp.mp4" @() 'v' 0.1 1 1 1 } catch { $err = $_.Exception.Message }
Check 'compression: refused before encoding' ($err -match 'Too big' -and -not $script:encoded)

# A10: the compression only reports the shutdown, it never starts it
function Get-Encoder { @{ n = 'libx265'; a = @() } }
function Convert-Media { }
$script:shut = 0; function shutdown { $script:shut++ }
Set-Setting 'shutdown-when-done' $true
$AnalysedHex = Get-Hex "$root\video\a.mp4"
$r = Compress-Picked 'video' | ConvertFrom-Json
Check 'shutdown: asked for after the run, nothing scheduled by the script' ($r.shutdown -and $script:shut -eq 0 -and (Get-Setting 'shutdown-when-done'))
$global:LASTEXITCODE = 0
Start-Shutdown
Check 'shutdown: scheduled once, then the switch resets' ($script:shut -eq 1 -and -not (Get-Setting 'shutdown-when-done'))

# A22: RAM in use is never a warning
$null = Write-Measure 'ram' 11.3 'GB' 1 -Neutral; $r = Write-Measure 'ram' 16.3 'GB' 1 -Neutral | ConvertFrom-Json
Check 'RAM measure stays neutral' ($null -eq $r.PSObject.Properties['ok'])

# A23: graphics and audio services are not offered
function Get-Svc($n, $d, $p) { [pscustomobject]@{ Name = $n; DisplayName = $d; PathName = $p } }
Check 'services: NVIDIA and audio hidden, others offered' (-not (Test-SvcOffered (Get-Svc 'NvContainerLocalSystem' 'NVIDIA LocalSystem Container' 'C:\Dummy\nvcontainer.exe')) -and -not (Test-SvcOffered (Get-Svc 'RtkAudioUniversalService' 'Realtek Audio Universal Service' 'C:\Dummy\rtk.exe')) -and (Test-SvcOffered (Get-Svc 'FooUpdate' 'Foo Update Service' 'C:\Dummy\foo.exe')))

# A24: an analysis never accepts winget's terms
$script:seen = @()
function winget { $script:seen += $args; if ($args -contains '--accept-source-agreements') { $global:LASTEXITCODE = 0 } else { $global:LASTEXITCODE = -1978335162 } }
$r = Write-WingetRows | ConvertFrom-Json
Check 'winget: not accepted by the analysis, the UI is told to ask' ($r.accept -eq 'winget-accept' -and $script:seen -notcontains '--accept-source-agreements' -and $global:LASTEXITCODE -eq 0)
$null = Approve-Winget
Check 'winget: accepted only by the explicit action' ($script:seen -contains '--accept-source-agreements')

# A11: the router already in use = nothing changed, nothing journalled
$DryRun = $true
$nic = [pscustomobject]@{ InterfaceAlias = 'Eth'; InterfaceIndex = 1; NetAdapter = @{ InterfaceGuid = 'g' } }
function Get-Nics { $nic }
function Get-NicDns { '192.168.1.1' }
function Get-NicStatic { @() }
function Get-DnsBench { }
function Select-Dns { @{ best = @{ ip = '192.168.1.1'; med = 2; prov = '' }; action = 'auto' } }
$r = Set-FastestDns 2>$null | ConvertFrom-Json
Check 'DNS: unchanged, no prev' ($r.unchanged -and $null -eq $r.PSObject.Properties['prev'] -and $r.note)
function Select-Dns { @{ best = @{ ip = '1.1.1.1'; med = 9; prov = 'Cloudflare' }; action = 'set' } }
$r = Set-FastestDns 2>$null | ConvertFrom-Json
Check 'DNS: a change keeps the previous setting' (-not $r.unchanged -and @($r.prev).Count -eq 1)

# A15: switching the refresh rate off without a saved rate does nothing and says why
$undo = ((Get-Content -Raw -Encoding UTF8 (Join-Path $repo 'catalog\performance.json') | ConvertFrom-Json).items | Where-Object { $_.id -eq 'refresh-rate' }).undo
$Prev = $null; $r = Invoke-Expression $undo | ConvertFrom-Json
Check 'refresh rate: unchanged with a reason' ($r.unchanged -and $r.note)

Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
"failures: $fails"
exit $fails
