param(
    [string]$BackupDir = (Join-Path $env:USERPROFILE 'dualnet-backup'),
    [string]$WifiAdapterName = ''
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath $BackupDir)) {
    New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
}
$bk = $BackupDir
Start-Transcript -Path (Join-Path $bk 'admin-stage2.log') -Force | Out-Null
try {
    # 0. Capture stage0 adapter baseline once before any alias changes
    $stage0Path = Join-Path $bk 'stage0-adapters.json'
    if (-not (Test-Path -LiteralPath $stage0Path)) {
        $appleInit = @(Get-NetAdapter -IncludeHidden | Where-Object { $_.InterfaceDescription -like 'Apple Mobile Device Ethernet*' })
        $occupantInit = @(Get-NetAdapter -IncludeHidden | Where-Object { $_.Name -eq 'iPhone-Roaming' })
        $wifiInit = if (-not [string]::IsNullOrWhiteSpace($WifiAdapterName)) {
            @(Get-NetAdapter | Where-Object { $_.Status -eq 'Up' -and ($_.Name -eq $WifiAdapterName -or $_.InterfaceDescription -eq $WifiAdapterName) })
        } else {
            @(Get-NetAdapter | Where-Object {
                $_.Status -eq 'Up' -and
                $_.InterfaceDescription -notlike 'Apple Mobile Device Ethernet*' -and
                $_.InterfaceDescription -notmatch 'Wintun|WireGuard|Tailscale|Hyper-V|VirtualBox|VMware|TAP-|Loopback' -and
                ($_.PhysicalMediaType -eq 'Native 802.11' -or $_.MediaType -eq 'Native 802.11' -or $_.Name -match '^(Wi-Fi|WLAN)$' -or $_.InterfaceDescription -match 'Wi-Fi|Wireless|WLAN|802\.11')
            })
        }
        $trackedAdapters = @(@($wifiInit) + @($appleInit) + @($occupantInit) | Where-Object { $_ } | Group-Object InterfaceGuid | ForEach-Object { $_.Group[0] })
        $stage0Records = [System.Collections.Generic.List[object]]::new()
        foreach ($ad in $trackedAdapters) {
            $families = [System.Collections.Generic.List[object]]::new()
            foreach ($af in @('IPv4', 'IPv6')) {
                $ip = Get-NetIPInterface -InterfaceIndex $ad.ifIndex -AddressFamily $af -ErrorAction SilentlyContinue
                if ($ip) {
                    $families.Add([PSCustomObject]@{
                        AddressFamily   = $af
                        InterfaceMetric = $ip.InterfaceMetric
                        AutomaticMetric = $ip.AutomaticMetric.ToString()
                        Dhcp            = $ip.Dhcp.ToString()
                        Forwarding      = $ip.Forwarding.ToString()
                    })
                }
            }
            if ($families.Count -gt 0) {
                $stage0Records.Add([PSCustomObject]@{
                    InterfaceGuid        = $ad.InterfaceGuid.ToString()
                    Name                 = $ad.Name
                    Status               = $ad.Status.ToString()
                    InterfaceDescription = $ad.InterfaceDescription
                    PnPDeviceID          = $ad.PnPDeviceID
                    ifIndex              = $ad.ifIndex
                    Families             = @($families)
                })
            }
        }
        ConvertTo-Json -InputObject @($stage0Records) -Depth 5 | Set-Content -Path $stage0Path -Encoding UTF8
    }

    # 1. Stage 2 rename-only (DO NOT touch Metrics yet)
    $changed = [System.Collections.Generic.List[object]]::new()
    Get-NetAdapter -IncludeHidden | Where-Object { $_.Name -eq 'iPhone-Roaming' } | ForEach-Object {
        if ($_.InterfaceDescription -notlike 'Apple Mobile Device Ethernet*' -or $_.Status -ne 'Up') {
            $newAlias = "iPhone-Roaming-Old-$($_.ifIndex)"
            $changed.Add([PSCustomObject]@{ InterfaceGuid = $_.InterfaceGuid.ToString(); OldName = $_.Name; TempName = $newAlias; Description = $_.InterfaceDescription })
            $_ | Rename-NetAdapter -NewName $newAlias
        }
    }
    $usbs = @(Get-NetAdapter | Where-Object { $_.InterfaceDescription -like 'Apple Mobile Device Ethernet*' -and $_.Status -eq 'Up' })
    if ($usbs.Count -eq 0) { throw 'No active Apple Mobile Device Ethernet USB adapter detected. Unlock your iPhone, Trust this PC, and enable Personal Hotspot over USB.' }
    if ($usbs.Count -gt 1) { throw "Multiple active Apple USB Ethernet adapters detected ($($usbs.Count)); unplug extras before running." }
    $changed.Add([PSCustomObject]@{ InterfaceGuid = $usbs[0].InterfaceGuid.ToString(); OldName = $usbs[0].Name; TempName = 'iPhone-Roaming'; Description = $usbs[0].InterfaceDescription })
    ConvertTo-Json -InputObject @($changed) | Set-Content (Join-Path $bk 'renamed-adapters.json') -Encoding UTF8
    if ($usbs[0].Name -ne 'iPhone-Roaming') {
        $usbs[0] | Rename-NetAdapter -NewName 'iPhone-Roaming'
    }

    # 2. UWP Loopback Exemptions (quoted "-n=$pfn", immutable baseline, per-item journal)
    $baselineFile = Join-Path $bk 'uwp-before.txt'
    $addedFile    = Join-Path $bk 'uwp-added.txt'
    $currentText = CheckNetIsolation.exe LoopbackExempt -s | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Failed reading UWP loopback exemptions (exit=$LASTEXITCODE)" }
    if (-not (Test-Path $baselineFile)) { $currentText | Set-Content $baselineFile -Encoding UTF8 }
    if (-not (Test-Path $addedFile)) { [System.IO.File]::WriteAllText($addedFile, '', [System.Text.UTF8Encoding]::new($false)) }

    $targetPfns = @(
        'Claude_pzs8sxrjxfjjc',
        'OpenAI.Codex_2p2nqsd0c76g0',
        '5319275A.WhatsAppDesktop_cv1g1gvanyjgm',
        '91750D7E.Slack_8she8kybcnzg4',
        '7EE7776C.LinkedInforWindows_w1wdnht996qgy',
        '4DF9E0F8.Netflix_mcm4njqhnhss8'
    )
    foreach ($pfn in $targetPfns) {
        if ($currentText -match [regex]::Escape($pfn)) { continue }
        CheckNetIsolation.exe LoopbackExempt -a "-n=$pfn"
        if ($LASTEXITCODE -ne 0) { throw "CheckNetIsolation failed adding UWP exemption for $pfn (exit=$LASTEXITCODE)" }
        Add-Content -Path $addedFile -Value $pfn -Encoding UTF8
    }
    $afterText = CheckNetIsolation.exe LoopbackExempt -s | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Failed verifying updated UWP loopback exemptions (exit=$LASTEXITCODE)" }
    foreach ($pfn in $targetPfns) {
        if ($afterText -notmatch [regex]::Escape($pfn)) { throw "UWP loopback exemption verification failed for $pfn" }
    }
    Write-Output 'STAGE2_ADMIN_OK'
} finally {
    Stop-Transcript | Out-Null
}
