<#
.SYNOPSIS
Checks Deliver-Apk.ps1 with temporary git repositories, a fake gradlew.bat and a fake MTP folder.
Never touches a phone, ~\.apk-delivery, the Android SDK or real Gradle.

.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File .github\skills\apk-delivery\reference\Deliver-Apk.Tests.ps1
#>
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Deliver-Apk.ps1')

$root = Join-Path ([IO.Path]::GetTempPath()) ("apk-delivery-test-" + [guid]::NewGuid().ToString('N'))
$failures = New-Object System.Collections.Generic.List[string]

function Assert([bool]$Condition, [string]$Message) {
    if ($Condition) { Write-Host "ok   $Message" }
    else { Write-Host "FAIL $Message"; $failures.Add($Message) }
}

function G([string]$Repo, [string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'
    $out = & git -C $Repo -c user.name=Test -c user.email=test@example.invalid -c commit.gpgsign=false @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git $($Arguments -join ' '): $out" }
    return ((@($out) | ForEach-Object { "$_" }) -join "`n").Trim()
}

function Get-StopCode([scriptblock]$Block) {
    try { & $Block | Out-Null; return 0 }
    catch { $code = $_.Exception.Data['DeliveryExit']; if ($null -ne $code) { return [int]$code }; return -1 }
}

# --- Test doubles for the SDK and MTP functions defined in Deliver-Apk.ps1 ---
$script:ApkInfo = [pscustomobject]@{ Package = 'com.example.demo'; VersionName = '1.0'; CertSha256 = @('aa' * 32) }
function Get-ApkInfo([string]$Path, $Config) { return $script:ApkInfo }
$script:Devices = @()
function Get-MtpCandidates { return , @($script:Devices) }
function Get-MtpTargetFolder($Candidate, [string]$Storage, [string]$Folder) {
    $dir = Join-Path $root "phones\$($Candidate.Name)\$Storage\$Folder"
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    return $dir
}
$script:NoSize = $false
function Get-MtpFolderEntries($TargetFolder) {
    # Real MTP listings show names without the extension.
    return @(Get-ChildItem -LiteralPath $TargetFolder -File | ForEach-Object {
        [pscustomobject]@{ Name = $_.BaseName; Size = $(if ($script:NoSize) { $null } else { $_.Length }) } })
}
$script:CorruptCopy = $false
function Copy-FileToMtp($TargetFolder, [string]$LocalPath, [string]$Name, [int]$TimeoutSec) {
    $target = Join-Path $TargetFolder $Name
    if (Test-Path -LiteralPath $target) { throw "fake phone: $Name would be overwritten" }
    Copy-Item -LiteralPath $LocalPath -Destination $target
    # Simulates a transfer that reported the full size but landed different bytes.
    if ($script:CorruptCopy) { $bytes = [IO.File]::ReadAllBytes($target); $bytes[0] = $bytes[0] -bxor 1; [IO.File]::WriteAllBytes($target, $bytes) }
    return $true
}
$script:Unreadable = $false
function Get-MtpFileSha256($TargetFolder, [string]$Name, [int64]$ExpectedSize, [string]$ExpectedHash, [int]$TimeoutSec) {
    if ($script:Unreadable) { return $null }
    $file = Get-ChildItem -LiteralPath $TargetFolder -File | Where-Object { Test-NameTaken @($_.BaseName) $Name } | Select-Object -First 1
    if ($file) { return Get-FileSha256 $file.FullName }
    return $null
}

function New-Device([string]$Name, [string]$Vid, [string]$ProductId) {
    return [pscustomobject]@{ Name = $Name; VendorId = $Vid; ProductId = $ProductId; Item = $null }
}

function Write-Config([string]$Path, $Object) {
    Set-Content -LiteralPath $Path -Value ($Object | ConvertTo-Json -Depth 5) -Encoding UTF8
}

try {
    New-Item -ItemType Directory -Path $root | Out-Null
    $origin = Join-Path $root 'demo.git'
    $work = Join-Path $root 'work'
    $other = Join-Path $root 'other'
    G $root @('init', '--quiet', '--bare', '--initial-branch=main', $origin) | Out-Null
    G $root @('clone', '--quiet', $origin, $work) | Out-Null
    Set-Content -LiteralPath (Join-Path $work 'README') -Value 'one'
    Set-Content -LiteralPath (Join-Path $work '.gitignore') -Value 'build/'
    # Fake Gradle: writes the APK only when it is missing, like an UP-TO-DATE packageRelease.
    Set-Content -LiteralPath (Join-Path $work 'gradlew.bat') -Encoding ASCII -Value @'
@echo off
echo %* >> "%~dp0build-calls.log"
set out=%~dp0app\build\outputs\apk\release
if not exist "%out%" mkdir "%out%"
if not exist "%out%\app-release.apk" echo built> "%out%\app-release.apk"
echo {"elements":[{"outputFile":"app-release.apk"}]}> "%out%\output-metadata.json"
echo BUILD SUCCESSFUL
'@
    Add-Content -LiteralPath (Join-Path $work '.gitignore') -Value 'build-calls.log'
    G $work @('add', '-A') | Out-Null
    G $work @('commit', '--quiet', '-m', 'one') | Out-Null
    G $work @('push', '--quiet', 'origin', 'HEAD:main') | Out-Null
    G $work @('remote', 'set-head', 'origin', 'main') | Out-Null
    $sha = G $work @('rev-parse', 'HEAD')
    $sha7 = $sha.Substring(0, 7)

    $release = Join-Path $root 'release'
    $configPath = Join-Path $root 'config\config.json'
    New-Item -ItemType Directory -Path (Split-Path $configPath) | Out-Null
    $certHex = 'aa' * 32
    $certColons = (($certHex -split '(..)' | Where-Object { $_ }) -join ':').ToUpperInvariant()
    $repoSettings = @{ app = 'demo'; package = 'com.example.demo'; certSha256 = $certColons; releaseDir = $release }
    Write-Config $configPath @{ repos = @{ demo = $repoSettings } }
    $inbox = Join-Path $root 'inbox'
    New-Item -ItemType Directory -Path $inbox | Out-Null
    $apk = Join-Path $inbox "app-release-$sha7.apk"
    Set-Content -LiteralPath $apk -Value 'fake apk bytes'
    $expectedName = "demo-1.0-$sha7.apk"
    $common = @{ RepoPath = $work; ConfigPath = $configPath }

    # Config and usage errors
    $r = Invoke-ApkDelivery -RepoPath $work -ConfigPath (Join-Path $root 'missing.json') -Apk $apk -NoDevice
    Assert ($r.exitCode -eq 6 -and $r.message -match 'does not exist') 'missing config is exit 6 and names the file'
    $emptyConfig = Join-Path $root 'config\empty.json'
    Write-Config $emptyConfig @{ repos = @{} }
    $r = Invoke-ApkDelivery -RepoPath $work -ConfigPath $emptyConfig -Apk $apk -NoDevice
    Assert ($r.exitCode -eq 6 -and $r.message -match "repos.demo") 'empty repos is exit 6 and names the missing entry'
    $placeholder = Join-Path $root 'config\placeholder.json'
    Write-Config $placeholder @{ repos = @{ demo = @{ app = 'demo'; certSha256 = '<release certificate SHA-256>' } } }
    $r = Invoke-ApkDelivery -RepoPath $work -ConfigPath $placeholder -Apk $apk -NoDevice
    Assert ($r.exitCode -eq 6 -and $r.message -match '64-digit') 'a placeholder certSha256 is exit 6'
    Assert ((Invoke-ApkDelivery @common -Apk $apk -Build -NoDevice).exitCode -eq 8) '-Build with -Apk is a usage error (8)'
    Assert ((Invoke-ApkDelivery @common -Apk $apk -Pull -Commit $sha -NoDevice).exitCode -eq 8) '-Pull with -Commit is a usage error (8)'
    Assert ((Invoke-ApkDelivery @common -Apk $apk -Commit 'HEAD' -NoDevice).exitCode -eq 8) '-Commit HEAD is refused: only hex SHAs'
    Assert ((Invoke-ApkDelivery @common -Apk $apk -NoDevice -Suffix 'bad suffix').exitCode -eq 8) 'a suffix without a leading dash or with spaces is refused'

    # Naming
    Assert ((Get-ApkName 'md-reader' '0.1.0' 'f1bf385aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa') -eq 'md-reader-0.1.0-f1bf385.apk') 'name is <app>-<versionName>-<sha7>.apk'
    Assert ((Get-ApkName 'md-reader' '0.1.0' 'f1bf385' '-e2e1') -eq 'md-reader-0.1.0-f1bf385-e2e1.apk') 'suffix goes before .apk'
    Assert ((Get-StopCode { Get-ApkName 'demo' '1.0 beta' $sha }) -eq 6) 'a versionName with a space is refused'
    # Real aapt2 36 output for md-reader f1bf385: platformBuildVersionName follows versionName.
    $badging = ConvertFrom-Badging "package: name='io.github.stopcran.mdreader' versionCode='1' versionName='0.1.0' platformBuildVersionName='16' platformBuildVersionCode='36' compileSdkVersion='36' compileSdkVersionCodename='16'`nsdkVersion:'26'"
    Assert ($badging.Package -eq 'io.github.stopcran.mdreader' -and $badging.VersionName -eq '0.1.0') 'versionName is not taken from platformBuildVersionName'

    # Fresh delivery to the master copy
    $r = Invoke-ApkDelivery @common -Apk $apk -NoDevice
    $master = Join-Path $release $expectedName
    Assert ($r.exitCode -eq 0 -and $r.commit -eq $sha -and $r.apk -eq $expectedName -and $r.target -eq 'origin-default') 'fresh clean checkout with a bound APK succeeds'
    Assert ((Test-Path $master) -and (Test-Path "$master.provenance.json")) 'master copy and provenance sidecar are written'
    Assert (((Get-Content "$master.provenance.json" -Raw | ConvertFrom-Json).commit) -eq $sha) 'provenance names the full commit'
    Assert ($r.sha256 -eq (Get-FileSha256 $apk) -and @($r.certSha256) -contains $certHex) 'report carries SHA-256 and certificate digest'
    $r = Invoke-ApkDelivery @common -NoDevice
    Assert ($r.exitCode -eq 0 -and $r.master -like 'Reused*') 'without -Apk the master copy for the commit is found and reused'
    $sub = Join-Path $work 'nested'
    New-Item -ItemType Directory -Path $sub | Out-Null
    $r = Invoke-ApkDelivery -RepoPath $sub -ConfigPath $configPath -NoDevice
    Assert ($r.exitCode -eq 0) '-RepoPath inside the checkout resolves to its top level'
    Remove-Item -LiteralPath $sub

    # No overwrite of the master copy
    Set-Content -LiteralPath $apk -Value 'different bytes'
    $r = Invoke-ApkDelivery @common -Apk $apk -NoDevice
    Assert ($r.exitCode -eq 5 -and ((Get-Content $master -Raw) -match 'fake apk bytes')) 'differing master copy is a collision and stays untouched'
    Set-Content -LiteralPath $apk -Value 'fake apk bytes'

    # Signature and package checks
    $script:ApkInfo = [pscustomobject]@{ Package = 'com.example.demo'; VersionName = '1.0'; CertSha256 = @('cc' * 32) }
    $r = Invoke-ApkDelivery @common -Apk $apk -NoDevice
    Assert ($r.exitCode -eq 6 -and $r.message -match 'not only the configured') 'a different signing certificate is refused'
    $script:ApkInfo = [pscustomobject]@{ Package = 'com.example.demo'; VersionName = '1.0'; CertSha256 = @($certHex, ('cc' * 32)) }
    Assert ((Invoke-ApkDelivery @common -Apk $apk -NoDevice).exitCode -eq 6) 'an extra signer besides the expected one is refused'
    $script:ApkInfo = [pscustomobject]@{ Package = 'com.example.other'; VersionName = '1.0'; CertSha256 = @($certHex) }
    Assert ((Invoke-ApkDelivery @common -Apk $apk -NoDevice).exitCode -eq 6) 'a different package is refused'
    $script:ApkInfo = [pscustomobject]@{ Package = 'com.example.demo'; VersionName = '1.0'; CertSha256 = @($certHex) }

    # Building: an UP-TO-DATE rerun still yields the APK
    $buildRelease = Join-Path $root 'release-build'
    $repoSettings.releaseDir = $buildRelease
    Write-Config $configPath @{ repos = @{ demo = $repoSettings } }
    $r = Invoke-ApkDelivery @common -Build -DryRun -NoDevice
    Assert ($r.exitCode -eq 0 -and $r.status -eq 'planned' -and -not (Test-Path (Join-Path $work 'build-calls.log'))) '-Build -DryRun checks freshness without building'
    $r = Invoke-ApkDelivery @common -Build -NoDevice
    Assert ($r.exitCode -eq 0 -and $r.master -like 'Created*') '-Build delivers the Gradle output to the master copy'
    (Get-Item (Join-Path $work 'app\build\outputs\apk\release\app-release.apk')).LastWriteTime = (Get-Date).AddHours(-1)
    $r = Invoke-ApkDelivery @common -Build -NoDevice
    Assert ($r.exitCode -eq 0 -and $r.master -like 'Reused*') 'a rerun with -Build accepts an UP-TO-DATE (old) output'
    Assert (@(Get-Content (Join-Path $work 'build-calls.log')).Count -eq 2) 'the fake Gradle ran exactly twice'
    $repoSettings.releaseDir = $release
    Write-Config $configPath @{ repos = @{ demo = $repoSettings } }

    # Dirty and stale checkouts
    Set-Content -LiteralPath (Join-Path $work 'stray.txt') -Value 'x'
    $r = Invoke-ApkDelivery @common -Apk $apk -NoDevice
    Assert ($r.exitCode -eq 2 -and $r.message -match 'not clean') 'untracked file makes the checkout dirty'
    Remove-Item -LiteralPath (Join-Path $work 'stray.txt')
    Add-Content -LiteralPath (Join-Path $work 'README') -Value 'edit'
    $r = Invoke-ApkDelivery @common -Apk $apk -NoDevice
    Assert ($r.exitCode -eq 2) 'modified tracked file makes the checkout dirty'
    G $work @('checkout', '--quiet', '--', 'README') | Out-Null

    G $root @('clone', '--quiet', $origin, $other) | Out-Null
    Set-Content -LiteralPath (Join-Path $other 'README') -Value 'two'
    G $other @('commit', '--quiet', '-am', 'two') | Out-Null
    G $other @('push', '--quiet', 'origin', 'HEAD:main') | Out-Null
    $sha2 = G $other @('rev-parse', 'HEAD')
    $r = Invoke-ApkDelivery @common -Apk $apk -NoDevice -NoFetch
    Assert ($r.exitCode -eq 0 -and $r.fetched -eq $false) '-NoFetch checks only the last fetched state and says so'
    $r = Invoke-ApkDelivery @common -Apk $apk -NoDevice
    Assert ($r.exitCode -eq 2 -and $r.message -match 'is not origin/main') 'stale checkout is refused after fetch'
    Assert ((G $work @('rev-parse', 'HEAD')) -eq $sha) 'refusal does not move HEAD'
    $r = Invoke-ApkDelivery @common -Apk $apk -NoDevice -Commit $sha
    Assert ($r.exitCode -eq 0 -and $r.commit -eq $sha -and $r.target -eq 'explicit') '-Commit delivers an explicit older commit and the report says so'

    G $work @('checkout', '--quiet', '-b', 'feature') | Out-Null
    $r = Invoke-ApkDelivery @common -Apk $apk -NoDevice -Pull
    Assert ($r.exitCode -eq 2 -and (G $work @('rev-parse', 'HEAD')) -eq $sha) '-Pull refuses a non-default branch and leaves it'
    G $work @('checkout', '--quiet', 'main') | Out-Null
    G $work @('branch', '--quiet', '-D', 'feature') | Out-Null

    $r = Invoke-ApkDelivery @common -Apk $apk -NoDevice -Pull -DryRun
    Assert ((G $work @('rev-parse', 'HEAD')) -eq $sha -and $r.pull.from -eq $sha -and $r.pull.to -eq $sha2 -and -not $r.pull.done) '-DryRun -Pull reports the fast-forward without moving HEAD'
    $r = Invoke-ApkDelivery @common -Apk $apk -NoDevice -Pull
    Assert ((G $work @('rev-parse', 'HEAD')) -eq $sha2 -and $r.pull.done) '-Pull fast-forwards a clean checkout to origin/main'
    Assert ($r.exitCode -eq 7 -and $r.commit -eq $sha2) 'an APK named for the old commit is not bound to the new one'

    Set-Content -LiteralPath (Join-Path $work 'local.txt') -Value 'local'
    G $work @('add', 'local.txt') | Out-Null
    G $work @('commit', '--quiet', '-m', 'local') | Out-Null
    $local = G $work @('rev-parse', 'HEAD')
    $r = Invoke-ApkDelivery @common -Apk $apk -NoDevice -Pull
    Assert ($r.exitCode -eq 2 -and $r.message -match 'refusing to pull' -and (G $work @('rev-parse', 'HEAD')) -eq $local) '-Pull refuses a checkout with local commits and leaves HEAD'
    G $work @('reset', '--quiet', '--hard', $sha2) | Out-Null

    # Binding an APK to the commit
    $sha2_7 = $sha2.Substring(0, 7)
    $unbound = Join-Path $inbox 'app-release.apk'
    Set-Content -LiteralPath $unbound -Value 'second build'
    Assert ((Invoke-ApkDelivery @common -Apk $unbound -NoDevice).exitCode -eq 7) 'an APK without the SHA in its name or a sidecar is refused'
    Set-Content -LiteralPath "$unbound.provenance.json" -Value (@{ commit = $sha2 } | ConvertTo-Json)
    $r = Invoke-ApkDelivery @common -Apk $unbound -NoDevice
    Assert ($r.exitCode -eq 0 -and $r.apk -eq "demo-1.0-$sha2_7.apk") 'a provenance sidecar naming the commit binds the APK'
    $misnamed = Join-Path $inbox "demo-1.0-$sha2_7-old.apk"
    Set-Content -LiteralPath $misnamed -Value 'old build'
    Set-Content -LiteralPath "$misnamed.provenance.json" -Value (@{ commit = ('0' * 40) } | ConvertTo-Json)
    Assert ((Invoke-ApkDelivery @common -Apk $misnamed -NoDevice).exitCode -eq 7) 'a sidecar naming another commit wins over the SHA in the name'

    # Finding master copies
    $masters = Join-Path $root 'masters'
    New-Item -ItemType Directory -Path $masters | Out-Null
    Set-Content -LiteralPath (Join-Path $masters "demo-1.0-$sha2_7-e2e1.apk") -Value 'same'
    Assert ((Split-Path -Leaf (Find-BoundApk $masters 'demo' $sha2)) -eq "demo-1.0-$sha2_7-e2e1.apk") 'a master copy that exists only with a suffix is found'
    Set-Content -LiteralPath (Join-Path $masters "demo-1.0-$sha2_7-e2e2.apk") -Value 'other'
    Assert ((Get-StopCode { Find-BoundApk $masters 'demo' $sha2 }) -eq 7) 'several different master copies for one commit are exit 7'
    Set-Content -LiteralPath (Join-Path $masters "demo-1.0-$sha2_7-e2e2.apk.provenance.json") -Value '{ not json'
    Assert ((Get-StopCode { Find-BoundApk $masters 'demo' $sha2 }) -eq 7) 'a malformed sidecar is exit 7, not an unexpected error'
    $orphanDir = Join-Path $root 'orphan'
    New-Item -ItemType Directory -Path $orphanDir | Out-Null
    $orphan = Join-Path $orphanDir "demo-1.0-$sha2_7.apk.provenance.json"
    Set-Content -LiteralPath $orphan -Value 'owner note'
    $info = [pscustomobject]@{ Package = 'p'; VersionName = '1.0'; CertSha256 = @($certHex) }
    Assert ((Get-StopCode { Publish-MasterCopy $unbound $orphanDir "demo-1.0-$sha2_7.apk" $sha2 $info }) -eq 5 -and
        (Get-Content $orphan -Raw) -match 'owner note' -and -not (Test-Path (Join-Path $orphanDir "demo-1.0-$sha2_7.apk"))) 'an orphan sidecar is not overwritten'

    # Device selection (pure logic)
    $phoneA = New-Device 'PHONE-A 1234' '12d1' '107e'
    $tablet = New-Device 'Tablet' '18d1' '4ee1'
    $ids = Get-UsbIds '::{20D04FE0-3AEA-1069-A2D8-08002B30309D}\\\?\usb#vid_12D1&pid_107E&mi_00#7&1a2b3c4d&0&0000#{6ac27878-a6fa-4155-ba85-f98f491d4f33}'
    Assert ($ids.VendorId -eq '12d1' -and $ids.ProductId -eq '107e') 'USB VID/PID are parsed from the shell path'
    Assert ($null -eq (Get-UsbIds '::{20D04FE0-3AEA-1069-A2D8-08002B30309D}\C:\')) 'non-USB items are not candidates'
    Assert ((Get-StopCode { Select-Device @($phoneA) $null '' }) -eq 3) 'no record: ask, even with one candidate'
    Assert ((Get-StopCode { Select-Device @() $null '' }) -eq 4) 'no candidates: not connected'
    $record = [pscustomobject]@{ name = 'PHONE-A 1234'; vendorId = '12D1'; productId = '107E' }
    Assert ((Select-Device @($tablet, $phoneA) $record '').Candidate.Name -eq $phoneA.Name) 'saved name selects the phone among others'
    $renamed = New-Device 'PHONE-A renamed' '12d1' '107e'
    $choice = Select-Device @($tablet, $renamed) $record ''
    Assert ($choice.Candidate.Name -eq 'PHONE-A renamed' -and $choice.Note -match 'VID/PID') 'saved VID/PID selects a renamed phone and reports it'
    Assert ((Get-StopCode { Select-Device @($tablet) $record '' }) -eq 3) 'a record matching nothing asks again'
    Assert ((Get-StopCode { Select-Device @($phoneA, (New-Device 'PHONE-A 1234' '12d1' '107e')) $record '' }) -eq 3) 'two devices with the saved identity ask again'
    $choice = Select-Device @($tablet, $phoneA) $null 'PHONE-A 1234'
    Assert ($choice.Save -and $choice.Candidate.VendorId -eq '12d1') '-Device selects by exact name and marks the record for saving'
    Assert ((Get-StopCode { Select-Device @($tablet) $null 'Missing' }) -eq 3) '-Device with an unknown name lists candidates'

    # Delivery to the (fake) phone
    $script:Devices = @($tablet, $phoneA)
    $phone = Join-Path $root 'phones\PHONE-A 1234\Internal storage\Download'
    $delivered = Join-Path $phone "demo-1.0-$sha2_7.apk"
    $r = Invoke-ApkDelivery @common
    Assert ($r.exitCode -eq 3 -and -not ((Get-Content $configPath -Raw) -match 'vendorId')) 'first device run asks and saves nothing'
    $r = Invoke-ApkDelivery @common -Device 'PHONE-A 1234' -DryRun
    Assert ($r.exitCode -eq 0 -and $r.status -eq 'planned' -and -not (Test-Path $delivered)) '-DryRun copies nothing'
    Assert (-not ((Get-Content $configPath -Raw) -match 'vendorId')) '-DryRun saves no device record'
    $r = Invoke-ApkDelivery @common -Device 'PHONE-A 1234'
    Assert ($r.exitCode -eq 0 -and $r.status -eq 'delivered' -and (Test-Path $delivered)) '-Device delivers to Internal storage\Download'
    $saved = (Get-Content $configPath -Raw | ConvertFrom-Json)
    Assert ($saved.device.vendorId -eq '12d1' -and $saved.device.name -eq 'PHONE-A 1234' -and $saved.repos.demo.app -eq 'demo' -and $saved.repos.demo.releaseDir -eq $release) 'device record is saved and repo settings are kept'
    Assert ($r.destination -eq "PHONE-A 1234\Internal storage\Download\demo-1.0-$sha2_7.apk") 'report names the destination'
    $r = Invoke-ApkDelivery @common
    Assert ($r.exitCode -eq 0 -and $r.status -eq 'already-present' -and ($r.notes -match 'read back')) 'same file on the phone is verified by read-back and reported as already present'
    $script:Unreadable = $true
    $r = Invoke-ApkDelivery @common
    Assert ($r.exitCode -eq 4 -and $r.message -match 'could not be read back') 'an existing file that cannot be read back is exit 4, not 5'
    $script:Unreadable = $false
    $script:NoSize = $true
    $r = Invoke-ApkDelivery @common
    Assert ($r.exitCode -eq 0 -and $r.status -eq 'already-present') 'a phone that reports no size leaves the decision to the read-back'
    $script:NoSize = $false
    $changed = [IO.File]::ReadAllBytes($delivered); $changed[0] = $changed[0] -bxor 1; [IO.File]::WriteAllBytes($delivered, $changed)
    $r = Invoke-ApkDelivery @common
    Assert ($r.exitCode -eq 5 -and $r.message -match 'SHA-256') 'same name and size but different content is exit 5, not already present'
    Set-Content -LiteralPath $delivered -Value 'xx' -NoNewline
    $r = Invoke-ApkDelivery @common
    Assert ($r.exitCode -eq 5 -and $r.message -match 'partial' -and (Get-Content $delivered -Raw) -eq 'xx') 'a different-size file with that name is exit 5 and stays untouched'
    $script:CorruptCopy = $true
    $r = Invoke-ApkDelivery @common -Suffix '-bad'
    Assert ($r.exitCode -eq 4 -and $r.message -match 'incomplete') 'a copy whose read-back differs is exit 4, not delivered'
    $script:CorruptCopy = $false
    $r = Invoke-ApkDelivery @common -Suffix '-e2e1'
    Assert ($r.exitCode -eq 0 -and (Test-Path (Join-Path $phone "demo-1.0-$sha2_7-e2e1.apk"))) '-Suffix delivers under a new name'
    Assert ((Test-NameTaken @('demo-1.0-abcdef1') 'demo-1.0-abcdef1.apk')) 'a listing without extensions still counts as a collision'
    Assert (-not (Test-NameTaken @('demo-1.0-abcdef1-e2e1.apk') 'demo-1.0-abcdef1.apk')) 'a longer name is not a collision'
    $script:Devices = @()
    Assert ((Invoke-ApkDelivery @common -Suffix '-e2e2').exitCode -eq 4) 'unplugged phone: device not ready'
}
finally {
    if (Test-Path $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}

if ($failures.Count) {
    Write-Host "$($failures.Count) check(s) failed."
    exit 1
}
Write-Host 'All apk-delivery checks passed.'
