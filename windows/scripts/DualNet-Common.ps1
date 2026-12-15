# Shared pure-ASCII helpers for DualNet Auto-TUN & Rollback (Windows PowerShell 5.1)

$script:DualNetRequiredExcludes = @(
    '100.64.0.0/10',
    'fd7a:115c:a1e0::/48',
    '192.168.0.0/16',
    '10.0.0.0/8',
    '172.16.0.0/12'
)
$script:DualNetClashExePath = 'C:\Program Files\Clash Verge\clash-verge.exe'
$script:DualNetMihomoExePath = 'C:\Program Files\Clash Verge\verge-mihomo.exe'

if (-not ([System.Management.Automation.PSTypeName]'DualNet.NativePipe').Type) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace DualNet {
    public static class NativePipe {
        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool GetNamedPipeServerProcessId(SafePipeHandle Pipe, out uint ServerProcessId);
    }
}
'@
}

function Restore-DisplacedAtomicFile {
    param(
        [Parameter(Mandatory = $true)][string]$DisplacedPath,
        [Parameter(Mandatory = $true)][string]$TargetPath
    )
    [System.IO.File]::Replace($DisplacedPath, $TargetPath, $null, $true)
}

function Write-DualNetFileAtomic {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Content,
        [Parameter(Mandatory = $true)][System.Text.Encoding]$Encoding,
        [bool]$KeepBackup = $true,
        [AllowEmptyString()][string]$ExpectedOriginalSha256 = ''
    )
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        [void](New-Item -ItemType Directory -Path $dir -Force)
    }
    $useCas = -not [string]::IsNullOrEmpty($ExpectedOriginalSha256)
    $tmp = "$Path.tmp.$([guid]::NewGuid().ToString('N'))"
    $transientBak = "$Path.old.$([guid]::NewGuid().ToString('N'))"
    $restoreCopy = "$Path.restore.$([guid]::NewGuid().ToString('N'))"
    $preserveTransientBak = $false
    try {
        [System.IO.File]::WriteAllText($tmp, $Content, $Encoding)
        if ($useCas) {
            $writtenSha = Get-FileBytesSha256Hex -Bytes ([System.IO.File]::ReadAllBytes($tmp))
            $preSha = Get-FileBytesSha256Hex -Bytes ([System.IO.File]::ReadAllBytes($Path))
            if ($preSha -ne $ExpectedOriginalSha256) {
                return $false
            }
            [System.IO.File]::Replace($tmp, $Path, $transientBak, $true)
            $preserveTransientBak = $true

            $displacedSha = $null
            try {
                $displacedSha = Get-FileBytesSha256Hex -Bytes ([System.IO.File]::ReadAllBytes($transientBak))
            } catch {
                throw "YAML_CONFLICT_RESTORE_FAILED: Unable to verify displaced backup for '$Path' ($($_.Exception.Message)); displaced update preserved at '$transientBak'."
            }
            if ($displacedSha -eq $ExpectedOriginalSha256) {
                $preserveTransientBak = $false
                return $true
            }

            $curAfterSha = $null
            try {
                $curAfterSha = Get-FileBytesSha256Hex -Bytes ([System.IO.File]::ReadAllBytes($Path))
            } catch {
                throw "YAML_CONFLICT_RESTORE_FAILED: Unable to verify destination '$Path' after swap ($($_.Exception.Message)); displaced update preserved at '$transientBak'."
            }

            if ($curAfterSha -eq $writtenSha) {
                try {
                    [System.IO.File]::Copy($transientBak, $restoreCopy, $true)
                    Restore-DisplacedAtomicFile -DisplacedPath $restoreCopy -TargetPath $Path
                    $restoredSha = Get-FileBytesSha256Hex -Bytes ([System.IO.File]::ReadAllBytes($Path))
                    if ($restoredSha -ne $displacedSha) {
                        throw "Post-restore checksum mismatch ($restoredSha != $displacedSha)."
                    }
                    $preserveTransientBak = $false
                } catch {
                    throw "YAML_CONFLICT_RESTORE_FAILED: Concurrent update restoration failed for '$Path' ($($_.Exception.Message)); displaced update preserved at '$transientBak'."
                }
            } else {
                $preserveTransientBak = $false
            }
            return $false
        }

        if (Test-Path -LiteralPath $Path) {
            if ($KeepBackup) {
                $bak = "$Path.bak"
                [System.IO.File]::Replace($tmp, $Path, $bak, $true)
            } else {
                [System.IO.File]::Replace($tmp, $Path, $transientBak, $true)
            }
        } else {
            [System.IO.File]::Move($tmp, $Path)
            if ($KeepBackup) {
                [System.IO.File]::Copy($Path, "$Path.bak", $true)
            }
        }
    } finally {
        if (Test-Path -LiteralPath $tmp) {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath $restoreCopy) {
            Remove-Item -LiteralPath $restoreCopy -Force -ErrorAction SilentlyContinue
        }
        if (-not $preserveTransientBak -and (Test-Path -LiteralPath $transientBak)) {
            Remove-Item -LiteralPath $transientBak -Force -ErrorAction SilentlyContinue
        }
    }
}

