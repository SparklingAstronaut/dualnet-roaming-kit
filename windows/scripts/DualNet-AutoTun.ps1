[CmdletBinding()]
param(
    [ValidateSet('Event', 'Reconcile', 'Watch', 'Retry')]
    [string]$Mode = 'Event'
)

$ErrorActionPreference = 'Stop'

$ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$CommonScript = Join-Path $ScriptDir 'DualNet-Common.ps1'
if (-not (Test-Path -LiteralPath $CommonScript)) {
    throw "Missing required helper script: $CommonScript"
}
. $CommonScript

$StateFile = Join-Path $ScriptDir 'autotun-state.json'
$StateBakFile = "$StateFile.bak"
$RecoveryFile = Join-Path $ScriptDir 'autotun-recovery.json'
$RecoveryBakFile = "$RecoveryFile.bak"
$LegacyPendingFlagFile = Join-Path $ScriptDir 'autotun-pending.flag'
$LogFile = Join-Path $ScriptDir 'autotun.log'
$CvDir = Join-Path $env:APPDATA 'io.github.clash-verge-rev.clash-verge-rev'
$ConfigYamlPath = Join-Path $CvDir 'config.yaml'
$VergeYamlPath = Join-Path $CvDir 'verge.yaml'
$RetryTaskName = 'DualNet-AutoTun-Retry'
$VbsWrapperPath = Join-Path $ScriptDir 'run-autotun-hidden.vbs'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

$script:MaxAutoRetries = 3
$script:ScheduledRetryThisRun = $false

function Write-AutoTunLog {
    param([string]$Message)
    try {
        $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        $line = "[$stamp] [$Mode] $Message"
        $lines = @()
        if (Test-Path -LiteralPath $LogFile) {
            $lines = @([System.IO.File]::ReadAllLines($LogFile, [System.Text.Encoding]::UTF8))
        }
        $lines += $line
        if ($lines.Count -gt 200) {
            $lines = @($lines | Select-Object -Last 200)
        }
        Write-DualNetFileAtomic -Path $LogFile -Content (($lines -join "`r`n") + "`r`n") -Encoding $Utf8NoBom -KeepBackup $false
    } catch {
        # Best-effort logging only
    }
}

function Get-IntentPriority {
    param([string]$Intent)
    switch ($Intent) {
        'Retry'     { return 0 }
        'DnsOnly'   { return 1 }
        'Event'     { return 2 }
        'Watch'     { return 3 }
        'Reconcile' { return 4 }
        default     { return 0 }
    }
}

function Select-StrongerIntent {
    param([string]$A, [string]$B)
    if ((Get-IntentPriority -Intent $A) -ge (Get-IntentPriority -Intent $B)) {
        if ((Get-IntentPriority -Intent $A) -gt 0) { return $A }
        return 'None'
    }
    return $B
}

function Test-RecoveryRecordObject {
    param($Obj)
    if ($null -eq $Obj) { return $false }
    $props = @($Obj.PSObject.Properties.Name)
    foreach ($req in @('Generation', 'PendingIntent', 'RetryCount')) {
        if ($props -notcontains $req) { return $false }
    }
    if ($Obj.PendingIntent -notin @('None', 'DnsOnly', 'Event', 'Watch', 'Reconcile')) { return $false }
    return $true
}

function ConvertFrom-RecoveryFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        $parsed = $raw | ConvertFrom-Json -ErrorAction Stop
        if (-not (Test-RecoveryRecordObject -Obj $parsed)) { return $null }
        return [pscustomobject]@{
            Generation = [long]$parsed.Generation
            PendingIntent = [string]$parsed.PendingIntent
            RetryCount = [int]$parsed.RetryCount
            LastReason = if ($parsed.LastReason) { [string]$parsed.LastReason } else { '' }
            UpdatedUtc = if ($parsed.UpdatedUtc) { [string]$parsed.UpdatedUtc } else { '' }
        }
    } catch {
        return $null
    }
}

function Read-RecoveryRecordUnsafe {
    $p = ConvertFrom-RecoveryFile -Path $RecoveryFile
    if ($null -ne $p) { return $p }
    $b = ConvertFrom-RecoveryFile -Path $RecoveryBakFile
    if ($null -ne $b) { return $b }
    return [pscustomobject]@{
        Generation = 0L
        PendingIntent = 'None'
        RetryCount = 0
        LastReason = ''
        UpdatedUtc = ''
    }
}

function Write-RecoveryRecordUnsafe {
    param(
        [long]$Generation,
        [ValidateSet('None', 'DnsOnly', 'Event', 'Watch', 'Reconcile')][string]$PendingIntent,
        [int]$RetryCount,
        [AllowEmptyString()][string]$LastReason = ''
    )
    $obj = [ordered]@{
        Generation = $Generation
        PendingIntent = $PendingIntent
        RetryCount = $RetryCount
        LastReason = $LastReason
        UpdatedUtc = (Get-Date).ToUniversalTime().ToString('o')
    }
    $json = $obj | ConvertTo-Json -Depth 3
    $rt = $json | ConvertFrom-Json -ErrorAction Stop
    if (-not (Test-RecoveryRecordObject -Obj $rt)) {
        throw 'Serialized recovery record failed validation.'
    }
    Write-DualNetFileAtomic -Path $RecoveryFile -Content $json -Encoding $Utf8NoBom -KeepBackup $true
}

function Invoke-WithRecoveryLock {
    param([Parameter(Mandatory = $true)][scriptblock]$Body)
    $recMutex = New-Object System.Threading.Mutex($false, 'Local\DualNetAutoTunRecoveryMutex')
    $got = $false
    try {
        try {
            $got = $recMutex.WaitOne(5000)
        } catch [System.Threading.AbandonedMutexException] {
            $got = $true
        }
        if (-not $got) {
            throw 'Timed out acquiring Local\DualNetAutoTunRecoveryMutex.'
        }
        return (& $Body)
    } finally {
        if ($got) {
            try { $recMutex.ReleaseMutex() } catch {}
        }
        $recMutex.Dispose()
    }
}

function Get-RecoverySnapshot {
    return (Invoke-WithRecoveryLock -Body { Read-RecoveryRecordUnsafe })
}

function Resolve-FailureIntentForMode {
    param([Parameter(Mandatory = $true)][string]$InvocationMode)
    if ($InvocationMode -ne 'Retry') {
        return $InvocationMode
    }
    try {
        $snap = Get-RecoverySnapshot
        if ($snap -and $snap.PendingIntent -and $snap.PendingIntent -ne 'None') {
            return [string]$snap.PendingIntent
        }
    } catch {}
    return 'Event'
}

function Merge-RecoveryIntent {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('DnsOnly', 'Event', 'Watch', 'Reconcile')][string]$Intent,
        [AllowEmptyString()][string]$Reason = '',
        [switch]$IncrementRetry
    )
    $inc = [bool]$IncrementRetry
    return (Invoke-WithRecoveryLock -Body {
        $cur = Read-RecoveryRecordUnsafe
        $newGen = $cur.Generation + 1L
        $mergedIntent = Select-StrongerIntent -A $cur.PendingIntent -B $Intent
        $baseRetry = $cur.RetryCount
        if ($baseRetry -ge $script:MaxAutoRetries -and $Mode -notin @('Watch', 'Retry') -and -not [string]::IsNullOrWhiteSpace($cur.UpdatedUtc)) {
            try {
                $prevUtc = [datetime]::Parse($cur.UpdatedUtc, $null, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
                if (((Get-Date).ToUniversalTime() - $prevUtc).TotalMinutes -ge 10) {
                    $baseRetry = 0
                }
            } catch {}
        }
        $newRetry = if ($inc) { $baseRetry + 1 } else { $baseRetry }
        Write-RecoveryRecordUnsafe -Generation $newGen -PendingIntent $mergedIntent -RetryCount $newRetry -LastReason $Reason
        return [pscustomobject]@{
            Generation = $newGen
            PendingIntent = $mergedIntent
            RetryCount = $newRetry
            LastReason = $Reason
        }
    })
}

function Acknowledge-RecoveryGeneration {
    param([long]$ClaimedGeneration)
    return (Invoke-WithRecoveryLock -Body {
        $cur = Read-RecoveryRecordUnsafe
        if ($cur.Generation -eq $ClaimedGeneration) {
            if ($cur.PendingIntent -ne 'None' -or $cur.RetryCount -ne 0) {
                $ackGen = $cur.Generation + 1L
                Write-RecoveryRecordUnsafe -Generation $ackGen -PendingIntent 'None' -RetryCount 0 -LastReason ''
            }
            Clear-BoundedRetryTask
            return [pscustomobject]@{ Cleared = $true; Latest = $cur }
        }
        return [pscustomobject]@{ Cleared = $false; Latest = $cur }
    })
}

