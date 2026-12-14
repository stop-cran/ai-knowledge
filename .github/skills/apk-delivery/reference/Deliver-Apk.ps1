<#
.SYNOPSIS
Delivers a signed release APK, bound to a verified-fresh commit, to the owner's phone over USB (MTP).

.DESCRIPTION
Steps, in order; each refusal exits with a distinct code and prints a JSON report:
  1. Load the local config (outside git) and the settings for this repository.
  2. Freshness: git fetch, then require a clean worktree and HEAD equal to
     origin/<default branch> (or -Commit). -Pull fast-forwards a clean, behind checkout.
  3. APK: build it with -Build, or accept an existing APK only if it is bound to
     that commit (its file name ends in -<sha7>.apk or its provenance sidecar names the commit).
  4. Inspect it with aapt2/apksigner: package, versionName and the signing certificate
     SHA-256, which must equal the configured certSha256.
  5. Name it <app>-<versionName>-<sha7>[<Suffix>].apk and keep a master copy in releaseDir.
     An existing master file is reused only if its SHA-256 is identical; never overwritten.
  6. Select the phone from the saved device record (name, USB VID/PID). Without a record,
     or when it matches nothing, list candidates and exit 3; rerun with -Device to save one.
  7. Copy to <storage>\<folder> (default Internal storage\Download) unless a file with that
     name, with or without the .apk extension, is already there; poll until the size matches.

Exit codes: 0 delivered (or planned with -DryRun); 1 unexpected error or failed build;
2 stale or dirty checkout; 3 choose a device; 4 device not ready or copy timed out;
5 name collision; 6 config, package or signature mismatch; 7 no APK bound to the commit.

.PARAMETER RepoPath
The Android repository checkout. Defaults to the current directory.

.PARAMETER Commit
Deliver this commit instead of origin/<default branch>. HEAD must still equal it.

.PARAMETER Apk
An already-built APK. It must be bound to the commit (see step 3).

.PARAMETER Build
Run gradlew :<module>:assembleRelease. Callers that gate Gradle runs must obtain consent first.

.PARAMETER Pull
Fast-forward a clean checkout that is behind origin/<default branch> before checking freshness.

.PARAMETER NoFetch
Skip git fetch (offline). The report marks fetched=false.

.PARAMETER Device
Exact MTP name of the phone to use; saved as the device record after it is found.

.PARAMETER Suffix
Appended to the base name before .apk, for example -test1, to avoid a collision deliberately.

.PARAMETER NoDevice
Stop after the master copy.

.PARAMETER DryRun
Check everything and select the device, but write nothing (no master copy, no copy, no config).

.PARAMETER ConfigPath
Defaults to $env:APK_DELIVERY_CONFIG, then ~\.apk-delivery\config.json.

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

function Get-DefaultConfigPath {
    if ($env:APK_DELIVERY_CONFIG) { return $env:APK_DELIVERY_CONFIG }
    return Join-Path $HOME '.apk-delivery\config.json'
}

function Read-DeliveryConfig([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return [pscustomobject]@{ device = $null; repos = [pscustomobject]@{} }
    }
    $config = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($name in 'device', 'repos') {
        if (-not ($config.PSObject.Properties.Name -contains $name)) {
            $config | Add-Member -NotePropertyName $name -NotePropertyValue $null
        }
    }
    if ($null -eq $config.repos) { $config.repos = [pscustomobject]@{} }
    return $config
}

function Save-DeviceRecord([string]$Path, $Config, $Candidate, [string]$Storage, [string]$Folder) {
    $record = [pscustomobject]@{
        name = $Candidate.Name; vendorId = $Candidate.VendorId; productId = $Candidate.ProductId
        storage = $Storage; folder = $Folder
    }
    $Config.device = $record
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    $temp = "$Path.tmp"
    [IO.File]::WriteAllText($temp, ($Config | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding $false))
    Move-Item -LiteralPath $temp -Destination $Path -Force
    return $record
}

function Get-Setting($Object, [string]$Name, $Default = $null) {
    if ($null -ne $Object -and ($Object.PSObject.Properties.Name -contains $Name) -and
        $null -ne $Object.$Name -and "$($Object.$Name)" -ne '') { return $Object.$Name }
    return $Default
}

