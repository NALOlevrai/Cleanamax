# DNS choice on made-up timings: nothing is measured or changed. Usage: powershell -NoProfile -ExecutionPolicy Bypass -File tools\test-dns.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\src-tauri\prelude.ps1')
$fails = 0
function Check([string]$Name, $Ok) { if ($Ok) { "ok    $Name" } else { "FAIL  $Name"; $script:fails++ } }
function Get-Bench($Used, [hashtable]$Ms) {
  $t = @(Get-DnsTargets @('192.168.1.1') $Used)
  foreach ($x in $t) { $x.n = 15; $x.med = if ($Ms.ContainsKey($x.ip)) { $Ms[$x.ip] } else { 200 } }
  Set-DnsVerdicts $t; $t
}
Check 'median ignores a spike' ((Get-Median @(20, 21, 22, 23, 1600)) -eq 22 -and (Get-Median @(10, 20)) -eq 15)
$b = Get-Bench (, @('1.1.1.1', '1.0.0.1')) @{ '192.168.1.1' = 56; '1.1.1.1' = 142; '8.8.8.8' = 70 }
$box = $b | Where-Object { $_.ip -eq '192.168.1.1' }
Check 'the router is listed even when unused, and not marked in use' ($box.router -and -not $box.used -and $box.label -match '192\.168\.1\.1$' -and $box.label -match 'box|router')
Check 'the DNS in use is the one marked' ((($b | Where-Object { $_.used } | ForEach-Object { $_.ip }) -join ',') -eq '1.1.1.1,1.0.0.1')
$p = Select-Dns $b
Check 'router wins: back to automatic' ($p.action -eq 'auto' -and $p.best.ip -eq '192.168.1.1' -and $p.other.prov -eq 'Google')
Check 'provider wins: its pair is set' ((Select-Dns (Get-Bench (, @('192.168.1.1')) @{ '192.168.1.1' = 60; '9.9.9.9' = 12 })).action -eq 'set')
$p = Select-Dns (Get-Bench (, @('4.4.4.4')) @{ '192.168.1.1' = 60; '4.4.4.4' = 9; '1.1.1.1' = 30 })
Check 'a custom DNS in use wins: kept' ($p.action -eq 'keep' -and $p.best.ip -eq '4.4.4.4')
Check 'a tie goes to the router' ((Select-Dns (Get-Bench (, @('192.168.1.1')) @{ '192.168.1.1' = 30; '1.1.1.1' = 30 })).action -eq 'auto')
Check 'AdGuard is never picked unless in use' ((Select-Dns (Get-Bench (, @('192.168.1.1')) @{ '192.168.1.1' = 60; '94.140.14.14' = 1 })).action -eq 'auto')
"failures: $fails"
exit $fails
