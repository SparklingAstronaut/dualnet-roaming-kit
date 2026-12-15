param(
    [string]$BackupDir = (Join-Path $env:USERPROFILE 'dualnet-backup')
)

$ErrorActionPreference = 'Stop'
$bk = $BackupDir

function Test-InetSnapshotSchema {
    param([Parameter(Mandatory = $true)]$Obj)
    if ($null -eq $Obj -or -not ($Obj -is [System.Management.Automation.PSCustomObject])) {
        throw 'stage0-inet.json root must be a JSON object.'
    }
    $props = @($Obj.PSObject.Properties.Name)
    foreach ($key in @('ProxyEnable','ProxyServer','ProxyOverride','AutoConfigURL')) {
        if ($props -notcontains $key) {
            throw "stage0-inet.json missing required property '$key'."
        }
        $rec = $Obj.$key
        if ($null -eq $rec -or -not ($rec -is [System.Management.Automation.PSCustomObject])) {
            throw "stage0-inet.json.$key must be an object."
        }
        $subProps = @($rec.PSObject.Properties.Name)
        if (($subProps -notcontains 'Exists') -or ($subProps -notcontains 'Value')) {
            throw "stage0-inet.json.$key must contain Exists and Value properties."
        }
        if (-not ($rec.Exists -is [bool])) {
            throw "stage0-inet.json.$key.Exists must be Boolean."
        }
        if ($rec.Exists) {
            if ($key -eq 'ProxyEnable') {
                if (-not ($rec.Value -is [int] -or $rec.Value -is [long]) -or ($rec.Value -ne 0 -and $rec.Value -ne 1)) {
                    throw 'stage0-inet.json.ProxyEnable.Value must be integer 0 or 1.'
                }
            } elseif (-not ($rec.Value -is [string])) {
                throw "stage0-inet.json.$key.Value must be a string when Exists is true."
            }
        } elseif ($null -ne $rec.Value) {
            throw "stage0-inet.json.$key.Value must be null when Exists is false."
        }
    }
}

function Test-DevSnapshotSchema {
    param([Parameter(Mandatory = $true)]$Obj)
    if ($null -eq $Obj -or -not ($Obj -is [System.Management.Automation.PSCustomObject])) {
        throw 'stage0-dev.json root must be a JSON object.'
    }
    $props = @($Obj.PSObject.Properties.Name)
    foreach ($reqKey in @('PipConfigList','ProfileExisted','HF_ENDPOINT_User','ProfilePath','ExecutionPolicyCurrentUser')) {
        if ($props -notcontains $reqKey) {
            throw "stage0-dev.json missing required property '$reqKey'."
        }
    }
    if (-not ($Obj.PipConfigList -is [string])) { throw 'stage0-dev.json.PipConfigList must be a string.' }
    if (-not ($Obj.ProfileExisted -is [bool])) { throw 'stage0-dev.json.ProfileExisted must be Boolean.' }
    if (($null -ne $Obj.HF_ENDPOINT_User) -and -not ($Obj.HF_ENDPOINT_User -is [string])) {
        throw 'stage0-dev.json.HF_ENDPOINT_User must be null or string.'
    }
    if ($null -eq $Obj.ProfilePath -or -not ($Obj.ProfilePath -is [System.Management.Automation.PSCustomObject]) -or
        (@($Obj.ProfilePath.PSObject.Properties.Name) -notcontains 'value') -or
        -not ($Obj.ProfilePath.value -is [string]) -or [string]::IsNullOrWhiteSpace($Obj.ProfilePath.value)) {
        throw 'stage0-dev.json.ProfilePath.value must be a non-empty string.'
    }
    if (-not ($Obj.ExecutionPolicyCurrentUser -is [string]) -or
        (@('Undefined','Restricted','AllSigned','RemoteSigned','Unrestricted','Bypass') -notcontains $Obj.ExecutionPolicyCurrentUser)) {
        throw 'stage0-dev.json.ExecutionPolicyCurrentUser is invalid.'
    }
}

