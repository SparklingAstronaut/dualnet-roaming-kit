param(
    [string]$BackupDir = (Join-Path $env:USERPROFILE 'dualnet-backup'),
    [switch]$PreflightOnly
)

$ErrorActionPreference = 'Stop'
$bk = $BackupDir
$logName = if ($PreflightOnly) { 'admin-rollback-preflight.log' } else { 'admin-rollback.log' }
Start-Transcript -Path (Join-Path $bk $logName) -Force | Out-Null

function Read-JsonArray {
    param([Parameter(Mandatory = $true)][string]$Path)
    $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($raw)) {
        return ,([object[]]@())
    }
    $parsed = ConvertFrom-Json -InputObject $raw
    if ($null -eq $parsed) {
        return ,([object[]]@())
    }
    if ($parsed -is [System.Array]) {
        $flat = @($parsed | ForEach-Object { $_ })
        return ,([object[]]$flat)
    }
    return ,([object[]]@($parsed))
}

function Restore-AdaptersTwoPass {
    param(
        [Parameter(Mandatory = $true)][hashtable]$TargetAliasByGuid,
        [Parameter(Mandatory = $true)][string[]]$ManagedGuids,
        [Parameter(Mandatory = $true)][string]$TempPrefix
    )
    $allNow = @(Get-NetAdapter -IncludeHidden -ErrorAction Stop)
    $currentNames = @($allNow.Name)
    foreach ($guid in $TargetAliasByGuid.Keys) {
        $targetAlias = $TargetAliasByGuid[$guid]
        $occupants = @(Get-NetAdapter -IncludeHidden -ErrorAction Stop | Where-Object { $_.Name -eq $targetAlias -and $_.InterfaceGuid.ToString() -ne $guid })
        foreach ($occ in $occupants) {
            $occGuid = $occ.InterfaceGuid.ToString()
            if ($ManagedGuids -notcontains $occGuid) {
                throw "Unmanaged adapter ($occGuid) occupies target alias '$targetAlias'."
            }
            $tmpName = "$TempPrefix-$($occ.ifIndex)"
            while ($currentNames -contains $tmpName) { $tmpName = "$tmpName-x" }
            $occ | Rename-NetAdapter -NewName $tmpName -ErrorAction Stop
            $currentNames += $tmpName
        }
    }
    foreach ($guid in $TargetAliasByGuid.Keys) {
        $targetAlias = $TargetAliasByGuid[$guid]
        $ad = Get-NetAdapter -IncludeHidden -ErrorAction Stop | Where-Object { $_.InterfaceGuid.ToString() -eq $guid } | Select-Object -First 1
        if (-not $ad) { throw "Adapter $guid missing during alias restoration." }
        if ($ad.Name -ne $targetAlias) {
            $ad | Rename-NetAdapter -NewName $targetAlias -ErrorAction Stop
        }
    }
    foreach ($guid in $TargetAliasByGuid.Keys) {
        $targetAlias = $TargetAliasByGuid[$guid]
        $chk = Get-NetAdapter -IncludeHidden -ErrorAction Stop | Where-Object { $_.InterfaceGuid.ToString() -eq $guid } | Select-Object -First 1
        if (-not $chk -or $chk.Name -ne $targetAlias) {
            throw "Alias verification failed on $guid : '$($chk.Name)' != '$targetAlias'."
        }
    }
}

