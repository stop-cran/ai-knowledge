<#
.SYNOPSIS
Delivers a signed release APK, bound to a verified-fresh commit, to the owner's phone over USB (MTP).

.DESCRIPTION
Steps, in order; each refusal exits with a distinct code and prints one JSON report on stdout:
  1. Load the local config (outside git) and the settings for this repository.
  2. Freshness: git fetch, then require a clean worktree and HEAD equal to
     origin/<default branch> (or the hex SHA in -Commit). -Pull fast-forwards a clean
     checkout of the default branch (or a detached HEAD) that is behind; -DryRun only reports it.
  3. APK: build it with -Build, or accept an existing APK only if it is bound to that commit
     (a provenance sidecar naming the commit, or without a sidecar -<sha7> in its file name).
  4. Inspect it with aapt2/apksigner: package, versionName and the signing certificates;
     every signer must equal the configured certSha256.
  5. Name it <app>-<versionName>-<sha7>[<Suffix>].apk and keep a master copy in releaseDir.
     An existing master file is reused only if its SHA-256 is identical; never overwritten.
  6. Select the phone from the saved device record (name, USB VID/PID). Without a record,
     or when it matches nothing, list candidates and exit 3; rerun with -Device to save one.
  7. Copy to <storage>\<folder> (default Internal storage\Download). If that name, with or
     without .apk, is already there with another size -> exit 5. The phone file (existing or
     just copied) is read back to %TEMP% and its SHA-256 must equal the master's: an existing
     match is already present (exit 0), an existing mismatch exit 5, a bad fresh copy exit 4.
     Nothing on the phone or in the master folder is overwritten or deleted.

Exit codes: 0 delivered, already present, or planned (-DryRun); 1 unexpected error or failed
build; 2 stale or dirty checkout; 3 choose a device; 4 device not ready, copy timed out, phone file unreadable,
or a fresh copy read back different; 5 a different file with that name exists; 6 config, package or signature
problem; 7 no APK bound to the commit; 8 invalid combination of parameters.

.PARAMETER RepoPath
The Android repository checkout (any folder inside it). Defaults to the current directory.

.PARAMETER Commit
Deliver this commit (hex SHA, 7-40 characters) instead of origin/<default branch>.
HEAD must equal it. The report marks target=explicit.

.PARAMETER Apk
An already-built APK. It must be bound to the commit (see step 3).

.PARAMETER Build
Run gradlew :<module>:assembleRelease. Callers that gate Gradle runs must obtain consent first.
With -DryRun the build is skipped and freshness and the device are checked.

.PARAMETER Pull
Fast-forward the default branch (or a detached HEAD) to origin/<default branch> first.

.PARAMETER NoFetch
Skip git fetch (offline). The report marks fetched=false.

.PARAMETER Device
Exact MTP name of the phone to use; saved as the device record after it is found.

.PARAMETER Suffix
Appended to the base name before .apk, for example -test1, to avoid a collision deliberately.

.PARAMETER NoDevice
Stop after the master copy.

.PARAMETER DryRun
Check everything and select the device, but write nothing: no pull, build, master copy,
phone copy or config change.

.PARAMETER ConfigPath
Defaults to $env:APK_DELIVERY_CONFIG, then ~\.apk-delivery\config.json.

.PARAMETER CopyTimeoutSec
How long to wait for the phone to report the full size. Default 180.

.EXAMPLE
.\Deliver-Apk.ps1 -RepoPath C:\src\md-reader-android -DryRun
#>
[CmdletBinding()]
param(
    [string]$RepoPath = (Get-Location).Path,
    [string]$Commit,
    [string]$Apk,
    [switch]$Build,
    [switch]$Pull,
    [switch]$NoFetch,
    [string]$Device,
    [string]$Suffix = '',
    [switch]$NoDevice,
    [switch]$DryRun,
    [string]$ConfigPath,
    [int]$CopyTimeoutSec = 180
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Stop-Delivery([int]$Code, [string]$Message) {
    $ex = New-Object System.Exception $Message
    $ex.Data['DeliveryExit'] = $Code
    throw $ex
}

function Invoke-Git([string]$Repo, [string[]]$Arguments, [switch]$AllowFailure) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $output = & git -C $Repo @Arguments 2>&1 }
    finally { $ErrorActionPreference = $previous }
    $text = (@($output) | ForEach-Object { "$_" }) -join "`n"
    if ($LASTEXITCODE -ne 0 -and -not $AllowFailure) {
        Stop-Delivery 1 "git $($Arguments -join ' ') failed: $text"
    }
    return $text.Trim()
}