function Split-YamlScalarAndComment {
    param([AllowEmptyString()][string]$RawTail)
    $s = if ($null -eq $RawTail) { '' } else { $RawTail.TrimStart(' ', "`t") }
    if ($s -eq '' -or $s.StartsWith('#')) {
        return [pscustomobject]@{ Valid = $true; Kind = 'null'; IsNull = $true; Value = ''; TrailingComment = if ($s) { " $s" } else { '' } }
    }
    $first = $s[0]
    if ($first -eq '|' -or $first -eq '>') {
        return [pscustomobject]@{ Valid = $false; Kind = 'block'; IsNull = $false; Value = ''; TrailingComment = ''; Reason = 'Block scalar not valid here' }
    }
    if ($first -eq '{' -or $first -eq '[') {
        return [pscustomobject]@{ Valid = $false; Kind = 'flow'; IsNull = $false; Value = ''; TrailingComment = ''; Reason = 'Flow collection not supported for scalar key' }
    }

    if ($first -eq "'") {
        $sb = New-Object System.Text.StringBuilder
        $i = 1
        while ($i -lt $s.Length) {
            $ch = $s[$i]
            if ($ch -eq "'") {
                if (($i + 1) -lt $s.Length -and $s[$i + 1] -eq "'") {
                    [void]$sb.Append("'")
                    $i += 2
                    continue
                }
                $after = $s.Substring($i + 1)
                if ($after -eq '' -or $after -match '^\s*(#.*)?$') {
                    return [pscustomobject]@{ Valid = $true; Kind = 'single'; IsNull = $false; Value = $sb.ToString(); TrailingComment = $after }
                }
                return [pscustomobject]@{ Valid = $false; Kind = 'single'; IsNull = $false; Value = ''; TrailingComment = ''; Reason = 'Unexpected trailing characters after single-quoted scalar' }
            }
            [void]$sb.Append($ch)
            $i++
        }
        return [pscustomobject]@{ Valid = $false; Kind = 'single'; IsNull = $false; Value = ''; TrailingComment = ''; Reason = 'Unterminated single-quoted scalar' }
    }

    if ($first -eq '"') {
        $sb = New-Object System.Text.StringBuilder
        $i = 1
        while ($i -lt $s.Length) {
            $ch = $s[$i]
            if ($ch -eq '"') {
                $after = $s.Substring($i + 1)
                if ($after -eq '' -or $after -match '^\s*(#.*)?$') {
                    return [pscustomobject]@{ Valid = $true; Kind = 'double'; IsNull = $false; Value = $sb.ToString(); TrailingComment = $after }
                }
                return [pscustomobject]@{ Valid = $false; Kind = 'double'; IsNull = $false; Value = ''; TrailingComment = ''; Reason = 'Unexpected trailing characters after double-quoted scalar' }
            }
            if ($ch -eq '\') {
                if (($i + 1) -ge $s.Length) {
                    return [pscustomobject]@{ Valid = $false; Kind = 'double'; IsNull = $false; Value = ''; TrailingComment = ''; Reason = 'Trailing backslash in double-quoted scalar' }
                }
                $esc = $s[$i + 1]
                switch ($esc) {
                    '0' { [void]$sb.Append([char]0); $i += 2 }
                    'a' { [void]$sb.Append([char]7); $i += 2 }
                    'b' { [void]$sb.Append([char]8); $i += 2 }
                    't' { [void]$sb.Append("`t"); $i += 2 }
                    'n' { [void]$sb.Append("`n"); $i += 2 }
                    'v' { [void]$sb.Append([char]11); $i += 2 }
                    'f' { [void]$sb.Append([char]12); $i += 2 }
                    'r' { [void]$sb.Append("`r"); $i += 2 }
                    'e' { [void]$sb.Append([char]27); $i += 2 }
                    ' ' { [void]$sb.Append(' '); $i += 2 }
                    '"' { [void]$sb.Append('"'); $i += 2 }
                    '/' { [void]$sb.Append('/'); $i += 2 }
                    '\' { [void]$sb.Append('\'); $i += 2 }
                    'N' { [void]$sb.Append([char]0x85); $i += 2 }
                    '_' { [void]$sb.Append([char]0xA0); $i += 2 }
                    'x' {
                        if (($i + 4) -gt $s.Length) { return [pscustomobject]@{ Valid = $false; Kind = 'double'; IsNull = $false; Value = ''; TrailingComment = ''; Reason = 'Invalid \x escape' } }
                        $hex = $s.Substring($i + 2, 2)
                        if ($hex -notmatch '^[0-9a-fA-F]{2}$') { return [pscustomobject]@{ Valid = $false; Kind = 'double'; IsNull = $false; Value = ''; TrailingComment = ''; Reason = 'Invalid \x escape hex' } }
                        [void]$sb.Append([char][Convert]::ToInt32($hex, 16))
                        $i += 4
                    }
                    'u' {
                        if (($i + 6) -gt $s.Length) { return [pscustomobject]@{ Valid = $false; Kind = 'double'; IsNull = $false; Value = ''; TrailingComment = ''; Reason = 'Invalid \u escape' } }
                        $hex = $s.Substring($i + 2, 4)
                        if ($hex -notmatch '^[0-9a-fA-F]{4}$') { return [pscustomobject]@{ Valid = $false; Kind = 'double'; IsNull = $false; Value = ''; TrailingComment = ''; Reason = 'Invalid \u escape hex' } }
                        [void]$sb.Append([char][Convert]::ToInt32($hex, 16))
                        $i += 6
                    }
                    default { return [pscustomobject]@{ Valid = $false; Kind = 'double'; IsNull = $false; Value = ''; TrailingComment = ''; Reason = "Unsupported escape \$esc" } }
                }
                continue
            }
            [void]$sb.Append($ch)
            $i++
        }
        return [pscustomobject]@{ Valid = $false; Kind = 'double'; IsNull = $false; Value = ''; TrailingComment = ''; Reason = 'Unterminated double-quoted scalar' }
    }

    $comment = ''
    $valPart = $s
    $mComment = [regex]::Match($s, '^([^\r\n]*?)(\s+#.*)$')
    if ($mComment.Success) {
        $valPart = $mComment.Groups[1].Value.TrimEnd(' ', "`t")
        $comment = $mComment.Groups[2].Value
    } else {
        $valPart = $s.TrimEnd(' ', "`t")
    }
    if ($valPart -eq '' -or $valPart -match '^(null|Null|NULL|~)$') {
        return [pscustomobject]@{ Valid = $true; Kind = 'null'; IsNull = $true; Value = ''; TrailingComment = $comment }
    }
    return [pscustomobject]@{ Valid = $true; Kind = 'plain'; IsNull = $false; Value = $valPart; TrailingComment = $comment }
}

function Parse-YamlMappingLineKey {
    param([Parameter(Mandatory = $true)][string]$Body)
    if ($Body.StartsWith('"')) {
        $sb = New-Object System.Text.StringBuilder
        $i = 1
        while ($i -lt $Body.Length) {
            $c = $Body[$i]
            if ($c -eq '"') {
                $rest = $Body.Substring($i + 1)
                if ($rest -match '^\s*:(.*)$') {
                    return [pscustomobject]@{ Matched = $true; Key = $sb.ToString(); Tail = $Matches[1] }
                }
                return [pscustomobject]@{ Matched = $false }
            }
            if ($c -eq '\' -and ($i + 1) -lt $Body.Length) {
                [void]$sb.Append($Body[$i + 1])
                $i += 2
                continue
            }
            [void]$sb.Append($c)
            $i++
        }
        return [pscustomobject]@{ Matched = $false }
    }
    if ($Body.StartsWith("'")) {
        $sb = New-Object System.Text.StringBuilder
        $i = 1
        while ($i -lt $Body.Length) {
            $c = $Body[$i]
            if ($c -eq "'") {
                if (($i + 1) -lt $Body.Length -and $Body[$i + 1] -eq "'") {
                    [void]$sb.Append("'")
                    $i += 2
                    continue
                }
                $rest = $Body.Substring($i + 1)
                if ($rest -match '^\s*:(.*)$') {
                    return [pscustomobject]@{ Matched = $true; Key = $sb.ToString(); Tail = $Matches[1] }
                }
                return [pscustomobject]@{ Matched = $false }
            }
            [void]$sb.Append($c)
            $i++
        }
        return [pscustomobject]@{ Matched = $false }
    }
    if ($Body -match '^([^\s:\{\}\[\],#][^:\{\}\[\]]*?)\s*:(\s.*|$)') {
        return [pscustomobject]@{ Matched = $true; Key = $Matches[1].TrimEnd(); Tail = $Matches[2] }
    }
    return [pscustomobject]@{ Matched = $false }
}