function Set-BoundedRetryTask {
    param([int]$NextRetryCount, [int]$DelaySeconds = 15)
    if ($NextRetryCount -gt $script:MaxAutoRetries) {
        Write-AutoTunLog "Bounded retry limit ($script:MaxAutoRetries) reached (attempt=$NextRetryCount); not scheduling retry"
        return $false
    }
    try {
        $at = (Get-Date).AddSeconds($DelaySeconds)
        $trig = New-ScheduledTaskTrigger -Once -At $at
        $act = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument "//B `"$VbsWrapperPath`" -Mode Retry"
        $prin = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Limited
        $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 2) -MultipleInstances Queue
        $task = New-ScheduledTask -Action $act -Trigger $trig -Principal $prin -Settings $set -Description "DualNet bounded Auto-TUN recovery retry #$NextRetryCount"
        Register-ScheduledTask -TaskName $RetryTaskName -InputObject $task -Force -ErrorAction Stop | Out-Null
        Write-AutoTunLog "Scheduled bounded retry #$NextRetryCount in ${DelaySeconds}s"
        return $true
    } catch {
        Write-AutoTunLog ("Failed scheduling bounded retry: " + $_.Exception.Message)
        return $false
    }
}

function Clear-BoundedRetryTask {
    try {
        $existing = Get-ScheduledTask -TaskName $RetryTaskName -ErrorAction SilentlyContinue
        if ($null -ne $existing) {
            Unregister-ScheduledTask -TaskName $RetryTaskName -Confirm:$false -ErrorAction Stop
        }
    } catch {
        # Ignore cleanup failures
    }
}

function Register-AutoTunFailure {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('DnsOnly', 'Event', 'Watch', 'Reconcile')][string]$Intent,
        [AllowEmptyString()][string]$Reason = ''
    )
    $rec = Merge-RecoveryIntent -Intent $Intent -Reason $Reason -IncrementRetry
    $scheduled = Set-BoundedRetryTask -NextRetryCount $rec.RetryCount -DelaySeconds 15
    $script:ScheduledRetryThisRun = $true
    Write-AutoTunLog "Recorded failure (intent=$($rec.PendingIntent), gen=$($rec.Generation), retry=$($rec.RetryCount)/$($script:MaxAutoRetries), scheduled=$scheduled): $Reason"
    return $rec
}

function Test-AutoTunStateObject {
    param($Obj)
    if ($null -eq $Obj -or -not ($Obj -is [System.Management.Automation.PSCustomObject])) { return $false }
    $props = @($Obj.PSObject.Properties.Name)
    if ($props -notcontains 'LastUsbState') { return $false }
    if (-not ($Obj.LastUsbState -is [string]) -or ($Obj.LastUsbState -notin @('Up', 'Down'))) { return $false }

    if ($props -contains 'LastEventRecordId' -and $null -ne $Obj.LastEventRecordId) {
        $recVal = $Obj.LastEventRecordId
        if (-not ($recVal -is [int] -or $recVal -is [long] -or $recVal -is [int64]) -or $recVal -lt 0) {
            return $false
        }
    }
    if ($props -contains 'PendingDnsFlush' -and $null -ne $Obj.PendingDnsFlush) {
        if (-not ($Obj.PendingDnsFlush -is [bool])) { return $false }
    }
    foreach ($tsProp in @('LastTransitionUtc', 'LastReconcileUtc')) {
        if ($props -contains $tsProp -and $null -ne $Obj.$tsProp) {
            if (-not ($Obj.$tsProp -is [string])) { return $false }
            $tsVal = [string]$Obj.$tsProp
            if (-not [string]::IsNullOrWhiteSpace($tsVal)) {
                $parsedDt = [datetime]::MinValue
                if (-not [datetime]::TryParse($tsVal, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsedDt)) {
                    return $false
                }
            }
        }
    }
    foreach ($strProp in @('KnownProfileName', 'KnownProfileGuid', 'LastMode', 'LastResult')) {
        if ($props -contains $strProp -and $null -ne $Obj.$strProp) {
            if (-not ($Obj.$strProp -is [string])) { return $false }
        }
    }
    return $true
}

function ConvertFrom-StateFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        return [pscustomobject]@{ Found = $false; Valid = $false; Data = $null; Error = 'Missing' }
    }
    try {
        $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return [pscustomobject]@{ Found = $true; Valid = $false; Data = $null; Error = 'Empty file' }
        }
        $parsed = $raw | ConvertFrom-Json -ErrorAction Stop
        if (-not (Test-AutoTunStateObject -Obj $parsed)) {
            return [pscustomobject]@{ Found = $true; Valid = $false; Data = $null; Error = 'Invalid schema' }
        }
        return [pscustomobject]@{ Found = $true; Valid = $true; Data = $parsed; Error = '' }
    } catch {
        return [pscustomobject]@{ Found = $true; Valid = $false; Data = $null; Error = $_.Exception.Message }
    }
}

function Read-AutoTunState {
    $primary = ConvertFrom-StateFile -Path $StateFile
    if ($primary.Valid) {
        return [pscustomobject]@{
            Status = 'Valid'
            RecoveredFromBackup = $false
            Data = $primary.Data
        }
    }

    $backup = ConvertFrom-StateFile -Path $StateBakFile
    if ($backup.Valid) {
        Write-AutoTunLog "Primary state invalid ($($primary.Error)); recovered state from backup"
        return [pscustomobject]@{
            Status = 'Valid'
            RecoveredFromBackup = $true
            Data = $backup.Data
        }
    }

    if ($primary.Found -or $backup.Found) {
        return [pscustomobject]@{
            Status = 'Corrupt'
            RecoveredFromBackup = $false
            Data = $null
        }
    }

    return [pscustomobject]@{
        Status = 'Missing'
        RecoveredFromBackup = $false
        Data = $null
    }
}

function Write-AutoTunState {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('Up', 'Down')][string]$UsbState,
        [Parameter(Mandatory = $true)][string]$Result,
        [AllowEmptyString()][string]$TransitionUtc = '',
        [AllowEmptyString()][string]$ReconcileUtc = '',
        [long]$LastEventRecordId = 0,
        [AllowEmptyString()][string]$KnownProfileName = '',
        [AllowEmptyString()][string]$KnownProfileGuid = '',
        [bool]$PendingDnsFlush = $false
    )

    $obj = [ordered]@{
        LastUsbState = $UsbState
        LastTransitionUtc = if ([string]::IsNullOrWhiteSpace($TransitionUtc)) { (Get-Date).ToUniversalTime().ToString('o') } else { $TransitionUtc }
        LastReconcileUtc = if ([string]::IsNullOrWhiteSpace($ReconcileUtc)) { $null } else { $ReconcileUtc }
        LastEventRecordId = $LastEventRecordId
        KnownProfileName = if ([string]::IsNullOrWhiteSpace($KnownProfileName)) { $null } else { $KnownProfileName }
        KnownProfileGuid = if ([string]::IsNullOrWhiteSpace($KnownProfileGuid)) { $null } else { $KnownProfileGuid }
        PendingDnsFlush = $PendingDnsFlush
        LastMode = $Mode
        LastResult = $Result
    }
    $json = $obj | ConvertTo-Json -Depth 4
    $roundTrip = $json | ConvertFrom-Json -ErrorAction Stop
    if (-not (Test-AutoTunStateObject -Obj $roundTrip)) {
        throw 'Serialized state failed round-trip validation.'
    }
    Write-DualNetFileAtomic -Path $StateFile -Content $json -Encoding $Utf8NoBom -KeepBackup $true
}

function Get-TetherSample {
    try {
        $adapters = @(Get-NetAdapter -ErrorAction Stop | Where-Object {
            $_.Name -eq 'iPhone-Roaming' -or $_.InterfaceDescription -like '*Apple Mobile Device Ethernet*'
        })
    } catch {
        return [pscustomobject]@{ Sample = 'Error'; ProfileName = $null; Reason = $_.Exception.Message }
    }

    if ($adapters.Count -eq 0) {
        return [pscustomobject]@{ Sample = 'Absent'; ProfileName = $null; Reason = 'Adapter not present' }
    }

    $upAdapters = @($adapters | Where-Object { $_.Status -eq 'Up' })
    if ($upAdapters.Count -eq 0) {
        $inactiveAdapters = @($adapters | Where-Object { $_.Status -in @('Disconnected', 'Disabled', 'Not Present') })
        if ($inactiveAdapters.Count -eq $adapters.Count) {
            return [pscustomobject]@{ Sample = 'Inactive'; ProfileName = $null; Reason = "Adapter inactive ($($adapters[0].Status))" }
        }
        return [pscustomobject]@{ Sample = 'Transitional'; ProfileName = $null; Reason = "Adapter status=$($adapters[0].Status)" }
    }

    foreach ($ad in $upAdapters) {
        try {
            $ips = @(Get-NetIPAddress -InterfaceIndex $ad.ifIndex -AddressFamily IPv4 -ErrorAction Stop | Where-Object {
                $_.IPAddress -and
                $_.IPAddress -notlike '169.254.*' -and
                $_.IPAddress -ne '0.0.0.0' -and
                $_.IPAddress -ne '127.0.0.1' -and
                $_.AddressState -eq 'Preferred'
            })
        } catch {
            return [pscustomobject]@{ Sample = 'Error'; ProfileName = $null; Reason = $_.Exception.Message }
        }
        if ($ips.Count -gt 0) {
            $pName = $null
            try {
                $prof = Get-NetConnectionProfile -InterfaceIndex $ad.ifIndex -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($prof -and $prof.Name -and $prof.Name -notin @('Identifying...', 'Unidentified network')) {
                    $pName = [string]$prof.Name
                }
            } catch {}
            return [pscustomobject]@{ Sample = 'Up'; ProfileName = $pName; Reason = "Preferred IPv4 $($ips[0].IPAddress)" }
        }
    }

    return [pscustomobject]@{ Sample = 'Transitional'; ProfileName = $null; Reason = 'Adapter Up awaiting preferred non-APIPA IPv4' }
}

function Get-TetherState {
    param(
        [int]$SettlingSeconds = 8,
        [int]$RequiredUpStreak = 2,
        [int]$RequiredDownStreak = 3,
        [bool]$AllowFastAbsent = $false
    )

    $deadline = (Get-Date).AddSeconds($SettlingSeconds)
    $upStreak = 0
    $downStreak = 0
    $lastReason = ''
    $lastSample = ''
    $profileName = $null

    while ($true) {
        $s = Get-TetherSample
        $lastSample = $s.Sample
        $lastReason = $s.Reason

        if ($s.Sample -eq 'Up') {
            $upStreak++
            $downStreak = 0
            if ($s.ProfileName) { $profileName = $s.ProfileName }
            if ($upStreak -ge $RequiredUpStreak) {
                return [pscustomobject]@{ State = 'Up'; ProfileName = $profileName; Reason = $s.Reason }
            }
        } elseif ($s.Sample -in @('Absent', 'Inactive')) {
            $downStreak++
            $upStreak = 0
            if ($AllowFastAbsent -and $s.Sample -eq 'Absent' -and $downStreak -ge $RequiredDownStreak) {
                return [pscustomobject]@{ State = 'Down'; ProfileName = $null; Reason = 'Confirmed absent' }
            }
        } elseif ($s.Sample -eq 'Transitional') {
            $upStreak = 0
            $downStreak = 0
        } else {
            $upStreak = 0
            $downStreak = 0
        }

        if ((Get-Date) -ge $deadline) {
            if ($upStreak -ge $RequiredUpStreak) {
                return [pscustomobject]@{ State = 'Up'; ProfileName = $profileName; Reason = $lastReason }
            }
            if ($lastSample -in @('Absent', 'Inactive') -and $downStreak -ge $RequiredDownStreak) {
                return [pscustomobject]@{ State = 'Down'; ProfileName = $null; Reason = "Confirmed unavailable ($lastSample) across settling window" }
            }
            return [pscustomobject]@{ State = 'Unknown'; ProfileName = $null; Reason = "Unresolved tether state after ${SettlingSeconds}s (lastSample=$lastSample, upStreak=$upStreak, downStreak=$downStreak, detail=$lastReason)" }
        }
        Start-Sleep -Milliseconds 500
    }
}

function Get-NetworkProfileHighWaterId {
    try {
        $latest = Get-WinEvent -LogName 'Microsoft-Windows-NetworkProfile/Operational' -MaxEvents 1 -ErrorAction Stop
        if ($null -eq $latest) {
            return [pscustomobject]@{ Success = $true; Empty = $true; RecordId = 0L; Error = '' }
        }
        return [pscustomobject]@{ Success = $true; Empty = $false; RecordId = [long]$latest.RecordId; Error = '' }
    } catch {
        $fqid = $_.FullyQualifiedErrorId
        if ($fqid -like 'NoMatchingEventsFound*' -or $_.Exception.Message -like '*No events were found*') {
            return [pscustomobject]@{ Success = $true; Empty = $true; RecordId = 0L; Error = '' }
        }
        return [pscustomobject]@{ Success = $false; Empty = $false; RecordId = 0L; Error = $_.Exception.Message }
    }
}

function Get-ParsedNetworkProfileEventData {
    param([Parameter(Mandatory = $true)]$WinEventRecord)
    try {
        $xml = [xml]$WinEventRecord.ToXml()
        $nameNode = $xml.Event.EventData.Data | Where-Object { $_.Name -eq 'Name' } | Select-Object -First 1
        $guidNode = $xml.Event.EventData.Data | Where-Object { $_.Name -eq 'Guid' } | Select-Object -First 1
        return [pscustomobject]@{
            RecordId = [long]$WinEventRecord.RecordId
            EventId = [int]$WinEventRecord.Id
            Name = if ($nameNode -and $nameNode.'#text') { [string]$nameNode.'#text' } else { '' }
            Guid = if ($guidNode -and $guidNode.'#text') { [string]$guidNode.'#text' } else { '' }
        }
    } catch {
        return $null
    }
}

function Get-ProfileIdentityResolution {
    param(
        [string]$ProfileName,
        [string]$ExistingGuid = ''
    )
    if ([string]::IsNullOrWhiteSpace($ProfileName)) {
        return [pscustomobject]@{
            Guid = $ExistingGuid
            Resolved = (-not [string]::IsNullOrWhiteSpace($ExistingGuid))
            Ambiguous = [string]::IsNullOrWhiteSpace($ExistingGuid)
            QueryFailed = $false
        }
    }

    try {
        $otherActive = @(Get-NetConnectionProfile -ErrorAction Stop | Where-Object {
            $_.Name -ceq $ProfileName -and $_.InterfaceAlias -ne 'iPhone-Roaming'
        })
        if ($otherActive.Count -gt 0) {
            return [pscustomobject]@{ Guid = $ExistingGuid; Resolved = $false; Ambiguous = $true; QueryFailed = $false }
        }
    } catch {
        return [pscustomobject]@{ Guid = $ExistingGuid; Resolved = $false; Ambiguous = $true; QueryFailed = $true }
    }

    try {
        $q = '<QueryList><Query Id="0" Path="Microsoft-Windows-NetworkProfile/Operational"><Select Path="Microsoft-Windows-NetworkProfile/Operational">*[System[(EventID=10000 or EventID=10001)]]</Select></Query></QueryList>'
        $evs = @()
        try {
            $evs = @(Get-WinEvent -FilterXml $q -MaxEvents 60 -ErrorAction Stop)
        } catch {
            $fqid = $_.FullyQualifiedErrorId
            if (-not ($fqid -like 'NoMatchingEventsFound*' -or $_.Exception.Message -like '*No events were found*')) {
                return [pscustomobject]@{ Guid = $ExistingGuid; Resolved = $false; Ambiguous = $true; QueryFailed = $true }
            }
        }
        $distinctGuids = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($ev in $evs) {
            $parsed = Get-ParsedNetworkProfileEventData -WinEventRecord $ev
            if ($null -eq $parsed) {
                return [pscustomobject]@{ Guid = $ExistingGuid; Resolved = $false; Ambiguous = $true; QueryFailed = $true }
            }
            if ($parsed.Name -ceq $ProfileName -and (-not [string]::IsNullOrWhiteSpace($parsed.Guid))) {
                [void]$distinctGuids.Add($parsed.Guid)
            }
        }
        if ($distinctGuids.Count -gt 1) {
            return [pscustomobject]@{ Guid = $ExistingGuid; Resolved = $false; Ambiguous = $true; QueryFailed = $false }
        }
        if ($distinctGuids.Count -eq 1) {
            foreach ($g in $distinctGuids) {
                if ((-not [string]::IsNullOrWhiteSpace($ExistingGuid)) -and ($ExistingGuid -cne $g)) {
                    return [pscustomobject]@{ Guid = $ExistingGuid; Resolved = $false; Ambiguous = $true; QueryFailed = $false }
                }
                return [pscustomobject]@{ Guid = $g; Resolved = $true; Ambiguous = $false; QueryFailed = $false }
            }
        }
        return [pscustomobject]@{
            Guid = $ExistingGuid
            Resolved = (-not [string]::IsNullOrWhiteSpace($ExistingGuid))
            Ambiguous = [string]::IsNullOrWhiteSpace($ExistingGuid)
            QueryFailed = $false
        }
    } catch {
        return [pscustomobject]@{ Guid = $ExistingGuid; Resolved = $false; Ambiguous = $true; QueryFailed = $true }
    }
}

function Test-ProfileNameAmbiguous {
    param(
        [string]$ProfileName,
        [string]$AllowedGuid = ''
    )
    $res = Get-ProfileIdentityResolution -ProfileName $ProfileName -ExistingGuid $AllowedGuid
    return [bool]$res.Ambiguous
}

function Find-ProfileGuidFromRecentEvents {
    param(
        [string]$ProfileName,
        [string]$ExistingGuid = ''
    )
    return (Get-ProfileIdentityResolution -ProfileName $ProfileName -ExistingGuid $ExistingGuid)
}

function Resolve-SampledProfileIdentity {
    param(
        [AllowEmptyString()][string]$SampledName = '',
        [AllowEmptyString()][string]$CurrentName = '',
        [AllowEmptyString()][string]$CurrentGuid = ''
    )
    if ([string]::IsNullOrWhiteSpace($SampledName)) {
        $r = Get-ProfileIdentityResolution -ProfileName $CurrentName -ExistingGuid $CurrentGuid
        return [pscustomobject]@{ Name = $CurrentName; Guid = $r.Guid; Ambiguous = $r.Ambiguous; Resolved = $r.Resolved }
    }
    $nameChanged = (-not [string]::IsNullOrWhiteSpace($CurrentName)) -and ($SampledName -cne $CurrentName)
    $baseGuid = if ($nameChanged) { '' } else { $CurrentGuid }
    $r = Get-ProfileIdentityResolution -ProfileName $SampledName -ExistingGuid $baseGuid
    return [pscustomobject]@{ Name = $SampledName; Guid = $r.Guid; Ambiguous = $r.Ambiguous; Resolved = $r.Resolved }
}

function Test-NetworkProfileDisconnectInWindow {
    param(
        [string]$KnownGuid,
        [string]$KnownName,
        [long]$AfterRecordId,
        [long]$UpToRecordId,
        [bool]$NameAmbiguous = $false
    )
    if ($AfterRecordId -le 0 -or $UpToRecordId -le $AfterRecordId) {
        return [pscustomobject]@{ Bounced = $false; ExaminedUpToRecordId = $AfterRecordId; Complete = $true; Error = '' }
    }
    if ([string]::IsNullOrWhiteSpace($KnownGuid) -and [string]::IsNullOrWhiteSpace($KnownName)) {
        return [pscustomobject]@{ Bounced = $false; ExaminedUpToRecordId = $UpToRecordId; Complete = $true; Error = '' }
    }

    $nameFallbackAllowed = (-not $NameAmbiguous) -and (-not [string]::IsNullOrWhiteSpace($KnownName)) -and (-not (Test-ProfileNameAmbiguous -ProfileName $KnownName -AllowedGuid $KnownGuid))
    $pageCursor = $AfterRecordId
    $safeCursor = $AfterRecordId
    $maxPages = 5
    $pageSize = 50

    for ($page = 0; $page -lt $maxPages; $page++) {
        $q = "<QueryList><Query Id='0' Path='Microsoft-Windows-NetworkProfile/Operational'><Select Path='Microsoft-Windows-NetworkProfile/Operational'>*[System[EventID=10001 and (EventRecordID &gt; $pageCursor) and (EventRecordID &lt;= $UpToRecordId)]]</Select></Query></QueryList>"
        $evs = @()
        try {
            $evs = @(Get-WinEvent -FilterXml $q -MaxEvents $pageSize -Oldest -ErrorAction Stop)
        } catch {
            $fqid = $_.FullyQualifiedErrorId
            if ($fqid -like 'NoMatchingEventsFound*' -or $_.Exception.Message -like '*No events were found*') {
                return [pscustomobject]@{ Bounced = $false; ExaminedUpToRecordId = $UpToRecordId; Complete = $true; Error = '' }
            }
            return [pscustomobject]@{ Bounced = $false; ExaminedUpToRecordId = $safeCursor; Complete = $false; Error = $_.Exception.Message }
        }

        if ($evs.Count -eq 0) {
            return [pscustomobject]@{ Bounced = $false; ExaminedUpToRecordId = $UpToRecordId; Complete = $true; Error = '' }
        }

        foreach ($ev in $evs) {
            $recId = [long]$ev.RecordId
            $parsed = Get-ParsedNetworkProfileEventData -WinEventRecord $ev
            if ($null -eq $parsed -or ([string]::IsNullOrWhiteSpace($parsed.Guid) -and [string]::IsNullOrWhiteSpace($parsed.Name))) {
                return [pscustomobject]@{
                    Bounced = $false
                    ExaminedUpToRecordId = $safeCursor
                    Complete = $false
                    Error = "Unparseable or identity-less NetworkProfile EventRecordID $recId"
                }
            }
            if ($recId -gt $safeCursor) { $safeCursor = $recId }
            if ($recId -gt $pageCursor) { $pageCursor = $recId }
            if ($parsed.Name -eq 'Meta' -or $parsed.Name -eq 'Identifying...' -or $parsed.Name -eq 'Unidentified network') { continue }

            $hasKnownGuid = -not [string]::IsNullOrWhiteSpace($KnownGuid)
            $hasEvGuid = -not [string]::IsNullOrWhiteSpace($parsed.Guid)
            if ($hasKnownGuid -and $hasEvGuid) {
                if ($parsed.Guid -ceq $KnownGuid) {
                    return [pscustomobject]@{ Bounced = $true; ExaminedUpToRecordId = $safeCursor; Complete = $true; Error = '' }
                }
                continue
            }

            if ($nameFallbackAllowed -and $parsed.Name -ceq $KnownName) {
                return [pscustomobject]@{ Bounced = $true; ExaminedUpToRecordId = $safeCursor; Complete = $true; Error = '' }
            }
        }

        if ($evs.Count -lt $pageSize -or $safeCursor -ge $UpToRecordId) {
            return [pscustomobject]@{ Bounced = $false; ExaminedUpToRecordId = $UpToRecordId; Complete = $true; Error = '' }
        }
    }

    return [pscustomobject]@{
        Bounced = $false
        ExaminedUpToRecordId = $safeCursor
        Complete = ($safeCursor -ge $UpToRecordId)
        Error = if ($safeCursor -ge $UpToRecordId) { '' } else { "Event page limit ($maxPages x $pageSize) reached at record $safeCursor before $UpToRecordId" }
    }
}

function Test-RecentWakeEvent {
    param([string]$SinceUtc)
    if ([string]::IsNullOrWhiteSpace($SinceUtc)) { return $true }
    try {
        $dt = [datetime]::Parse($SinceUtc, $null, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
        $utcStr = $dt.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
        $q = "<QueryList><Query Id='0' Path='System'><Select Path='System'>*[System[((Provider[@Name='Microsoft-Windows-Power-Troubleshooter'] and EventID=1) or (Provider[@Name='Microsoft-Windows-Kernel-Power'] and (EventID=107 or EventID=507))) and TimeCreated[@SystemTime &gt; '$utcStr']]]</Select></Query></QueryList>"
        $ev = Get-WinEvent -FilterXml $q -MaxEvents 1 -ErrorAction SilentlyContinue
        return ($null -ne $ev)
    } catch {
        return $true
    }
}

function Sync-PersistentTunPreference {
    param([bool]$EnableTun)
    $valStr = if ($EnableTun) { 'true' } else { 'false' }
    if (Test-Path -LiteralPath $VergeYamlPath) {
        $curV = Get-YamlTopLevelScalar -Path $VergeYamlPath -Key 'enable_tun_mode'
        if (-not $curV.Exists -or $curV.Value -ne $valStr) {
            [void](Set-YamlTopLevelScalar -Path $VergeYamlPath -Key 'enable_tun_mode' -FormattedValue $valStr -EnsurePresent)
        }
    }
    if (Test-Path -LiteralPath $ConfigYamlPath) {
        $curC = Get-YamlMappingScalar -Path $ConfigYamlPath -ParentKey 'tun' -ChildKey 'enable'
        if (-not $curC.Exists -or $curC.Value -ne $valStr) {
            [void](Set-YamlMappingBoolean -Path $ConfigYamlPath -ParentKey 'tun' -ChildKey 'enable' -Value $EnableTun -EnsureSection)
        }
    }
}

function Get-DownStateStatus {
    $rt = Get-MihomoTunRuntimeState -ConfigYamlPath $ConfigYamlPath
    $meta = Get-MetaAdapterState
    $vergeVal = if (Test-Path -LiteralPath $VergeYamlPath) { (Get-YamlTopLevelScalar -Path $VergeYamlPath -Key 'enable_tun_mode').Value } else { 'false' }
    $cfgVal = if (Test-Path -LiteralPath $ConfigYamlPath) { (Get-YamlMappingScalar -Path $ConfigYamlPath -ParentKey 'tun' -ChildKey 'enable').Value } else { 'false' }

    $vergeDrifted = ($vergeVal -ne 'false')
    $cfgDrifted = ($cfgVal -ne 'false')
    $runtimeNeedsWork = ($rt.Status -notin @('ConfirmedOff', 'ConfirmedAbsent')) -or ($meta.Status -notin @('Absent', 'Down'))

    return [pscustomobject]@{
        Runtime = $rt
        Meta = $meta
        VergeDrifted = $vergeDrifted
        CfgDrifted = $cfgDrifted
        RuntimeNeedsWork = $runtimeNeedsWork
        PersistentNeedsRepair = ($vergeDrifted -or $cfgDrifted)
    }
}

function Ensure-ClashVergeRunning {
    for ($i = 0; $i -lt 3; $i++) {
        $rt = Get-MihomoTunRuntimeState -ConfigYamlPath $ConfigYamlPath
        if ($rt.Status -in @('ConfirmedOn', 'ConfirmedOff')) {
            return $rt
        }
        if ($rt.Reason -like 'MIHOMO_AUTH_ERROR*') {
            throw "Clash Verge Mihomo pipe rejected authentication: $($rt.Reason)"
        }
        Start-Sleep -Milliseconds 500
    }

    $proc = Get-Process -Name 'clash-verge' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $proc) {
        if (-not (Test-Path -LiteralPath $script:DualNetClashExePath)) {
            throw "Clash Verge executable not found at $script:DualNetClashExePath"
        }
        Write-AutoTunLog 'Starting Clash Verge silently via explorer.exe'
        Start-Process -FilePath 'explorer.exe' -ArgumentList "`"$script:DualNetClashExePath`""
    }

    $deadline = (Get-Date).AddSeconds(12)
    while ((Get-Date) -lt $deadline) {
        $rt = Get-MihomoTunRuntimeState -ConfigYamlPath $ConfigYamlPath
        if ($rt.Status -in @('ConfirmedOn', 'ConfirmedOff')) {
            return $rt
        }
        if ($rt.Reason -like 'MIHOMO_AUTH_ERROR*') {
            throw "Clash Verge Mihomo pipe rejected authentication: $($rt.Reason)"
        }
        Start-Sleep -Milliseconds 500
    }
    throw 'Timed out waiting for verified Mihomo pipe after starting Clash Verge.'
}