function Test-Property($Object, [string]$Name) {
    # Works under StrictMode for empty objects, where .PSObject.Properties.Name throws.
    return ($null -ne $Object) -and ($null -ne $Object.PSObject.Properties[$Name])
}

function Get-Setting($Object, [string]$Name, $Default = $null) {
    if ((Test-Property $Object $Name) -and $null -ne $Object.$Name -and "$($Object.$Name)" -ne '') { return $Object.$Name }
    return $Default
}

function Get-DefaultConfigPath {
    if ($env:APK_DELIVERY_CONFIG) { return $env:APK_DELIVERY_CONFIG }
    return Join-Path $HOME '.apk-delivery\config.json'
}

function Read-DeliveryConfig([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        Stop-Delivery 6 "Config $Path does not exist. Create it from reference/config.example.json (repos.<repo>.app and certSha256)."
    }
    try { $config = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json }
    catch { Stop-Delivery 6 "Config $Path is not valid JSON: $($_.Exception.Message)" }
    foreach ($name in 'device', 'repos') {
        if (-not (Test-Property $config $name)) { $config | Add-Member -NotePropertyName $name -NotePropertyValue $null }
    }
    if ($null -eq $config.repos) { $config.repos = New-Object psobject }
    return $config
}

function Save-DeviceRecord([string]$Path, $Config, $Candidate, [string]$Storage, [string]$Folder) {
    $record = [pscustomobject]@{
        name = $Candidate.Name; vendorId = $Candidate.VendorId; productId = $Candidate.ProductId
        storage = $Storage; folder = $Folder
    }
    $Config.device = $record
    $temp = "$Path.tmp"
    [IO.File]::WriteAllText($temp, ($Config | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding $false))
    Move-Item -LiteralPath $temp -Destination $Path -Force
    return $record
}