function ConvertFrom-YamlLineStream {
    param([AllowEmptyString()][AllowEmptyCollection()][string[]]$Lines)
    $inBlock = $false
    $blockMinIndent = 0
    $records = New-Object System.Collections.Generic.List[object]

    for ($idx = 0; $idx -lt $Lines.Count; $idx++) {
        $line = $Lines[$idx]
        if ($inBlock) {
            if ([string]::IsNullOrWhiteSpace($line)) {
                continue
            }
            if ($line -match '^\s*\t') {
                throw "Tab indentation inside block scalar at line $($idx + 1) is unsupported."
            }
            $ind = $line.Length - $line.TrimStart(' ').Length
            if ($ind -ge $blockMinIndent) {
                continue
            }
            $inBlock = $false
        }

        if ([string]::IsNullOrWhiteSpace($line) -or $line -match '^\s*#') {
            continue
        }
        if ($line -match '^\s*\t') {
            throw "Tab indentation in YAML at line $($idx + 1) is unsupported."
        }

        $indent = $line.Length - $line.TrimStart(' ').Length
        $body = $line.Substring($indent)
        if ($indent -eq 0 -and $body -match '^(---|\.\.\.)\s*$') {
            [void]$records.Add([pscustomobject]@{ LineIndex = $idx; Indent = 0; IsBoundaryOnly = $true; IsSequenceItem = $false; Key = $null; Tail = '' })
            continue
        }
        if ($body -match '^-(\s|$)') {
            [void]$records.Add([pscustomobject]@{ LineIndex = $idx; Indent = $indent; IsBoundaryOnly = $true; IsSequenceItem = $true; Key = $null; Tail = '' })
            continue
        }

        $km = Parse-YamlMappingLineKey -Body $body
        if ($km.Matched) {
            $k = $km.Key
            $tail = $km.Tail
            if ($tail -match '^\s*[|>][+-]?\d*(\s+#.*)?$') {
                $inBlock = $true
                $blockMinIndent = $indent + 1
            }
            [void]$records.Add([pscustomobject]@{
                LineIndex = $idx
                Indent = $indent
                IsBoundaryOnly = $false
                IsSequenceItem = $false
                Key = $k
                Tail = $tail
            })
        } else {
            # Non-empty structurally unrecognized content line still acts as indentation boundary
            [void]$records.Add([pscustomobject]@{
                LineIndex = $idx
                Indent = $indent
                IsBoundaryOnly = $true
                IsSequenceItem = $false
                Key = $null
                Tail = ''
            })
        }
    }
    return ,$records.ToArray()
}

function Get-FileBytesSha256Hex {
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][byte[]]$Bytes)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash($Bytes)
        return ([BitConverter]::ToString($hash)).Replace('-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Read-YamlSnapshot {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "YAML file not found: $Path"
    }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $sha256 = Get-FileBytesSha256Hex -Bytes $bytes
    $hadBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $offset = if ($hadBom) { 3 } else { 0 }
    $strictUtf8 = [System.Text.UTF8Encoding]::new($false, $true)
    $text = $strictUtf8.GetString($bytes, $offset, $bytes.Length - $offset)
    $nl = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $hasTrailingNewline = $text.EndsWith("`n")
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($ln in ($text -split "\r?\n")) {
        [void]$lines.Add($ln)
    }
    if ($hasTrailingNewline -and $lines.Count -gt 0 -and $lines[$lines.Count - 1] -eq '') {
        $lines.RemoveAt($lines.Count - 1)
    }
    return [pscustomobject]@{
        Sha256 = $sha256
        HadBom = $hadBom
        NewLine = $nl
        HasTrailingNewline = $hasTrailingNewline
        Lines = $lines
    }
}

function Invoke-YamlSnapshotEdit {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][scriptblock]$TransformAndVerify
    )
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $snap = Read-YamlSnapshot -Path $Path
        $op = & $TransformAndVerify $snap $Path
        if ($op.NoChange) {
            return $op.Result
        }
        $newText = ($op.Lines) -join $snap.NewLine
        if ($snap.HasTrailingNewline -and $op.Lines.Count -gt 0 -and -not $newText.EndsWith($snap.NewLine)) {
            $newText += $snap.NewLine
        }
        $enc = New-Object System.Text.UTF8Encoding($snap.HadBom)
        $committed = Write-DualNetFileAtomic -Path $Path -Content $newText -Encoding $enc -KeepBackup $false -ExpectedOriginalSha256 $snap.Sha256
        if (-not $committed) {
            if ($attempt -lt 3) {
                Start-Sleep -Milliseconds 50
                continue
            }
            throw "Concurrent modification detected while updating YAML file: $Path"
        }
        return (& $op.Verify $Path $op.VerifyArg)
    }
}

function Get-YamlTopLevelScalarFromLines {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][AllowEmptyCollection()][string[]]$Lines,
        [Parameter(Mandatory = $true)][string]$Key,
        [string]$SourceName = 'YAML'
    )
    $records = ConvertFrom-YamlLineStream -Lines $Lines
    $hits = @($records | Where-Object { (-not $_.IsBoundaryOnly) -and $_.Indent -eq 0 -and $_.Key -ceq $Key })
    if ($hits.Count -eq 0) {
        return [pscustomobject]@{ Exists = $false; Valid = $true; IsNull = $true; Value = $null; TrailingComment = ''; LineIndex = -1 }
    }
    $last = $hits[$hits.Count - 1]
    $parsed = Split-YamlScalarAndComment -RawTail $last.Tail
    if (-not $parsed.Valid) {
        throw "Invalid YAML scalar for key '$Key' in ${SourceName}: $($parsed.Reason)"
    }
    return [pscustomobject]@{
        Exists = $true
        Valid = $true
        IsNull = $parsed.IsNull
        Value = if ($parsed.IsNull) { $null } else { $parsed.Value }
        TrailingComment = $parsed.TrailingComment
        LineIndex = $last.LineIndex
    }
}

