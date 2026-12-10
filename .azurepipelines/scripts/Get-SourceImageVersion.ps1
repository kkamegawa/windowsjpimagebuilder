#Requires -Version 7.0
<#
.SYNOPSIS
    Selects the Windows Server platform image version to pin as the image template base.

.DESCRIPTION
    Returns the newest MicrosoftWindowsServer/WindowsServer image version of the given sku
    that was released before the first day of the previous month (UTC). That base is older
    than the newest cumulative update, so the WindowsUpdate customizer installs a cumulative
    update after the Japanese language components and services them (issue #28).

    Image versions look like 20348.5773.261025; the third field is the release date (yyMMdd).
    Versions with an unexpected format are skipped with a pipeline warning. When two versions
    share a release date, the higher build wins.

    Only the selected version is written to the success stream, so callers can capture it
    with `$version = & ./Get-SourceImageVersion.ps1 ...`. All logging goes through Write-Host.
    The script throws when no version qualifies or an Azure CLI call fails.

.PARAMETER ResourceGroup
    Resource group whose location is used to list the platform images.

.PARAMETER Sku
    Exact image sku, for example 2022-datacenter-azure-edition.

.PARAMETER Versions
    Image versions to select from instead of listing them with the Azure CLI. Used for
    offline testing of the selection.

.PARAMETER Now
    Reference time for the cutoff. Defaults to the current UTC time.

.EXAMPLE
    $version = & ./Get-SourceImageVersion.ps1 -ResourceGroup communitypublic -Sku 2022-datacenter-azure-edition

.EXAMPLE
    & ./Get-SourceImageVersion.ps1 -Versions 20348.5773.261025, 20348.6016.261207 -Now 2026-12-08
#>
[CmdletBinding(DefaultParameterSetName = 'Azure')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Azure')]
    [ValidateNotNullOrEmpty()]
    [string]$ResourceGroup,

    [Parameter(Mandatory, ParameterSetName = 'Azure')]
    [ValidateNotNullOrEmpty()]
    [string]$Sku,

    [Parameter(Mandatory, ParameterSetName = 'Offline')]
    [ValidateNotNullOrEmpty()]
    [string[]]$Versions,

    [datetime]$Now = [datetime]::UtcNow
)

$ErrorActionPreference = 'Stop'

function Select-SourceImageVersion {
    param(
        [Parameter(Mandatory)][string[]]$Versions,
        [Parameter(Mandatory)][datetime]$Now
    )

    $cutoff = [datetime]::new($Now.Year, $Now.Month, 1, 0, 0, 0, [DateTimeKind]::Utc).AddMonths(-1)
    $parsed = foreach ($v in $Versions) {
        $parts = $v.Split('.')
        $date = [datetime]::MinValue
        if ($parts.Count -ne 3 -or $parts[2] -notmatch '^\d{6}$' -or
            -not [datetime]::TryParseExact($parts[2], 'yyMMdd', [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$date)) {
            Write-Host "##vso[task.logissue type=warning]Skipping image version with an unexpected format: '$v'"
            continue
        }
        [pscustomobject]@{
            Version = $v
            Date    = $date
            Build   = [version]('{0}.{1}' -f $parts[0], $parts[1])
        }
    }

    $sorted = @($parsed | Sort-Object -Property @{ Expression = 'Date'; Descending = $true }, @{ Expression = 'Build'; Descending = $true })
    $candidate = $sorted | Where-Object { $_.Date -lt $cutoff } | Select-Object -First 1

    Write-Host ('Cutoff date (UTC): {0:yyyy-MM-dd}' -f $cutoff)
    Write-Host ('Image versions found: {0}' -f $Versions.Count)
    if ($sorted.Count -gt 0) { Write-Host ('Newest available version: {0}' -f $sorted[0].Version) }

    if (-not $candidate) {
        throw ('No image version released before {0:yyyy-MM-dd}. Versions found: {1}' -f $cutoff, ($Versions -join ', '))
    }
    Write-Host ('Selected source image version: {0}' -f $candidate.Version)
    return $candidate.Version
}

if ($PSCmdlet.ParameterSetName -eq 'Offline') {
    $imageVersions = $Versions
}
else {
    $location = az group show --name $ResourceGroup --query location -o tsv
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($location)) { throw "Failed to get the location of resource group '$ResourceGroup'." }

    # --all matches the sku as a substring, so filter on the exact sku as well.
    $versionsJson = az vm image list --publisher MicrosoftWindowsServer --offer WindowsServer --sku $Sku --location $location --all --query "[?sku=='$Sku'].version" -o json
    if ($LASTEXITCODE -ne 0) { throw "Failed to list image versions for sku '$Sku' in '$location'." }
    $imageVersions = @(($versionsJson | Out-String) | ConvertFrom-Json)
    if ($imageVersions.Count -eq 0) { throw "No image versions found for sku '$Sku' in '$location'." }
}

Select-SourceImageVersion -Versions $imageVersions -Now $Now