function Get-RepoKey([string]$Repo) {
    $url = Invoke-Git $Repo @('remote', 'get-url', 'origin')
    $leaf = ($url.TrimEnd('/', '\') -split '[/\\:]')[-1]
    return ($leaf -replace '\.git$', '')
}

function ConvertTo-Digest([string]$Value) { return ($Value -replace '[^0-9A-Fa-f]', '').ToLowerInvariant() }

function Get-RepoSettings($Config, [string]$Key, [string]$ConfigPath) {
    if (-not (Test-Property $Config.repos $Key)) {
        Stop-Delivery 6 "No settings for repository '$Key' in $ConfigPath. Add repos.$Key with at least app and certSha256."
    }
    $settings = $Config.repos.$Key
    foreach ($required in 'app', 'certSha256') {
        if (-not (Get-Setting $settings $required)) { Stop-Delivery 6 "repos.$Key.$required is missing in $ConfigPath." }
    }
    if ((ConvertTo-Digest $settings.certSha256) -notmatch '^[0-9a-f]{64}$') {
        Stop-Delivery 6 "repos.$Key.certSha256 in $ConfigPath is not a 64-digit SHA-256 (placeholder?)."
    }
    return $settings
}

function Get-DefaultBranch([string]$Repo, $Settings) {
    $configured = Get-Setting $Settings 'defaultBranch'
    if ($configured) { return $configured }
    $head = Invoke-Git $Repo @('symbolic-ref', '--quiet', '--short', 'refs/remotes/origin/HEAD') -AllowFailure
    if ($head -match '^origin/(.+)$') { return $Matches[1] }
    return 'main'
}

function Test-Freshness([string]$Repo, [string]$DefaultBranch, [string]$Commit, [switch]$Fetch, [switch]$Pull, [switch]$DryRun) {
    if ($Fetch) { Invoke-Git $Repo @('fetch', '--quiet', 'origin') | Out-Null }
    $targetRef = if ($Commit) { $Commit } else { "origin/$DefaultBranch" }
    $target = Invoke-Git $Repo @('rev-parse', '--verify', '--quiet', "$targetRef^{commit}") -AllowFailure
    if ($target -notmatch '^[0-9a-f]{40}$') { Stop-Delivery 2 "Cannot resolve $targetRef." }
    $dirty = Invoke-Git $Repo @('status', '--porcelain', '--untracked-files=normal')
    if ($dirty) { Stop-Delivery 2 "The worktree is not clean:`n$dirty" }
    $head = Invoke-Git $Repo @('rev-parse', 'HEAD')
    $pullInfo = $null
    if ($head -ne $target -and $Pull) {
        $branch = Invoke-Git $Repo @('symbolic-ref', '--quiet', '--short', 'HEAD') -AllowFailure
        if ($branch -and $branch -ne $DefaultBranch) {
            Stop-Delivery 2 "-Pull only fast-forwards '$DefaultBranch' or a detached HEAD; '$branch' is checked out."
        }
        Invoke-Git $Repo @('merge-base', '--is-ancestor', $head, $target) -AllowFailure | Out-Null
        if ($LASTEXITCODE -ne 0) { Stop-Delivery 2 "HEAD $head has commits that are not in $targetRef; refusing to pull." }
        $pullInfo = [ordered]@{ from = $head; to = $target; done = (-not $DryRun) }
        if (-not $DryRun) {
            Invoke-Git $Repo @('merge', '--ff-only', '--quiet', $target) | Out-Null
            $head = Invoke-Git $Repo @('rev-parse', 'HEAD')
        }
        else { $head = $target }
    }
    if ($head -ne $target) {
        Stop-Delivery 2 "HEAD $head is not $targetRef ($target). Check out or pull that commit (or use -Pull)."
    }
    return [pscustomobject]@{ Sha = $target; Pull = $pullInfo }
}

function Get-ApkName([string]$App, [string]$VersionName, [string]$Sha, [string]$Suffix = '') {
    if ($Sha -notmatch '^[0-9a-f]{7,40}$') { throw "Not a commit SHA: $Sha" }
    $name = "$App-$VersionName-$($Sha.Substring(0, 7))$Suffix.apk"
    if ($name -match '[\\/:*?"<>|\s]' -or -not $App -or -not $VersionName) {
        Stop-Delivery 6 "Invalid APK name '$name' (app '$App', versionName '$VersionName', suffix '$Suffix')."
    }
    return $name
}

function Get-FileSha256([string]$Path) {
    $sha = [Security.Cryptography.SHA256]::Create()
    $stream = [IO.File]::OpenRead($Path)
    try { return ([BitConverter]::ToString($sha.ComputeHash($stream)) -replace '-', '').ToLowerInvariant() }
    finally { $stream.Dispose(); $sha.Dispose() }
}

function Get-BuildToolsDir($Config) {
    $roots = @((Get-Setting $Config 'sdkDir'), $env:ANDROID_HOME, $env:ANDROID_SDK_ROOT,
        $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'Android\Sdk' })) | Where-Object { $_ }
    foreach ($root in $roots) {
        $tools = Join-Path $root 'build-tools'
        if (-not (Test-Path -LiteralPath $tools)) { continue }
        $dir = Get-ChildItem -LiteralPath $tools -Directory |
            Where-Object { (Test-Path (Join-Path $_.FullName 'apksigner.bat')) -and (Test-Path (Join-Path $_.FullName 'aapt2.exe')) } |
            Sort-Object { try { [version]($_.Name -replace '-.*$', '') } catch { [version]'0.0' } } -Descending |
            Select-Object -First 1
        if ($dir) { return $dir.FullName }
    }
    Stop-Delivery 6 'Android build-tools with apksigner and aapt2 not found; set sdkDir in the config or ANDROID_HOME.'
}

function Invoke-Tool([string]$Path, [string[]]$Arguments) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $output = & $Path @Arguments 2>&1 }
    finally { $ErrorActionPreference = $previous }
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Text = ((@($output) | ForEach-Object { "$_" }) -join "`n") }
}

function ConvertFrom-Badging([string]$Text) {
    # Case-sensitive and anchored on a space: platformBuildVersionName also ends in "VersionName".
    if ($Text -cmatch "(?m)^package: name='([^']+)'[^\r\n]*? versionName='([^']*)'") {
        return [pscustomobject]@{ Package = $Matches[1]; VersionName = $Matches[2] }
    }
    return $null
}

function Get-ApkInfo([string]$Path, $Config) {
    $tools = Get-BuildToolsDir $Config
    $badging = Invoke-Tool (Join-Path $tools 'aapt2.exe') @('dump', 'badging', $Path)
    $parsed = ConvertFrom-Badging $badging.Text
    if ($badging.ExitCode -ne 0 -or -not $parsed) {
        Stop-Delivery 6 "aapt2 could not read $Path`: $($badging.Text)"
    }
    $certs = Invoke-Tool (Join-Path $tools 'apksigner.bat') @('verify', '--print-certs', $Path)
    $digests = @([regex]::Matches($certs.Text, 'certificate SHA-256 digest:\s*([0-9A-Fa-f:]+)') | ForEach-Object { ConvertTo-Digest $_.Groups[1].Value })
    if ($certs.ExitCode -ne 0 -or $digests.Count -eq 0) {
        Stop-Delivery 6 "apksigner verify failed for $Path (is it signed?): $($certs.Text)"
    }
    return [pscustomobject]@{ Package = $parsed.Package; VersionName = $parsed.VersionName; CertSha256 = @($digests | Select-Object -Unique) }
}

