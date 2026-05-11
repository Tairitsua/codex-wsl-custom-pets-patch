param(
    [switch]$Launch,
    [switch]$StopExistingCodex,
    [switch]$Restore,
    [string]$PackageName = "OpenAI.Codex",
    [string]$PatchRoot = (Join-Path $env:LOCALAPPDATA "CodexWslCustomPetsPatch"),
    [string]$ShortcutPath = (Join-Path (Get-Location).Path "Codex Patched.lnk")
)

$ErrorActionPreference = "Stop"

function Get-FullPath([string]$Path) {
    return [System.IO.Path]::GetFullPath($Path)
}

function Assert-UnderDirectory([string]$Path, [string]$Root) {
    $fullPath = Get-FullPath $Path
    $fullRoot = (Get-FullPath $Root).TrimEnd("\")
    $prefix = "$fullRoot\"
    if ($fullPath -ne $fullRoot -and -not $fullPath.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to operate outside patch root: $fullPath"
    }
}

function Remove-DirectoryIfPresent([string]$Path, [string]$Root) {
    Assert-UnderDirectory $Path $Root
    if (Test-Path -LiteralPath $Path) {
        Remove-Item -LiteralPath $Path -Recurse -Force
    }
}

function Remove-ShortcutIfPresent([string]$Path) {
    $fullPath = Get-FullPath $Path
    if ([System.IO.Path]::GetExtension($fullPath) -ne ".lnk") {
        throw "Refusing to remove non-shortcut path: $fullPath"
    }
    if (Test-Path -LiteralPath $fullPath) {
        Remove-Item -LiteralPath $fullPath -Force
    }
}

function Require-Command([string]$Name) {
    $command = Get-Command $Name -ErrorAction SilentlyContinue
    if ($null -eq $command) {
        throw "Required command not found: $Name"
    }
    return $command
}

function Invoke-Robocopy([string]$Source, [string]$Destination) {
    Require-Command "robocopy" | Out-Null

    & robocopy $Source $Destination /E /NFL /NDL /NJH /NJS /NP | Out-Host
    if ($LASTEXITCODE -ge 8) {
        throw "robocopy failed with exit code $LASTEXITCODE"
    }
}

function Read-Exact([System.IO.Stream]$Stream, [byte[]]$Buffer, [int]$Count) {
    $offset = 0
    while ($offset -lt $Count) {
        $read = $Stream.Read($Buffer, $offset, $Count - $offset)
        if ($read -le 0) {
            throw "Unexpected end of stream."
        }
        $offset += $read
    }
}

function Convert-BytesToLowerHex([byte[]]$Bytes) {
    return -join ($Bytes | ForEach-Object { $_.ToString("x2") })
}

function Get-AsarHeaderIntegrityHash([string]$AsarPath) {
    $stream = [System.IO.File]::OpenRead($AsarPath)
    try {
        $sizeBuffer = [byte[]]::new(8)
        Read-Exact $stream $sizeBuffer $sizeBuffer.Length

        $headerSize = [System.BitConverter]::ToUInt32($sizeBuffer, 4)
        if ($headerSize -gt [int]::MaxValue) {
            throw "ASAR header is too large to hash safely: $headerSize bytes"
        }

        $headerBuffer = [byte[]]::new([int]$headerSize)
        Read-Exact $stream $headerBuffer $headerBuffer.Length

        $headerStringLength = [System.BitConverter]::ToInt32($headerBuffer, 4)
        if ($headerStringLength -lt 0 -or 8 + $headerStringLength -gt $headerBuffer.Length) {
            throw "Invalid ASAR header string length: $headerStringLength"
        }

        $sha256 = [System.Security.Cryptography.SHA256]::Create()
        try {
            $hash = $sha256.ComputeHash($headerBuffer, 8, $headerStringLength)
        } finally {
            $sha256.Dispose()
        }
        return Convert-BytesToLowerHex $hash
    } finally {
        $stream.Dispose()
    }
}

function Get-EmbeddedAsarIntegrityHash([string]$ExePath) {
    $text = [System.Text.Encoding]::ASCII.GetString([System.IO.File]::ReadAllBytes($ExePath))
    $matches = [regex]::Matches($text, 'resources\\\\app\.asar","alg":"SHA256","value":"([a-f0-9]{64})"')
    if ($matches.Count -ne 1) {
        throw "Expected exactly one embedded app.asar integrity hash in Codex.exe; found $($matches.Count)."
    }
    return $matches[0].Groups[1].Value
}

function Stop-ExistingCodexProcesses([string]$InstallLocation, [string]$PatchRoot) {
    $installRoot = Get-FullPath $InstallLocation
    $patchRootFull = Get-FullPath $PatchRoot

    $targets = Get-CimInstance Win32_Process |
        Where-Object {
            $_.Name -eq "Codex.exe" -and
            $_.ExecutablePath -and
            (
                $_.ExecutablePath.StartsWith($installRoot, [System.StringComparison]::OrdinalIgnoreCase) -or
                $_.ExecutablePath.StartsWith($patchRootFull, [System.StringComparison]::OrdinalIgnoreCase)
            )
        }

    if ($null -eq $targets -or @($targets).Count -eq 0) {
        return
    }

    Write-Host "Stopping running Codex Desktop processes..."
    foreach ($process in @($targets)) {
        Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Seconds 2
}

function Find-ByteSequenceOffsets([byte[]]$Bytes, [byte[]]$Pattern) {
    $offsets = New-Object System.Collections.Generic.List[int]
    if ($Pattern.Length -eq 0 -or $Bytes.Length -lt $Pattern.Length) {
        return $offsets
    }

    $index = 0
    while ($index -lt $Bytes.Length) {
        $index = [Array]::IndexOf($Bytes, $Pattern[0], $index)
        if ($index -lt 0) {
            break
        }
        if ($index + $Pattern.Length -le $Bytes.Length) {
            $matched = $true
            for ($i = 1; $i -lt $Pattern.Length; $i++) {
                if ($Bytes[$index + $i] -ne $Pattern[$i]) {
                    $matched = $false
                    break
                }
            }
            if ($matched) {
                $offsets.Add($index)
            }
        }
        $index += 1
    }
    return $offsets
}

function Replace-ByteSequence([byte[]]$Bytes, [byte[]]$OldBytes, [byte[]]$NewBytes) {
    $offsets = Find-ByteSequenceOffsets $Bytes $OldBytes
    if ($offsets.Count -ne 1) {
        throw "Expected exactly one custom pet/avatar loader byte sequence; found $($offsets.Count)."
    }

    $offset = $offsets[0]
    $prefixLength = $offset
    $suffixOffset = $offset + $OldBytes.Length
    $suffixLength = $Bytes.Length - $suffixOffset
    $result = [byte[]]::new($Bytes.Length - $OldBytes.Length + $NewBytes.Length)

    [Array]::Copy($Bytes, 0, $result, 0, $prefixLength)
    [Array]::Copy($NewBytes, 0, $result, $prefixLength, $NewBytes.Length)
    [Array]::Copy($Bytes, $suffixOffset, $result, $prefixLength + $NewBytes.Length, $suffixLength)
    return $result
}

function Update-AsarIntegrityHash([string]$ExePath, [string]$OldHash, [string]$NewHash) {
    $old = $OldHash.ToLowerInvariant()
    $new = $NewHash.ToLowerInvariant()
    if ($old -eq $new) {
        return
    }
    if ($old.Length -ne 64 -or $new.Length -ne 64) {
        throw "Unexpected SHA-256 hash length while updating ASAR integrity."
    }

    $encoding = [System.Text.Encoding]::ASCII
    $oldBytes = $encoding.GetBytes($old)
    $newBytes = $encoding.GetBytes($new)
    $bytes = [System.IO.File]::ReadAllBytes($ExePath)
    $offsets = Find-ByteSequenceOffsets $bytes $oldBytes
    if ($offsets.Count -eq 0) {
        throw "Original ASAR integrity hash not found in patched Codex.exe: $old"
    }

    foreach ($offset in $offsets) {
        [Array]::Copy($newBytes, 0, $bytes, $offset, $newBytes.Length)
    }
    [System.IO.File]::WriteAllBytes($ExePath, $bytes)
    Write-Host "Updated ASAR integrity hash in patched Codex.exe ($($offsets.Count) occurrence(s))."
}

function Test-JavaScriptSyntax([string]$Path) {
    $node = Get-Command "node" -ErrorAction SilentlyContinue
    if ($null -eq $node) {
        Write-Host "node not found; skipping JavaScript syntax check."
        return
    }

    & $node.Source --check $Path
    if ($LASTEXITCODE -ne 0) {
        throw "JavaScript syntax check failed after patching: $Path"
    }
}

function Start-CodexApp([string]$AppPath) {
    $exe = Join-Path $AppPath "Codex.exe"
    if (-not (Test-Path -LiteralPath $exe)) {
        throw "Codex.exe not found: $exe"
    }

    Write-Host "Launching patched Codex..."
    $process = Start-Process `
        -FilePath $exe `
        -WorkingDirectory $AppPath `
        -PassThru

    Write-Host "Patched Codex process id: $($process.Id)"
}

function New-CodexShortcut([string]$ShortcutPath, [string]$AppPath) {
    $shortcutFullPath = Get-FullPath $ShortcutPath
    if ([System.IO.Path]::GetExtension($shortcutFullPath) -ne ".lnk") {
        throw "ShortcutPath must point to a .lnk file: $shortcutFullPath"
    }

    $exe = Join-Path $AppPath "Codex.exe"
    if (-not (Test-Path -LiteralPath $exe)) {
        throw "Codex.exe not found: $exe"
    }

    $shortcutParent = Split-Path -Parent $shortcutFullPath
    if ($shortcutParent) {
        New-Item -ItemType Directory -Path $shortcutParent -Force | Out-Null
    }

    $shellType = [type]::GetTypeFromProgID("WScript.Shell")
    if ($null -eq $shellType) {
        throw "WScript.Shell COM object is not available; cannot create shortcut."
    }

    $shell = [Activator]::CreateInstance($shellType)
    $shortcut = $shell.CreateShortcut($shortcutFullPath)
    $shortcut.TargetPath = $exe
    $shortcut.WorkingDirectory = $AppPath
    $shortcut.IconLocation = "$exe,0"
    $shortcut.Description = "Launch patched Codex Desktop"
    $shortcut.Save()

    Write-Host "Created shortcut:"
    Write-Host $shortcutFullPath
}

$package = Get-AppxPackage -Name $PackageName
if ($null -eq $package) {
    throw "Codex package not found: $PackageName"
}

$sourceApp = Join-Path $package.InstallLocation "app"
if (-not (Test-Path -LiteralPath $sourceApp)) {
    throw "Codex app directory not found: $sourceApp"
}

$packagePatchRoot = Get-FullPath (Join-Path $PatchRoot $package.PackageFullName)
$patchedApp = Join-Path $packagePatchRoot "app"
$extractDir = Join-Path $packagePatchRoot "asar"
$shortcutFullPath = Get-FullPath $ShortcutPath

if ($StopExistingCodex) {
    Stop-ExistingCodexProcesses $package.InstallLocation $PatchRoot
}

if ($Restore) {
    Remove-DirectoryIfPresent $packagePatchRoot $PatchRoot
    Remove-ShortcutIfPresent $shortcutFullPath
    Write-Host "Removed patched Codex copy:"
    Write-Host $packagePatchRoot
    Write-Host "Removed shortcut:"
    Write-Host $shortcutFullPath
    return
}

Require-Command "npx" | Out-Null

New-Item -ItemType Directory -Path $packagePatchRoot -Force | Out-Null
Remove-DirectoryIfPresent $patchedApp $packagePatchRoot
Remove-DirectoryIfPresent $extractDir $packagePatchRoot
New-Item -ItemType Directory -Path $patchedApp -Force | Out-Null

Write-Host "Copying Codex app to patched directory..."
Invoke-Robocopy $sourceApp $patchedApp

$asarPath = Join-Path $patchedApp "resources\app.asar"
if (-not (Test-Path -LiteralPath $asarPath)) {
    throw "app.asar not found in patched copy: $asarPath"
}

$copiedExe = Join-Path $patchedApp "Codex.exe"
if (-not (Test-Path -LiteralPath $copiedExe)) {
    throw "Codex.exe not found in patched copy: $copiedExe"
}

$originalAsarHash = Get-AsarHeaderIntegrityHash $asarPath
$embeddedAsarHash = Get-EmbeddedAsarIntegrityHash $copiedExe
if ($embeddedAsarHash -ne $originalAsarHash) {
    throw "Copied Codex.exe ASAR integrity hash ($embeddedAsarHash) does not match copied app.asar header hash ($originalAsarHash)."
}

Write-Host "Extracting copied app.asar..."
New-Item -ItemType Directory -Path $extractDir -Force | Out-Null
& npx --yes '@electron/asar' extract $asarPath $extractDir
if ($LASTEXITCODE -ne 0) {
    throw "ASAR extract failed with exit code $LASTEXITCODE"
}

$bundle = Get-ChildItem -LiteralPath $extractDir -Recurse -Filter "workspace-root-drop-handler-*.js" |
    Select-Object -First 1
if ($null -eq $bundle) {
    throw "workspace-root-drop-handler bundle not found in extracted ASAR."
}

$old = 'let n=We({preferWsl:t,hostConfig:e.hostConfig}),r=await e.platformPath(),i=r.join(n,`pets`),a=r.join(n,`avatars`);'
$new = 'let n=We({preferWsl:t,hostConfig:e.hostConfig}),r=await e.platformPath();r.join(n,`pets`).includes(`/`)&&/^[a-zA-Z]:[\\/]/.test(n)&&(n=Ue(n));let i=r.join(n,`pets`),a=r.join(n,`avatars`);'

$encoding = [System.Text.Encoding]::ASCII
$oldBytes = $encoding.GetBytes($old)
$newBytes = $encoding.GetBytes($new)
$bundleBytes = [System.IO.File]::ReadAllBytes($bundle.FullName)
if ((Find-ByteSequenceOffsets $bundleBytes $newBytes).Count -eq 1) {
    Write-Host "Custom pet/avatar loader is already patched."
} elseif ((Find-ByteSequenceOffsets $bundleBytes $oldBytes).Count -eq 1) {
    Write-Host "Patching custom pet/avatar loader..."
    [System.IO.File]::WriteAllBytes($bundle.FullName, (Replace-ByteSequence $bundleBytes $oldBytes $newBytes))
} else {
    throw "Expected custom pet/avatar loader code not found. Codex bundle shape may have changed."
}
Test-JavaScriptSyntax $bundle.FullName

Copy-Item -LiteralPath $asarPath -Destination "$asarPath.bak" -Force

Write-Host "Repacking copied app.asar..."
& npx --yes '@electron/asar' pack $extractDir $asarPath
if ($LASTEXITCODE -ne 0) {
    throw "ASAR pack failed with exit code $LASTEXITCODE"
}

$patchedAsarHash = Get-AsarHeaderIntegrityHash $asarPath
Update-AsarIntegrityHash $copiedExe $embeddedAsarHash $patchedAsarHash

$updatedAsarHash = Get-EmbeddedAsarIntegrityHash $copiedExe
if ($updatedAsarHash -ne $patchedAsarHash) {
    throw "Patched Codex.exe ASAR integrity hash was not updated correctly."
}

New-CodexShortcut $shortcutFullPath $patchedApp

Write-Host "Patched app directory:"
Write-Host $patchedApp

if ($Launch) {
    Start-CodexApp $patchedApp
}