function Get-YamlTopLevelScalar {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Key
    )
    $snap = Read-YamlSnapshot -Path $Path
    return (Get-YamlTopLevelScalarFromLines -Lines $snap.Lines.ToArray() -Key $Key -SourceName $Path)
}

function Set-YamlTopLevelScalar {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Key,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$FormattedValue,
        [switch]$EnsurePresent
    )
    $ensure = [bool]$EnsurePresent
    return (Invoke-YamlSnapshotEdit -Path $Path -TransformAndVerify {
        param($snap, $targetPath)
        $linesArr = $snap.Lines.ToArray()
        $rec = Get-YamlTopLevelScalarFromLines -Lines $linesArr -Key $Key -SourceName $targetPath
        $outLines = New-Object System.Collections.Generic.List[string]
        foreach ($l in $linesArr) { [void]$outLines.Add($l) }
        if ($rec.Exists) {
            $outLines[$rec.LineIndex] = "${Key}: $FormattedValue$($rec.TrailingComment)"
        } elseif ($ensure) {
            [void]$outLines.Add("${Key}: $FormattedValue")
        } else {
            throw "Top-level YAML key '$Key' not found in $targetPath"
        }
        $expectedRec = Get-YamlTopLevelScalarFromLines -Lines $outLines.ToArray() -Key $Key -SourceName $targetPath
        return [pscustomobject]@{
            NoChange = $false
            Lines = $outLines.ToArray()
            VerifyArg = [pscustomobject]@{ Key = $Key; ExpectedValue = $expectedRec.Value }
            Verify = {
                param($vPath, $vArg)
                $rb = Get-YamlTopLevelScalar -Path $vPath -Key $vArg.Key
                if (-not $rb.Exists -or $rb.Value -ne $vArg.ExpectedValue) {
                    throw "Verification failed after writing '$($vArg.Key)' to $vPath (expected '$($vArg.ExpectedValue)', got '$($rb.Value)')."
                }
                return $rb
            }
        }
    })
}

function Remove-YamlTopLevelKey {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Key
    )
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    return (Invoke-YamlSnapshotEdit -Path $Path -TransformAndVerify {
        param($snap, $targetPath)
        $linesArr = $snap.Lines.ToArray()
        $records = ConvertFrom-YamlLineStream -Lines $linesArr
        $hits = @($records | Where-Object { (-not $_.IsBoundaryOnly) -and $_.Indent -eq 0 -and $_.Key -ceq $Key })
        if ($hits.Count -eq 0) {
            return [pscustomobject]@{ NoChange = $true; Result = $false }
        }
        $removeSet = New-Object 'System.Collections.Generic.HashSet[int]'
        foreach ($h in $hits) { [void]$removeSet.Add($h.LineIndex) }
        $kept = New-Object System.Collections.Generic.List[string]
        for ($i = 0; $i -lt $linesArr.Length; $i++) {
            if (-not $removeSet.Contains($i)) { [void]$kept.Add($linesArr[$i]) }
        }
        return [pscustomobject]@{
            NoChange = $false
            Lines = $kept.ToArray()
            VerifyArg = [pscustomobject]@{ Key = $Key }
            Verify = {
                param($vPath, $vArg)
                $chk = Get-YamlTopLevelScalar -Path $vPath -Key $vArg.Key
                if ($chk.Exists) {
                    throw "Verification failed removing key '$($vArg.Key)' from $vPath."
                }
                return $true
            }
        }
    })
}

function Get-YamlMappingScalarFromLines {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][AllowEmptyCollection()][string[]]$Lines,
        [Parameter(Mandatory = $true)][string]$ParentKey,
        [Parameter(Mandatory = $true)][string]$ChildKey,
        [string]$SourceName = 'YAML'
    )
    $records = ConvertFrom-YamlLineStream -Lines $Lines
    $parentHits = @($records | Where-Object { (-not $_.IsBoundaryOnly) -and $_.Indent -eq 0 -and $_.Key -ceq $ParentKey })
    if ($parentHits.Count -gt 1) {
        throw "Duplicate top-level YAML section '$ParentKey' in $SourceName is ambiguous."
    }
    $parent = $parentHits | Select-Object -Last 1
    if ($null -eq $parent) {
        return [pscustomobject]@{ SectionExists = $false; Exists = $false; IsNull = $true; Value = $null; TrailingComment = ''; LineIndex = -1 }
    }
    $pParsed = Split-YamlScalarAndComment -RawTail $parent.Tail
    if (-not $pParsed.Valid -and $pParsed.Kind -eq 'flow') {
        throw "Flow syntax on mapping '$ParentKey' in $SourceName is not supported."
    }
    if (-not $pParsed.IsNull) {
        throw "Mapping '$ParentKey' in $SourceName has an unexpected inline value."
    }

    $sectionStart = $parent.LineIndex
    $sectionEnd = $Lines.Length - 1
    foreach ($rec in $records) {
        if ($rec.LineIndex -gt $sectionStart -and $rec.Indent -le $parent.Indent) {
            $sectionEnd = $rec.LineIndex - 1
            break
        }
    }

    $childRecs = @($records | Where-Object { (-not $_.IsBoundaryOnly) -and $_.LineIndex -gt $sectionStart -and $_.LineIndex -le $sectionEnd -and $_.Indent -gt $parent.Indent })
    $childIndent = if ($childRecs.Count -gt 0) { [int](($childRecs | Measure-Object -Property Indent -Minimum).Minimum) } else { 2 }
    $hits = @($childRecs | Where-Object { $_.Indent -eq $childIndent -and $_.Key -ceq $ChildKey })
    if ($hits.Count -eq 0) {
        return [pscustomobject]@{ SectionExists = $true; Exists = $false; IsNull = $true; Value = $null; TrailingComment = ''; SectionLineIndex = $sectionStart; ChildIndent = $childIndent; LineIndex = -1 }
    }
    $last = $hits[$hits.Count - 1]
    $parsed = Split-YamlScalarAndComment -RawTail $last.Tail
    if (-not $parsed.Valid) {
        throw "Invalid YAML scalar for '$ParentKey.$ChildKey' in ${SourceName}: $($parsed.Reason)"
    }
    return [pscustomobject]@{
        SectionExists = $true
        Exists = $true
        IsNull = $parsed.IsNull
        Value = if ($parsed.IsNull) { $null } else { $parsed.Value }
        TrailingComment = $parsed.TrailingComment
        SectionLineIndex = $sectionStart
        ChildIndent = $last.Indent
        LineIndex = $last.LineIndex
    }
}

