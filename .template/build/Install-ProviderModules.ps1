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
#
# Dependencies are installed only when nothing installed already satisfies
# them. PSResourceGet's own resolution does not count the modules PowerShell
# ships in $PSHOME, so left to itself it re-installs PackageManagement and
# PowerShellGet (which ExchangeOnlineManagement, among others, declares) into
# the user scope - and those newer copies shadow the shipped pair and break
# every later Install-Module in the job with "Unable to find module providers
# (PowerShellGet)".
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

function Test-DependencySatisfied {
    # Is some installed version of $Name inside $Range? A $null range means
    # "any version". Get-Module -ListAvailable covers every PSModulePath entry,
    # $PSHOME's shipped modules included - which is the whole point.
    #
    # The range is a NuGet VersionRange, but PSResourceGet loads NuGet in an
    # isolated load context, so [NuGet.Versioning.*] cannot be named from a
    # script. Compare against its bounds as System.Version instead.
    param([string]$Name, $Range)

    foreach ($installed in @(Get-Module -ListAvailable -Name $Name)) {
        if (Test-VersionInRange -Version $installed.Version -Range $Range) { return $installed }
    }
    return $null
}

function Test-VersionInRange {
    param([version]$Version, $Range)

    if ($null -eq $Range) { return $true }
    $v = ConvertTo-PaddedVersion $Version
    if ($Range.HasLowerBound) {
        $c = $v.CompareTo((ConvertTo-PaddedVersion $Range.MinVersion.Version))
        if ($c -lt 0 -or ($c -eq 0 -and -not $Range.IsMinInclusive)) { return $false }
    }
    if ($Range.HasUpperBound) {
        $c = $v.CompareTo((ConvertTo-PaddedVersion $Range.MaxVersion.Version))
        if ($c -gt 0 -or ($c -eq 0 -and -not $Range.IsMaxInclusive)) { return $false }
    }
    return $true
}

function ConvertTo-PaddedVersion {
    # [version]'1.2.3' (Revision -1) sorts below '1.2.3.0'; pad to four parts
    # so a manifest's 1.0.0.1 and a range's 1.0.0.1 compare as equal.
    param([version]$Version)
    [version]::new($Version.Major, [math]::Max($Version.Minor, 0), [math]::Max($Version.Build, 0), [math]::Max($Version.Revision, 0))
}

function Install-MissingDependency {
    # Install whatever $Resource (a Find-PSResource result) depends on that is
    # not already satisfied, recursively, each with -SkipDependencyCheck so
    # PSResourceGet never second-guesses what is installed.
    param($Resource, [string]$Repository, [int]$Depth = 0)

    if ($Depth -gt 10) { throw "[modules] dependency chain under $($Resource.Name) is more than 10 levels deep - is it circular?" }
    foreach ($dep in @($Resource.Dependencies)) {
        $satisfiedBy = Test-DependencySatisfied -Name $dep.Name -Range $dep.VersionRange
        if ($satisfiedBy) {
            Write-Host "[modules]   dependency $($dep.Name) $($dep.VersionRange) already satisfied by $($satisfiedBy.Version) ($($satisfiedBy.ModuleBase))."
            continue
        }
        $range = if ($null -eq $dep.VersionRange) { '*' } else { $dep.VersionRange.ToNormalizedString() }
        # Find-PSResource does not return a range's matches newest-first.
        $pick = Find-PSResource -Name $dep.Name -Version $range -Repository $Repository -ErrorAction Stop |
            Sort-Object -Property Version -Descending | Select-Object -First 1
        if (-not $pick) { throw "[modules] dependency $($dep.Name) $range of $($Resource.Name) was not found in $Repository." }
        Write-Host "[modules]   installing dependency $($dep.Name) $($pick.Version) ..."
        Install-PSResource -Name $pick.Name -Version ([string]$pick.Version) -Repository $Repository -Scope $Scope `
            -TrustRepository -AcceptLicense -Quiet -Reinstall -SkipDependencyCheck
        Install-MissingDependency -Resource $pick -Repository $Repository -Depth ($Depth + 1)
    }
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
            -Prerelease:$isPrerelease -TrustRepository -AcceptLicense -Quiet -Reinstall -SkipDependencyCheck
        $resource = Find-PSResource -Name $name -Version $version -Repository $repository `
            -Prerelease:$isPrerelease -ErrorAction Stop | Select-Object -First 1
        Install-MissingDependency -Resource $resource -Repository $repository
    }

    # Import in a child process: proves the module loads on this OS/PowerShell
    # without leaving it imported into the caller's session, where it could
    # shadow the stub functions unit tests define.
    #
    # Anything on the child's error stream fails the probe, not just a non-zero
    # exit. A module can finish importing while its own load code reports
    # errors - ExchangeOnlineManagement 3.10 on a PowerShell older than it
    # supports prints "Could not load file or assembly 'System.Management.
    # Automation...'" yet still imports - and the engine fails any script that
    # writes to the error stream, so a module that does this is not usable.
    $probe = "Import-Module -Name '$name' -RequiredVersion '$numeric' -ErrorAction Stop; " +
             "(Get-Module -Name '$name').Version.ToString()"
    $output = @(pwsh -NoProfile -NonInteractive -Command $probe 2>&1)
    $probeErrors = @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
    $loaded = ($output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join ' '
    if ($LASTEXITCODE -ne 0 -or $probeErrors.Count -gt 0) {
        throw "[modules] $name $version installed but did not import cleanly on PowerShell $($PSVersionTable.PSVersion):`n$(($probeErrors | ForEach-Object { "  $_" }) -join "`n")"
    }
    Write-Host "[modules] $name $loaded imports cleanly."
}
