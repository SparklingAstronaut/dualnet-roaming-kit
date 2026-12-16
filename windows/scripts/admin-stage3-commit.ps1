param(
    [string]$BackupDir = (Join-Path $env:USERPROFILE 'dualnet-backup'),
    [string]$WifiAdapterName = '',
    [switch]$SkipUsbPowerFix
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath $BackupDir)) {
    throw "BackupDir not found: $BackupDir (run admin-stage2-prep.ps1 first)."
}
$bk = $BackupDir
Start-Transcript -Path (Join-Path $bk 'admin-stage3.log') -Force | Out-Null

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

function Write-ManifestAtomic {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string[]]$Ids
    )
    $tmp = "$Path.tmp"
    $json = ConvertTo-Json -InputObject @($Ids)
    [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
    Move-Item -Path $tmp -Destination $Path -Force -ErrorAction Stop
}

try {
    $icloudPkg = Get-AppxPackage AppleInc.iCloud -ErrorAction SilentlyContinue

    # 1. Auto-discover high-bandwidth / updater executables installed on this PC
    $candidatePatterns = [System.Collections.Generic.List[string]]::new()
    foreach ($pat in @(
        "$env:LOCALAPPDATA\Microsoft\OneDrive\OneDrive.exe",
        "$env:ProgramFiles\Microsoft OneDrive\OneDrive.exe",
        "${env:ProgramFiles(x86)}\Microsoft OneDrive\OneDrive.exe",
        "$env:LOCALAPPDATA\Microsoft\OneDrive\*\OneDrive.Sync.Service.exe",
        "$env:LOCALAPPDATA\Microsoft\OneDrive\OneDriveStandaloneUpdater.exe",
        "$env:LOCALAPPDATA\Microsoft\OneDrive\*\FileCoAuth.exe",
        "${env:ProgramFiles(x86)}\Steam\steam.exe",
        "${env:ProgramFiles(x86)}\Steam\bin\cef\cef.win64\steamwebhelper.exe",
        "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
        "${env:ProgramFiles(x86)}\Google\GoogleUpdater\*\updater.exe",
        "$env:ProgramFiles\Google\GoogleUpdater\*\updater.exe",
        "${env:ProgramFiles(x86)}\Google\Update\GoogleUpdate.exe",
        "${env:ProgramFiles(x86)}\Ubisoft\Ubisoft Game Launcher\UbisoftConnect.exe",
        "${env:ProgramFiles(x86)}\Ubisoft\Ubisoft Game Launcher\upc.exe",
        "$env:ProgramFiles\Vortex\Vortex.exe",
        "$env:ProgramFiles\Black Tree Gaming Ltd\Vortex\Vortex.exe"
    )) {
        $candidatePatterns.Add($pat)
    }
    if ($icloudPkg -and -not [string]::IsNullOrWhiteSpace($icloudPkg.InstallLocation)) {
        foreach ($sub in @('iCloudDrive.exe', 'iCloudPhotos.exe', 'ApplePhotoStreams.exe', 'APSDaemon.exe')) {
            $candidatePatterns.Add((Join-Path $icloudPkg.InstallLocation "iCloud\$sub"))
        }
    }
    # NOTE: Exclude chrome.exe from Roaming block (only background updaters/downloaders are blocked on iPhone-Roaming)
    $resolvedExes = @(
        $candidatePatterns |
            Where-Object { $_ -notlike '*\chrome.exe' } |
            ForEach-Object { Resolve-Path $_ -ErrorAction SilentlyContinue } |
            Select-Object -ExpandProperty Path -Unique
    )
    Write-Output "Discovered $($resolvedExes.Count) installed high-bandwidth updater/launcher executable(s) to block on iPhone-Roaming."
    $requiredServices = @(@('wuauserv','BITS','DoSvc') | Where-Object { $null -ne (Get-Service -Name $_ -ErrorAction SilentlyContinue) })
    if ($requiredServices.Count -eq 0) {
        throw 'Expected at least one Windows Update/BITS service (wuauserv, BITS, DoSvc) to guard on iPhone-Roaming.'
    }

    # 2. Strict adapter identity validation
    $appleUp = @(Get-NetAdapter | Where-Object { $_.InterfaceDescription -like 'Apple Mobile Device Ethernet*' -and $_.Status -eq 'Up' })
    if ($appleUp.Count -ne 1) { throw "Expected exactly 1 active Apple Mobile Device Ethernet adapter; found $($appleUp.Count)." }
    $apple = $appleUp[0]
    if ($apple.Name -ne 'iPhone-Roaming') {
        throw "Active Apple adapter alias is '$($apple.Name)' instead of 'iPhone-Roaming'."
    }

    $wifi = if (-not [string]::IsNullOrWhiteSpace($WifiAdapterName)) {
        @(Get-NetAdapter | Where-Object { $_.Status -eq 'Up' -and $_.InterfaceGuid -ne $apple.InterfaceGuid -and ($_.Name -eq $WifiAdapterName -or $_.InterfaceDescription -eq $WifiAdapterName) })
    } else {
        @(Get-NetAdapter | Where-Object {
            $_.Status -eq 'Up' -and
            $_.InterfaceGuid -ne $apple.InterfaceGuid -and
            $_.InterfaceDescription -notlike 'Apple Mobile Device Ethernet*' -and
            $_.InterfaceDescription -notmatch 'Wintun|WireGuard|Tailscale|Hyper-V|VirtualBox|VMware|TAP-|Loopback' -and
            ($_.PhysicalMediaType -eq 'Native 802.11' -or $_.MediaType -eq 'Native 802.11' -or $_.Name -match '^(Wi-Fi|WLAN)$' -or $_.InterfaceDescription -match 'Wi-Fi|Wireless|WLAN|802\.11')
        })
    }
    if ($wifi.Count -ne 1) {
        $upSummary = ((Get-NetAdapter | Where-Object { $_.Status -eq 'Up' } | ForEach-Object { "'$($_.Name)' ($($_.InterfaceDescription))" }) -join '; ')
        throw "Expected exactly 1 active primary Wi-Fi adapter (found $($wifi.Count)). Pass -WifiAdapterName '<Alias>' explicitly. Active adapters: $upSummary"
    }
    $wifi = $wifi[0]
    Write-Output "Selected primary Wi-Fi adapter: '$($wifi.Name)' ($($wifi.InterfaceDescription))"
    if ($apple.Name -ne 'iPhone-Roaming') {
        throw "Active Apple adapter alias is '$($apple.Name)' instead of 'iPhone-Roaming'."
    }
    $renamedPath = Join-Path $bk 'renamed-adapters.json'
    if (-not (Test-Path $renamedPath)) {
        throw "Missing required identity backup file: $renamedPath"
    }
    $renamed = Read-JsonArray -Path $renamedPath
    $matchingApple = @($renamed | Where-Object { $_.TempName -eq 'iPhone-Roaming' })
    if ($matchingApple.Count -ne 1 -or [string]::IsNullOrWhiteSpace([string]$matchingApple[0].InterfaceGuid)) {
        throw "Expected exactly 1 iPhone-Roaming identity record in $renamedPath; found $($matchingApple.Count)."
    }
    if ($apple.InterfaceGuid.ToString() -ne $matchingApple[0].InterfaceGuid.ToString()) {
        throw "Active iPhone-Roaming GUID ($($apple.InterfaceGuid)) does not match saved GUID ($($matchingApple[0].InterfaceGuid))."
    }

    # 3. Reconcile prior DualNet-RoamingGuard ownership strictly against guard-manifest.json
    $manifestPath = Join-Path $bk 'guard-manifest.json'
    $allPers = @(Get-NetFirewallRule -PolicyStore PersistentStore -ErrorAction Stop)
    $allAct = @(Get-NetFirewallRule -PolicyStore ActiveStore -ErrorAction Stop)
    $persGuard = @($allPers | Where-Object { $_.Group -eq 'DualNet-RoamingGuard' })
    $actGuard = @($allAct | Where-Object { $_.Group -eq 'DualNet-RoamingGuard' })
    [string[]]$oldRuleNames = @()
    if ($persGuard.Count -gt 0 -or $actGuard.Count -gt 0) {
        if (-not (Test-Path $manifestPath)) {
            throw "Existing DualNet-RoamingGuard rules found ($($persGuard.Count) persistent, $($actGuard.Count) active) without $manifestPath; aborting instead of adopting untracked rules."
        }
        $rawPrior = Read-JsonArray -Path $manifestPath
        $priorList = [System.Collections.Generic.List[string]]::new()
        foreach ($item in $rawPrior) {
            if (-not ($item -is [string]) -or [string]::IsNullOrWhiteSpace($item)) {
                throw "Malformed identifier in $manifestPath."
            }
            $priorList.Add($item)
        }
        [string[]]$priorIds = $priorList.ToArray()
        foreach ($g in @($persGuard) + @($actGuard)) {
            if ($priorIds -notcontains [string]$g.Name) {
                throw "Existing DualNet-RoamingGuard rule '$($g.Name)' is not tracked in $manifestPath."
            }
        }
        $foreignMatches = @((@($allPers) + @($allAct)) | Where-Object { $priorIds -contains $_.Name -and $_.Group -ne 'DualNet-RoamingGuard' })
        if ($foreignMatches.Count -gt 0) {
            throw "Prior manifest references foreign-group firewall rules: $($foreignMatches.Name -join ', ')"
        }
        $oldRuleNames = @(@($persGuard) + @($actGuard) | ForEach-Object { [string]$_.Name } | Select-Object -Unique)
    }

    # 4. Complete validated pre-mutation snapshot for every family to mutate
    $snap = [System.Collections.Generic.List[object]]::new()
    foreach ($pair in @(@{ Adapter = $wifi; TargetMetric = 10; RequiredFamilies = @('IPv4') }, @{ Adapter = $apple; TargetMetric = 500; RequiredFamilies = @('IPv4') })) {
        $ad = $pair.Adapter
        foreach ($af in @('IPv4','IPv6')) {
            $ip = $null
            if ($pair.RequiredFamilies -contains $af) {
                $ip = Get-NetIPInterface -InterfaceIndex $ad.ifIndex -AddressFamily $af -ErrorAction Stop
            } else {
                $ip = Get-NetIPInterface -InterfaceIndex $ad.ifIndex -AddressFamily $af -ErrorAction SilentlyContinue
            }
            if ($ip) {
                $snap.Add([PSCustomObject]@{
                    InterfaceGuid   = $ad.InterfaceGuid.ToString()
                    InterfaceIndex  = $ad.ifIndex
                    InterfaceAlias  = $ad.Name
                    AddressFamily   = $af
                    InterfaceMetric = $ip.InterfaceMetric
                    AutomaticMetric = $ip.AutomaticMetric.ToString()
                    Forwarding      = $ip.Forwarding.ToString()
                    TargetMetric    = $pair.TargetMetric
                })
            }
        }
    }
    ConvertTo-Json -InputObject @($snap) | Set-Content (Join-Path $bk 'stage3-premetrics.json') -Encoding UTF8

    # 5. Pre-allocate deterministic rule IDs and write merged manifest BEFORE creating any rule
    $ruleSpecs = [System.Collections.Generic.List[object]]::new()
    foreach ($exe in $resolvedExes) {
        $ruleSpecs.Add([PSCustomObject]@{
            Kind        = 'Exe'
            Target      = $exe
            DisplayName = "DualNet Block $(Split-Path $exe -Leaf)"
            Id          = "DualNet-$([guid]::NewGuid().ToString())"
        })
    }
    foreach ($svc in $requiredServices) {
        $ruleSpecs.Add([PSCustomObject]@{
            Kind        = 'Svc'
            Target      = $svc
            DisplayName = "DualNet Block Svc $svc"
            Id          = "DualNet-$([guid]::NewGuid().ToString())"
        })
    }
    [string[]]$preallocatedNewNames = @($ruleSpecs | ForEach-Object { [string]$_.Id })
    [string[]]$transitional = @(@($oldRuleNames) + @($preallocatedNewNames) | Select-Object -Unique)
    Write-ManifestAtomic -Path $manifestPath -Ids $transitional

    try {
        foreach ($spec in $ruleSpecs) {
            if ($spec.Kind -eq 'Exe') {
                $null = New-NetFirewallRule -Name $spec.Id -Group 'DualNet-RoamingGuard' -DisplayName $spec.DisplayName `
                    -Direction Outbound -InterfaceAlias 'iPhone-Roaming' -Program $spec.Target -Action Block -Profile Any -ErrorAction Stop
            } else {
                $null = New-NetFirewallRule -Name $spec.Id -Group 'DualNet-RoamingGuard' -DisplayName $spec.DisplayName `
                    -Direction Outbound -InterfaceAlias 'iPhone-Roaming' -Service $spec.Target -Action Block -Profile Any -ErrorAction Stop
            }
        }

        $activeRules = @(Get-NetFirewallRule -PolicyStore ActiveStore -ErrorAction Stop | Where-Object { $preallocatedNewNames -contains $_.Name })
        if ($activeRules.Count -ne $preallocatedNewNames.Count) { throw "ActiveStore rule count mismatch: $($activeRules.Count) != $($preallocatedNewNames.Count)" }
        foreach ($ar in $activeRules) {
            $ifFilter = $ar | Get-NetFirewallInterfaceFilter -PolicyStore ActiveStore -ErrorAction Stop
            if ($ar.Enabled -ne 'True' -or $ar.Action -ne 'Block' -or $ar.Direction -ne 'Outbound' -or ($ifFilter.InterfaceAlias -notcontains 'iPhone-Roaming')) {
                throw "Rule $($ar.DisplayName) attributes or interface filter invalid."
            }
        }

        foreach ($rec in $snap) {
            Set-NetIPInterface -InterfaceIndex $rec.InterfaceIndex -AddressFamily $rec.AddressFamily -InterfaceMetric $rec.TargetMetric -Forwarding Disabled -ErrorAction Stop
        }

        foreach ($rec in $snap) {
            $chk = Get-NetIPInterface -InterfaceIndex $rec.InterfaceIndex -AddressFamily $rec.AddressFamily -ErrorAction Stop
            if ($chk.InterfaceMetric -ne $rec.TargetMetric -or $chk.Forwarding -ne 'Disabled') {
                throw "Postcondition check failed for $($rec.InterfaceAlias) ($($rec.AddressFamily))."
            }
        }
    } catch {
        $origErr = $_.Exception.Message
        $restoreErrors = [System.Collections.Generic.List[string]]::new()
        $newCleanupVerified = $false
        $survivingNew = @($preallocatedNewNames)
        try {
            $persNew = @(Get-NetFirewallRule -PolicyStore PersistentStore -ErrorAction Stop | Where-Object { $preallocatedNewNames -contains $_.Name })
            if ($persNew.Count -gt 0) {
                [string[]]$delNew = @($persNew | ForEach-Object { [string]$_.Name })
                Remove-NetFirewallRule -Name $delNew -ErrorAction Stop
            }
            $remPers = @(Get-NetFirewallRule -PolicyStore PersistentStore -ErrorAction Stop | Where-Object { $preallocatedNewNames -contains $_.Name })
            $remAct = @(Get-NetFirewallRule -PolicyStore ActiveStore -ErrorAction Stop | Where-Object { $preallocatedNewNames -contains $_.Name })
            $survivingNew = @((@($remPers) + @($remAct)) | ForEach-Object { [string]$_.Name } | Select-Object -Unique)
            if ($survivingNew.Count -eq 0) {
                $newCleanupVerified = $true
            } else {
                $restoreErrors.Add("Surviving new rules remained in Persistent/Active store: $($survivingNew -join ', ')")
            }
        } catch {
            $restoreErrors.Add("Failed removing/verifying preallocated rules: $($_.Exception.Message)")
        }

        try {
            if ($newCleanupVerified) {
                if ($oldRuleNames.Count -gt 0) {
                    Write-ManifestAtomic -Path $manifestPath -Ids $oldRuleNames
                } elseif (Test-Path $manifestPath) {
                    Remove-Item -Path $manifestPath -Force -ErrorAction Stop
                }
            } else {
                [string[]]$keptManifest = @(@($oldRuleNames) + @($survivingNew) | Select-Object -Unique)
                Write-ManifestAtomic -Path $manifestPath -Ids $keptManifest
                $restoreErrors.Add('Manifest preserved with all potentially surviving rules for follow-up cleanup.')
            }
        } catch {
            $restoreErrors.Add("Failed updating manifest during compensation: $($_.Exception.Message)")
        }

        foreach ($s in $snap) {
            try {
                $ad = Get-NetAdapter -IncludeHidden -ErrorAction Stop | Where-Object { $_.InterfaceGuid.ToString() -eq $s.InterfaceGuid } | Select-Object -First 1
                if (-not $ad) { throw "Missing adapter GUID $($s.InterfaceGuid)" }
                if ($s.AutomaticMetric -eq 'Enabled') {
                    Set-NetIPInterface -InterfaceIndex $ad.ifIndex -AddressFamily $s.AddressFamily -AutomaticMetric Enabled -Forwarding $s.Forwarding -ErrorAction Stop
                } else {
                    Set-NetIPInterface -InterfaceIndex $ad.ifIndex -AddressFamily $s.AddressFamily -InterfaceMetric $s.InterfaceMetric -Forwarding $s.Forwarding -ErrorAction Stop
                }
            } catch {
                $restoreErrors.Add("Failed restoring $($s.InterfaceAlias) ($($s.AddressFamily)): $($_.Exception.Message)")
            }
        }
        if ($restoreErrors.Count -gt 0) {
            throw "Commit failed ($origErr) AND recovery pending/errors: $($restoreErrors -join '; ')"
        }
        throw "Commit failed (metrics/firewall reverted cleanly): $origErr"
    }

    # 6. Remove stale rules, verify zero stale rules in PersistentStore & ActiveStore, then commit final manifest
    [string[]]$stale = @($oldRuleNames | Where-Object { $preallocatedNewNames -notcontains $_ })
    if ($stale.Count -gt 0) {
        $persStaleDel = @(Get-NetFirewallRule -PolicyStore PersistentStore -ErrorAction Stop | Where-Object { $stale -contains $_.Name })
        if ($persStaleDel.Count -gt 0) {
            Remove-NetFirewallRule -Name @($persStaleDel | ForEach-Object { [string]$_.Name }) -ErrorAction Stop
        }
        $stalePers = @(Get-NetFirewallRule -PolicyStore PersistentStore -ErrorAction Stop | Where-Object { $stale -contains $_.Name })
        $staleAct = @(Get-NetFirewallRule -PolicyStore ActiveStore -ErrorAction Stop | Where-Object { $stale -contains $_.Name })
        if ($stalePers.Count -gt 0 -or $staleAct.Count -gt 0) {
            throw "Stale firewall rules remained after cleanup (Persistent=$($stalePers.Count), Active=$($staleAct.Count))."
        }
    }
    Write-ManifestAtomic -Path $manifestPath -Ids $preallocatedNewNames

    # 7. Disable USB Selective Suspend & Apple USB Ethernet PnP power-off (prevents netaapl64.sys ~3-min sleep drop)
    if (-not $SkipUsbPowerFix) {
        $usbSubgroup = '2a737441-1930-4402-8d77-b2bebba308a3'
        $usbSetting  = '48e6b7a6-50f5-4782-a5d4-53bb8f07e226'
        $usbSnapPath = Join-Path $bk 'stage3-usb-power.json'
        $appleGuidStr = $apple.InterfaceGuid.ToString('B').ToUpperInvariant()
        $nicClassRoot = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}'
        $adapterRegKey = Get-ChildItem -Path $nicClassRoot -ErrorAction SilentlyContinue | Where-Object {
            $p = Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction SilentlyContinue
            $p -and $p.NetCfgInstanceId -and ([string]$p.NetCfgInstanceId).ToUpperInvariant() -eq $appleGuidStr
        } | Select-Object -First 1

        if (-not (Test-Path -LiteralPath $usbSnapPath)) {
            $schemeGuid = $null
            $schemeOut = (& powercfg.exe /getactivescheme 2>&1) -join "`n"
            if ($LASTEXITCODE -eq 0 -and $schemeOut -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') {
                $schemeGuid = $matches[1]
            }
            $qOut = (& powercfg.exe /q SCHEME_CURRENT $usbSubgroup $usbSetting 2>&1) -join "`n"
            $hexMatches = [regex]::Matches($qOut, '0x[0-9a-fA-F]{8}')
            $priorAc = $null
            $priorDc = $null
            if ($LASTEXITCODE -eq 0 -and $hexMatches.Count -ge 2) {
                $priorAc = [Convert]::ToInt32($hexMatches[$hexMatches.Count - 2].Value, 16)
                $priorDc = [Convert]::ToInt32($hexMatches[$hexMatches.Count - 1].Value, 16)
            }
            $pnpExisted = $false
            $pnpVal = $null
            if ($adapterRegKey) {
                $regObj = Get-ItemProperty -LiteralPath $adapterRegKey.PSPath -ErrorAction SilentlyContinue
                if ($regObj -and (@($regObj.PSObject.Properties.Name) -contains 'PnPCapabilities')) {
                    $pnpExisted = $true
                    $pnpVal = [int]$regObj.PnPCapabilities
                }
            }
            $usbSnap = [ordered]@{
                CreatedUtc             = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
                SchemeGuid             = $schemeGuid
                PriorAcIndex           = $priorAc
                PriorDcIndex           = $priorDc
                NetCfgInstanceId       = $appleGuidStr
                AdapterRegPath         = if ($adapterRegKey) { $adapterRegKey.PSPath } else { $null }
                PnPCapabilitiesExisted = $pnpExisted
                PriorPnPCapabilities   = $pnpVal
            }
            $usbTmp = "$usbSnapPath.tmp"
            [System.IO.File]::WriteAllText($usbTmp, (ConvertTo-Json -InputObject $usbSnap -Depth 4), [System.Text.UTF8Encoding]::new($false))
            Move-Item -Path $usbTmp -Destination $usbSnapPath -Force -ErrorAction Stop
        }

        & powercfg.exe /setacvalueindex SCHEME_CURRENT $usbSubgroup $usbSetting 0 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "powercfg /setacvalueindex failed (exit=$LASTEXITCODE)." }
        & powercfg.exe /setdcvalueindex SCHEME_CURRENT $usbSubgroup $usbSetting 0 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "powercfg /setdcvalueindex failed (exit=$LASTEXITCODE)." }
        & powercfg.exe /setactive SCHEME_CURRENT | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "powercfg /setactive failed (exit=$LASTEXITCODE)." }

        if ($adapterRegKey) {
            Set-ItemProperty -LiteralPath $adapterRegKey.PSPath -Name 'PnPCapabilities' -Value 24 -Type DWord -ErrorAction Stop
            Write-Output "Disabled USB Selective Suspend (AC/DC=0) and set PnPCapabilities=24 on $($adapterRegKey.PSChildName). Note: replug iPhone USB or reboot once for PnPCapabilities to take effect."
        } else {
            Write-Output "Disabled USB Selective Suspend (AC/DC=0); skipped PnPCapabilities (no matching registry key for $appleGuidStr)."
        }
    }

    Write-Output 'STAGE3_ADMIN_OK'
} finally {
    Stop-Transcript | Out-Null
}