function Wait-MetaAdapterState {
    param(
        [Parameter(Mandatory = $true)][bool]$ExpectUp,
        [int]$TimeoutMs = 5000
    )
    $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
    while ($true) {
        $m = Get-MetaAdapterState
        if ($ExpectUp -and $m.Status -eq 'Up') { return $true }
        if ((-not $ExpectUp) -and ($m.Status -in @('Absent', 'Down'))) { return $true }
        if ((Get-Date) -ge $deadline) { return $false }
        Start-Sleep -Milliseconds 300
    }
}

function Set-TunState {
    param([bool]$Enable)

    if ($Enable) {
        Sync-PersistentTunPreference -EnableTun $true
        $rt = Ensure-ClashVergeRunning
        $txPid = $rt.ServerPid

        if ($rt.Status -eq 'ConfirmedOn' -and $rt.ExcludesOk -and (Wait-MetaAdapterState -ExpectUp $true -TimeoutMs 1500)) {
            $dnsRes = Invoke-DualNetDnsFlush
            if ($dnsRes.Success) {
                Write-AutoTunLog 'TUN already confirmed ON with full excludes; DNS flushed'
            } else {
                Write-AutoTunLog ("TUN ON verified but DNS flush failed (exit=$($dnsRes.ExitCode)): $($dnsRes.Output)")
            }
            return [pscustomobject]@{ TunApplied = $true; DnsFlushed = $dnsRes.Success; DnsError = $dnsRes.Output }
        }

        $mergedExcludes = New-Object System.Collections.Generic.List[string]
        $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        if ($rt.Config -and $rt.Config.tun -and $rt.Config.tun.'route-exclude-address') {
            foreach ($item in @($rt.Config.tun.'route-exclude-address')) {
                $sItem = ([string]$item).Trim()
                if (-not [string]::IsNullOrWhiteSpace($sItem) -and $seen.Add($sItem)) {
                    [void]$mergedExcludes.Add($sItem)
                }
            }
        }
        foreach ($req in $script:DualNetRequiredExcludes) {
            if ($seen.Add($req)) {
                [void]$mergedExcludes.Add($req)
            }
        }

        $payloadObj = [ordered]@{
            tun = [ordered]@{
                enable = $true
                stack = 'mixed'
                'auto-route' = $true
                'strict-route' = $false
                'auto-detect-interface' = $true
                'dns-hijack' = @('any:53', 'tcp://any:53')
                'route-exclude-address' = $mergedExcludes.ToArray()
            }
        }
        $payload = $payloadObj | ConvertTo-Json -Depth 5 -Compress
        $resp = Invoke-MihomoPipe -Method 'PATCH' -Path '/configs' -ConfigYamlPath $ConfigYamlPath -BodyJson $payload -ExpectedServerPid $txPid
        if ($null -eq $resp -or ($resp.StatusCode -lt 200 -or $resp.StatusCode -ge 300)) {
            $code = if ($resp) { $resp.StatusCode } else { 'NO_PIPE' }
            throw "PATCH /configs (enable=true) failed: $code"
        }

        $verify = Get-MihomoTunRuntimeState -ConfigYamlPath $ConfigYamlPath -ExpectedServerPid $txPid
        if ($verify.Status -ne 'ConfirmedOn') {
            throw "Enable verification failed: runtime state=$($verify.Status) ($($verify.Reason))"
        }
        if (-not $verify.ExcludesOk) {
            throw "Enable verification failed: missing route-exclude-address entries: $($verify.MissingExcludes -join ', ')"
        }
        if (-not (Wait-MetaAdapterState -ExpectUp $true -TimeoutMs 5000)) {
            throw 'Enable verification failed: Meta tunnel adapter did not reach Up state within 5000ms.'
        }

        $dnsRes = Invoke-DualNetDnsFlush
        if ($dnsRes.Success) {
            Write-AutoTunLog 'TUN enabled cleanly (all Tailscale/LAN excludes verified) and DNS flushed'
        } else {
            Write-AutoTunLog ("TUN enabled cleanly but DNS flush failed (exit=$($dnsRes.ExitCode)): $($dnsRes.Output)")
        }
        return [pscustomobject]@{ TunApplied = $true; DnsFlushed = $dnsRes.Success; DnsError = $dnsRes.Output }
    } else {
        Sync-PersistentTunPreference -EnableTun $false
        $rt = $null
        for ($a = 0; $a -lt 3; $a++) {
            $rt = Get-MihomoTunRuntimeState -ConfigYamlPath $ConfigYamlPath
            if ($rt.Status -ne 'Unknown') { break }
            Start-Sleep -Milliseconds 800
        }

        if ($rt.Status -eq 'Unknown') {
            throw "Cannot confirm TUN disabled because Mihomo runtime state is Unknown: $($rt.Reason)"
        }

        if ($rt.Status -eq 'ConfirmedOn') {
            $txPid = $rt.ServerPid
            $payload = ([ordered]@{ tun = [ordered]@{ enable = $false } }) | ConvertTo-Json -Depth 4 -Compress
            $resp = Invoke-MihomoPipe -Method 'PATCH' -Path '/configs' -ConfigYamlPath $ConfigYamlPath -BodyJson $payload -ExpectedServerPid $txPid
            if ($null -eq $resp -or ($resp.StatusCode -lt 200 -or $resp.StatusCode -ge 300)) {
                $code = if ($resp) { $resp.StatusCode } else { 'NO_PIPE' }
                throw "PATCH /configs (enable=false) failed: $code"
            }

            $verify = Get-MihomoTunRuntimeState -ConfigYamlPath $ConfigYamlPath -ExpectedServerPid $txPid
            if ($verify.Status -eq 'Unknown') {
                $verify = Get-MihomoTunRuntimeState -ConfigYamlPath $ConfigYamlPath
            }
            if ($verify.Status -notin @('ConfirmedOff', 'ConfirmedAbsent')) {
                throw "Disable verification failed: expected ConfirmedOff or ConfirmedAbsent, got $($verify.Status) ($($verify.Reason))"
            }
        }

        if (-not (Wait-MetaAdapterState -ExpectUp $false -TimeoutMs 4000)) {
            throw 'Disable verification failed: Meta tunnel adapter remained Up or unreadable after disabling TUN.'
        }

        $dnsRes = Invoke-DualNetDnsFlush
        if ($dnsRes.Success) {
            Write-AutoTunLog "TUN disabled cleanly (runtime=$($rt.Status)) and DNS flushed"
        } else {
            Write-AutoTunLog ("TUN disabled cleanly but DNS flush failed (exit=$($dnsRes.ExitCode)): $($dnsRes.Output)")
        }
        return [pscustomobject]@{ TunApplied = $true; DnsFlushed = $dnsRes.Success; DnsError = $dnsRes.Output }
    }
}

