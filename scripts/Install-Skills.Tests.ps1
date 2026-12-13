<#
.SYNOPSIS
Checks Install-Skills.ps1 against temporary directories; never touches ~\.copilot.

.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install-Skills.Tests.ps1
#>
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$installer = Join-Path $PSScriptRoot 'Install-Skills.ps1'
$root = Join-Path ([IO.Path]::GetTempPath()) ("skill-install-test-" + [guid]::NewGuid().ToString('N'))
$failures = New-Object System.Collections.Generic.List[string]

function Assert([bool]$Condition, [string]$Message) {
    if ($Condition) { Write-Host "ok   $Message" }
    else { Write-Host "FAIL $Message"; $failures.Add($Message) }
}

function Invoke-Installer([string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'
    $output = & powershell -NoProfile -ExecutionPolicy Bypass -File $installer @Arguments 2>&1
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output | Out-String) }
}

function Get-Target([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force
    if (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $null }
    return [IO.Path]::GetFullPath((@($item.Target) | Select-Object -First 1)).TrimEnd('\')
}

function New-Skill([string]$Parent, [string]$Name, [string]$Body) {
    $dir = Join-Path $Parent $Name
    New-Item -ItemType Directory -Path (Join-Path $dir 'reference') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $dir 'SKILL.md') -Value $Body -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $dir 'reference\note.txt') -Value "note for $Name" -Encoding UTF8
    return $dir
}