function Remove-DualNetPipSetting {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][AllowEmptyCollection()][string[]]$Lines,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$PriorPipConfigList
    )
    if (-not [string]::IsNullOrWhiteSpace($PriorPipConfigList)) {
        return [PSCustomObject]@{ Changed = $false; DeleteFile = $false; Lines = $Lines }
    }
    $targetUrl = 'https://pypi.tuna.tsinghua.edu.cn/simple'
    $currentSection = ''
    $kept = [System.Collections.Generic.List[string]]::new()
    $removedGlobalMirror = $false
    foreach ($ln in $Lines) {
        if ($ln -match '^\s*\[([^\]]+)\]\s*$') {
            $currentSection = $matches[1].Trim()
            $kept.Add($ln)
            continue
        }
        if ($currentSection -ieq 'global' -and $ln -match ('^\s*index-url\s*=\s*' + [regex]::Escape($targetUrl) + '\s*$')) {
            $removedGlobalMirror = $true
            continue
        }
        $kept.Add($ln)
    }
    if (-not $removedGlobalMirror) {
        return [PSCustomObject]@{ Changed = $false; DeleteFile = $false; Lines = $Lines }
    }
    $finalLines = [System.Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $kept.Count; $i++) {
        if ($kept[$i] -match '^\s*\[global\]\s*$') {
            $hasSetting = $false
            for ($j = $i + 1; $j -lt $kept.Count; $j++) {
                if ($kept[$j] -match '^\s*\[[^\]]+\]\s*$') { break }
                if (-not [string]::IsNullOrWhiteSpace($kept[$j]) -and $kept[$j] -notmatch '^\s*[;#]') {
                    $hasSetting = $true; break
                }
            }
            if (-not $hasSetting) { continue }
        }
        $finalLines.Add($kept[$i])
    }
    $hasNonBlank = @($finalLines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count -gt 0
    return [PSCustomObject]@{
        Changed    = $true
        DeleteFile = (-not $hasNonBlank)
        Lines      = $finalLines.ToArray()
    }
}

# 1. Resolve shared helper & validate optional snapshot schemas BEFORE -PreflightOnly or UAC
$scriptFallbackDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$commonPath = Join-Path $bk 'DualNet-Common.ps1'
if (-not (Test-Path -LiteralPath $commonPath)) {
    $commonPath = Join-Path $scriptFallbackDir 'DualNet-Common.ps1'
}
if (-not (Test-Path -LiteralPath $commonPath)) {
    throw "Missing required helper script: $commonPath"
}
. $commonPath

$inetSnapPath = Join-Path $bk 'stage0-inet.json'
$inetSnap = $null
if (Test-Path -LiteralPath $inetSnapPath) {
    $inetSnap = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($inetSnapPath, [System.Text.Encoding]::UTF8))
    Test-InetSnapshotSchema -Obj $inetSnap
}

$devSnapPath = Join-Path $bk 'stage0-dev.json'
$devSnap = $null
if (Test-Path -LiteralPath $devSnapPath) {
    $devSnap = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($devSnapPath, [System.Text.Encoding]::UTF8))
    Test-DevSnapshotSchema -Obj $devSnap
}

$chromeBefore = Join-Path $bk 'chrome-local-state.before.json'
$chromeLive = Join-Path $env:LOCALAPPDATA 'Google\Chrome\User Data\Local State'
$restoreChrome = (Test-Path -LiteralPath $chromeBefore) -and (Test-Path -LiteralPath $chromeLive)
if ($restoreChrome) {
    if ((Get-Process -Name 'chrome' -ErrorAction SilentlyContinue | Measure-Object).Count -gt 0) {
        throw 'Please close Google Chrome completely before running user-rollback.ps1.'
    }
    $nodeCmd = Get-Command node -ErrorAction SilentlyContinue
    if (-not $nodeCmd) { throw 'Node.js executable is required to restore Chrome Local State safely.' }
    & node -e "const fs=require('fs'); JSON.parse(fs.readFileSync(process.argv[1],'utf8')); JSON.parse(fs.readFileSync(process.argv[2],'utf8'));" $chromeBefore $chromeLive
    if ($LASTEXITCODE -ne 0) { throw 'Chrome Local State JSON validation failed before rollback.' }
}

