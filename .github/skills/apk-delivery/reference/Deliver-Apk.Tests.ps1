<#
.SYNOPSIS
Checks Deliver-Apk.ps1 with temporary git repositories and a fake MTP folder.
Never touches a phone, ~\.apk-delivery, the Android SDK or Gradle.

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
$script:ApkInfo = [pscustomobject]@{ Package = 'com.example.demo'; VersionName = '1.0'; CertSha256 = @('aabb') }
function Get-ApkInfo([string]$Path, $Config) { return $script:ApkInfo }
$script:Devices = @()
function Get-MtpCandidates { return , @($script:Devices) }
function Get-MtpTargetFolder($Candidate, [string]$Storage, [string]$Folder) {
    $dir = Join-Path $root "phones\$($Candidate.Name)\$Storage\$Folder"
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    return $dir
}
function Get-MtpFolderNames($TargetFolder) { return @(Get-ChildItem -LiteralPath $TargetFolder -Name) }
function Copy-FileToMtp($TargetFolder, [string]$LocalPath, [string]$Name, [int]$TimeoutSec) {
    $target = Join-Path $TargetFolder $Name
    if (Test-Path -LiteralPath $target) { throw "fake phone: $Name would be overwritten" }
    Copy-Item -LiteralPath $LocalPath -Destination $target
    return $true
}

function New-Device([string]$Name, [string]$Vid, [string]$ProductId) {
    return [pscustomobject]@{ Name = $Name; VendorId = $Vid; ProductId = $ProductId; Item = $null }
}