function Select-BuildOutput([string]$OutDir) {
    # Picks the APK Gradle reports, whether or not this run rewrote it (UP-TO-DATE keeps old files).
    $metadata = Join-Path $OutDir 'output-metadata.json'
    if (Test-Path -LiteralPath $metadata) {
        $files = @((Get-Content -LiteralPath $metadata -Raw | ConvertFrom-Json).elements | ForEach-Object { $_.outputFile })
        if ($files.Count -eq 1) { return Join-Path $OutDir $files[0] }
    }
    $apks = @(Get-ChildItem -LiteralPath $OutDir -Filter '*.apk' -File -ErrorAction SilentlyContinue)
    if ($apks.Count -ne 1) { Stop-Delivery 1 "Expected one APK in $OutDir, found $($apks.Count)." }
    return $apks[0].FullName
}

function Invoke-ReleaseBuild([string]$Repo, $Settings, $Config) {
    $module = Get-Setting $Settings 'module' 'app'
    Push-Location $Repo
    try {
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        # Gradle output goes to stderr so stdout carries only the JSON report.
        & .\gradlew.bat --no-daemon ":$($module):assembleRelease" 2>&1 | ForEach-Object { [Console]::Error.WriteLine("$_") }
        $code = $LASTEXITCODE
        $ErrorActionPreference = $previous
    }
    finally { Pop-Location }
    if ($code -ne 0) { Stop-Delivery 1 "Gradle assembleRelease failed with exit code $code." }
    $apk = Select-BuildOutput (Join-Path $Repo "$module\build\outputs\apk\release")
    if ((Split-Path -Leaf $apk) -like '*unsigned*') {
        $keystore = Get-Setting $Settings 'keystore'
        if (-not $keystore) {
            Stop-Delivery 6 "The build produced an unsigned APK and repos.<repo>.keystore is not configured. See the signing guide: $(Get-Setting $Settings 'signingGuide' '(none configured)')."
        }
        $tools = Get-BuildToolsDir $Config
        $signed = Join-Path ([IO.Path]::GetTempPath()) ("apk-delivery-" + [guid]::NewGuid().ToString('N') + '.apk')
        $sign = Invoke-Tool (Join-Path $tools 'apksigner.bat') @('sign', '--ks', $keystore,
            '--ks-key-alias', (Get-Setting $Settings 'keyAlias' 'upload'),
            '--ks-pass', "env:$(Get-Setting $Settings 'ksPassEnv' 'APK_KS_PASS')",
            '--key-pass', "env:$(Get-Setting $Settings 'keyPassEnv' 'APK_KEY_PASS')",
            '--out', $signed, $apk)
        if ($sign.ExitCode -ne 0) { Stop-Delivery 6 "apksigner sign failed: $($sign.Text)" }
        return [pscustomobject]@{ Path = $signed; Temporary = $true }
    }
    return [pscustomobject]@{ Path = $apk; Temporary = $false }
}

function Get-ProvenancePath([string]$ApkPath) { return "$ApkPath.provenance.json" }

function Test-ApkBoundToCommit([string]$Path, [string]$Sha) {
    $sidecar = Get-ProvenancePath $Path
    if (Test-Path -LiteralPath $sidecar) {
        # A sidecar is authoritative, even when the file name suggests another commit.
        try { $record = Get-Content -LiteralPath $sidecar -Raw | ConvertFrom-Json }
        catch { Stop-Delivery 7 "Provenance sidecar $sidecar is not valid JSON; fix or remove it (owner's call)." }
        return ((Get-Setting $record 'commit') -eq $Sha)
    }
    return ([IO.Path]::GetFileNameWithoutExtension($Path) -match "-$($Sha.Substring(0, 7))(-[^\\]*)?$")
}