function Get-YamlMappingScalar {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$ParentKey,
        [Parameter(Mandatory = $true)][string]$ChildKey
    )
    $snap = Read-YamlSnapshot -Path $Path
    return (Get-YamlMappingScalarFromLines -Lines $snap.Lines.ToArray() -ParentKey $ParentKey -ChildKey $ChildKey -SourceName $Path)
}

function Set-YamlMappingBoolean {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$ParentKey,
        [Parameter(Mandatory = $true)][string]$ChildKey,
        [Parameter(Mandatory = $true)][bool]$Value,
        [switch]$EnsureSection
    )
    $valStr = if ($Value) { 'true' } else { 'false' }
    $ensureSec = [bool]$EnsureSection
    return (Invoke-YamlSnapshotEdit -Path $Path -TransformAndVerify {
        param($snap, $targetPath)
        $linesArr = $snap.Lines.ToArray()
        $info = Get-YamlMappingScalarFromLines -Lines $linesArr -ParentKey $ParentKey -ChildKey $ChildKey -SourceName $targetPath
        $outLines = New-Object System.Collections.Generic.List[string]
        foreach ($l in $linesArr) { [void]$outLines.Add($l) }

        if (-not $info.SectionExists) {
            if (-not $ensureSec) {
                throw "YAML section '$ParentKey' not found in $targetPath"
            }
            [void]$outLines.Add("${ParentKey}:")
            [void]$outLines.Add("  ${ChildKey}: $valStr")
        } elseif ($info.Exists) {
            $pad = ' ' * $info.ChildIndent
            $outLines[$info.LineIndex] = "${pad}${ChildKey}: $valStr$($info.TrailingComment)"
        } else {
            $pad = ' ' * $info.ChildIndent
            $outLines.Insert($info.SectionLineIndex + 1, "${pad}${ChildKey}: $valStr")
        }
        return [pscustomobject]@{
            NoChange = $false
            Lines = $outLines.ToArray()
            VerifyArg = [pscustomobject]@{ ParentKey = $ParentKey; ChildKey = $ChildKey; ValStr = $valStr }
            Verify = {
                param($vPath, $vArg)
                $rb = Get-YamlMappingScalar -Path $vPath -ParentKey $vArg.ParentKey -ChildKey $vArg.ChildKey
                if (-not $rb.Exists -or $rb.IsNull -or $rb.Value -ne $vArg.ValStr) {
                    throw "Verification failed: expected '$($vArg.ParentKey).$($vArg.ChildKey)' = '$($vArg.ValStr)' in $vPath, got '$($rb.Value)'."
                }
                return $rb
            }
        }
    })
}

function Get-MihomoSecretInfo {
    param([Parameter(Mandatory = $true)][string]$ConfigYamlPath)
    $rec = Get-YamlTopLevelScalar -Path $ConfigYamlPath -Key 'secret'
    if (-not $rec.Exists -or $rec.IsNull -or $rec.Value -eq '') {
        return [pscustomobject]@{ HasSecret = $false; Secret = '' }
    }
    $s = [string]$rec.Value
    if ($s -match '[\x00-\x1F\x7F\u0080-\uFFFF]') {
        throw 'Mihomo controller secret contains non-printable or non-ASCII control characters unsupported in HTTP Bearer headers.'
    }
    return [pscustomobject]@{ HasSecret = $true; Secret = $s }
}

