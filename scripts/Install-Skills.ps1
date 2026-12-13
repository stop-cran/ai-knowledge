<#
.SYNOPSIS
Links this checkout's skills into the user-level Copilot skills directory.

.DESCRIPTION
Each skill under .github\skills is exposed as a directory junction in the
destination (by default ~\.copilot\skills), so every new Copilot session
sees the checkout's current content without copying. Junctions need no
administrator rights or Developer Mode.

The script is idempotent. An existing junction to the same skill is left as
is. A plain directory is replaced only when its files are identical to the
skill's files. A junction to another location is repointed only with -Force.
Anything else is reported as a conflict, left untouched, and makes the script
exit with code 1.

Copilot reads the available skills when a session starts: open a new session
after installing.

.PARAMETER Skill
Names of the skills to install. Defaults to every skill in the checkout.

.PARAMETER Destination
The user-level skills directory. Defaults to ~\.copilot\skills.

.PARAMETER SourceRoot
The directory that holds the skills. Defaults to this checkout's .github\skills.

.PARAMETER Force
Repoint junctions that point to another location. Plain directories with
different content are never deleted.

.EXAMPLE
.\scripts\Install-Skills.ps1 -WhatIf

.EXAMPLE
.\scripts\Install-Skills.ps1 -Skill skill-methodology
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string[]]$Skill,
    [string]$Destination = (Join-Path $HOME '.copilot\skills'),
    [string]$SourceRoot,
    [switch]$Force
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# Windows PowerShell 5.1 leaves $PSScriptRoot empty in parameter defaults.
if (-not $SourceRoot) { $SourceRoot = Join-Path $PSScriptRoot '..\.github\skills' }