$stage0AdaptersPath = Join-Path $bk 'stage0-adapters.json'
$adminScript = Join-Path $bk 'admin-rollback.ps1'
if (-not (Test-Path -LiteralPath $adminScript)) {
    $adminScript = Join-Path $scriptFallbackDir 'admin-rollback.ps1'
}
$runAdminRollback = Test-Path -LiteralPath $stage0AdaptersPath
if ($runAdminRollback) {
    if (-not (Test-Path -LiteralPath $adminScript)) {
        throw "Found $stage0AdaptersPath but missing admin-rollback.ps1."
    }

    # 2. Non-mutating preflight check BEFORE requesting UAC or altering user settings
    $preOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $adminScript -BackupDir $bk -PreflightOnly 2>&1
    if ($LASTEXITCODE -ne 0 -or -not (($preOut -join "`n") -match 'PREFLIGHT_OK')) {
        throw "Preflight failed before user-space mutation: $($preOut -join ' ')"
    }

    # 3. Elevated admin rollback FIRST so declined UAC / admin errors abort with ZERO user-file mutations
    $proc = Start-Process powershell.exe -Verb RunAs -Wait -PassThru -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File',$adminScript,'-BackupDir',$bk
    if ($proc.ExitCode -ne 0) {
        throw "Elevated rollback aborted or failed (exit $($proc.ExitCode)); user settings left untouched. Check $bk\admin-rollback.log."
    }
    $adminLog = Join-Path $bk 'admin-rollback.log'
    if (-not (Test-Path $adminLog) -or -not (Select-String -Path $adminLog -Pattern '^ROLLBACK_OK$' -Quiet)) {
        throw "admin-rollback.ps1 did not record ROLLBACK_OK in $adminLog; user settings left untouched."
    }
}