function Find-BoundApk([string]$ReleaseDir, [string]$App, [string]$Sha) {
    if (-not (Test-Path -LiteralPath $ReleaseDir)) { return $null }
    $sha7 = $Sha.Substring(0, 7)
    $found = @(Get-ChildItem -LiteralPath $ReleaseDir -Filter "$App-*.apk" -File |
        Where-Object { $_.BaseName -match "-$sha7(-[A-Za-z0-9._-]+)?$" -and (Test-ApkBoundToCommit $_.FullName $Sha) })
    if ($found.Count -eq 0) { return $null }
    $hashes = @($found | ForEach-Object { Get-FileSha256 $_.FullName } | Select-Object -Unique)
    if ($hashes.Count -gt 1) {
        Stop-Delivery 7 "Several different master APKs match $sha7 in $ReleaseDir ($(($found | ForEach-Object Name) -join ', ')); pass -Apk."
    }
    return ($found | Sort-Object { $_.Name.Length } | Select-Object -First 1).FullName
}

function Publish-MasterCopy([string]$Source, [string]$ReleaseDir, [string]$Name, [string]$Sha, $Info, [switch]$DryRun) {
    $target = Join-Path $ReleaseDir $Name
    $hash = Get-FileSha256 $Source
    if (Test-Path -LiteralPath $target) {
        if ((Get-FileSha256 $target) -ne $hash) {
            Stop-Delivery 5 "Master copy $target already exists with different content; it is never overwritten."
        }
        return [pscustomobject]@{ Path = $target; Sha256 = $hash; Action = 'Reused' }
    }
    if ($DryRun) { return [pscustomobject]@{ Path = $target; Sha256 = $hash; Action = 'WouldCreate' } }
    $sidecar = Get-ProvenancePath $target
    if (Test-Path -LiteralPath $sidecar) {
        Stop-Delivery 5 "$sidecar exists without its APK; it is never overwritten. Ask the owner, or use -Suffix."
    }
    if (-not (Test-Path -LiteralPath $ReleaseDir)) { New-Item -ItemType Directory -Path $ReleaseDir | Out-Null }
    [IO.File]::Copy($Source, $target, $false)
    $provenance = [pscustomobject]@{ commit = $Sha; sha256 = $hash; package = $Info.Package
        versionName = $Info.VersionName; certSha256 = @($Info.CertSha256); created = (Get-Date).ToString('o') }
    [IO.File]::WriteAllText($sidecar, ($provenance | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding $false))
    return [pscustomobject]@{ Path = $target; Sha256 = $hash; Action = 'Created' }
}

# --- MTP access through the Windows Shell. Tests replace the five functions after Get-UsbIds. ---

function Get-UsbIds([string]$ShellPath) {
    # MTP items in NameSpace(17) carry the PnP path, e.g. ...\\?\usb#vid_12d1&pid_107e&mi_00#...
    if ($ShellPath -match '(?i)usb#vid_([0-9a-f]{4})&pid_([0-9a-f]{4})') {
        return [pscustomobject]@{ VendorId = $Matches[1].ToLowerInvariant(); ProductId = $Matches[2].ToLowerInvariant() }
    }
    return $null
}

function Get-MtpCandidates {
    $shell = New-Object -ComObject Shell.Application
    $computer = $shell.NameSpace(17)
    $list = @()
    foreach ($item in @($computer.Items())) {
        $ids = Get-UsbIds "$($item.Path)"
        if ($ids) {
            $list += [pscustomobject]@{ Name = $item.Name; VendorId = $ids.VendorId; ProductId = $ids.ProductId; Item = $item }
        }
    }
    return , $list
}

function Get-MtpTargetFolder($Candidate, [string]$Storage, [string]$Folder) {
    $root = $Candidate.Item.GetFolder
    $storages = @($root.Items())
    if ($storages.Count -eq 0) {
        Stop-Delivery 4 "'$($Candidate.Name)' shows no storage: unlock the phone and choose USB mode 'File transfer', then rerun."
    }
    $storageItem = $storages | Where-Object { $_.Name -eq $Storage } | Select-Object -First 1
    if (-not $storageItem) {
        Stop-Delivery 4 "Storage '$Storage' not found on '$($Candidate.Name)'. Found: $(($storages | ForEach-Object Name) -join ', '). If the name is localized, set device.storage in the config."
    }
    $folderItem = @($storageItem.GetFolder.Items()) | Where-Object { $_.Name -eq $Folder } | Select-Object -First 1
    if (-not $folderItem) { Stop-Delivery 4 "Folder '$Storage\$Folder' not found on '$($Candidate.Name)'; set device.folder in the config if it is named differently." }
    return $folderItem.GetFolder
}

