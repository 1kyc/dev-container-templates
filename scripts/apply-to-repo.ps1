<#
.SYNOPSIS
  Copy this template's .devcontainer/ into another repository (Windows host).

.DESCRIPTION
  Whatever branch of THIS repo is checked out is what gets copied:
    main    minimal - Claude Code, Codex, git/GitHub
    python  the same, plus uv and a managed Python

  Only .devcontainer/ travels. This repo's README, LICENSE, scripts/ and
  examples/ stay here.

.EXAMPLE
  .\scripts\apply-to-repo.ps1 C:\Users\me\dev\my-project
  .\scripts\apply-to-repo.ps1 C:\Users\me\dev\my-project -Force
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$TargetRepo,

    [switch]$Force
)

$ErrorActionPreference = 'Stop'

$srcRoot = Split-Path -Parent $PSScriptRoot
$src = Join-Path $srcRoot '.devcontainer'
if (-not (Test-Path -LiteralPath $src)) {
    throw "No .devcontainer/ found in $srcRoot"
}

if (-not (Test-Path -LiteralPath $TargetRepo)) {
    throw "Target does not exist: $TargetRepo"
}
$destRoot = (Resolve-Path -LiteralPath $TargetRepo).Path
$dest = Join-Path $destRoot '.devcontainer'

if ($destRoot -eq $srcRoot) {
    throw 'Target is this template repo itself; nothing to do.'
}

if (-not (Test-Path -LiteralPath (Join-Path $destRoot '.git'))) {
    Write-Warning "$destRoot is not a git repository. The container expects one (it mounts this folder)."
}

if (Test-Path -LiteralPath $dest) {
    if (-not $Force) {
        throw "$dest already exists. Re-run with -Force to replace it."
    }
    $backup = "$dest.backup-" + (Get-Date -Format 'yyyyMMdd-HHmmss')
    Move-Item -LiteralPath $dest -Destination $backup
    Write-Host "Moved existing .devcontainer/ to $(Split-Path -Leaf $backup)"
}

Copy-Item -LiteralPath $src -Destination $dest -Recurse

# Files copied on Windows lose their Unix executable bit once they reach git.
# Set it in the index so setup.sh and the guards stay runnable in the container
# (a non-executable hook is a silently disabled hook).
Push-Location $destRoot
try {
    $isRepo = $false
    git rev-parse --git-dir 2>$null | Out-Null
    if ($?) { $isRepo = $true }
    if ($isRepo) {
        git add --intent-to-add .devcontainer 2>$null | Out-Null
        foreach ($f in @(
                '.devcontainer/setup.sh',
                '.devcontainer/guards/bin/gh',
                '.devcontainer/guards/hooks/pre-push')) {
            if (Test-Path -LiteralPath (Join-Path $destRoot $f)) {
                git update-index --chmod=+x $f 2>$null | Out-Null
            }
        }
    }
}
finally {
    Pop-Location
}

$branch = (git -C $srcRoot rev-parse --abbrev-ref HEAD 2>$null)
if (-not $branch) { $branch = '?' }
$name = Split-Path -Leaf $destRoot

Write-Host ""
Write-Host "Copied .devcontainer/ (template branch: $branch) into $destRoot"
Write-Host ""
Write-Host "Next:"
Write-Host "  1. Create a fine-grained GitHub token limited to the '$name' repo:"
Write-Host "     https://github.com/settings/personal-access-tokens/new"
Write-Host "     Repository access: Only select repositories -> $name"
Write-Host "     Permissions: Contents RW, Pull requests RW, Metadata RO"
Write-Host "  2. Open $destRoot in VS Code -> 'Dev Containers: Reopen in Container'"
Write-Host "  3. In the container terminal:"
Write-Host "       gh auth login --hostname github.com --git-protocol https   # paste the token"
Write-Host "       bash .devcontainer/setup.sh"
Write-Host "       claude        # then /login"
Write-Host "       codex login"
Write-Host "  4. Commit .devcontainer/ to the repo when you are happy with it."
Write-Host ""