function Split-WindowsCommandLine {
    param([AllowEmptyString()][string]$CommandLine)
    $argsOut = New-Object System.Collections.Generic.List[string]
    if ([string]::IsNullOrWhiteSpace($CommandLine)) {
        return ,$argsOut.ToArray()
    }
    $len = $CommandLine.Length
    $i = 0
    while ($i -lt $len) {
        while ($i -lt $len -and ($CommandLine[$i] -eq ' ' -or $CommandLine[$i] -eq "`t")) { $i++ }
        if ($i -ge $len) { break }
        $sb = New-Object System.Text.StringBuilder
        $inQuotes = $false
        while ($i -lt $len) {
            $c = $CommandLine[$i]
            if (-not $inQuotes -and ($c -eq ' ' -or $c -eq "`t")) { break }
            if ($c -eq '\') {
                $bsCount = 0
                while ($i -lt $len -and $CommandLine[$i] -eq '\') { $bsCount++; $i++ }
                if ($i -lt $len -and $CommandLine[$i] -eq '"') {
                    for ($k = 0; $k -lt [int]($bsCount / 2); $k++) { [void]$sb.Append('\') }
                    if (($bsCount % 2) -eq 1) {
                        [void]$sb.Append('"')
                        $i++
                    } else {
                        $inQuotes = -not $inQuotes
                        $i++
                    }
                } else {
                    for ($k = 0; $k -lt $bsCount; $k++) { [void]$sb.Append('\') }
                }
                continue
            }
            if ($c -eq '"') {
                if ($inQuotes -and ($i + 1) -lt $len -and $CommandLine[$i + 1] -eq '"') {
                    [void]$sb.Append('"')
                    $i += 2
                } else {
                    $inQuotes = -not $inQuotes
                    $i++
                }
                continue
            }
            [void]$sb.Append($c)
            $i++
        }
        [void]$argsOut.Add($sb.ToString())
    }
    return ,$argsOut.ToArray()
}

function Test-IsAutoTunWorkerCommandLine {
    param(
        [AllowEmptyString()][string]$ProcessName,
        [AllowEmptyString()][string]$CommandLine,
        [Parameter(Mandatory = $true)][string]$BackupDir
    )
    if ([string]::IsNullOrWhiteSpace($ProcessName) -or [string]::IsNullOrWhiteSpace($CommandLine)) {
        return $false
    }
    $targetPs1 = [System.IO.Path]::GetFullPath((Join-Path $BackupDir 'DualNet-AutoTun.ps1'))
    $targetVbs = [System.IO.Path]::GetFullPath((Join-Path $BackupDir 'run-autotun-hidden.vbs'))
    $argv = Split-WindowsCommandLine -CommandLine $CommandLine
    if ($argv.Count -lt 2) { return $false }

    if ($ProcessName -ieq 'powershell.exe' -or $ProcessName -ieq 'pwsh.exe') {
        for ($i = 1; $i -lt $argv.Count; $i++) {
            $tok = $argv[$i]
            if ($tok -match '^[-/](NoLogo|nol|NoExit|noe|NoProfile|nop|NonInteractive|noni|Sta|Mta)$') {
                continue
            }
            if ($tok -match '^[-/](ExecutionPolicy|ep|WindowStyle|w|InputFormat|if|OutputFormat|of|Version|v|WorkingDirectory|wd|ConfigurationName|PSConsoleFile|CustomPipeName|SettingsFile)$') {
                $i++
                continue
            }
            if ($tok -match '^[-/](Command|c|EncodedCommand|e|ec|EncodedArguments|ea|Help|\?)$') {
                return $false
            }
            if ($tok -match '^[-/](File|f)$') {
                if (($i + 1) -ge $argv.Count) { return $false }
                try {
                    return ([System.IO.Path]::GetFullPath($argv[$i + 1]) -ieq $targetPs1)
                } catch {
                    return $false
                }
            }
            if ($tok.StartsWith('-') -or $tok.StartsWith('/')) {
                return $false
            }
            try {
                return ([System.IO.Path]::GetFullPath($tok) -ieq $targetPs1)
            } catch {
                return $false
            }
        }
        return $false
    }

    if ($ProcessName -ieq 'wscript.exe') {
        for ($i = 1; $i -lt $argv.Count; $i++) {
            $tok = $argv[$i]
            if ($tok.StartsWith('/') -or $tok.StartsWith('-')) { continue }
            try {
                return ([System.IO.Path]::GetFullPath($tok) -ieq $targetVbs)
            } catch {
                return $false
            }
        }
        return $false
    }
    return $false
}

function Confirm-MihomoAndMetaStopped {
    param(
        [Parameter(Mandatory = $true)][string]$CfgPath,
        [int]$WaitSeconds = 6,
        [switch]$AllowDisablePatch
    )
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    $rt = $null
    while ($true) {
        $rt = Get-MihomoTunRuntimeState -ConfigYamlPath $CfgPath
        if ($AllowDisablePatch -and $rt.Status -eq 'ConfirmedOn' -and $rt.ServerPid -gt 0) {
            $offResp = Invoke-MihomoPipe -Method 'PATCH' -Path '/configs' -ConfigYamlPath $CfgPath -BodyJson '{"tun":{"enable":false}}' -ExpectedServerPid $rt.ServerPid
            if ($null -eq $offResp -or ($offResp.StatusCode -lt 200 -or $offResp.StatusCode -ge 300)) {
                $code = if ($offResp) { $offResp.StatusCode } else { 'NO_PIPE' }
                throw "Failed disabling live Mihomo TUN before rollback: $code"
            }
            $rt = Get-MihomoTunRuntimeState -ConfigYamlPath $CfgPath
        }
        if ($rt.Status -in @('ConfirmedOff', 'ConfirmedAbsent')) {
            break
        }
        if ((Get-Date) -ge $deadline) {
            throw "Authoritative Mihomo TUN verification failed during rollback: status=$($rt.Status) ($($rt.Reason))"
        }
        Start-Sleep -Milliseconds 400
    }

    $metaDeadline = (Get-Date).AddSeconds(4)
    while ($true) {
        $mState = Get-MetaAdapterState
        if ($mState.Status -in @('Absent', 'Down')) {
            return $rt
        }
        if ((Get-Date) -ge $metaDeadline) {
            throw "Authoritative Meta adapter verification failed during rollback: status=$($mState.Status) ($($mState.Reason))"
        }
        Start-Sleep -Milliseconds 300
    }
}

# 4a. Quiesce Auto-TUN tasks, stop active workers (ancestry/user/exact-path scoped), acquire mutex, and stop live TUN/Clash Verge
$cvDir = Join-Path $env:APPDATA 'io.github.clash-verge-rev.clash-verge-rev'
$vergePath = Join-Path $cvDir 'verge.yaml'
$cfgPath = Join-Path $cvDir 'config.yaml'
$autoTunTasks = @('DualNet-AutoTun-Event', 'DualNet-AutoTun-Reconcile', 'DualNet-AutoTun-Watch', 'DualNet-AutoTun-Retry')

foreach ($tName in $autoTunTasks) {
    $tObj = Get-ScheduledTask -TaskName $tName -ErrorAction SilentlyContinue
    if ($null -ne $tObj) {
        Disable-ScheduledTask -TaskName $tName -ErrorAction SilentlyContinue | Out-Null
        Stop-ScheduledTask -TaskName $tName -ErrorAction SilentlyContinue | Out-Null
        $wDeadline = (Get-Date).AddSeconds(5)
        while ((Get-Date) -lt $wDeadline) {
            $curTask = Get-ScheduledTask -TaskName $tName -ErrorAction SilentlyContinue
            if ($null -eq $curTask -or $curTask.State -ne 'Running') { break }
            Start-Sleep -Milliseconds 250
        }
        Unregister-ScheduledTask -TaskName $tName -Confirm:$false -ErrorAction Stop
        if ($null -ne (Get-ScheduledTask -TaskName $tName -ErrorAction SilentlyContinue)) {
            throw "Failed verifying removal of scheduled task '$tName'."
        }
    }
}

$allProcs = @(Get-CimInstance Win32_Process -ErrorAction Stop)
$procById = @{}
foreach ($pr in $allProcs) {
    $procById[[int]$pr.ProcessId] = $pr
}
$ancestryPids = New-Object 'System.Collections.Generic.HashSet[int]'
$walkPid = $PID
for ($step = 0; $step -lt 32 -and $walkPid -gt 0; $step++) {
    if (-not $ancestryPids.Add($walkPid)) { break }
    if ($procById.ContainsKey($walkPid)) {
        $walkPid = [int]$procById[$walkPid].ParentProcessId
    } else {
        break
    }
}
$curSessionId = (Get-Process -Id $PID).SessionId
$curUserSid = ([System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value)

$strayWorkers = @()
foreach ($pr in $allProcs) {
    $wpid = [int]$pr.ProcessId
    if ($ancestryPids.Contains($wpid)) { continue }
    if ([int]$pr.SessionId -ne $curSessionId) { continue }
    if (-not (Test-IsAutoTunWorkerCommandLine -ProcessName $pr.Name -CommandLine $pr.CommandLine -BackupDir $bk)) { continue }
    try {
        $sidRes = Invoke-CimMethod -InputObject $pr -MethodName 'GetOwnerSid' -ErrorAction Stop
        if ($sidRes.ReturnValue -ne 0 -or $sidRes.Sid -ne $curUserSid) { continue }
    } catch {
        continue
    }
    $strayWorkers += $wpid
}
foreach ($wpid in $strayWorkers) {
    try { Stop-Process -Id $wpid -Force -ErrorAction SilentlyContinue } catch {}
}
if ($strayWorkers.Count -gt 0) {
    $stopDeadline = (Get-Date).AddSeconds(5)
    while ((Get-Date) -lt $stopDeadline) {
        $alive = @($strayWorkers | Where-Object { $null -ne (Get-Process -Id $_ -ErrorAction SilentlyContinue) })
        if ($alive.Count -eq 0) { break }
        Start-Sleep -Milliseconds 250
    }
    $stillAlive = @($strayWorkers | Where-Object { $null -ne (Get-Process -Id $_ -ErrorAction SilentlyContinue) })
    if ($stillAlive.Count -gt 0) {
        throw "Auto-TUN worker PIDs refused to exit before rollback: $($stillAlive -join ', ')"
    }
}

$rbMutex = New-Object System.Threading.Mutex($false, 'Local\DualNetAutoTunMutex')
$rbMutexAcquired = $false
try {
    $mDeadline = (Get-Date).AddSeconds(20)
    while ((Get-Date) -lt $mDeadline) {
        try {
            if ($rbMutex.WaitOne(500)) {
                $rbMutexAcquired = $true
                break
            }
        } catch [System.Threading.AbandonedMutexException] {
            $rbMutexAcquired = $true
            break
        }
    }
    if (-not $rbMutexAcquired) {
        throw 'Timed out waiting for Local\DualNetAutoTunMutex during user rollback.'
    }

# Disable and verify live Mihomo TUN BEFORE stopping GUI or editing YAML
[void](Confirm-MihomoAndMetaStopped -CfgPath $cfgPath -WaitSeconds 6 -AllowDisablePatch)

$cvProcs = @(Get-Process -Name 'clash-verge' -ErrorAction SilentlyContinue)
foreach ($cvProc in $cvProcs) {
    try {
        [void]$cvProc.CloseMainWindow()
        if (-not $cvProc.WaitForExit(3000)) {
            Stop-Process -Id $cvProc.Id -Force -ErrorAction Stop
            $cvProc.WaitForExit(3000) | Out-Null
        }
    } catch {
        Stop-Process -Id $cvProc.Id -Force -ErrorAction SilentlyContinue
    }
}

# Re-verify authoritative ConfirmedOff/ConfirmedAbsent & Meta Absent/Down AFTER GUI shutdown
[void](Confirm-MihomoAndMetaStopped -CfgPath $cfgPath -WaitSeconds 6)

# 4b. Save timestamped recovery copies of user files, WinINET registry, Auto-TUN state, and HF_ENDPOINT
$recDir = Join-Path $bk ("rollback-recovery\" + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Path $recDir -Force | Out-Null
$pipIni = Join-Path $env:APPDATA 'pip\pip.ini'
$profPath = if ($devSnap) { $devSnap.ProfilePath.value } else { $null }
$autoTunFiles = @(
    (Join-Path $bk 'autotun-state.json'),
    (Join-Path $bk 'autotun-state.json.bak'),
    (Join-Path $bk 'autotun-recovery.json'),
    (Join-Path $bk 'autotun-recovery.json.bak'),
    (Join-Path $bk 'autotun-pending.flag'),
    (Join-Path $bk 'autotun-install-snapshot.json')
)
foreach ($f in (@($vergePath, $cfgPath, $chromeLive, $pipIni, $profPath) + $autoTunFiles)) {
    if ($f -and (Test-Path $f)) {
        Copy-Item -Path $f -Destination (Join-Path $recDir (Split-Path $f -Leaf)) -Force
    }
}
if ($inetSnap -or $devSnap) {
    $inetKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    $curRegObj = Get-ItemProperty -Path $inetKey -ErrorAction Stop
    $recReg = [ordered]@{ HF_ENDPOINT_User = [Environment]::GetEnvironmentVariable('HF_ENDPOINT', 'User') }
    foreach ($prop in @('ProxyEnable','ProxyServer','ProxyOverride','AutoConfigURL')) {
        $hasProp = @($curRegObj.PSObject.Properties.Name) -contains $prop
        $recReg[$prop] = [ordered]@{ Exists = $hasProp; Value = if ($hasProp) { $curRegObj.$prop } else { $null } }
    }
    ConvertTo-Json -InputObject $recReg | Set-Content (Join-Path $recDir 'pre-rollback-inet-and-env.json') -Encoding UTF8
}

# 5. Schema-aware rollback of Clash Verge user config files & Auto-TUN preferences with readback verification
if (Test-Path $vergePath) {
    $rTun = Set-YamlTopLevelScalar -Path $vergePath -Key 'enable_tun_mode' -FormattedValue 'false' -EnsurePresent
    $rSys = Set-YamlTopLevelScalar -Path $vergePath -Key 'enable_system_proxy' -FormattedValue 'false' -EnsurePresent
    if ($rTun.Value -ne 'false' -or $rSys.Value -ne 'false') {
        throw 'Failed verifying enable_tun_mode=false and enable_system_proxy=false in verge.yaml.'
    }

    $installSnapPath = Join-Path $bk 'autotun-install-snapshot.json'
    if (Test-Path -LiteralPath $installSnapPath) {
        $instSnap = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($installSnapPath, [System.Text.Encoding]::UTF8))
        foreach ($prefKey in @('enable_silent_start', 'enable_auto_launch')) {
            if ($instSnap.PreAutoTunSettings -and (@($instSnap.PreAutoTunSettings.PSObject.Properties.Name) -contains $prefKey)) {
                $entry = $instSnap.PreAutoTunSettings.$prefKey
                if ($entry.Exists) {
                    $expVal = if ($entry.Value -is [bool]) { if ($entry.Value) { 'true' } else { 'false' } } else { [string]$entry.Value }
                    $rbPref = Set-YamlTopLevelScalar -Path $vergePath -Key $prefKey -FormattedValue $expVal -EnsurePresent
                    if ($rbPref.Value -ne $expVal) {
                        throw "Failed verifying restored $prefKey=$expVal in verge.yaml."
                    }
                } else {
                    [void](Remove-YamlTopLevelKey -Path $vergePath -Key $prefKey)
                    $chk = Get-YamlTopLevelScalar -Path $vergePath -Key $prefKey
                    if ($chk.Exists) { throw "Failed removing newly introduced $prefKey from verge.yaml." }
                }
            }
        }
    } else {
        $rbSilent = Set-YamlTopLevelScalar -Path $vergePath -Key 'enable_silent_start' -FormattedValue 'false' -EnsurePresent
        if ($rbSilent.Value -ne 'false') {
            throw 'Failed verifying fallback enable_silent_start=false in verge.yaml.'
        }
    }
}
if (Test-Path $cfgPath) {
    [void](Set-YamlMappingBoolean -Path $cfgPath -ParentKey 'tun' -ChildKey 'enable' -Value $false -EnsureSection)
}

# 6. Restore WinINET Internet Settings and verify every property/deletion (when snapshot exists)
if ($inetSnap) {
    $inetKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    foreach ($prop in @('ProxyEnable','ProxyServer','ProxyOverride','AutoConfigURL')) {
        $rec = $inetSnap.$prop
        if ($rec.Exists) {
            Set-ItemProperty -Path $inetKey -Name $prop -Value $rec.Value -ErrorAction Stop
        } else {
            Remove-ItemProperty -Path $inetKey -Name $prop -ErrorAction SilentlyContinue
        }
    }
    $afterReg = Get-ItemProperty -Path $inetKey -ErrorAction Stop
    foreach ($prop in @('ProxyEnable','ProxyServer','ProxyOverride','AutoConfigURL')) {
        $rec = $inetSnap.$prop
        $existsNow = @($afterReg.PSObject.Properties.Name) -contains $prop
        if ($rec.Exists) {
            if (-not $existsNow -or $afterReg.$prop -ne $rec.Value) {
                throw "Failed verifying restored HKCU $prop value."
            }
        } elseif ($existsNow) {
            throw "Failed verifying deletion of HKCU $prop."
        }
    }
}

# 7. Surgical Chrome Local State restoration (preserve unrelated preferences & experiments)
if ($restoreChrome) {
    $nodeJs = @'
const fs = require('fs');
const before = JSON.parse(fs.readFileSync(process.argv[1], 'utf8'));
const livePath = process.argv[2];
const curr = JSON.parse(fs.readFileSync(livePath, 'utf8'));
if (Object.prototype.hasOwnProperty.call(before, 'dns_over_https')) {
  curr.dns_over_https = before.dns_over_https;
} else {
  delete curr.dns_over_https;
}
const beforeQuic = (before.browser && Array.isArray(before.browser.enabled_labs_experiments))
  ? before.browser.enabled_labs_experiments.filter(x => /^enable-quic(@\d+)?$/i.test(x))
  : [];
if (curr.browser && Array.isArray(curr.browser.enabled_labs_experiments)) {
  const filtered = curr.browser.enabled_labs_experiments.filter(x => !/^enable-quic(@\d+)?$/i.test(x));
  const merged = Array.from(new Set([...filtered, ...beforeQuic]));
  if (merged.length === 0 && !(before.browser && Object.prototype.hasOwnProperty.call(before.browser, 'enabled_labs_experiments'))) {
    delete curr.browser.enabled_labs_experiments;
  } else {
    curr.browser.enabled_labs_experiments = merged;
  }
}
const tmpPath = livePath + '.dualnet.tmp';
fs.writeFileSync(tmpPath, JSON.stringify(curr), 'utf8');
JSON.parse(fs.readFileSync(tmpPath, 'utf8'));
fs.renameSync(tmpPath, livePath);
'@
    & node -e $nodeJs $chromeBefore $chromeLive
    if ($LASTEXITCODE -ne 0) { throw 'Surgical Chrome Local State restoration failed.' }
}

# 8. Section-aware surgical pip.ini restoration
if ($devSnap -and (Test-Path $pipIni)) {
    $pipLines = [System.IO.File]::ReadAllLines($pipIni, [System.Text.Encoding]::UTF8)
    $pipRes = Remove-DualNetPipSetting -Lines $pipLines -PriorPipConfigList $devSnap.PipConfigList
    if ($pipRes.DeleteFile) {
        Remove-Item -Path $pipIni -Force -ErrorAction Stop
    } elseif ($pipRes.Changed) {
        [System.IO.File]::WriteAllLines($pipIni, $pipRes.Lines, [System.Text.UTF8Encoding]::new($false))
    }
}

# 9. Encoding-preserving surgical PowerShell $PROFILE & verified HF_ENDPOINT restoration
if ($devSnap) {
    [Environment]::SetEnvironmentVariable('HF_ENDPOINT', $devSnap.HF_ENDPOINT_User, 'User')
    $hfAfter = [Environment]::GetEnvironmentVariable('HF_ENDPOINT', 'User')
    if ($hfAfter -ne $devSnap.HF_ENDPOINT_User) {
        throw "Failed verifying HF_ENDPOINT restoration: expected '$($devSnap.HF_ENDPOINT_User)', got '$hfAfter'."
    }
}

if ($profPath -and (Test-Path $profPath)) {
    $rawBytes = [System.IO.File]::ReadAllBytes($profPath)
    $enc = $null
    $offset = 0
    if ($rawBytes.Length -ge 3 -and $rawBytes[0] -eq 0xEF -and $rawBytes[1] -eq 0xBB -and $rawBytes[2] -eq 0xBF) {
        $enc = [System.Text.UTF8Encoding]::new($true)
        $offset = 3
    } elseif ($rawBytes.Length -ge 2 -and $rawBytes[0] -eq 0xFF -and $rawBytes[1] -eq 0xFE) {
        $enc = [System.Text.UnicodeEncoding]::new($false, $true)
        $offset = 2
    } elseif ($rawBytes.Length -ge 2 -and $rawBytes[0] -eq 0xFE -and $rawBytes[1] -eq 0xFF) {
        $enc = [System.Text.UnicodeEncoding]::new($true, $true)
        $offset = 2
    } else {
        $strictUtf8 = [System.Text.UTF8Encoding]::new($false, $true)
        try {
            $null = $strictUtf8.GetString($rawBytes)
            $enc = [System.Text.UTF8Encoding]::new($false)
        } catch {
            $enc = [System.Text.Encoding]::Default
        }
    }
    $text = $enc.GetString($rawBytes, $offset, $rawBytes.Length - $offset)
    $blockPattern = '(?s)# >>> DualNet roam helper >>>.*?# <<< DualNet roam helper <<<(\r?\n)?'
    if ($text -match $blockPattern) {
        $stripped = [regex]::Replace($text, $blockPattern, '')
        if (-not $devSnap.ProfileExisted -and [string]::IsNullOrWhiteSpace($stripped)) {
            Remove-Item -Path $profPath -Force -ErrorAction Stop
        } else {
            [System.IO.File]::WriteAllText($profPath, $stripped, $enc)
            $toks = $null; $errs = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($profPath, [ref]$toks, [ref]$errs)
            if ($errs.Count -gt 0) { throw "Restored PowerShell profile failed AST validation ($($errs.Count) syntax errors)." }
        }
    }
}

# 10. Clean Auto-TUN runtime state/flags, flush DNS, authoritatively verify final state, and release mutex
foreach ($stArtifact in @('autotun-state.json', 'autotun-state.json.bak', 'autotun-recovery.json', 'autotun-recovery.json.bak', 'autotun-pending.flag')) {
    $sp = Join-Path $bk $stArtifact
    if (Test-Path -LiteralPath $sp) {
        Remove-Item -LiteralPath $sp -Force -ErrorAction Stop
    }
}
foreach ($tName in $autoTunTasks) {
    if ($null -ne (Get-ScheduledTask -TaskName $tName -ErrorAction SilentlyContinue)) {
        throw "Auto-TUN scheduled task '$tName' still exists at end of rollback."
    }
}
[void](Confirm-MihomoAndMetaStopped -CfgPath $cfgPath -WaitSeconds 4)
if (Test-Path $cfgPath) {
    $rbCfgTun = Get-YamlMappingScalar -Path $cfgPath -ParentKey 'tun' -ChildKey 'enable'
    if ($rbCfgTun.Value -ne 'false') {
        throw "Final config.yaml verification failed: tun.enable='$($rbCfgTun.Value)'."
    }
}
$dnsFinal = Invoke-DualNetDnsFlush
if (-not $dnsFinal.Success) {
    throw "Final DNS flush failed during rollback (exit=$($dnsFinal.ExitCode)): $($dnsFinal.Output)"
}

if ($devSnap) {
    Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy $devSnap.ExecutionPolicyCurrentUser -Force -ErrorAction Stop
}

Write-Output 'USER_AND_ADMIN_ROLLBACK_OK'
} finally {
    if ($rbMutexAcquired) {
        try { $rbMutex.ReleaseMutex() } catch {}
    }
    $rbMutex.Dispose()
}