function Get-AuthorizedMihomoPipeInfo {
    param([Parameter(Mandatory = $true)][string]$ConfigYamlPath)
    $expectedHash = $null
    if (Test-Path -LiteralPath $ConfigYamlPath) {
        try {
            $ecp = Get-YamlTopLevelScalar -Path $ConfigYamlPath -Key 'external-controller-pipe'
            if ($ecp.Exists -and -not $ecp.IsNull -and $ecp.Value -match '^\\\\\.\\pipe\\verge-mihomo-(?:production|sidecar-release)-([0-9a-f]{64})$') {
                $expectedHash = $Matches[1]
            }
        } catch {
            # Ignore optional external-controller-pipe validation error cleanly if key is absent
        }
    }

    $allPipes = [System.IO.Directory]::GetFiles('\\.\pipe\')
    $candidates = @()
    foreach ($fullPipe in $allPipes) {
        $leaf = $fullPipe -replace '^\\\\\.\\pipe\\', ''
        if ($leaf -match '^verge-mihomo-(production|sidecar-release)-([0-9a-f]{64})$') {
            $kind = $Matches[1]
            $hash = $Matches[2]
            if ($null -ne $expectedHash -and $hash -ne $expectedHash) {
                continue
            }
            $rank = if ($kind -eq 'production') { 0 } else { 1 }
            $candidates += [pscustomobject]@{ Leaf = $leaf; Kind = $kind; Hash = $hash; Rank = $rank }
        }
    }
    if ($candidates.Count -eq 0) {
        return $null
    }
    $selected = $candidates | Sort-Object Rank, Leaf | Select-Object -First 1
    return $selected
}

function Test-TrustedMihomoProcess {
    param(
        [Parameter(Mandatory = $true)][System.IO.Pipes.NamedPipeClientStream]$Pipe,
        [int]$ExpectedServerPid = 0
    )
    [uint32]$spid = 0
    $ok = [DualNet.NativePipe]::GetNamedPipeServerProcessId($Pipe.SafePipeHandle, [ref]$spid)
    if (-not $ok -or $spid -eq 0) {
        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "Failed verifying Mihomo named-pipe server process ID (win32=$err)."
    }
    $serverPid = [int]$spid
    if ($ExpectedServerPid -gt 0 -and $serverPid -ne $ExpectedServerPid) {
        throw "MIHOMO_PID_CHANGED:$ExpectedServerPid->$serverPid"
    }
    $proc = Get-Process -Id $serverPid -ErrorAction Stop
    if ($proc.ProcessName -ne 'verge-mihomo') {
        throw "Untrusted named-pipe server process '$($proc.ProcessName)' (pid=$serverPid)."
    }
    if ($proc.SessionId -ne 0) {
        $path = $null
        try { $path = $proc.Path } catch { $path = $null }
        if ($path -ne $script:DualNetMihomoExePath) {
            throw "Untrusted user-session Mihomo binary path '$path' (pid=$serverPid)."
        }
    }
    return $serverPid
}

function Invoke-ChunkedDecoder {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][byte[]]$Data,
        [switch]$AllowIncomplete
    )
    $out = New-Object System.IO.MemoryStream
    $pos = 0
    $sawTerminator = $false
    while ($pos -lt $Data.Length) {
        $lineEnd = -1
        for ($i = $pos; $i -le ($Data.Length - 2); $i++) {
            if ($Data[$i] -eq 13 -and $Data[$i + 1] -eq 10) {
                $lineEnd = $i
                break
            }
        }
        if ($lineEnd -lt 0) {
            if ($AllowIncomplete) { return [pscustomobject]@{ Complete = $false; Bytes = ([byte[]]@()) } }
            throw 'Malformed chunked body: missing CRLF after chunk size line.'
        }
        $sizeLine = [System.Text.Encoding]::ASCII.GetString($Data, $pos, $lineEnd - $pos)
        $semiIdx = $sizeLine.IndexOf(';')
        $sizeHex = if ($semiIdx -ge 0) { $sizeLine.Substring(0, $semiIdx).Trim() } else { $sizeLine.Trim() }
        if ($sizeHex -notmatch '^[0-9a-fA-F]+$') {
            throw "Malformed chunked body: invalid chunk size '$sizeHex'."
        }
        $chunkSize = [Convert]::ToInt64($sizeHex, 16)
        $pos = $lineEnd + 2
        if ($chunkSize -eq 0) {
            $rem = $Data.Length - $pos
            if ($rem -lt 2) {
                if ($AllowIncomplete) { return [pscustomobject]@{ Complete = $false; Bytes = ([byte[]]@()) } }
                throw 'Malformed chunked body: missing trailer CRLF after zero chunk.'
            }
            if ($Data[$pos] -eq 13 -and $Data[$pos + 1] -eq 10) {
                if (($pos + 2) -ne $Data.Length) {
                    throw 'Malformed chunked body: trailing bytes after zero chunk.'
                }
                $sawTerminator = $true
                break
            }
            $trailerEnd = -1
            for ($t = $pos; $t -le ($Data.Length - 4); $t++) {
                if ($Data[$t] -eq 13 -and $Data[$t + 1] -eq 10 -and $Data[$t + 2] -eq 13 -and $Data[$t + 3] -eq 10) {
                    $trailerEnd = $t + 4
                    break
                }
            }
            if ($trailerEnd -lt 0) {
                if ($AllowIncomplete) { return [pscustomobject]@{ Complete = $false; Bytes = ([byte[]]@()) } }
                throw 'Malformed chunked body: incomplete chunked trailers.'
            }
            if ($trailerEnd -ne $Data.Length) {
                throw 'Malformed chunked body: trailing bytes after chunked trailers.'
            }
            $sawTerminator = $true
            break
        }
        if (($pos + $chunkSize + 2) -gt $Data.Length) {
            if ($AllowIncomplete) { return [pscustomobject]@{ Complete = $false; Bytes = ([byte[]]@()) } }
            throw "Truncated chunked body: declared chunk $chunkSize exceeds available bytes."
        }
        $out.Write($Data, $pos, [int]$chunkSize)
        $pos += [int]$chunkSize
        if ($Data[$pos] -ne 13 -or $Data[$pos + 1] -ne 10) {
            throw 'Malformed chunked body: missing CRLF after chunk payload.'
        }
        $pos += 2
    }
    if (-not $sawTerminator) {
        if ($AllowIncomplete) { return [pscustomobject]@{ Complete = $false; Bytes = ([byte[]]@()) } }
        throw 'Truncated chunked body: missing terminating zero chunk.'
    }
    return [pscustomobject]@{ Complete = $true; Bytes = ([byte[]]$out.ToArray()) }
}

function Decode-StrictChunkedBytes {
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][byte[]]$Data)
    $res = Invoke-ChunkedDecoder -Data $Data
    return ,([byte[]]$res.Bytes)
}

function Wait-TaskWithDeadline {
    param(
        [Parameter(Mandatory = $true)][System.Threading.Tasks.Task]$Task,
        [Parameter(Mandatory = $true)][System.Diagnostics.Stopwatch]$Timer,
        [Parameter(Mandatory = $true)][int]$DeadlineMs,
        [Parameter(Mandatory = $true)][System.Threading.CancellationTokenSource]$Cts,
        [string]$Phase = 'pipe I/O'
    )
    $rem = $DeadlineMs - [int]$Timer.ElapsedMilliseconds
    if ($rem -le 0) {
        try { $Cts.Cancel() } catch {}
        throw [System.TimeoutException]::new("Mihomo pipe $Phase exceeded deadline ($DeadlineMs ms).")
    }
    if (-not $Task.Wait($rem)) {
        try { $Cts.Cancel() } catch {}
        throw [System.TimeoutException]::new("Mihomo pipe $Phase timed out after $DeadlineMs ms.")
    }
}