function Get-NormalizedPath([string]$Path) {
    return [IO.Path]::GetFullPath($Path).TrimEnd('\')
}

function Test-ReparsePoint($Item) {
    return [bool]($Item.Attributes -band [IO.FileAttributes]::ReparsePoint)
}

function Get-LinkTarget($Item) {
    $target = @($Item.Target) | Select-Object -First 1
    if (-not $target) { return $null }
    if (-not [IO.Path]::IsPathRooted($target)) {
        $target = Join-Path (Split-Path $Item.FullName -Parent) $target
    }
    return Get-NormalizedPath $target
}

function Resolve-RealPath([string]$Path) {
    # Follows junctions and symlinks in every component, so aliases of one directory compare equal.
    $full = Get-NormalizedPath $Path
    for ($depth = 0; $depth -lt 32; $depth++) {
        $parts = $full.Split('\')
        $prefix = $parts[0]
        $changed = $false
        for ($i = 1; $i -lt $parts.Length; $i++) {
            $prefix = $prefix + '\' + $parts[$i]
            $item = Get-Item -LiteralPath $prefix -Force -ErrorAction SilentlyContinue
            if (-not $item) { return $full }
            if (Test-ReparsePoint $item) {
                $target = Get-LinkTarget $item
                if (-not $target) { return $full }
                $rest = if ($i + 1 -lt $parts.Length) { ($parts[($i + 1)..($parts.Length - 1)] | Where-Object { $_ }) -join '\' } else { '' }
                $full = if ($rest) { Get-NormalizedPath (Join-Path $target $rest) } else { $target }
                $changed = $true
                break
            }
        }
        if (-not $changed) { return $full }
    }
    throw "Too many nested links while resolving $Path"
}

function Test-SameOrInside([string]$Inner, [string]$Outer) {
    return ($Inner -ieq $Outer) -or $Inner.StartsWith($Outer + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Get-Sha256([string]$Path) {
    # Get-FileHash in Windows PowerShell 5.1 does nothing under -WhatIf.
    $sha = [Security.Cryptography.SHA256]::Create()
    $stream = [IO.File]::OpenRead($Path)
    try { return [BitConverter]::ToString($sha.ComputeHash($stream)) }
    finally { $stream.Dispose(); $sha.Dispose() }
}

function Get-ContentDifference([string]$Left, [string]$Right) {
    $hashes = @{}
    foreach ($side in @(@{ Name = 'source'; Root = $Left }, @{ Name = 'installed'; Root = $Right })) {
        $root = Get-NormalizedPath $side.Root
        foreach ($file in Get-ChildItem -LiteralPath $root -Recurse -Force -File) {
            $relative = $file.FullName.Substring($root.Length + 1)
            if ($relative -match '(^|\\)__pycache__(\\|$)') { continue }
            if (-not $hashes.ContainsKey($relative)) { $hashes[$relative] = @{} }
            $hashes[$relative][$side.Name] = Get-Sha256 $file.FullName
        }
    }
    $differences = @()
    foreach ($relative in ($hashes.Keys | Sort-Object)) {
        $entry = $hashes[$relative]
        if (-not $entry.ContainsKey('source')) { $differences += "only installed: $relative" }
        elseif (-not $entry.ContainsKey('installed')) { $differences += "only in source: $relative" }
        elseif ($entry['source'] -ne $entry['installed']) { $differences += "differs: $relative" }
    }
    return , $differences
}

function New-Result([string]$Name, [string]$Action, [string]$Detail) {
    return [pscustomobject]@{ Skill = $Name; Action = $Action; Detail = $Detail }
}

$SourceRoot = Get-NormalizedPath $SourceRoot
$Destination = Get-NormalizedPath $Destination

if (-not (Test-Path -LiteralPath $SourceRoot -PathType Container)) {
    throw "Skill source directory not found: $SourceRoot"
}

$realSource = Resolve-RealPath $SourceRoot
$realDestination = Resolve-RealPath $Destination
if ((Test-SameOrInside $realDestination $realSource) -or (Test-SameOrInside $realSource $realDestination)) {
    throw "Destination $Destination resolves to $realDestination, which overlaps the skill source $realSource. Remove that link first; per-skill links are created inside a real directory."
}

$available = @(Get-ChildItem -LiteralPath $SourceRoot -Directory |
    Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'SKILL.md') -PathType Leaf } |
    Select-Object -ExpandProperty Name)

if (-not $Skill) { $Skill = $available }
$unknown = @($Skill | Where-Object { $available -notcontains $_ })
if ($unknown.Count) {
    throw "Unknown skill(s): $($unknown -join ', '). Available: $($available -join ', ')"
}

if (-not (Test-Path -LiteralPath $Destination -PathType Container)) {
    if ($PSCmdlet.ShouldProcess($Destination, 'Create skills directory')) {
        New-Item -ItemType Directory -Path $Destination | Out-Null
    }
}

$results = @(foreach ($name in $Skill) {
    $source = Join-Path $SourceRoot $name
    $link = Join-Path $Destination $name
    $existing = $null
    if (Test-Path -LiteralPath $Destination -PathType Container) {
        # Get-ChildItem also lists broken junctions, which Test-Path reports as absent.
        $existing = Get-ChildItem -LiteralPath $Destination -Force | Where-Object { $_.Name -eq $name }
    }

    if (-not $existing) {
        if ($PSCmdlet.ShouldProcess($link, "Create junction to $source")) {
            New-Item -ItemType Junction -Path $link -Value $source | Out-Null
        }
        New-Result $name 'Created' $source
    }
    elseif (Test-ReparsePoint $existing) {
        $target = Get-LinkTarget $existing
        if ($target -and ($target -ieq $source)) {
            New-Result $name 'Unchanged' $source
        }
        elseif ($Force) {
            if ($PSCmdlet.ShouldProcess($link, "Repoint junction from $target to $source")) {
                # Deletes only the link; Remove-Item may recurse into the target.
                [IO.Directory]::Delete($link, $false)
                New-Item -ItemType Junction -Path $link -Value $source | Out-Null
            }
            New-Result $name 'Repointed' "$target -> $source"
        }
        else {
            New-Result $name 'Conflict' "links to $target; rerun with -Force to repoint"
        }
    }
    elseif (-not $existing.PSIsContainer) {
        New-Result $name 'Conflict' "a file named $name is in the way"
    }
    else {
        $nested = @(Get-ChildItem -LiteralPath $link -Recurse -Force | Where-Object { Test-ReparsePoint $_ })
        if ($nested.Count) {
            New-Result $name 'Conflict' "plain copy contains links; resolve manually: $link"
            continue
        }
        if ((Resolve-RealPath $link) -ieq (Resolve-RealPath $source)) {
            New-Result $name 'Conflict' "$link is the source itself through another link; resolve manually"
            continue
        }
        $differences = Get-ContentDifference $source $link
        if ($differences.Count) {
            $shown = ($differences | Select-Object -First 5) -join '; '
            New-Result $name 'Conflict' "plain copy differs from source; reconcile it manually ($shown)"
        }
        else {
            if ($PSCmdlet.ShouldProcess($link, "Replace identical copy with junction to $source")) {
                Remove-Item -LiteralPath $link -Recurse -Force
                New-Item -ItemType Junction -Path $link -Value $source | Out-Null
            }
            New-Result $name 'ReplacedCopy' $source
        }
    }
})

Write-Host ($results | Format-Table -AutoSize -Wrap | Out-String -Width 4096).TrimEnd()
$conflicts = @($results | Where-Object { $_.Action -eq 'Conflict' })
if ($conflicts.Count) {
    Write-Host "Left $($conflicts.Count) conflict(s) untouched; resolve them and rerun." -ForegroundColor Red
    exit 1
}
if (-not $WhatIfPreference) {
    Write-Host 'Start a new Copilot session to load the installed skills.'
}
