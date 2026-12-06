# MANAGED FILE - do not edit in your fork.
#
# Checks this provider's upstream dependencies for newer releases and, unless
# -WhatIf is given, moves the pins forward in place:
#
#   engine   provider/settings.tfps.json "engine_version" (an exact pin) -> the
#            newest terraform-provider-powershell GitHub release ON THE SAME
#            CHANNEL: a prerelease pin (0.4.0-beta.3) follows every release,
#            prereleases included, and so graduates to GA as soon as one
#            outranks it; a GA pin (0.4.2) follows GA releases only. "latest"
#            is re-resolved at every build already and is left alone.
#   modules  provider/modules.json "version" pins -> the newest PowerShell
#            Gallery version (prereleases only for entries that set
#            "prerelease": true).
#
# Emits one object per dependency - Kind, Name, Current, Latest, Status, Url -
# where Status is 'updated', 'available' (-WhatIf), 'current' or 'skipped'.
# The Dependency Updates workflow turns every 'updated' one into a single PR;
# run it locally to see what is out of date without changing anything:
#
#   ./.template/build/Update-Dependencies.ps1 -WhatIf | Format-Table
#
# See .template/docs/dependency-updates.md.
#Requires -Version 7
[CmdletBinding(SupportsShouldProcess)]
param(
    # Also move go.mod's engine require line. ONLY for the template repo, which
    # keeps that line equal to its own pin (its REPO-NOTES.md); in a fork go.mod
    # is managed and must never be edited, so the workflow passes this only when
    # it runs in the template itself.
    [switch]$SyncGoMod,

    # Optional token for the GitHub API (raises the unauthenticated 60
    # requests/hour limit). The workflow supplies GH_TOKEN.
    [string]$GitHubToken = $env:GH_TOKEN
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$engineRepo = 'markdomansky/terraform-provider-powershell'
$engineModule = "github.com/$engineRepo"
$settingsPath = Join-Path $repoRoot 'provider/settings.tfps.json'
$modulesPath = Join-Path $repoRoot 'provider/modules.json'

function ConvertTo-VersionKey {
    # Gallery versions can have four numeric parts (1.2.3.4), which [semver]
    # rejects, so compare the numeric core as [version] and only the
    # prerelease label with semver rules.
    param([Parameter(Mandatory)][string]$Version)
    $core, $pre = $Version.Trim().TrimStart('v') -split '-', 2
    # Pad to four parts: [version]'1.2.3' (Revision -1) would otherwise sort
    # below '1.2.3.0' and look like an update.
    $parts = @($core -split '\.')
    while ($parts.Count -lt 4) { $parts += '0' }
    [pscustomobject]@{
        Core = [version]($parts -join '.')
        Pre  = $pre
    }
}

function Compare-DependencyVersion {
    # -1 / 0 / 1, like IComparable. A release outranks any prerelease of the
    # same core version; prerelease labels compare per semver (beta.10 > beta.9).
    param([string]$Left, [string]$Right)
    $a = ConvertTo-VersionKey $Left
    $b = ConvertTo-VersionKey $Right
    $c = $a.Core.CompareTo($b.Core)
    if ($c -ne 0) { return [math]::Sign($c) }
    if (-not $a.Pre -and -not $b.Pre) { return 0 }
    if (-not $a.Pre) { return 1 }
    if (-not $b.Pre) { return -1 }
    return [math]::Sign(([semver]"0.0.0-$($a.Pre)").CompareTo([semver]"0.0.0-$($b.Pre)"))
}

function Write-TextFile {
    # UTF-8 without BOM, content exactly as given - the edits below are surgical
    # and must not reflow the rest of the file.
    param([string]$Path, [string]$Content)
    [System.IO.File]::WriteAllText($Path, $Content, [System.Text.UTF8Encoding]::new($false))
}

# ---------------------------------------------------------------------------
# Engine
# ---------------------------------------------------------------------------
$settingsText = Get-Content -LiteralPath $settingsPath -Raw
$settings = $settingsText | ConvertFrom-Json
$current = [string]$settings.engine_version

if (-not $current -or $current -eq 'latest') {
    [pscustomobject]@{
        Kind = 'engine'; Name = 'terraform-provider-powershell'; Current = 'latest'; Latest = ''
        Status = 'skipped'; Url = ''
    }
    Write-Verbose 'engine_version is "latest": every build resolves the newest GA engine, so there is no pin to move.'
}
else {
    $current = $current.TrimStart('v')
    $headers = @{ Accept = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = '2022-11-28' }
    if ($GitHubToken) { $headers.Authorization = "Bearer $GitHubToken" }
    # Newest 100 releases: the newest one is always on the first page.
    $releases = Invoke-RestMethod -Headers $headers `
        -Uri "https://api.github.com/repos/$engineRepo/releases?per_page=100"

    $followPrereleases = [bool](ConvertTo-VersionKey $current).Pre
    $candidates = @(
        foreach ($r in $releases) {
            if ($r.draft) { continue }
            if ($r.prerelease -and -not $followPrereleases) { continue }
            $v = ([string]$r.tag_name).TrimStart('v')
            try { $null = ConvertTo-VersionKey $v } catch { continue }
            [pscustomobject]@{ Version = $v; Url = $r.html_url }
        }
    )
    $newest = $null
    foreach ($c in $candidates) {
        if (-not $newest -or (Compare-DependencyVersion $c.Version $newest.Version) -gt 0) { $newest = $c }
    }

    $result = [pscustomobject]@{
        Kind = 'engine'; Name = 'terraform-provider-powershell'; Current = $current
        Latest = if ($newest) { $newest.Version } else { '' }
        Status = 'current'; Url = if ($newest) { $newest.Url } else { '' }
    }
    if ($newest -and (Compare-DependencyVersion $newest.Version $current) -gt 0) {
        $result.Status = 'available'
        if ($PSCmdlet.ShouldProcess($settingsPath, "engine_version $current -> $($newest.Version)")) {
            # Surgical replace, so the file's own formatting survives.
            $pattern = '("engine_version"\s*:\s*")[^"]*(")'
            Write-TextFile $settingsPath ([regex]::Replace($settingsText, $pattern, "`${1}$($newest.Version)`${2}"))
            if ($SyncGoMod) {
                Push-Location $repoRoot
                try {
                    go mod edit "-require=$engineModule@v$($newest.Version)"
                    if ($LASTEXITCODE -ne 0) { throw "go mod edit failed (exit $LASTEXITCODE)" }
                }
                finally { Pop-Location }
            }
            $result.Status = 'updated'
        }
    }
    $result
}

# ---------------------------------------------------------------------------
# PowerShell modules
# ---------------------------------------------------------------------------
if (Test-Path -LiteralPath $modulesPath) {
    $manifest = Get-Content -LiteralPath $modulesPath -Raw | ConvertFrom-Json
    $dirty = $false
    foreach ($m in @($manifest.modules)) {
        if (-not $m.name -or -not $m.version) {
            throw "provider/modules.json: every entry needs a `"name`" and a `"version`" (got: $($m | ConvertTo-Json -Compress))"
        }
        $repository = if ($m.repository) { [string]$m.repository } else { 'PSGallery' }
        $found = Find-PSResource -Name $m.name -Repository $repository -Prerelease:([bool]$m.prerelease) -ErrorAction Stop |
            Select-Object -First 1
        if (-not $found) { throw "provider/modules.json: $($m.name) was not found in $repository." }
        $latest = if ($found.Prerelease) { "$($found.Version)-$($found.Prerelease)" } else { [string]$found.Version }

        $result = [pscustomobject]@{
            Kind = 'module'; Name = [string]$m.name; Current = [string]$m.version; Latest = $latest
            Status = 'current'
            Url = if ($repository -eq 'PSGallery') { "https://www.powershellgallery.com/packages/$($m.name)/$latest" } else { '' }
        }
        if ((Compare-DependencyVersion $latest $m.version) -gt 0) {
            $result.Status = 'available'
            if ($PSCmdlet.ShouldProcess($modulesPath, "$($m.name) $($m.version) -> $latest")) {
                $m.version = $latest
                $dirty = $true
                $result.Status = 'updated'
            }
        }
        $result
    }
    if ($dirty) {
        Write-TextFile $modulesPath (($manifest | ConvertTo-Json -Depth 10) + "`n")
    }
}