function Invoke-MihomoPipe {
    param(
        [Parameter(Mandatory = $true)][string]$Method,
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$ConfigYamlPath,
        [AllowEmptyString()][string]$BodyJson = '',
        [int]$ExpectedServerPid = 0,
        [int]$DeadlineMs = 5000,
        [int]$MaxResponseBytes = 2097152
    )

    $pipeInfo = Get-AuthorizedMihomoPipeInfo -ConfigYamlPath $ConfigYamlPath
    if ($null -eq $pipeInfo) {
        return $null
    }

    $secretInfo = Get-MihomoSecretInfo -ConfigYamlPath $ConfigYamlPath
    $bodyBytes = if ([string]::IsNullOrEmpty($BodyJson)) { [byte[]]@() } else { [System.Text.Encoding]::UTF8.GetBytes($BodyJson) }

    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    $cts = New-Object System.Threading.CancellationTokenSource($DeadlineMs)
    $pipe = New-Object System.IO.Pipes.NamedPipeClientStream('.', $pipeInfo.Leaf, [System.IO.Pipes.PipeDirection]::InOut, [System.IO.Pipes.PipeOptions]::Asynchronous)
    try {
        $connRem = [Math]::Max(1, $DeadlineMs - [int]$timer.ElapsedMilliseconds)
        $pipe.Connect($connRem)

        # Verify pipe server identity strictly BEFORE building/sending Authorization headers
        $serverPid = Test-TrustedMihomoProcess -Pipe $pipe -ExpectedServerPid $ExpectedServerPid

        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append("$Method $Path HTTP/1.1`r`n")
        [void]$sb.Append("Host: localhost`r`n")
        if ($secretInfo.HasSecret) {
            [void]$sb.Append("Authorization: Bearer $($secretInfo.Secret)`r`n")
        }
        [void]$sb.Append("Connection: close`r`n")
        if ($bodyBytes.Length -gt 0) {
            [void]$sb.Append("Content-Type: application/json`r`n")
            [void]$sb.Append("Content-Length: $($bodyBytes.Length)`r`n")
        }
        [void]$sb.Append("`r`n")
        $hdrBytes = [System.Text.Encoding]::ASCII.GetBytes($sb.ToString())

        $writeHdrTask = $pipe.WriteAsync($hdrBytes, 0, $hdrBytes.Length, $cts.Token)
        Wait-TaskWithDeadline -Task $writeHdrTask -Timer $timer -DeadlineMs $DeadlineMs -Cts $cts -Phase 'header write'
        if ($bodyBytes.Length -gt 0) {
            $writeBodyTask = $pipe.WriteAsync($bodyBytes, 0, $bodyBytes.Length, $cts.Token)
            Wait-TaskWithDeadline -Task $writeBodyTask -Timer $timer -DeadlineMs $DeadlineMs -Cts $cts -Phase 'body write'
        }
        $flushTask = $pipe.FlushAsync($cts.Token)
        Wait-TaskWithDeadline -Task $flushTask -Timer $timer -DeadlineMs $DeadlineMs -Cts $cts -Phase 'flush'

        $ms = New-Object System.IO.MemoryStream
        $buf = New-Object byte[] 4096
        $hdrEnd = -1
        $statusCode = 0
        $contentLength = -1
        $isChunked = $false
        $eofReached = $false

        while ($true) {
            $readTask = $pipe.ReadAsync($buf, 0, $buf.Length, $cts.Token)
            Wait-TaskWithDeadline -Task $readTask -Timer $timer -DeadlineMs $DeadlineMs -Cts $cts -Phase 'read'
            $n = $readTask.Result
            if ($n -le 0) {
                $eofReached = $true
                break
            }
            if (($ms.Length + $n) -gt $MaxResponseBytes) {
                throw "Mihomo HTTP response exceeded cap of $MaxResponseBytes bytes."
            }
            $ms.Write($buf, 0, $n)
            $allBytes = $ms.ToArray()

            if ($hdrEnd -lt 0 -and $allBytes.Length -ge 4) {
                for ($i = 0; $i -le ($allBytes.Length - 4); $i++) {
                    if ($allBytes[$i] -eq 13 -and $allBytes[$i + 1] -eq 10 -and $allBytes[$i + 2] -eq 13 -and $allBytes[$i + 3] -eq 10) {
                        $hdrEnd = $i
                        break
                    }
                }
                if ($hdrEnd -ge 0) {
                    $hdrText = [System.Text.Encoding]::ASCII.GetString($allBytes, 0, $hdrEnd)
                    $hdrLines = $hdrText -split "`r`n"
                    if ($hdrLines.Count -gt 0 -and $hdrLines[0] -match '^HTTP/\d+\.\d+\s+(\d{3})') {
                        $statusCode = [int]$Matches[1]
                    } else {
                        throw "Invalid HTTP status line from Mihomo pipe: '$($hdrLines[0])'"
                    }
                    foreach ($line in $hdrLines) {
                        if ($line -match '^(?i)Content-Length:\s*(\d+)\s*$') {
                            $contentLength = [int]$Matches[1]
                            if ($contentLength -gt $MaxResponseBytes) {
                                throw "Declared Content-Length ($contentLength) exceeds max response cap ($MaxResponseBytes)."
                            }
                        } elseif ($line -match '^(?i)Transfer-Encoding:\s*.*chunked') {
                            $isChunked = $true
                        }
                    }
                }
            }

            if ($hdrEnd -ge 0) {
                $rawBodyLen = $allBytes.Length - ($hdrEnd + 4)
                if ($statusCode -eq 204 -or $statusCode -eq 304) {
                    break
                }
                if ($isChunked) {
                    $slice = New-Object byte[] $rawBodyLen
                    if ($rawBodyLen -gt 0) {
                        [Array]::Copy($allBytes, $hdrEnd + 4, $slice, 0, $rawBodyLen)
                    }
                    if ((Invoke-ChunkedDecoder -Data $slice -AllowIncomplete).Complete) {
                        break
                    }
                } elseif ($contentLength -ge 0 -and $rawBodyLen -ge $contentLength) {
                    break
                }
            }
        }

        if ($hdrEnd -lt 0) {
            throw 'Premature EOF before complete HTTP response headers from Mihomo pipe.'
        }

        $finalBytes = $ms.ToArray()
        $rawBodyLen = $finalBytes.Length - ($hdrEnd + 4)
        $bodyText = ''

        if ($statusCode -ne 204 -and $statusCode -ne 304) {
            if ($isChunked) {
                $rawChunked = New-Object byte[] $rawBodyLen
                if ($rawBodyLen -gt 0) {
                    [Array]::Copy($finalBytes, $hdrEnd + 4, $rawChunked, 0, $rawBodyLen)
                }
                $decodedBytes = Decode-StrictChunkedBytes -Data $rawChunked
                $bodyText = [System.Text.Encoding]::UTF8.GetString($decodedBytes)
            } elseif ($contentLength -ge 0) {
                if ($rawBodyLen -lt $contentLength) {
                    throw "Truncated HTTP body from Mihomo pipe: expected $contentLength bytes, got $rawBodyLen (eof=$eofReached)."
                }
                if ($contentLength -gt 0) {
                    $bodyText = [System.Text.Encoding]::UTF8.GetString($finalBytes, $hdrEnd + 4, $contentLength)
                }
            } else {
                if (-not $eofReached) {
                    throw 'Unexpected termination reading unframed HTTP body without EOF.'
                }
                if ($rawBodyLen -gt 0) {
                    $bodyText = [System.Text.Encoding]::UTF8.GetString($finalBytes, $hdrEnd + 4, $rawBodyLen)
                }
            }
        }

        if ($statusCode -eq 401 -or $statusCode -eq 403) {
            throw "MIHOMO_AUTH_ERROR:HTTP_$statusCode"
        }

        return [pscustomobject]@{
            StatusCode = $statusCode
            Body = $bodyText
            ServerPid = $serverPid
            PipeLeaf = $pipeInfo.Leaf
        }
    } finally {
        $cts.Dispose()
        $pipe.Dispose()
    }
}