function Get-RepoKey([string]$Repo) {
    $url = Invoke-Git $Repo @('remote', 'get-url', 'origin')
    $leaf = ($url.TrimEnd('/', '\') -split '[/\\:]')[-1]
    return ($leaf -replace '\.git$', '')
}

function Get-RepoSettings($Config, [string]$Key) {
    $repos = $Config.repos
    if (-not ($repos.PSObject.Properties.Name -contains $Key)) {
        Stop-Delivery 6 "No settings for repository '$Key' in the config. Add repos.$Key with at least app and certSha256."
    }
    $settings = $repos.$Key
    foreach ($required in 'app', 'certSha256') {
        if (-not (Get-Setting $settings $required)) { Stop-Delivery 6 "repos.$Key.$required is missing in the config." }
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

function Test-Freshness([string]$Repo, [string]$DefaultBranch, [string]$Commit, [switch]$Fetch, [switch]$Pull) {
    if ($Fetch) { Invoke-Git $Repo @('fetch', '--quiet', 'origin') | Out-Null }
    $targetRef = if ($Commit) { $Commit } else { "origin/$DefaultBranch" }
    $target = Invoke-Git $Repo @('rev-parse', '--verify', "$targetRef^{commit}") -AllowFailure
    if ($LASTEXITCODE -ne 0 -or $target -notmatch '^[0-9a-f]{40}$') { Stop-Delivery 2 "Cannot resolve $targetRef." }
    $dirty = Invoke-Git $Repo @('status', '--porcelain', '--untracked-files=normal')
    if ($dirty) { Stop-Delivery 2 "The worktree is not clean:`n$dirty" }
    $head = Invoke-Git $Repo @('rev-parse', 'HEAD')
    if ($head -ne $target -and $Pull -and -not $Commit) {
        Invoke-Git $Repo @('merge-base', '--is-ancestor', $head, $target) -AllowFailure | Out-Null
        if ($LASTEXITCODE -ne 0) { Stop-Delivery 2 "HEAD $head has commits that are not in $targetRef; refusing to pull." }
        Invoke-Git $Repo @('merge', '--ff-only', '--quiet', $target) | Out-Null
        $head = Invoke-Git $Repo @('rev-parse', 'HEAD')
    }
    if ($head -ne $target) {
        Stop-Delivery 2 "HEAD $head is not $targetRef ($target). Check out or pull that commit (or use -Pull)."
    }
    return $target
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

function ConvertTo-Digest([string]$Value) { return ($Value -replace '[^0-9A-Fa-f]', '').ToLowerInvariant() }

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
    $package = $parsed.Package; $versionName = $parsed.VersionName
    $certs = Invoke-Tool (Join-Path $tools 'apksigner.bat') @('verify', '--print-certs', $Path)
    $digests = @([regex]::Matches($certs.Text, 'certificate SHA-256 digest:\s*([0-9A-Fa-f:]+)') | ForEach-Object { ConvertTo-Digest $_.Groups[1].Value })
    if ($certs.ExitCode -ne 0 -or $digests.Count -eq 0) {
        Stop-Delivery 6 "apksigner verify failed for $Path (is it signed?): $($certs.Text)"
    }
    return [pscustomobject]@{ Package = $package; VersionName = $versionName; CertSha256 = @($digests | Select-Object -Unique) }
}

function Invoke-ReleaseBuild([string]$Repo, $Settings, $Config) {
    $module = Get-Setting $Settings 'module' 'app'
    $started = Get-Date
    Push-Location $Repo
    try {
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        & .\gradlew.bat --no-daemon ":$($module):assembleRelease" 2>&1 | ForEach-Object { Write-Host "$_" }
        $code = $LASTEXITCODE
        $ErrorActionPreference = $previous
    }
    finally { Pop-Location }
    if ($code -ne 0) { Stop-Delivery 1 "Gradle assembleRelease failed with exit code $code." }
    $outDir = Join-Path $Repo "$module\build\outputs\apk\release"
    $built = @(Get-ChildItem -LiteralPath $outDir -Filter '*.apk' -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -ge $started.AddSeconds(-2) })
    if ($built.Count -ne 1) { Stop-Delivery 1 "Expected one fresh APK in $outDir, found $($built.Count)." }
    $apk = $built[0].FullName
    if ($built[0].Name -like '*unsigned*') {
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
        $apk = $signed
    }
    return $apk
}

function Get-ProvenancePath([string]$ApkPath) { return "$ApkPath.provenance.json" }

function Test-ApkBoundToCommit([string]$Path, [string]$Sha) {
    if ([IO.Path]::GetFileNameWithoutExtension($Path) -match "-$($Sha.Substring(0, 7))(-[^\\]*)?$") { return $true }
    $sidecar = Get-ProvenancePath $Path
    if (Test-Path -LiteralPath $sidecar) {
        $record = Get-Content -LiteralPath $sidecar -Raw | ConvertFrom-Json
        return ((Get-Setting $record 'commit') -eq $Sha)
    }
    return $false
}

function Find-BoundApk([string]$ReleaseDir, [string]$App, [string]$Sha) {
    if (-not (Test-Path -LiteralPath $ReleaseDir)) { return $null }
    $found = @(Get-ChildItem -LiteralPath $ReleaseDir -Filter "$App-*-$($Sha.Substring(0, 7)).apk" -File)
    if ($found.Count -gt 1) { Stop-Delivery 7 "Several master APKs match $($Sha.Substring(0, 7)) in $ReleaseDir; pass -Apk." }
    if ($found.Count -eq 1) { return $found[0].FullName }
    return $null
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
    if (-not (Test-Path -LiteralPath $ReleaseDir)) { New-Item -ItemType Directory -Path $ReleaseDir | Out-Null }
    Copy-Item -LiteralPath $Source -Destination $target
    $sidecar = Get-ProvenancePath $target
    if (-not (Test-Path -LiteralPath $sidecar)) {
        $provenance = [pscustomobject]@{ commit = $Sha; sha256 = $hash; package = $Info.Package
            versionName = $Info.VersionName; certSha256 = @($Info.CertSha256); created = (Get-Date).ToString('o') }
        [IO.File]::WriteAllText($sidecar, ($provenance | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding $false))
    }
    return [pscustomobject]@{ Path = $target; Sha256 = $hash; Action = 'Created' }
}

# --- MTP access through the Windows Shell. Tests replace these four functions. ---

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
    if (-not $storageItem) { Stop-Delivery 4 "Storage '$Storage' not found on '$($Candidate.Name)'. Found: $(($storages | ForEach-Object Name) -join ', ')." }
    $folderItem = @($storageItem.GetFolder.Items()) | Where-Object { $_.Name -eq $Folder } | Select-Object -First 1
    if (-not $folderItem) { Stop-Delivery 4 "Folder '$Storage\$Folder' not found on '$($Candidate.Name)'." }
    return $folderItem.GetFolder
}

function Get-MtpFolderNames($TargetFolder) { return @(@($TargetFolder.Items()) | ForEach-Object { $_.Name }) }

function Copy-FileToMtp($TargetFolder, [string]$LocalPath, [string]$Name, [int]$TimeoutSec) {
    # The local file already carries the final name; CopyHere keeps it. 4 = no progress UI,
    # 1024 = no error UI. 16 ("yes to all") is never used, so Windows cannot overwrite silently.
    $TargetFolder.CopyHere($LocalPath, 1028)
    $expected = (Get-Item -LiteralPath $LocalPath).Length
    $base = [IO.Path]::GetFileNameWithoutExtension($Name)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 750
        $item = @($TargetFolder.Items()) | Where-Object { $_.Name -eq $Name -or $_.Name -eq $base } | Select-Object -First 1
        if ($item) {
            $size = $item.ExtendedProperty('System.Size')
            if ($null -eq $size) { $size = $item.Size }
            if ([int64]$size -eq $expected) { return $true }
        }
    }
    Stop-Delivery 4 "Copy of $Name did not reach $expected bytes within $TimeoutSec s; check the phone is unlocked and in File transfer mode."
}

# --- Device selection: pure logic, unit-tested. ---

function Select-Device($Candidates, $Record, [string]$Requested) {
    $Candidates = @($Candidates)
    $names = ($Candidates | ForEach-Object { "'$($_.Name)' (VID $($_.VendorId), PID $($_.ProductId))" }) -join '; '
    if ($Requested) {
        $hit = @($Candidates | Where-Object { $_.Name -eq $Requested })
        if ($hit.Count -eq 1) { return [pscustomobject]@{ Candidate = $hit[0]; Save = $true; Note = 'selected by -Device' } }
        if ($Candidates.Count -eq 0) { Stop-Delivery 4 "No MTP device is connected. Connect the phone by USB, unlock it and choose 'File transfer'." }
        Stop-Delivery 3 "No single MTP device is named '$Requested'. Candidates: $names"
    }
    if ($Candidates.Count -eq 0) {
        Stop-Delivery 4 "No MTP device is connected. Connect the phone by USB, unlock it and choose 'File transfer'."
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
    Stop-Delivery 3 "The saved device '$savedName' matches no connected device. Ask the owner, then rerun with -Device '<name>'. Candidates: $names"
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
        fetched = (-not $NoFetch); apk = $null; sha256 = $null; package = $null; versionName = $null
        certSha256 = $null; master = $null; device = $null; destination = $null; dryRun = [bool]$DryRun; notes = @() }
    try {
        if (-not $ConfigPath) { $ConfigPath = Get-DefaultConfigPath }
        if ($Suffix -and $Suffix -notmatch '^-[A-Za-z0-9._-]+$') { Stop-Delivery 6 "Suffix must start with '-' and use only letters, digits, '.', '_' or '-'." }
        $RepoPath = (Resolve-Path -LiteralPath $RepoPath).Path
        $config = Read-DeliveryConfig $ConfigPath
        $key = Get-RepoKey $RepoPath
        $report.repo = $key
        $settings = Get-RepoSettings $config $key
        $app = Get-Setting $settings 'app'
        $branch = Get-DefaultBranch $RepoPath $settings
        if ($Build -and $Apk) { Stop-Delivery 6 'Use either -Build or -Apk, not both.' }

        $sha = Test-Freshness $RepoPath $branch $Commit -Fetch:(-not $NoFetch) -Pull:$Pull
        $report.commit = $sha
        $releaseDir = Get-Setting $settings 'releaseDir' (Join-Path 'D:\Copilot' (Join-Path $key 'release'))

        if ($Build) {
            if ($DryRun) { Stop-Delivery 6 '-Build cannot be combined with -DryRun.' }
            $source = Invoke-ReleaseBuild $RepoPath $settings $config
        }
        elseif ($Apk) {
            $source = (Resolve-Path -LiteralPath $Apk).Path
            if (-not (Test-ApkBoundToCommit $source $sha)) {
                Stop-Delivery 7 "$source is not bound to $($sha.Substring(0, 7)): its name lacks -$($sha.Substring(0, 7)) and no provenance sidecar names this commit. Build it with -Build."
            }
        }
        else {
            $source = Find-BoundApk $releaseDir $app $sha
            if (-not $source) { Stop-Delivery 7 "No APK for $($sha.Substring(0, 7)) in $releaseDir. Build with -Build (needs Gradle consent) or pass -Apk." }
        }

        $info = Get-ApkInfo $source $config
        $report.package = $info.Package; $report.versionName = $info.VersionName; $report.certSha256 = @($info.CertSha256)
        $expectedPackage = Get-Setting $settings 'package'
        if ($expectedPackage -and $info.Package -ne $expectedPackage) { Stop-Delivery 6 "Package $($info.Package) is not the configured $expectedPackage." }
        $expectedCert = ConvertTo-Digest (Get-Setting $settings 'certSha256')
        if (@($info.CertSha256) -notcontains $expectedCert) {
            Stop-Delivery 6 "Signing certificate $(@($info.CertSha256) -join ', ') is not the configured $expectedCert. Do not deliver; see $(Get-Setting $settings 'signingGuide' 'the signing guide')."
        }

        $name = Get-ApkName $app $info.VersionName $sha $Suffix
        $report.apk = $name
        $master = Publish-MasterCopy $source $releaseDir $name $sha $info -DryRun:$DryRun
        $report.sha256 = $master.Sha256
        $report.master = "$($master.Action): $($master.Path)"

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
            if (Test-NameTaken (Get-MtpFolderNames $targetFolder) $name) {
                Stop-Delivery 5 "$name already exists in $storage\$folder on '$($candidate.Name)'; it is never overwritten. Use -Suffix for a deliberate new name."
            }
            $report.destination = "$($candidate.Name)\$storage\$folder\$name"
            if (-not $DryRun) { Copy-FileToMtp $targetFolder $master.Path $name $CopyTimeoutSec | Out-Null }
        }
        $report.status = if ($DryRun) { 'planned' } else { 'delivered' }
        $report.exitCode = 0
    }
    catch {
        $code = $_.Exception.Data['DeliveryExit']
        $report.exitCode = if ($null -ne $code) { [int]$code } else { 1 }
        $report.status = 'refused'
        if ($report.exitCode -eq 1) { $report.status = 'error' }
        $report.message = $_.Exception.Message
    }
    return [pscustomobject]$report
}

if ($MyInvocation.InvocationName -eq '.') { return }

$result = Invoke-ApkDelivery -RepoPath $RepoPath -Commit $Commit -Apk $Apk -Build:$Build -Pull:$Pull -NoFetch:$NoFetch `
    -Device $Device -Suffix $Suffix -NoDevice:$NoDevice -DryRun:$DryRun -ConfigPath $ConfigPath -CopyTimeoutSec $CopyTimeoutSec
$result | ConvertTo-Json -Depth 5
exit $result.exitCode