function Get-MtpFolderEntries($TargetFolder) {
    return @(@($TargetFolder.Items()) | ForEach-Object {
        $size = $_.ExtendedProperty('System.Size'); if ($null -eq $size) { $size = $_.Size }
        [pscustomobject]@{ Name = $_.Name; Size = $(if ($null -eq $size -or "$size" -eq '') { $null } else { [int64]$size }) } })
}

function Copy-FileToMtp($TargetFolder, [string]$LocalPath, [string]$Name, [int]$TimeoutSec) {
    # The local file already carries the final name; CopyHere keeps it. 4 = no progress UI,
    # 1024 = no error UI. 16 ("yes to all") is never used, so Windows cannot overwrite silently.
    $TargetFolder.CopyHere($LocalPath, 1028)
    $expected = (Get-Item -LiteralPath $LocalPath).Length
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $stable = 0
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 750
        $entry = Get-MtpFolderEntries $TargetFolder | Where-Object { Test-NameTaken @($_.Name) $Name } | Select-Object -First 1
        # MTP can announce the full size before the data arrives; require it to hold for several polls.
        if ($entry -and $entry.Size -eq $expected) { $stable++ } else { $stable = 0 }
        if ($stable -ge 4) { Start-Sleep -Seconds 2; return $true }
    }
    Stop-Delivery 4 "Copy of $Name did not reach a stable $expected bytes within $TimeoutSec s. A partial '$Name' may now be on the phone: ask the owner to check or delete it (this script never deletes). Check the phone is unlocked and in File transfer mode."
}

function Get-MtpFileSha256($TargetFolder, [string]$Name, [int64]$ExpectedSize, [string]$ExpectedHash, [int]$TimeoutSec) {
    # Copies the phone file back into an empty temp folder and hashes it: the phone's reported size
    # alone cannot show that the data has landed. Keeps hashing until it equals $ExpectedHash or the
    # deadline passes; returns the last hash, or $null if the file could never be read.
    $item = @($TargetFolder.Items()) | Where-Object { Test-NameTaken @($_.Name) $Name } | Select-Object -First 1
    if (-not $item) { return $null }
    $dir = Join-Path ([IO.Path]::GetTempPath()) ("apk-delivery-readback-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir | Out-Null
    try {
        (New-Object -ComObject Shell.Application).NameSpace($dir).CopyHere($item, 1028)
        $deadline = (Get-Date).AddSeconds($TimeoutSec)
        $last = $null
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 750
            $file = Get-ChildItem -LiteralPath $dir -File | Select-Object -First 1
            if (-not $file -or $file.Length -lt $ExpectedSize) { continue }
            try { $last = Get-FileSha256 $file.FullName } catch [IO.IOException] { continue }
            if ($last -eq $ExpectedHash) { return $last }
        }
        return $last
    }
    finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
}

# --- Device selection and collision rules: pure logic, unit-tested. ---

function Select-Device($Candidates, $Record, [string]$Requested) {
    $Candidates = @($Candidates)
    $names = ($Candidates | ForEach-Object { "'$($_.Name)' (VID $($_.VendorId), PID $($_.ProductId))" }) -join '; '
    if ($Candidates.Count -eq 0) {
        Stop-Delivery 4 "No MTP device is connected. Connect the phone by USB, unlock it and choose 'File transfer'."
    }
    if ($Requested) {
        $hit = @($Candidates | Where-Object { $_.Name -eq $Requested })
        if ($hit.Count -eq 1) { return [pscustomobject]@{ Candidate = $hit[0]; Save = $true; Note = 'selected by -Device' } }
        Stop-Delivery 3 "No single MTP device is named '$Requested'. Candidates: $names"
    }
    if ($null -eq $Record) {
        Stop-Delivery 3 "No saved device. Ask the owner which phone to use, then rerun with -Device '<name>'. Candidates: $names"
    }
    $savedName = Get-Setting $Record 'name'
    $byName = @($Candidates | Where-Object { $savedName -and $_.Name -eq $savedName })
    if ($byName.Count -eq 1) { return [pscustomobject]@{ Candidate = $byName[0]; Save = $false; Note = 'matched saved name' } }
    $vid = "$(Get-Setting $Record 'vendorId')".ToLowerInvariant(); $productId = "$(Get-Setting $Record 'productId')".ToLowerInvariant()
    if ($vid -and $productId) {
        $byId = @($Candidates | Where-Object { $_.VendorId -eq $vid -and $_.ProductId -eq $productId })
        if ($byId.Count -eq 1) {
            return [pscustomobject]@{ Candidate = $byId[0]; Save = $false
                Note = "saved name '$savedName' not found; matched saved VID/PID, now named '$($byId[0].Name)'" }
        }
    }
    Stop-Delivery 3 "The saved device '$savedName' matches no single connected device. Ask the owner, then rerun with -Device '<name>'. Candidates: $names"
}