$failures = [System.Collections.Generic.List[string]]::new()
try {
    # 1. Strict backup schema + manifest <-> firewall store reconciliation BEFORE any mutation
    $stage0Path = Join-Path $bk 'stage0-adapters.json'
    if (-not (Test-Path $stage0Path)) { throw "Missing required backup file: $stage0Path" }
    $stage0 = Read-JsonArray -Path $stage0Path
    if ($stage0.Count -eq 0) { throw "Backup file $stage0Path contains zero adapter records." }
    foreach ($rec in $stage0) {
        if (-not ($rec.InterfaceGuid -is [string]) -or [string]::IsNullOrWhiteSpace($rec.InterfaceGuid) -or
            -not ($rec.Name -is [string]) -or [string]::IsNullOrWhiteSpace($rec.Name) -or
            $null -eq $rec.Families -or @($rec.Families).Count -eq 0) {
            throw "Malformed adapter record in $stage0Path."
        }
    }

    $allPers = @(Get-NetFirewallRule -PolicyStore PersistentStore -ErrorAction Stop)
    $allAct = @(Get-NetFirewallRule -PolicyStore ActiveStore -ErrorAction Stop)
    $persGuard = @($allPers | Where-Object { $_.Group -eq 'DualNet-RoamingGuard' })
    $actGuard = @($allAct | Where-Object { $_.Group -eq 'DualNet-RoamingGuard' })

    $manifestPath = Join-Path $bk 'guard-manifest.json'
    [string[]]$manifestIds = @()
    if ($persGuard.Count -gt 0 -or $actGuard.Count -gt 0 -or (Test-Path $manifestPath)) {
        if (-not (Test-Path $manifestPath)) {
            throw "DualNet-RoamingGuard rules exist ($($persGuard.Count) persistent, $($actGuard.Count) active) but $manifestPath is missing."
        }
        $rawIds = Read-JsonArray -Path $manifestPath
        if (($persGuard.Count -gt 0 -or $actGuard.Count -gt 0) -and $rawIds.Count -eq 0) {
            throw "Firewall manifest $manifestPath is empty while DualNet-RoamingGuard rules remain installed."
        }
        $idList = [System.Collections.Generic.List[string]]::new()
        foreach ($item in $rawIds) {
            if (-not ($item -is [string]) -or [string]::IsNullOrWhiteSpace($item)) {
                throw "Malformed rule identifier in $manifestPath."
            }
            $idList.Add($item)
        }
        $manifestIds = [string[]]$idList.ToArray()

        foreach ($g in @($persGuard) + @($actGuard)) {
            if ($manifestIds -notcontains [string]$g.Name) {
                throw "Untracked DualNet-RoamingGuard rule '$($g.Name)' ($($g.DisplayName)) not listed in $manifestPath."
            }
        }
        $foreignMatches = @((@($allPers) + @($allAct)) | Where-Object { $manifestIds -contains $_.Name -and $_.Group -ne 'DualNet-RoamingGuard' })
        if ($foreignMatches.Count -gt 0) {
            throw "Manifest $manifestPath contains IDs belonging to non-DualNet groups: $($foreignMatches.Name -join ', ')"
        }
    }

    $uwpAddedPath = Join-Path $bk 'uwp-added.txt'
    [string[]]$uwpAdded = @()
    if (Test-Path $uwpAddedPath) {
        $uwpAdded = @(Get-Content $uwpAddedPath -Encoding UTF8 | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
    }

    $svc = Get-Service -Name 'clash_verge_service' -ErrorAction SilentlyContinue
    $svcUninstaller = 'C:\Program Files\Clash Verge\resources\clash-verge-service-uninstall.exe'
    if ($svc -and -not (Test-Path $svcUninstaller)) {
        throw "clash_verge_service is installed but uninstaller is missing: $svcUninstaller"
    }

    # 2. Adapter GUID presence and alias conflict check (no mutations)
    $allAdapters = @(Get-NetAdapter -IncludeHidden -ErrorAction Stop)
    $byGuid = @{}
    foreach ($ad in $allAdapters) { $byGuid[$ad.InterfaceGuid.ToString()] = $ad }
    [string[]]$managedGuids = @($stage0 | ForEach-Object { $_.InterfaceGuid.ToString() })

    foreach ($rec in $stage0) {
        $guid = $rec.InterfaceGuid.ToString()
        if (-not $byGuid.ContainsKey($guid)) {
            $failures.Add("Missing adapter GUID $guid (expected alias '$($rec.Name)'). Plug in the adapter before rollback.")
            continue
        }
        $occupants = @($allAdapters | Where-Object { $_.Name -eq $rec.Name -and $_.InterfaceGuid.ToString() -ne $guid })
        foreach ($occ in $occupants) {
            if ($managedGuids -notcontains $occ.InterfaceGuid.ToString()) {
                $failures.Add("Unmanaged adapter '$($occ.InterfaceDescription)' ($($occ.InterfaceGuid)) occupies alias '$($rec.Name)'.")
            }
        }
    }
    if ($failures.Count -gt 0) {
        throw "Preflight failed (no system changes made, roaming firewall preserved): $($failures -join '; ')"
    }

    if ($PreflightOnly) {
        Write-Output 'PREFLIGHT_OK'
        return
    }

    # 3. Stop Clash Verge user processes and uninstall Clash Verge Service if installed
    Get-Process -Name 'clash-verge','verge-mihomo' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
    if (Get-Service -Name 'clash_verge_service' -ErrorAction SilentlyContinue) {
        $p = Start-Process -FilePath $svcUninstaller -Wait -PassThru -ErrorAction Stop
        if ($p.ExitCode -ne 0) {
            $failures.Add("clash-verge-service-uninstall.exe exited with $($p.ExitCode)")
        }
        for ($i = 0; $i -lt 12; $i++) {
            if (-not (Get-Service -Name 'clash_verge_service' -ErrorAction SilentlyContinue)) { break }
            Start-Sleep -Milliseconds 500
        }
        if (Get-Service -Name 'clash_verge_service' -ErrorAction SilentlyContinue) {
            $failures.Add('clash_verge_service still present after uninstall.')
        }
    }

    # 4A. Phase 4A: Atomic two-pass alias restoration + full two-pass unwind on failure
    $origAliasByGuid = @{}
    $targetAliasByGuid = @{}
    foreach ($rec in $stage0) {
        $guid = $rec.InterfaceGuid.ToString()
        $origAliasByGuid[$guid] = $byGuid[$guid].Name
        $targetAliasByGuid[$guid] = [string]$rec.Name
    }
    $aliasPhaseOk = $false
    try {
        Restore-AdaptersTwoPass -TargetAliasByGuid $targetAliasByGuid -ManagedGuids $managedGuids -TempPrefix 'DualNetTmp'
        $aliasPhaseOk = $true
    } catch {
        $failures.Add("Alias restoration failed: $($_.Exception.Message)")
        try {
            Restore-AdaptersTwoPass -TargetAliasByGuid $origAliasByGuid -ManagedGuids $managedGuids -TempPrefix 'DualNetUnwind'
        } catch {
            $failures.Add("Failed unwinding adapter aliases to pre-rollback state: $($_.Exception.Message)")
        }
    }

    # 4B. Phase 4B: IP settings restoration ONLY after Phase 4A succeeded and verified
    if ($aliasPhaseOk) {
        try {
            foreach ($rec in $stage0) {
                $guid = $rec.InterfaceGuid.ToString()
                $ad = Get-NetAdapter -IncludeHidden -ErrorAction Stop | Where-Object { $_.InterfaceGuid.ToString() -eq $guid } | Select-Object -First 1
                if (-not $ad) { throw "Adapter $guid disappeared before IP restoration." }
                foreach ($f in @($rec.Families)) {
                    $ipCur = Get-NetIPInterface -InterfaceIndex $ad.ifIndex -AddressFamily $f.AddressFamily -ErrorAction Stop
                    if (-not $ipCur) {
                        throw "Missing $($f.AddressFamily) interface on $($rec.Name) ($guid)."
                    }
                    if ($f.AutomaticMetric -eq 'Enabled') {
                        Set-NetIPInterface -InterfaceIndex $ad.ifIndex -AddressFamily $f.AddressFamily -AutomaticMetric Enabled -Forwarding $f.Forwarding -ErrorAction Stop
                    } else {
                        Set-NetIPInterface -InterfaceIndex $ad.ifIndex -AddressFamily $f.AddressFamily -InterfaceMetric $f.InterfaceMetric -Forwarding $f.Forwarding -ErrorAction Stop
                    }
                }
            }
        } catch {
            $failures.Add("IP metric/forwarding restoration error: $($_.Exception.Message)")
        }
    }

    # Postcondition verification on every adapter before touching firewall rules
    foreach ($rec in $stage0) {
        $guid = $rec.InterfaceGuid.ToString()
        $ad = Get-NetAdapter -IncludeHidden -ErrorAction Stop | Where-Object { $_.InterfaceGuid.ToString() -eq $guid } | Select-Object -First 1
        if (-not $ad) {
            $failures.Add("Post-check missing adapter $guid.")
            continue
        }
        if ($ad.Name -ne $rec.Name) {
            $failures.Add("Post-check alias mismatch on $guid : '$($ad.Name)' != '$($rec.Name)'.")
        }
        foreach ($f in @($rec.Families)) {
            $chk = Get-NetIPInterface -InterfaceIndex $ad.ifIndex -AddressFamily $f.AddressFamily -ErrorAction Stop
            if ($chk.AutomaticMetric.ToString() -ne $f.AutomaticMetric -or $chk.Forwarding.ToString() -ne $f.Forwarding) {
                $failures.Add("Post-check mismatch on $($rec.Name) ($($f.AddressFamily)): Auto=$($chk.AutomaticMetric) Fwd=$($chk.Forwarding).")
            }
            if ($f.AutomaticMetric -ne 'Enabled' -and $chk.InterfaceMetric -ne $f.InterfaceMetric) {
                $failures.Add("Post-check metric mismatch on $($rec.Name) ($($f.AddressFamily)): $($chk.InterfaceMetric) != $($f.InterfaceMetric).")
            }
        }
    }

    if ($failures.Count -gt 0) {
        throw "ROLLBACK_INCOMPLETE (roaming firewall preserved): $($failures -join '; ')"
    }

    # 5. Delete ONLY confirmed DualNet-RoamingGuard rules from manifest and reconcile both stores
    if ($manifestIds.Count -gt 0) {
        $persOwned = @(Get-NetFirewallRule -PolicyStore PersistentStore -ErrorAction Stop | Where-Object { ($manifestIds -contains $_.Name) -and ($_.Group -eq 'DualNet-RoamingGuard') })
        if ($persOwned.Count -gt 0) {
            [string[]]$toDelete = @($persOwned | ForEach-Object { [string]$_.Name })
            Remove-NetFirewallRule -Name $toDelete -ErrorAction Stop
        }
    }
    $persAfter = @(Get-NetFirewallRule -PolicyStore PersistentStore -ErrorAction Stop)
    $actAfter = @(Get-NetFirewallRule -PolicyStore ActiveStore -ErrorAction Stop)
    $remManifestPers = @($persAfter | Where-Object { $manifestIds -contains $_.Name -and $_.Group -eq 'DualNet-RoamingGuard' })
    $remManifestAct = @($actAfter | Where-Object { $manifestIds -contains $_.Name -and $_.Group -eq 'DualNet-RoamingGuard' })
    $remGroupPers = @($persAfter | Where-Object { $_.Group -eq 'DualNet-RoamingGuard' })
    $remGroupAct = @($actAfter | Where-Object { $_.Group -eq 'DualNet-RoamingGuard' })
    if ($remManifestPers.Count -gt 0 -or $remManifestAct.Count -gt 0 -or $remGroupPers.Count -gt 0 -or $remGroupAct.Count -gt 0) {
        $failures.Add("Guard rules remained after removal (ManifestPers=$($remManifestPers.Count), ManifestAct=$($remManifestAct.Count), GroupPers=$($remGroupPers.Count), GroupAct=$($remGroupAct.Count)).")
    }

    # 6. Remove added UWP loopback exemptions and verify final list via CheckNetIsolation -s
    if ($uwpAdded.Count -gt 0) {
        foreach ($pfn in $uwpAdded) {
            $out = & checknetisolation.exe LoopbackExempt -d "-n=$pfn" 2>&1
            if ($LASTEXITCODE -ne 0) {
                $failures.Add("checknetisolation -d failed (exit $LASTEXITCODE) for $pfn : $($out -join ' ')")
            }
        }
        $uwpShow = & checknetisolation.exe LoopbackExempt -s 2>&1
        if ($LASTEXITCODE -ne 0) {
            $failures.Add("checknetisolation -s verification failed (exit $LASTEXITCODE).")
        } else {
            $uwpText = ($uwpShow -join "`n")
            foreach ($pfn in $uwpAdded) {
                if ($uwpText -match "(?im)\b$([regex]::Escape($pfn))\b") {
                    $failures.Add("UWP exemption still present after removal: $pfn")
                }
            }
        }
    }

    # 7. Restore USB Selective Suspend and Apple NIC PnPCapabilities if captured
    $usbSnapPath = Join-Path $bk 'stage3-usb-power.json'
    if (Test-Path -LiteralPath $usbSnapPath) {
        try {
            $usbSnap = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($usbSnapPath, [System.Text.Encoding]::UTF8))
            if ($usbSnap.AdapterRegPath -and (Test-Path -LiteralPath $usbSnap.AdapterRegPath)) {
                $regNow = Get-ItemProperty -LiteralPath $usbSnap.AdapterRegPath -ErrorAction Stop
                if (-not $usbSnap.NetCfgInstanceId -or ([string]$regNow.NetCfgInstanceId).ToUpperInvariant() -eq ([string]$usbSnap.NetCfgInstanceId).ToUpperInvariant()) {
                    if ($usbSnap.PnPCapabilitiesExisted) {
                        Set-ItemProperty -LiteralPath $usbSnap.AdapterRegPath -Name 'PnPCapabilities' -Value ([int]$usbSnap.PriorPnPCapabilities) -Type DWord -ErrorAction Stop
                    } else {
                        Remove-ItemProperty -LiteralPath $usbSnap.AdapterRegPath -Name 'PnPCapabilities' -ErrorAction SilentlyContinue
                    }
                } else {
                    $failures.Add("Skipped PnPCapabilities rollback: NetCfgInstanceId mismatch at $($usbSnap.AdapterRegPath).")
                }
            }
            $schemeTarget = if ($usbSnap.SchemeGuid) { [string]$usbSnap.SchemeGuid } else { 'SCHEME_CURRENT' }
            $usbSubgroup = '2a737441-1930-4402-8d77-b2bebba308a3'
            $usbSetting  = '48e6b7a6-50f5-4782-a5d4-53bb8f07e226'
            if ($null -ne $usbSnap.PriorAcIndex) {
                & powercfg.exe /setacvalueindex $schemeTarget $usbSubgroup $usbSetting ([int]$usbSnap.PriorAcIndex) | Out-Null
                if ($LASTEXITCODE -ne 0) { $failures.Add("powercfg /setacvalueindex rollback failed (exit $LASTEXITCODE).") }
            }
            if ($null -ne $usbSnap.PriorDcIndex) {
                & powercfg.exe /setdcvalueindex $schemeTarget $usbSubgroup $usbSetting ([int]$usbSnap.PriorDcIndex) | Out-Null
                if ($LASTEXITCODE -ne 0) { $failures.Add("powercfg /setdcvalueindex rollback failed (exit $LASTEXITCODE).") }
            }
            if ($null -ne $usbSnap.PriorAcIndex -or $null -ne $usbSnap.PriorDcIndex) {
                & powercfg.exe /setactive $schemeTarget | Out-Null
                if ($LASTEXITCODE -ne 0) { $failures.Add("powercfg /setactive rollback failed (exit $LASTEXITCODE).") }
            }
        } catch {
            $failures.Add("USB power baseline restoration error: $($_.Exception.Message)")
        }
    }

    if ($failures.Count -gt 0) {
        throw "ROLLBACK_FAILED: $($failures -join '; ')"
    }

    Write-Output 'ROLLBACK_OK'
} finally {
    Stop-Transcript | Out-Null
}