try {
    $sources = Join-Path $root 'checkout\.github\skills'
    $other = Join-Path $root 'other'
    $dest = Join-Path $root 'home\.copilot\skills'
    $alpha = New-Skill $sources 'alpha' 'alpha skill'
    $beta = New-Skill $sources 'beta' 'beta skill'
    New-Item -ItemType Directory -Path (Join-Path $sources 'not-a-skill') | Out-Null
    $common = @('-SourceRoot', $sources, '-Destination', $dest)

    $run = Invoke-Installer ($common + '-WhatIf')
    Assert ($run.ExitCode -eq 0 -and -not (Test-Path $dest)) 'WhatIf changes nothing'

    $run = Invoke-Installer $common
    Assert ($run.ExitCode -eq 0) 'fresh install succeeds'
    Assert ((Get-Target (Join-Path $dest 'alpha')) -ieq $alpha) 'alpha is a junction to the checkout'
    Assert ((Get-Target (Join-Path $dest 'beta')) -ieq $beta) 'beta is a junction to the checkout'
    Assert (-not (Test-Path (Join-Path $dest 'not-a-skill'))) 'directories without SKILL.md are skipped'

    $run = Invoke-Installer $common
    Assert ($run.ExitCode -eq 0 -and ($run.Output -match 'Unchanged') -and ($run.Output -notmatch 'Created')) 'rerun is a no-op'

    [IO.Directory]::Delete((Join-Path $dest 'alpha'), $false)
    Copy-Item -LiteralPath $alpha -Destination (Join-Path $dest 'alpha') -Recurse
    $run = Invoke-Installer ($common + @('-Skill', 'alpha', '-WhatIf'))
    Assert ($run.ExitCode -eq 0 -and (Get-Target (Join-Path $dest 'alpha')) -eq $null) 'WhatIf keeps an identical plain copy'
    $run = Invoke-Installer ($common + @('-Skill', 'alpha'))
    Assert ($run.ExitCode -eq 0 -and $run.Output -match 'ReplacedCopy') 'identical plain copy is replaced'
    Assert ((Get-Target (Join-Path $dest 'alpha')) -ieq $alpha) 'replaced copy becomes a junction'
    Assert (Test-Path (Join-Path $alpha 'reference\note.txt')) 'replacing a copy keeps the source intact'

    [IO.Directory]::Delete((Join-Path $dest 'alpha'), $false)
    Copy-Item -LiteralPath $alpha -Destination (Join-Path $dest 'alpha') -Recurse
    Add-Content -LiteralPath (Join-Path $dest 'alpha\SKILL.md') -Value 'local edit'
    $run = Invoke-Installer ($common + @('-Skill', 'alpha', '-Force'))
    Assert ($run.ExitCode -eq 1 -and $run.Output -match 'differs: SKILL.md') 'differing copy is a conflict, even with -Force'
    Assert ((Get-Target (Join-Path $dest 'alpha')) -eq $null -and
        ((Get-Content (Join-Path $dest 'alpha\SKILL.md') -Raw) -match 'local edit')) 'differing copy is left untouched'
    Remove-Item -LiteralPath (Join-Path $dest 'alpha') -Recurse -Force

    $elsewhere = New-Skill $other 'alpha' 'old alpha'
    New-Item -ItemType Junction -Path (Join-Path $dest 'alpha') -Value $elsewhere | Out-Null
    $run = Invoke-Installer ($common + @('-Skill', 'alpha'))
    Assert ($run.ExitCode -eq 1 -and (Get-Target (Join-Path $dest 'alpha')) -ieq $elsewhere) 'foreign junction is a conflict without -Force'
    $run = Invoke-Installer ($common + @('-Skill', 'alpha', '-Force'))
    Assert ($run.ExitCode -eq 0 -and (Get-Target (Join-Path $dest 'alpha')) -ieq $alpha) '-Force repoints a foreign junction'
    Assert (Test-Path (Join-Path $elsewhere 'reference\note.txt')) 'repointing keeps the old target intact'

    $missing = Join-Path $other 'gone'
    New-Item -ItemType Directory -Path $missing | Out-Null
    [IO.Directory]::Delete((Join-Path $dest 'beta'), $false)
    New-Item -ItemType Junction -Path (Join-Path $dest 'beta') -Value $missing | Out-Null
    Remove-Item -LiteralPath $missing
    $run = Invoke-Installer ($common + @('-Skill', 'beta', '-Force'))
    Assert ($run.ExitCode -eq 0 -and (Get-Target (Join-Path $dest 'beta')) -ieq $beta) '-Force repoints a broken junction'

    $run = Invoke-Installer ($common + @('-Skill', 'nope'))
    Assert ($run.ExitCode -ne 0 -and $run.Output -match 'Unknown skill') 'unknown skill names fail'

    $aliasHome = Join-Path $root 'alias-home'
    New-Item -ItemType Directory -Path $aliasHome | Out-Null
    $aliasDest = Join-Path $aliasHome 'skills'
    New-Item -ItemType Junction -Path $aliasDest -Value $sources | Out-Null
    $run = Invoke-Installer @('-SourceRoot', $sources, '-Destination', $aliasDest)
    Assert ($run.ExitCode -ne 0 -and $run.Output -match 'overlaps') 'destination linked to the source is refused'
    Assert ((Test-Path (Join-Path $alpha 'SKILL.md')) -and (Test-Path (Join-Path $beta 'reference\note.txt'))) 'refusal keeps the source intact'
    $run = Invoke-Installer @('-SourceRoot', $sources, '-Destination', (Join-Path $sources 'nested'))
    Assert ($run.ExitCode -ne 0 -and $run.Output -match 'overlaps') 'destination inside the source is refused'

    $run = Invoke-Installer @('-Destination', (Join-Path $root 'default'), '-WhatIf')
    Assert ($run.ExitCode -eq 0 -and $run.Output -match 'skill-methodology' -and
        -not (Test-Path (Join-Path $root 'default'))) 'default source is this checkout'
}
finally {
    if (Test-Path $root) {
        # Remove junctions first so recursive deletion cannot follow them.
        Get-ChildItem -LiteralPath $root -Recurse -Force -Directory |
            Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint } |
            ForEach-Object { [IO.Directory]::Delete($_.FullName, $false) }
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}

if ($failures.Count) {
    Write-Host "$($failures.Count) check(s) failed."
    exit 1
}
Write-Host 'All installer checks passed.'