function Test-NameTaken([string[]]$Existing, [string]$Name) {
    $base = [IO.Path]::GetFileNameWithoutExtension($Name)
    return [bool](@($Existing) | Where-Object { $_ -ieq $Name -or $_ -ieq $base })
}

# --- Orchestration ---

function Invoke-ApkDelivery {
    param([string]$RepoPath, [string]$Commit, [string]$Apk, [switch]$Build, [switch]$Pull, [switch]$NoFetch,
        [string]$Device, [string]$Suffix = '', [switch]$NoDevice, [switch]$DryRun, [string]$ConfigPath,
        [int]$CopyTimeoutSec = 180)

    $report = [ordered]@{ status = 'error'; exitCode = 1; message = ''; repo = $null; commit = $null
        target = $(if ($Commit) { 'explicit' } else { 'origin-default' }); fetched = (-not $NoFetch); pull = $null
        apk = $null; sha256 = $null; package = $null; versionName = $null; certSha256 = $null
        master = $null; device = $null; destination = $null; dryRun = [bool]$DryRun; notes = @() }
    $temporary = $null
    try {
        if ($Build -and $Apk) { Stop-Delivery 8 'Use either -Build or -Apk, not both.' }
        if ($Pull -and $Commit) { Stop-Delivery 8 '-Pull applies to origin/<default branch>; it cannot be combined with -Commit.' }
        if ($Commit -and $Commit -notmatch '^[0-9a-fA-F]{7,40}$') { Stop-Delivery 8 "-Commit must be a hex commit SHA, not '$Commit'." }
        if ($Suffix -and $Suffix -notmatch '^-[A-Za-z0-9._-]+$') { Stop-Delivery 8 "Suffix must start with '-' and use only letters, digits, '.', '_' or '-'." }
        if (-not $ConfigPath) { $ConfigPath = Get-DefaultConfigPath }
        $RepoPath = Invoke-Git (Resolve-Path -LiteralPath $RepoPath).Path @('rev-parse', '--show-toplevel')
        $RepoPath = [IO.Path]::GetFullPath($RepoPath)
        $config = Read-DeliveryConfig $ConfigPath
        $key = Get-RepoKey $RepoPath
        $report.repo = $key
        $settings = Get-RepoSettings $config $key $ConfigPath
        $app = Get-Setting $settings 'app'
        $branch = Get-DefaultBranch $RepoPath $settings

        $fresh = Test-Freshness $RepoPath $branch $Commit -Fetch:(-not $NoFetch) -Pull:$Pull -DryRun:$DryRun
        $sha = $fresh.Sha
        $report.commit = $sha
        $report.pull = $fresh.Pull
        $releaseDir = Get-Setting $settings 'releaseDir' (Join-Path 'D:\Copilot' (Join-Path $key 'release'))

        $source = $null
        if ($Build -and $DryRun) {
            $report.notes += 'build skipped by -DryRun; APK, signature and name not checked'
        }
        elseif ($Build) {
            $built = Invoke-ReleaseBuild $RepoPath $settings $config
            $source = $built.Path
            if ($built.Temporary) { $temporary = $source }
        }
        elseif ($Apk) {
            $source = (Resolve-Path -LiteralPath $Apk).Path
            if (-not (Test-ApkBoundToCommit $source $sha)) {
                Stop-Delivery 7 "$source is not bound to $($sha.Substring(0, 7)): its provenance sidecar names another commit, or it has none and its name lacks -$($sha.Substring(0, 7))."
            }
        }
        else {
            $source = Find-BoundApk $releaseDir $app $sha
            if (-not $source) { Stop-Delivery 7 "No APK for $($sha.Substring(0, 7)) in $releaseDir. Pass -Apk, or build with -Build (needs Gradle consent)." }
        }

        $name = $null
        $master = $null
        if ($source) {
            $info = Get-ApkInfo $source $config
            $report.package = $info.Package; $report.versionName = $info.VersionName; $report.certSha256 = @($info.CertSha256)
            $expectedPackage = Get-Setting $settings 'package'
            if ($expectedPackage -and $info.Package -ne $expectedPackage) { Stop-Delivery 6 "Package $($info.Package) is not the configured $expectedPackage." }
            $expectedCert = ConvertTo-Digest (Get-Setting $settings 'certSha256')
            $foreign = @(@($info.CertSha256) | Where-Object { $_ -ne $expectedCert })
            if ($foreign.Count -gt 0) {
                Stop-Delivery 6 "Signing certificate(s) $(@($info.CertSha256) -join ', ') are not only the configured $expectedCert. Do not deliver; see $(Get-Setting $settings 'signingGuide' 'the signing guide')."
            }
            $name = Get-ApkName $app $info.VersionName $sha $Suffix
            $report.apk = $name
            $master = Publish-MasterCopy $source $releaseDir $name $sha $info -DryRun:$DryRun
            $report.sha256 = $master.Sha256
            $report.master = "$($master.Action): $($master.Path)"
        }

        $status = if ($DryRun) { 'planned' } else { 'delivered' }
        if (-not $NoDevice) {
            $storage = Get-Setting $config.device 'storage' 'Internal storage'
            $folder = Get-Setting $config.device 'folder' 'Download'
            $choice = Select-Device (Get-MtpCandidates) $config.device $Device
            $candidate = $choice.Candidate
            $report.device = [ordered]@{ name = $candidate.Name; vendorId = $candidate.VendorId; productId = $candidate.ProductId }
            $report.notes += $choice.Note
            $targetFolder = Get-MtpTargetFolder $candidate $storage $folder
            if ($choice.Save -and -not $DryRun) {
                Save-DeviceRecord $ConfigPath $config $candidate $storage $folder | Out-Null
                $report.notes += "saved device record to $ConfigPath"
            }
            if ($name) {
                $report.destination = "$($candidate.Name)\$storage\$folder\$name"
                $existing = @(Get-MtpFolderEntries $targetFolder | Where-Object { Test-NameTaken @($_.Name) $name })
                $expectedSize = if (Test-Path -LiteralPath $master.Path) { (Get-Item -LiteralPath $master.Path).Length } else { (Get-Item -LiteralPath $source).Length }
                if ($existing.Count -gt 1 -or ($existing.Count -eq 1 -and $null -ne $existing[0].Size -and $existing[0].Size -ne $expectedSize)) {
                    Stop-Delivery 5 "$name already exists in $storage\$folder on '$($candidate.Name)' with size $(@($existing | ForEach-Object Size) -join '/') instead of $expectedSize (partial copy?). It is never overwritten or deleted: ask the owner to check it, or use -Suffix for a deliberate new name."
                }
                $copied = $false
                if ($existing.Count -eq 0) {
                    if ($DryRun) { $targetFolder = $null }
                    else { Copy-FileToMtp $targetFolder $master.Path $name $CopyTimeoutSec | Out-Null; $copied = $true }
                }
                if ($targetFolder) {
                    $phoneHash = Get-MtpFileSha256 $targetFolder $name $expectedSize $master.Sha256 $CopyTimeoutSec
                    if ($phoneHash -ne $master.Sha256) {
                        $what = if ($null -eq $phoneHash) { 'could not be read back' } else { "has SHA-256 $phoneHash" }
                        # Unreadable is a device problem (4), never grounds for deleting a possibly good file.
                        $code = if ($copied -or $null -eq $phoneHash) { 4 } else { 5 }
                        Stop-Delivery $code "$name on the phone $what, not the master's $($master.Sha256) (incomplete or different file). It is never overwritten or deleted: ask the owner to check it, or use -Suffix for a deliberate new name."
                    }
                    $report.notes += "phone copy read back; SHA-256 matches the master"
                    if (-not $copied) { $status = 'already-present' }
                }
            }
        }
        $report.status = $status
        $report.exitCode = 0
    }
    catch {
        $code = $_.Exception.Data['DeliveryExit']
        $report.exitCode = if ($null -ne $code) { [int]$code } else { 1 }
        $report.status = if ($report.exitCode -eq 1) { 'error' } else { 'refused' }
        $report.message = $_.Exception.Message
    }
    finally {
        if ($temporary -and (Test-Path -LiteralPath $temporary)) { Remove-Item -LiteralPath $temporary -Force }
    }
    return [pscustomobject]$report
}

if ($MyInvocation.InvocationName -eq '.') { return }

$result = Invoke-ApkDelivery -RepoPath $RepoPath -Commit $Commit -Apk $Apk -Build:$Build -Pull:$Pull -NoFetch:$NoFetch `
    -Device $Device -Suffix $Suffix -NoDevice:$NoDevice -DryRun:$DryRun -ConfigPath $ConfigPath -CopyTimeoutSec $CopyTimeoutSec
$result | ConvertTo-Json -Depth 5
exit $result.exitCode