function Get-MetaAdapterState {
    try {
        $all = @(Get-NetAdapter -ErrorAction Stop)
    } catch {
        return [pscustomobject]@{ Status = 'Error'; Reason = $_.Exception.Message }
    }
    $meta = @($all | Where-Object { $_.Name -eq 'Meta' })
    if ($meta.Count -eq 0) {
        return [pscustomobject]@{ Status = 'Absent'; Reason = 'Meta adapter not present' }
    }
    if (@($meta | Where-Object { $_.Status -eq 'Up' }).Count -gt 0) {
        return [pscustomobject]@{ Status = 'Up'; Reason = 'Meta adapter is Up' }
    }
    return [pscustomobject]@{ Status = 'Down'; Reason = "Meta adapter status=$($meta[0].Status)" }
}

function Get-MihomoTunRuntimeState {
    param(
        [Parameter(Mandatory = $true)][string]$ConfigYamlPath,
        [int]$ExpectedServerPid = 0
    )

    $pipeInfo = Get-AuthorizedMihomoPipeInfo -ConfigYamlPath $ConfigYamlPath
    if ($null -eq $pipeInfo) {
        $procs = @()
        try {
            $procs = @(Get-Process -ErrorAction Stop | Where-Object { $_.ProcessName -in @('clash-verge', 'verge-mihomo') })
        } catch {
            return [pscustomobject]@{
                Status = 'Unknown'
                Config = $null
                ServerPid = 0
                ExcludesOk = $false
                MissingExcludes = @($script:DualNetRequiredExcludes)
                Reason = "Process enumeration error while pipe unavailable: $($_.Exception.Message)"
            }
        }
        $metaState = Get-MetaAdapterState
        if ($procs.Count -eq 0 -and ($metaState.Status -in @('Absent', 'Down'))) {
            return [pscustomobject]@{
                Status = 'ConfirmedAbsent'
                Config = $null
                ServerPid = 0
                ExcludesOk = $false
                MissingExcludes = @($script:DualNetRequiredExcludes)
                Reason = 'No authorized pipe, no Clash/Mihomo process, and Meta adapter confirmed absent/down'
            }
        }
        return [pscustomobject]@{
            Status = 'Unknown'
            Config = $null
            ServerPid = 0
            ExcludesOk = $false
            MissingExcludes = @($script:DualNetRequiredExcludes)
            Reason = "Mihomo pipe unavailable (procs=$($procs.Count), meta=$($metaState.Status): $($metaState.Reason))"
        }
    }

    try {
        $resp = Invoke-MihomoPipe -Method 'GET' -Path '/configs' -ConfigYamlPath $ConfigYamlPath -ExpectedServerPid $ExpectedServerPid
        if ($null -eq $resp) {
            return [pscustomobject]@{ Status = 'Unknown'; Config = $null; ServerPid = 0; ExcludesOk = $false; MissingExcludes = @($script:DualNetRequiredExcludes); Reason = 'Authorized pipe disappeared during GET /configs' }
        }
        if ($resp.StatusCode -lt 200 -or $resp.StatusCode -ge 300) {
            return [pscustomobject]@{ Status = 'Unknown'; Config = $null; ServerPid = $resp.ServerPid; ExcludesOk = $false; MissingExcludes = @($script:DualNetRequiredExcludes); Reason = "GET /configs returned HTTP $($resp.StatusCode)" }
        }
        $cfg = $resp.Body | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $cfg -or $null -eq $cfg.tun -or -not ($cfg.tun.PSObject.Properties.Name -contains 'enable')) {
            return [pscustomobject]@{ Status = 'Unknown'; Config = $null; ServerPid = $resp.ServerPid; ExcludesOk = $false; MissingExcludes = @($script:DualNetRequiredExcludes); Reason = 'GET /configs response missing tun.enable schema' }
        }
        $enableVal = $cfg.tun.enable
        if (-not ($enableVal -is [bool])) {
            return [pscustomobject]@{ Status = 'Unknown'; Config = $null; ServerPid = $resp.ServerPid; ExcludesOk = $false; MissingExcludes = @($script:DualNetRequiredExcludes); Reason = "tun.enable is not a JSON Boolean ($($enableVal.GetType().FullName))" }
        }

        if ($enableVal) {
            $activeExcludes = @($cfg.tun.'route-exclude-address')
            $missing = @()
            foreach ($cidr in $script:DualNetRequiredExcludes) {
                if ($activeExcludes -notcontains $cidr) {
                    $missing += $cidr
                }
            }
            return [pscustomobject]@{
                Status = 'ConfirmedOn'
                Config = $cfg
                ServerPid = $resp.ServerPid
                ExcludesOk = ($missing.Count -eq 0)
                MissingExcludes = $missing
                Reason = if ($missing.Count -eq 0) { 'TUN enabled with all required exclusions' } else { "Missing route-exclude-address entries: $($missing -join ',')" }
            }
        } else {
            return [pscustomobject]@{
                Status = 'ConfirmedOff'
                Config = $cfg
                ServerPid = $resp.ServerPid
                ExcludesOk = $true
                MissingExcludes = @()
                Reason = 'TUN explicitly disabled'
            }
        }
    } catch {
        return [pscustomobject]@{
            Status = 'Unknown'
            Config = $null
            ServerPid = 0
            ExcludesOk = $false
            MissingExcludes = @($script:DualNetRequiredExcludes)
            Reason = $_.Exception.Message
        }
    }
}

function Invoke-DualNetDnsFlush {
    try {
        Clear-DnsClientCache -ErrorAction Stop
        return [pscustomobject]@{
            Success = $true
            ExitCode = 0
            Output = 'Cleared via Clear-DnsClientCache'
        }
    } catch {
        $clearErr = $_.Exception.Message
        $outLines = @(& ipconfig.exe /flushdns 2>&1 | ForEach-Object { [string]$_ })
        $rc = $LASTEXITCODE
        if ($rc -eq 0) {
            return [pscustomobject]@{
                Success = $true
                ExitCode = 0
                Output = ($outLines -join ' ').Trim()
            }
        }
        return [pscustomobject]@{
            Success = $false
            ExitCode = if ($rc -ne 0) { $rc } else { 1 }
            Output = "Clear-DnsClientCache: $clearErr; ipconfig: $(($outLines -join ' ').Trim())"
        }
    }
}