$script:FailureIntent = Resolve-FailureIntentForMode -InvocationMode $Mode
$mutex = New-Object System.Threading.Mutex($false, 'Local\DualNetAutoTunMutex')
$acquired = $false
try {
    $waitTimer = [System.Diagnostics.Stopwatch]::StartNew()
    while ($waitTimer.ElapsedMilliseconds -lt 45000) {
        try {
            if ($mutex.WaitOne(500)) {
                $acquired = $true
                break
            }
        } catch [System.Threading.AbandonedMutexException] {
            $acquired = $true
            break
        }
    }

    if (-not $acquired) {
        $contentionIntent = Resolve-FailureIntentForMode -InvocationMode $Mode
        [void](Register-AutoTunFailure -Intent $contentionIntent -Reason 'Mutex contended past 45s budget')
        exit 2
    }

    # Remove legacy untyped flag file if present from older runs
    if (Test-Path -LiteralPath $LegacyPendingFlagFile) {
        Remove-Item -LiteralPath $LegacyPendingFlagFile -Force -ErrorAction SilentlyContinue
    }

    $drainConverged = $false
    for ($drainPass = 0; $drainPass -lt 3; $drainPass++) {
        $recSnap = Get-RecoverySnapshot
        $claimedGen = $recSnap.Generation
        $claimedIntent = $recSnap.PendingIntent

        $stateObj = Read-AutoTunState
        $stData = $stateObj.Data
        $curRecUtc = if ($stData -and $stData.LastReconcileUtc) { [string]$stData.LastReconcileUtc } else { '' }
        $curTransUtc = if ($stData -and $stData.LastTransitionUtc) { [string]$stData.LastTransitionUtc } else { '' }
        $persistedRecId = if ($stData -and $null -ne $stData.LastEventRecordId) { [long]$stData.LastEventRecordId } else { 0L }
        $knownName = if ($stData -and $stData.KnownProfileName) { [string]$stData.KnownProfileName } else { '' }
        $knownGuid = if ($stData -and $stData.KnownProfileGuid) { [string]$stData.KnownProfileGuid } else { '' }
        $pendingDns = ($stData -and [bool]$stData.PendingDnsFlush) -or ($claimedIntent -eq 'DnsOnly')

        # Capture high-water cursor explicitly distinguishing log error vs cleared vs valid advancement
        $hwRes = Get-NetworkProfileHighWaterId
        $disconnectCheck = [pscustomobject]@{ Bounced = $false; ExaminedUpToRecordId = $persistedRecId; Complete = $true; Error = '' }
        $profileAmbiguous = $false
        if (-not $hwRes.Success) {
            $disconnectCheck.Complete = $false
            $disconnectCheck.Error = "High-water query failed: $($hwRes.Error)"
            $nextCursor = $persistedRecId
        } else {
            $highWaterRecId = $hwRes.RecordId
            if ($persistedRecId -gt 0 -and $highWaterRecId -gt $persistedRecId) {
                $disconnectCheck = Test-NetworkProfileDisconnectInWindow -KnownGuid $knownGuid -KnownName $knownName -AfterRecordId $persistedRecId -UpToRecordId $highWaterRecId
                $nextCursor = [Math]::Max($persistedRecId, $disconnectCheck.ExaminedUpToRecordId)
            } elseif ($persistedRecId -gt 0 -and ($hwRes.Empty -or ($highWaterRecId -lt $persistedRecId))) {
                $nextCursor = $highWaterRecId
            } else {
                $nextCursor = $highWaterRecId
            }
        }
        $disconnectWindowHit = $disconnectCheck.Bounced

        if ($Mode -eq 'Retry') {
            $effectiveMode = if ($claimedIntent -ne 'None') { $claimedIntent } else { 'Event' }
        } else {
            $effectiveMode = $Mode
            if ((Get-IntentPriority -Intent $claimedIntent) -gt (Get-IntentPriority -Intent $effectiveMode)) {
                $effectiveMode = $claimedIntent
            }
        }
        if ($effectiveMode -eq 'DnsOnly' -and ($disconnectWindowHit -or (-not $disconnectCheck.Complete))) {
            Write-AutoTunLog 'Pending DnsOnly coincided with unprocessed disconnect window; dispatching via Event semantics'
            $effectiveMode = 'Event'
        }
        $script:FailureIntent = if ($effectiveMode -eq 'DnsOnly') { 'DnsOnly' } else { $effectiveMode }

        # Dedicated DNS-only path (never advances LastEventRecordId)
        if ($effectiveMode -eq 'DnsOnly') {
            $dnsOnly = Invoke-DualNetDnsFlush
            if (-not $dnsOnly.Success) {
                if ($stData) {
                    Write-AutoTunState -UsbState $stData.LastUsbState -Result 'Pending DNS flush failed' -TransitionUtc $curTransUtc -ReconcileUtc $curRecUtc -LastEventRecordId $persistedRecId -KnownProfileName $knownName -KnownProfileGuid $knownGuid -PendingDnsFlush $true
                }
                [void](Register-AutoTunFailure -Intent 'DnsOnly' -Reason $dnsOnly.Output)
                throw "Pending DNS flush failed: $($dnsOnly.Output)"
            }
            if ($stData) {
                Write-AutoTunState -UsbState $stData.LastUsbState -Result 'Pending DNS flush completed' -TransitionUtc $curTransUtc -ReconcileUtc $curRecUtc -LastEventRecordId $persistedRecId -KnownProfileName $knownName -KnownProfileGuid $knownGuid -PendingDnsFlush $false
            }
            $ack = Acknowledge-RecoveryGeneration -ClaimedGeneration $claimedGen
            Write-AutoTunLog 'Completed pending DnsOnly recovery without toggling TUN (event cursor preserved)'
            if ($ack.Cleared) { $drainConverged = $true; break }
            continue
        }

        $allowFastAbs = ($effectiveMode -eq 'Event' -and $disconnectWindowHit)
        $sample = Get-TetherState -SettlingSeconds 8 -RequiredUpStreak 2 -RequiredDownStreak 3 -AllowFastAbsent $allowFastAbs

        if ($sample.State -eq 'Unknown') {
            [void](Register-AutoTunFailure -Intent $effectiveMode -Reason $sample.Reason)
            throw "USB tether state Unknown ($($sample.Reason)); deferred safely"
        }

        if ($sample.State -eq 'Up') {
            $profRes = Resolve-SampledProfileIdentity -SampledName $sample.ProfileName -CurrentName $knownName -CurrentGuid $knownGuid
            $knownName = $profRes.Name
            $knownGuid = $profRes.Guid
            $profileAmbiguous = $profRes.Ambiguous
        } elseif ($sample.ProfileName) {
            $knownName = $sample.ProfileName
        }

        if ($effectiveMode -eq 'Watch') {
            $wakeSince = if (-not [string]::IsNullOrWhiteSpace($curRecUtc)) { $curRecUtc } else { $curTransUtc }
            $wokeRecently = Test-RecentWakeEvent -SinceUtc $wakeSince
            $usbDrifted = ($stateObj.Status -ne 'Valid') -or ($sample.State -ne $stData.LastUsbState)
            $downStatus = if ($sample.State -eq 'Down') { Get-DownStateStatus } else { $null }
            $downNeedsSync = ($null -ne $downStatus) -and ($downStatus.RuntimeNeedsWork -or $downStatus.PersistentNeedsRepair)

            if ($wokeRecently -or $usbDrifted -or $downNeedsSync) {
                Write-AutoTunLog "Watch promoted to Reconcile (wake=$wokeRecently, drift=$usbDrifted, downNeedsSync=$downNeedsSync)"
                $effectiveMode = 'Reconcile'
                $script:FailureIntent = 'Reconcile'
            } elseif ($disconnectWindowHit -or (-not $disconnectCheck.Complete)) {
                Write-AutoTunLog "Watch detected pending disconnect interval (hit=$disconnectWindowHit, complete=$($disconnectCheck.Complete)); dispatching Event semantics"
                $effectiveMode = 'Event'
                $script:FailureIntent = 'Event'
            } elseif ($claimedIntent -eq 'Event') {
                Write-AutoTunLog 'Watch has no independent wake/drift; dispatching pending Event intent directly'
                $effectiveMode = 'Event'
                $script:FailureIntent = 'Event'
            } elseif ($pendingDns) {
                $dnsOnly = Invoke-DualNetDnsFlush
                if (-not $dnsOnly.Success) {
                    Write-AutoTunState -UsbState $stData.LastUsbState -Result 'Pending DNS flush failed' -TransitionUtc $curTransUtc -ReconcileUtc $curRecUtc -LastEventRecordId $persistedRecId -KnownProfileName $knownName -KnownProfileGuid $knownGuid -PendingDnsFlush $true
                    [void](Register-AutoTunFailure -Intent 'DnsOnly' -Reason $dnsOnly.Output)
                    throw "Pending DNS flush failed: $($dnsOnly.Output)"
                }
                Write-AutoTunState -UsbState $stData.LastUsbState -Result 'Pending DNS flush completed' -TransitionUtc $curTransUtc -ReconcileUtc $curRecUtc -LastEventRecordId $persistedRecId -KnownProfileName $knownName -KnownProfileGuid $knownGuid -PendingDnsFlush $false
                $ack = Acknowledge-RecoveryGeneration -ClaimedGeneration $claimedGen
                Write-AutoTunLog 'Watch completed pending DNS flush without toggling TUN (event cursor preserved)'
                if ($ack.Cleared) { $drainConverged = $true; break }
                continue
            } else {
                if ($claimedIntent -in @('Watch', 'DnsOnly', 'None')) {
                    if ($nextCursor -ne $persistedRecId -and $stData) {
                        Write-AutoTunState -UsbState $stData.LastUsbState -Result 'Watch cursor advance' -TransitionUtc $curTransUtc -ReconcileUtc $curRecUtc -LastEventRecordId $nextCursor -KnownProfileName $knownName -KnownProfileGuid $knownGuid -PendingDnsFlush $false
                    }
                    $ack = Acknowledge-RecoveryGeneration -ClaimedGeneration $claimedGen
                    Write-AutoTunLog "Watch: no wake/drift/pending ($($stData.LastUsbState) -> $($sample.State)); skipped"
                    if ($ack.Cleared) { $drainConverged = $true; break }
                    continue
                }
                continue
            }
        }

        if ($effectiveMode -eq 'Event' -and $stateObj.Status -ne 'Valid') {
            if ($sample.State -eq 'Down') {
                $tunRes = Set-TunState -Enable $false
                $dnsFailed = (-not $tunRes.DnsFlushed)
                Write-AutoTunState -UsbState 'Down' -Result $(if ($dnsFailed) { 'Recovered missing/corrupt state on USB Down (DNS flush failed)' } else { 'Recovered missing/corrupt state on USB Down' }) -LastEventRecordId $nextCursor -KnownProfileName $knownName -KnownProfileGuid $knownGuid -PendingDnsFlush $dnsFailed
                if ($dnsFailed) {
                    [void](Register-AutoTunFailure -Intent 'DnsOnly' -Reason $tunRes.DnsError)
                    throw "Recovered missing/corrupt state on USB Down, but DNS flush failed: $($tunRes.DnsError)"
                }
            } else {
                Write-AutoTunLog "State $($stateObj.Status) on Event while USB Up; preserving current TUN runtime state"
                Write-AutoTunState -UsbState 'Up' -Result "Recovered $($stateObj.Status) state on USB Up without forcing TUN" -LastEventRecordId $nextCursor -KnownProfileName $knownName -KnownProfileGuid $knownGuid -PendingDnsFlush $false
            }
            if (-not $disconnectCheck.Complete) {
                [void](Register-AutoTunFailure -Intent 'Event' -Reason ("Event history scan incomplete during state recovery: " + $disconnectCheck.Error))
                throw "Event history scan incomplete during state recovery ($($disconnectCheck.Error)); cursor preserved at $nextCursor"
            }
            $ack = Acknowledge-RecoveryGeneration -ClaimedGeneration $claimedGen
            if ($ack.Cleared) { $drainConverged = $true; break }
            continue
        }

        $needWork = $false
        $forceTarget = $null

        if ($effectiveMode -eq 'Reconcile') {
            if ($sample.State -eq 'Up') {
                $rtCheck = Get-MihomoTunRuntimeState -ConfigYamlPath $ConfigYamlPath
                $vergeVal = if (Test-Path -LiteralPath $VergeYamlPath) { (Get-YamlTopLevelScalar -Path $VergeYamlPath -Key 'enable_tun_mode').Value } else { 'true' }
                $cfgVal = if (Test-Path -LiteralPath $ConfigYamlPath) { (Get-YamlMappingScalar -Path $ConfigYamlPath -ParentKey 'tun' -ChildKey 'enable').Value } else { 'true' }
                $metaUp = ((Get-MetaAdapterState).Status -eq 'Up')
                if ($rtCheck.Status -eq 'ConfirmedOn' -and $rtCheck.ExcludesOk -and $metaUp -and $vergeVal -eq 'true' -and $cfgVal -eq 'true' -and (-not $pendingDns)) {
                    $nowIso = (Get-Date).ToUniversalTime().ToString('o')
                    Write-AutoTunState -UsbState 'Up' -Result 'Reconciled Up (verified active)' -TransitionUtc $(if ($curTransUtc) { $curTransUtc } else { $nowIso }) -ReconcileUtc $nowIso -LastEventRecordId $nextCursor -KnownProfileName $knownName -KnownProfileGuid $knownGuid -PendingDnsFlush $false
                    if (-not $disconnectCheck.Complete) {
                        [void](Register-AutoTunFailure -Intent 'Event' -Reason ("Reconcile Up scan incomplete: " + $disconnectCheck.Error))
                        throw "Reconcile Up event history scan incomplete ($($disconnectCheck.Error)); cursor preserved at $nextCursor"
                    }
                    $ack = Acknowledge-RecoveryGeneration -ClaimedGeneration $claimedGen
                    Write-AutoTunLog 'Reconcile: USB Up, TUN/Meta/excludes/config already active and verified'
                    if ($ack.Cleared) { $drainConverged = $true; break }
                    continue
                }
                $needWork = $true
                $forceTarget = $true
            } else {
                $ds = Get-DownStateStatus
                if ($ds.RuntimeNeedsWork) {
                    $needWork = $true
                    $forceTarget = $false
                } else {
                    if ($ds.PersistentNeedsRepair) {
                        Write-AutoTunLog 'Reconcile: repairing persistent YAML TUN drift while USB Down'
                        Sync-PersistentTunPreference -EnableTun $false
                    }
                    if ($pendingDns) {
                        $dnsOnly = Invoke-DualNetDnsFlush
                        if (-not $dnsOnly.Success) {
                            Write-AutoTunState -UsbState 'Down' -Result 'Reconcile Down DNS flush failed' -TransitionUtc $(if ($curTransUtc) { $curTransUtc } else { (Get-Date).ToUniversalTime().ToString('o') }) -ReconcileUtc $curRecUtc -LastEventRecordId $persistedRecId -KnownProfileName $knownName -KnownProfileGuid $knownGuid -PendingDnsFlush $true
                            [void](Register-AutoTunFailure -Intent 'DnsOnly' -Reason $dnsOnly.Output)
                            throw "Reconcile Down DNS flush failed: $($dnsOnly.Output)"
                        }
                    }
                    $nowIso = (Get-Date).ToUniversalTime().ToString('o')
                    Write-AutoTunState -UsbState 'Down' -Result 'Reconciled Down (verified off)' -TransitionUtc $(if ($curTransUtc) { $curTransUtc } else { $nowIso }) -ReconcileUtc $nowIso -LastEventRecordId $nextCursor -KnownProfileName $knownName -KnownProfileGuid $knownGuid -PendingDnsFlush $false
                    if (-not $disconnectCheck.Complete) {
                        [void](Register-AutoTunFailure -Intent 'Event' -Reason ("Reconcile Down scan incomplete: " + $disconnectCheck.Error))
                        throw "Reconcile Down event history scan incomplete ($($disconnectCheck.Error)); cursor preserved at $nextCursor"
                    }
                    $ack = Acknowledge-RecoveryGeneration -ClaimedGeneration $claimedGen
                    Write-AutoTunLog "Reconcile: USB Down and TUN verified $($ds.Runtime.Status)"
                    if ($ack.Cleared) { $drainConverged = $true; break }
                    continue
                }
            }
        } else {
            # Normal valid-state Event path (edge-preserving!)
            $prevUsb = [string]$stData.LastUsbState
            if ($sample.State -ne $prevUsb) {
                Write-AutoTunLog "Edge transition detected ($prevUsb -> $($sample.State))"
                $needWork = $true
                $forceTarget = ($sample.State -eq 'Up')
            } elseif ($sample.State -eq 'Up') {
                if ($disconnectWindowHit) {
                    Write-AutoTunLog "Rapid tether disconnect/reconnect detected in cursor window ($persistedRecId..$nextCursor]; enabling TUN"
                    $needWork = $true
                    $forceTarget = $true
                }
            } else {
                # USB remained Down: repair both runtime/Meta drift and persistent-only YAML drift
                $ds = Get-DownStateStatus
                if ($ds.RuntimeNeedsWork) {
                    Write-AutoTunLog "Event while USB Down detected active/unknown TUN ($($ds.Runtime.Status)); enforcing TUN OFF"
                    $needWork = $true
                    $forceTarget = $false
                } elseif ($ds.PersistentNeedsRepair) {
                    Write-AutoTunLog 'Event while USB Down detected persistent YAML drift; syncing false without toggling runtime'
                    Sync-PersistentTunPreference -EnableTun $false
                }
            }

            if (-not $needWork) {
                if (-not $disconnectCheck.Complete) {
                    if ($nextCursor -gt $persistedRecId) {
                        Write-AutoTunState -UsbState $sample.State -Result 'Partial event scan' -TransitionUtc $curTransUtc -ReconcileUtc $curRecUtc -LastEventRecordId $nextCursor -KnownProfileName $knownName -KnownProfileGuid $knownGuid -PendingDnsFlush $pendingDns
                    }
                    [void](Register-AutoTunFailure -Intent 'Event' -Reason ("Incomplete disconnect history scan: " + $disconnectCheck.Error))
                    throw "Disconnect history scan incomplete ($($disconnectCheck.Error)); cursor stopped safely at $nextCursor"
                }

                if ($pendingDns) {
                    $dnsOnly = Invoke-DualNetDnsFlush
                    if (-not $dnsOnly.Success) {
                        Write-AutoTunState -UsbState $sample.State -Result 'Pending DNS flush failed' -TransitionUtc $curTransUtc -ReconcileUtc $curRecUtc -LastEventRecordId $nextCursor -KnownProfileName $knownName -KnownProfileGuid $knownGuid -PendingDnsFlush $true
                        [void](Register-AutoTunFailure -Intent 'DnsOnly' -Reason $dnsOnly.Output)
                        throw "Pending DNS flush failed: $($dnsOnly.Output)"
                    }
                }
                if ($pendingDns -or ($nextCursor -ne $persistedRecId) -or $stateObj.RecoveredFromBackup) {
                    Write-AutoTunState -UsbState $sample.State -Result 'No edge transition' -TransitionUtc $curTransUtc -ReconcileUtc $curRecUtc -LastEventRecordId $nextCursor -KnownProfileName $knownName -KnownProfileGuid $knownGuid -PendingDnsFlush $false
                }
                $ack = Acknowledge-RecoveryGeneration -ClaimedGeneration $claimedGen
                Write-AutoTunLog "No edge transition ($prevUsb -> $($sample.State)); skipped"
                if ($ack.Cleared) { $drainConverged = $true; break }
                continue
            }
        }

        # Apply transition / reconcile with mid-flight USB resample guard
        $targetUsb = if ($forceTarget) { 'Up' } else { 'Down' }
        $converged = $false
        $lastTunRes = $null
        for ($pass = 0; $pass -lt 3; $pass++) {
            if ($targetUsb -notin @('Up', 'Down')) { break }
            $wantEnable = ($targetUsb -eq 'Up')
            $lastTunRes = Set-TunState -Enable $wantEnable

            $resample = Get-TetherState -SettlingSeconds 2 -RequiredUpStreak 2 -RequiredDownStreak 2 -AllowFastAbsent $true
            if ($resample.State -notin @('Up', 'Down')) {
                Write-AutoTunLog "Post-transition resample returned $($resample.State); stopping convergence without additional TUN mutation"
                break
            }
            if ($resample.State -eq 'Up') {
                $profAfter = Resolve-SampledProfileIdentity -SampledName $resample.ProfileName -CurrentName $knownName -CurrentGuid $knownGuid
                $knownName = $profAfter.Name
                $knownGuid = $profAfter.Guid
                $profileAmbiguous = $profAfter.Ambiguous
            } elseif ($resample.ProfileName) {
                $knownName = $resample.ProfileName
            }

            if ($disconnectCheck.Complete -and $nextCursor -gt 0) {
                $hwAfterRes = Get-NetworkProfileHighWaterId
                if (-not $hwAfterRes.Success) {
                    $disconnectCheck = [pscustomobject]@{ Bounced = $false; ExaminedUpToRecordId = $nextCursor; Complete = $false; Error = "Post-transition high-water query failed: $($hwAfterRes.Error)" }
                } elseif ($hwAfterRes.RecordId -gt $nextCursor) {
                    $postScan = Test-NetworkProfileDisconnectInWindow -KnownGuid $knownGuid -KnownName $knownName -AfterRecordId $nextCursor -UpToRecordId $hwAfterRes.RecordId -NameAmbiguous $profileAmbiguous
                    if ($postScan.ExaminedUpToRecordId -gt $nextCursor) {
                        $nextCursor = $postScan.ExaminedUpToRecordId
                    }
                    if (-not $postScan.Complete) {
                        $disconnectCheck = $postScan
                    } elseif ($postScan.Bounced -and $pass -lt 2) {
                        Write-AutoTunLog "Disconnect occurred during transition/resample ($($resample.State)); running extra convergence pass"
                        $targetUsb = $resample.State
                        continue
                    }
                }
            }

            if ($resample.State -eq $targetUsb) {
                $converged = $true
                break
            }
            Write-AutoTunLog "USB state changed mid-flight ($targetUsb -> $($resample.State)); re-converging"
            $targetUsb = $resample.State
        }

        if (-not $converged) {
            [void](Register-AutoTunFailure -Intent $effectiveMode -Reason 'Mid-flight USB convergence incomplete')
            throw 'USB state failed to converge cleanly after 3 passes; deferred via bounded recovery.'
        }

        $nowIso = (Get-Date).ToUniversalTime().ToString('o')
        $recIso = if ($effectiveMode -eq 'Reconcile') { $nowIso } else { $curRecUtc }
        $dnsFailed = ($null -ne $lastTunRes -and (-not $lastTunRes.DnsFlushed))
        $scanIncomplete = (-not $disconnectCheck.Complete)
        $resMsg = if ($effectiveMode -eq 'Reconcile') { "Reconciled $targetUsb" } else { "Transitioned -> $targetUsb" }
        Write-AutoTunState -UsbState $targetUsb -Result $resMsg -TransitionUtc $nowIso -ReconcileUtc $recIso -LastEventRecordId $nextCursor -KnownProfileName $knownName -KnownProfileGuid $knownGuid -PendingDnsFlush $dnsFailed

        if ($dnsFailed) {
            [void](Register-AutoTunFailure -Intent 'DnsOnly' -Reason $lastTunRes.DnsError)
            throw "TUN switched to $targetUsb, but DNS flush failed: $($lastTunRes.DnsError)"
        }
        if ($scanIncomplete) {
            [void](Register-AutoTunFailure -Intent 'Event' -Reason ("Post-transition event scan incomplete: " + $disconnectCheck.Error))
            throw "Post-transition disconnect scan incomplete ($($disconnectCheck.Error)); cursor preserved at $nextCursor"
        }

        $ack = Acknowledge-RecoveryGeneration -ClaimedGeneration $claimedGen
        if ($ack.Cleared) { $drainConverged = $true; break }
    }

    if (-not $drainConverged) {
        [void](Register-AutoTunFailure -Intent $script:FailureIntent -Reason 'Drain pass limit (3) exhausted before generation acknowledgement')
        throw 'Controller exhausted 3 drain passes with newer concurrent pending intents.'
    }
} catch {
    $msg = $_.Exception.Message
    Write-AutoTunLog ("ERROR: " + $msg)
    if (-not $script:ScheduledRetryThisRun) {
        try {
            [void](Register-AutoTunFailure -Intent $script:FailureIntent -Reason $msg)
        } catch {}
    }
    throw
} finally {
    if ($acquired) {
        try { $mutex.ReleaseMutex() } catch {}
    }
    $mutex.Dispose()
}