try {
    New-Item -ItemType Directory -Path $root | Out-Null
    $origin = Join-Path $root 'demo.git'
    $work = Join-Path $root 'work'
    $other = Join-Path $root 'other'
    G $root @('init', '--quiet', '--bare', '--initial-branch=main', $origin) | Out-Null
    G $root @('clone', '--quiet', $origin, $work) | Out-Null
    Set-Content -LiteralPath (Join-Path $work 'README') -Value 'one'
    G $work @('add', 'README') | Out-Null
    G $work @('commit', '--quiet', '-m', 'one') | Out-Null
    G $work @('push', '--quiet', 'origin', 'HEAD:main') | Out-Null
    G $work @('remote', 'set-head', 'origin', 'main') | Out-Null
    $sha = G $work @('rev-parse', 'HEAD')
    $sha7 = $sha.Substring(0, 7)

    $release = Join-Path $root 'release'
    $configPath = Join-Path $root 'config\config.json'
    New-Item -ItemType Directory -Path (Split-Path $configPath) | Out-Null
    $config = @{ repos = @{ demo = @{ app = 'demo'; package = 'com.example.demo'; certSha256 = 'AA:BB'; releaseDir = $release } } }
    Set-Content -LiteralPath $configPath -Value ($config | ConvertTo-Json -Depth 5) -Encoding UTF8
    $inbox = Join-Path $root 'inbox'
    New-Item -ItemType Directory -Path $inbox | Out-Null
    $apk = Join-Path $inbox "app-release-$sha7.apk"
    Set-Content -LiteralPath $apk -Value 'fake apk bytes'
    $expectedName = "demo-1.0-$sha7.apk"
    $common = @{ RepoPath = $work; ConfigPath = $configPath }

    # Naming
    Assert ((Get-ApkName 'md-reader' '0.1.0' 'f1bf385aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa') -eq 'md-reader-0.1.0-f1bf385.apk') 'name is <app>-<versionName>-<sha7>.apk'
    Assert ((Get-ApkName 'md-reader' '0.1.0' 'f1bf385' '-e2e1') -eq 'md-reader-0.1.0-f1bf385-e2e1.apk') 'suffix goes before .apk'
    Assert ((Get-StopCode { Get-ApkName 'demo' '1.0 beta' $sha }) -eq 6) 'a versionName with a space is refused'
    $r = Invoke-ApkDelivery @common -Apk $apk -NoDevice -Suffix 'bad suffix'
    Assert ($r.exitCode -eq 6) 'a suffix without a leading dash or with spaces is refused'
    # Real aapt2 36 output for md-reader f1bf385: platformBuildVersionName follows versionName.
    $badging = ConvertFrom-Badging "package: name='io.github.stopcran.mdreader' versionCode='1' versionName='0.1.0' platformBuildVersionName='16' platformBuildVersionCode='36' compileSdkVersion='36' compileSdkVersionCodename='16'`nsdkVersion:'26'"
    Assert ($badging.Package -eq 'io.github.stopcran.mdreader' -and $badging.VersionName -eq '0.1.0') 'versionName is not taken from platformBuildVersionName'

    # Fresh delivery to the master copy
    $r = Invoke-ApkDelivery @common -Apk $apk -NoDevice
    $master = Join-Path $release $expectedName
    Assert ($r.exitCode -eq 0 -and $r.commit -eq $sha -and $r.apk -eq $expectedName) 'fresh clean checkout with a bound APK succeeds'
    Assert ((Test-Path $master) -and (Test-Path "$master.provenance.json")) 'master copy and provenance sidecar are written'
    Assert (((Get-Content "$master.provenance.json" -Raw | ConvertFrom-Json).commit) -eq $sha) 'provenance names the full commit'
    Assert ($r.sha256 -eq (Get-FileSha256 $apk) -and @($r.certSha256) -contains 'aabb') 'report carries SHA-256 and certificate digest'
    $r = Invoke-ApkDelivery @common -NoDevice
    Assert ($r.exitCode -eq 0 -and $r.master -like 'Reused*') 'without -Apk the master copy for the commit is found and reused'

    # No overwrite of the master copy
    Set-Content -LiteralPath $apk -Value 'different bytes'
    $r = Invoke-ApkDelivery @common -Apk $apk -NoDevice
    Assert ($r.exitCode -eq 5 -and ((Get-Content $master -Raw) -match 'fake apk bytes')) 'differing master copy is a collision and stays untouched'
    Set-Content -LiteralPath $apk -Value 'fake apk bytes'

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
    Assert ($r.exitCode -eq 0 -and $r.commit -eq $sha) '-Commit delivers an explicit older commit when HEAD equals it'
    $r = Invoke-ApkDelivery @common -Apk $apk -NoDevice -Pull
    Assert ((G $work @('rev-parse', 'HEAD')) -eq $sha2) '-Pull fast-forwards a clean checkout to origin/main'
    Assert ($r.exitCode -eq 7 -and $r.commit -eq $sha2) 'an APK named for the old commit is not bound to the new one'

    Set-Content -LiteralPath (Join-Path $work 'local.txt') -Value 'local'
    G $work @('add', 'local.txt') | Out-Null
    G $work @('commit', '--quiet', '-m', 'local') | Out-Null
    $r = Invoke-ApkDelivery @common -Apk $apk -NoDevice -Pull
    Assert ($r.exitCode -eq 2 -and $r.message -match 'refusing to pull') '-Pull refuses a checkout with local commits'
    G $work @('reset', '--quiet', '--hard', $sha2) | Out-Null

    # Binding an APK to the commit
    $sha2_7 = $sha2.Substring(0, 7)
    $unbound = Join-Path $inbox 'app-release.apk'
    Set-Content -LiteralPath $unbound -Value 'second build'
    $r = Invoke-ApkDelivery @common -Apk $unbound -NoDevice
    Assert ($r.exitCode -eq 7) 'an APK without the SHA in its name or a sidecar is refused'
    Set-Content -LiteralPath "$unbound.provenance.json" -Value (@{ commit = $sha2 } | ConvertTo-Json)
    $r = Invoke-ApkDelivery @common -Apk $unbound -NoDevice
    Assert ($r.exitCode -eq 0 -and $r.apk -eq "demo-1.0-$sha2_7.apk") 'a provenance sidecar naming the commit binds the APK'

    # Signature and package checks
    $script:ApkInfo = [pscustomobject]@{ Package = 'com.example.demo'; VersionName = '1.0'; CertSha256 = @('ccdd') }
    $r = Invoke-ApkDelivery @common -Apk $unbound -NoDevice
    Assert ($r.exitCode -eq 6 -and $r.message -match 'not the configured') 'a different signing certificate is refused'
    $script:ApkInfo = [pscustomobject]@{ Package = 'com.example.other'; VersionName = '1.0'; CertSha256 = @('aabb') }
    $r = Invoke-ApkDelivery @common -Apk $unbound -NoDevice
    Assert ($r.exitCode -eq 6) 'a different package is refused'
    $script:ApkInfo = [pscustomobject]@{ Package = 'com.example.demo'; VersionName = '1.0'; CertSha256 = @('aabb') }

    # Device selection (pure logic)
    $huawei = New-Device 'LAPTOP-I0LGLLA8 6338' '12d1' '107e'
    $tablet = New-Device 'Tablet' '18d1' '4ee1'
    $ids = Get-UsbIds '::{20D04FE0-3AEA-1069-A2D8-08002B30309D}\\\?\usb#vid_12D1&pid_107E&mi_00#7&1a2b3c4d&0&0000#{6ac27878-a6fa-4155-ba85-f98f491d4f33}'
    Assert ($ids.VendorId -eq '12d1' -and $ids.ProductId -eq '107e') 'USB VID/PID are parsed from the shell path'
    Assert ($null -eq (Get-UsbIds '::{20D04FE0-3AEA-1069-A2D8-08002B30309D}\C:\')) 'non-USB items are not candidates'
    Assert ((Get-StopCode { Select-Device @($huawei) $null '' }) -eq 3) 'no record: ask, even with one candidate'
    Assert ((Get-StopCode { Select-Device @() $null '' }) -eq 4) 'no candidates: not connected'
    $record = [pscustomobject]@{ name = 'LAPTOP-I0LGLLA8 6338'; vendorId = '12D1'; productId = '107E' }
    Assert ((Select-Device @($tablet, $huawei) $record '').Candidate.Name -eq $huawei.Name) 'saved name selects the phone among others'
    $renamed = New-Device 'HUAWEI P30' '12d1' '107e'
    $choice = Select-Device @($tablet, $renamed) $record ''
    Assert ($choice.Candidate.Name -eq 'HUAWEI P30' -and $choice.Note -match 'VID/PID') 'saved VID/PID selects a renamed phone and reports it'
    Assert ((Get-StopCode { Select-Device @($tablet) $record '' }) -eq 3) 'a record matching nothing asks again'
    Assert ((Get-StopCode { Select-Device @($huawei, (New-Device 'LAPTOP-I0LGLLA8 6338' '12d1' '107e')) $record '' }) -eq 3) 'two devices with the saved identity ask again'
    $choice = Select-Device @($tablet, $huawei) $null 'LAPTOP-I0LGLLA8 6338'
    Assert ($choice.Save -and $choice.Candidate.VendorId -eq '12d1') '-Device selects by exact name and marks the record for saving'
    Assert ((Get-StopCode { Select-Device @($tablet) $null 'Missing' }) -eq 3) '-Device with an unknown name lists candidates'

    # Delivery to the (fake) phone
    $script:Devices = @($tablet, $huawei)
    $phone = Join-Path $root 'phones\LAPTOP-I0LGLLA8 6338\Internal storage\Download'
    $r = Invoke-ApkDelivery @common
    Assert ($r.exitCode -eq 3 -and -not ((Get-Content $configPath -Raw) -match 'vendorId')) 'first device run asks and saves nothing'
    $r = Invoke-ApkDelivery @common -Device 'LAPTOP-I0LGLLA8 6338' -DryRun
    Assert ($r.exitCode -eq 0 -and $r.status -eq 'planned' -and -not (Test-Path (Join-Path $phone "demo-1.0-$sha2_7.apk"))) '-DryRun copies nothing'
    Assert (-not ((Get-Content $configPath -Raw) -match 'vendorId')) '-DryRun saves no device record'
    $r = Invoke-ApkDelivery @common -Device 'LAPTOP-I0LGLLA8 6338'
    Assert ($r.exitCode -eq 0 -and (Test-Path (Join-Path $phone "demo-1.0-$sha2_7.apk"))) '-Device delivers to Internal storage\Download'
    $saved = (Get-Content $configPath -Raw | ConvertFrom-Json)
    Assert ($saved.device.vendorId -eq '12d1' -and $saved.device.name -eq 'LAPTOP-I0LGLLA8 6338' -and $saved.repos.demo.app -eq 'demo') 'device record is saved and repo settings are kept'
    Assert ($r.destination -eq "LAPTOP-I0LGLLA8 6338\Internal storage\Download\demo-1.0-$sha2_7.apk") 'report names the destination'
    $r = Invoke-ApkDelivery @common
    Assert ($r.exitCode -eq 5 -and $r.message -match 'never overwritten') 'existing file on the phone is a collision, not an overwrite'
    $r = Invoke-ApkDelivery @common -Suffix '-e2e1'
    Assert ($r.exitCode -eq 0 -and (Test-Path (Join-Path $phone "demo-1.0-$sha2_7-e2e1.apk"))) '-Suffix delivers under a new name'
    Assert ((Test-NameTaken @('demo-1.0-abcdef1') 'demo-1.0-abcdef1.apk')) 'a listing without extensions still counts as a collision'
    Assert (-not (Test-NameTaken @('demo-1.0-abcdef1-e2e1.apk') 'demo-1.0-abcdef1.apk')) 'a longer name is not a collision'
    $script:Devices = @()
    $r = Invoke-ApkDelivery @common -Suffix '-e2e2'
    Assert ($r.exitCode -eq 4) 'unplugged phone: device not ready'
}
finally {
    if (Test-Path $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}

if ($failures.Count) {
    Write-Host "$($failures.Count) check(s) failed."
    exit 1
}
Write-Host 'All apk-delivery checks passed.'
