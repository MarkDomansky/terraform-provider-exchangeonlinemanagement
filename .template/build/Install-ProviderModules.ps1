# MANAGED FILE - do not edit in your fork.
#
# Installs EXACTLY the PowerShell module versions pinned in
# provider/modules.json and proves each one imports. CI runs this before the
# unit and E2E suites, so a Dependency Updates PR that moves a pin is tested
# against the new module on every OS in the matrix, not just version-bumped.
#
# A no-op when provider/modules.json is absent or lists no modules.
#
#   ./.template/build/Install-ProviderModules.ps1
#
# The pins are what this repo tests against. They do not install anything for
# practitioners and are not the runtime minimum - that floor lives in your
# provider/scripts/startup.ps1. See .template/docs/dependency-updates.md.
#Requires -Version 7
[CmdletBinding()]
param(
    [ValidateSet('CurrentUser', 'AllUsers')]
    [string]$Scope = 'CurrentUser'
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$modulesPath = Join-Path $repoRoot 'provider/modules.json'

if (-not (Test-Path -LiteralPath $modulesPath)) {
    Write-Host '[modules] no provider/modules.json - nothing to install.'
    return
}
$modules = @((Get-Content -LiteralPath $modulesPath -Raw | ConvertFrom-Json).modules)
if ($modules.Count -eq 0) {
    Write-Host '[modules] provider/modules.json lists no modules - nothing to install.'
    return
}

foreach ($m in $modules) {
    if (-not $m.name -or -not $m.version) {
        throw "provider/modules.json: every entry needs a `"name`" and a `"version`" (got: $($m | ConvertTo-Json -Compress))"
    }
    $name = [string]$m.name
    $version = [string]$m.version
    $repository = if ($m.repository) { [string]$m.repository } else { 'PSGallery' }
    $isPrerelease = $version.Contains('-')
    # Import-Module matches the manifest's numeric ModuleVersion only.
    $numeric = ($version -split '-', 2)[0]

    $present = Get-Module -ListAvailable -Name $name | Where-Object { [string]$_.Version -eq $numeric }
    if ($present) {
        Write-Host "[modules] $name $version already installed ($($present[0].ModuleBase))."
    }
    else {
        Write-Host "[modules] installing $name $version from $repository ..."
        Install-PSResource -Name $name -Version $version -Repository $repository -Scope $Scope `
            -Prerelease:$isPrerelease -TrustRepository -AcceptLicense -Quiet -Reinstall
    }

    # Import in a child process: proves the module loads on this OS/PowerShell
    # without leaving it imported into the caller's session, where it could
    # shadow the stub functions unit tests define.
    $probe = "Import-Module -Name '$name' -RequiredVersion '$numeric' -ErrorAction Stop; " +
             "(Get-Module -Name '$name').Version.ToString()"
    $loaded = pwsh -NoProfile -NonInteractive -Command $probe
    if ($LASTEXITCODE -ne 0) { throw "[modules] $name $version installed but failed to import: $loaded" }
    Write-Host "[modules] $name $loaded imports cleanly."
}
