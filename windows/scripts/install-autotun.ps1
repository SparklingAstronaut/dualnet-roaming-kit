[CmdletBinding()]
param(
    [string]$InstallDir = (Join-Path $env:USERPROFILE 'dualnet-backup'),
    [switch]$SkipInitialReconcile
)

$ErrorActionPreference = 'Stop'

$sourceDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not (Test-Path -LiteralPath $InstallDir)) {
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
}

$resolvedSource = [System.IO.Path]::GetFullPath($sourceDir).TrimEnd('\')
$resolvedInstall = [System.IO.Path]::GetFullPath($InstallDir).TrimEnd('\')

$requiredCore = @('DualNet-Common.ps1', 'DualNet-AutoTun.ps1', 'run-autotun-hidden.vbs')
foreach ($file in $requiredCore) {
    $srcPath = Join-Path $sourceDir $file
    if (-not (Test-Path -LiteralPath $srcPath)) {
        throw "Missing required core script in source directory: $srcPath"
    }
}

$kitScripts = @(
    'DualNet-Common.ps1',
    'DualNet-AutoTun.ps1',
    'run-autotun-hidden.vbs',
    'admin-stage2-prep.ps1',
    'admin-stage3-commit.ps1',
    'admin-rollback.ps1',
    'user-rollback.ps1',
    'install-autotun.ps1'
)

if ($resolvedSource -ine $resolvedInstall) {
    foreach ($file in $kitScripts) {
        $srcPath = Join-Path $sourceDir $file
        if (Test-Path -LiteralPath $srcPath) {
            $dstPath = Join-Path $InstallDir $file
            Copy-Item -LiteralPath $srcPath -Destination $dstPath -Force -ErrorAction Stop
            Unblock-File -LiteralPath $dstPath -ErrorAction SilentlyContinue
        }
    }
}

$commonPath = Join-Path $InstallDir 'DualNet-Common.ps1'
$autoTunPath = Join-Path $InstallDir 'DualNet-AutoTun.ps1'
$vbsPath = Join-Path $InstallDir 'run-autotun-hidden.vbs'
. $commonPath

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$cvDir = Join-Path $env:APPDATA 'io.github.clash-verge-rev.clash-verge-rev'
$vergePath = Join-Path $cvDir 'verge.yaml'
$snapPath = Join-Path $InstallDir 'autotun-install-snapshot.json'

# Capture pre-Auto-TUN Verge settings once so user-rollback.ps1 can restore exact originals
if (-not (Test-Path -LiteralPath $snapPath)) {
    $vergeExists = Test-Path -LiteralPath $vergePath
    $preSettings = [ordered]@{}
    foreach ($prefKey in @('enable_silent_start', 'enable_auto_launch')) {
        if ($vergeExists) {
            $sc = Get-YamlTopLevelScalar -Path $vergePath -Key $prefKey
            if ($sc.Exists) {
                $typedVal = if ($sc.Value -eq 'true') { $true } elseif ($sc.Value -eq 'false') { $false } else { [string]$sc.Value }
                $preSettings[$prefKey] = [ordered]@{ Exists = $true; Value = $typedVal }
            } else {
                $preSettings[$prefKey] = [ordered]@{ Exists = $false; Value = $null }
            }
        } else {
            $preSettings[$prefKey] = [ordered]@{ Exists = $false; Value = $null }
        }
    }
    $snapObj = [ordered]@{
        CreatedUtc         = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        VergeYamlExisted   = $vergeExists
        PreAutoTunSettings = $preSettings
    }
    $snapJson = ConvertTo-Json -InputObject $snapObj -Depth 6
    Write-DualNetFileAtomic -Path $snapPath -Content ($snapJson + "`r`n") -Encoding $utf8NoBom -KeepBackup $false
    Write-Output "Saved Auto-TUN install baseline snapshot: $snapPath"
}

if (Test-Path -LiteralPath $vergePath) {
    $rSilent = Set-YamlTopLevelScalar -Path $vergePath -Key 'enable_silent_start' -FormattedValue 'true' -EnsurePresent
    $rLaunch = Set-YamlTopLevelScalar -Path $vergePath -Key 'enable_auto_launch' -FormattedValue 'true' -EnsurePresent
    if ($rSilent.Value -ne 'true' -or $rLaunch.Value -ne 'true') {
        throw 'Failed setting enable_silent_start / enable_auto_launch in verge.yaml.'
    }
    Write-Output 'Updated Clash Verge verge.yaml: enable_silent_start=true, enable_auto_launch=true'
} else {
    Write-Warning "Clash Verge verge.yaml not found at $vergePath; scheduled tasks will still be registered."
}

$currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$principal = New-ScheduledTaskPrincipal -UserId $currentUser -LogonType Interactive -RunLevel Limited

# Task 1: NetworkProfile connect/disconnect event trigger -> -Mode Event
$eventSub = '<QueryList><Query Id="0" Path="Microsoft-Windows-NetworkProfile/Operational"><Select Path="Microsoft-Windows-NetworkProfile/Operational">*[System[(EventID=10000 or EventID=10001)]] and *[EventData[Data[@Name="Name"]!="Meta"]]</Select></Query></QueryList>'
$eventTrigger = New-CimInstance -ClientOnly -Namespace 'Root/Microsoft/Windows/TaskScheduler' -ClassName 'MSFT_TaskEventTrigger' -Property @{
    Enabled      = $true
    Subscription = $eventSub
}
$eventAction = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument "//B `"$vbsPath`" -Mode Event"
$eventSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 2) -MultipleInstances Queue
$null = Register-ScheduledTask -TaskName 'DualNet-AutoTun-Event' -Description 'DualNet event-triggered TUN toggle on iPhone USB connect/disconnect' -Action $eventAction -Trigger $eventTrigger -Settings $eventSettings -Principal $principal -Force

# Task 2: Logon + S3 Wake / Modern Standby resume -> -Mode Reconcile
$logonTrigger = New-ScheduledTaskTrigger -AtLogOn -User $currentUser
$logonTrigger.Delay = 'PT5S'
$wakeSub = '<QueryList><Query Id="0" Path="System"><Select Path="System">*[System[(Provider[@Name="Microsoft-Windows-Power-Troubleshooter"] and EventID=1) or (Provider[@Name="Microsoft-Windows-Kernel-Power"] and (EventID=107 or EventID=507))]]</Select></Query></QueryList>'
$wakeTrigger = New-CimInstance -ClientOnly -Namespace 'Root/Microsoft/Windows/TaskScheduler' -ClassName 'MSFT_TaskEventTrigger' -Property @{
    Enabled      = $true
    Delay        = 'PT5S'
    Subscription = $wakeSub
}
$reconcileAction = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument "//B `"$vbsPath`" -Mode Reconcile"
$reconcileSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 2) -MultipleInstances Queue
$null = Register-ScheduledTask -TaskName 'DualNet-AutoTun-Reconcile' -Description 'DualNet logon, S3 wake, and Modern Standby 507 TUN reconciliation' -Action $reconcileAction -Trigger @($logonTrigger, $wakeTrigger) -Settings $reconcileSettings -Principal $principal -Force

# Task 3: Session unlock drift check -> -Mode Watch
$watchTrigger = New-CimInstance -ClientOnly -Namespace 'Root/Microsoft/Windows/TaskScheduler' -ClassName 'MSFT_TaskSessionStateChangeTrigger' -Property @{
    Enabled     = $true
    Delay       = 'PT2S'
    StateChange = [uint32]8
    UserId      = $currentUser
}
$watchAction = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument "//B `"$vbsPath`" -Mode Watch"
$watchSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 2) -MultipleInstances Queue
$null = Register-ScheduledTask -TaskName 'DualNet-AutoTun-Watch' -Description 'DualNet session-unlock missed-wake and drift watch' -Action $watchAction -Trigger $watchTrigger -Settings $watchSettings -Principal $principal -Force

Write-Output 'Registered scheduled tasks: DualNet-AutoTun-Event, DualNet-AutoTun-Reconcile, DualNet-AutoTun-Watch'

if (-not $SkipInitialReconcile) {
    Write-Output 'Running initial DualNet-AutoTun reconcile...'
    & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $autoTunPath -Mode Reconcile
    if ($LASTEXITCODE -ne 0) {
        throw "Initial DualNet-AutoTun reconcile failed with exit code $LASTEXITCODE. See $(Join-Path $InstallDir 'autotun.log')."
    }
}

Write-Output "INSTALL_AUTOTUN_OK ($InstallDir)"
