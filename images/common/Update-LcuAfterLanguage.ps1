################################################################################
##  File:  Update-LcuAfterLanguage.ps1
##  Desc:  Reinstall the latest cumulative update (LCU) after the Japanese
##         language components were added, so that they are serviced.
##
##  Why:
##    Microsoft documents that after adding a language pack or language
##    Features on Demand, the latest cumulative update has to be installed
##    again; otherwise the newly added language components stay at their RTM
##    level. Windows Update does not offer an LCU that is already installed,
##    so the regular WindowsUpdate customizer step cannot do this on its own.
##
##  When it triggers:
##    The build adds the Japanese language pack and FODs, restarts, runs the
##    WindowsUpdate customizer (IsInstalled=0) and restarts again. When the
##    Marketplace base image already contains the newest LCU, that step
##    installs no LCU after the language packages. This script detects that
##    case (LCU InstallTime older than the newest Japanese language package
##    InstallTime) and reinstalls the same LCU through the Windows Update
##    Agent API with IsForced. The template restarts the VM afterwards.
##
##  Force flag:
##    If C:\Windows\Temp\force-lcu-reapply.flag exists, the LCU is reapplied
##    regardless of the install times. The template writes this file when its
##    forceLcuReapply parameter is true (for testing). The flag is removed
##    after a successful run.
##
##  Every failure is terminating: shipping an image whose language components
##  were not serviced is exactly what this step exists to prevent.
##
##  Tracked in issue #28.
################################################################################

$ErrorActionPreference = 'Stop'

$ForceFlagPath = 'C:\Windows\Temp\force-lcu-reapply.flag'
$ClientApplicationId = 'windowsjpimagebuilder'

# WUA OperationResultCode values
$OrcSucceeded = 2
$OrcSucceededWithErrors = 3

function Format-HResult {
    param([Parameter(Mandatory = $true)] $HResult)
    return ('0x{0:X8}' -f [int]$HResult)
}

function Get-LatestInstalledLcu {
    param([Parameter(Mandatory = $true)] [AllowEmptyCollection()] [object[]] $Packages)

    $lcus = @($Packages | Where-Object {
            $_.PackageName -like 'Package_for_RollupFix*' -and
            [string]$_.PackageState -eq 'Installed'
        })
    if ($lcus.Count -eq 0) {
        throw 'No installed LCU package (Package_for_RollupFix*) was found.'
    }
    foreach ($lcu in $lcus) {
        Write-Host ("LCU package: {0} (InstallTime: {1:o})" -f $lcu.PackageName, $lcu.InstallTime)
    }
    return ($lcus | Sort-Object -Property { [datetime]$_.InstallTime } -Descending | Select-Object -First 1)
}

function Get-LatestJapaneseLanguagePackage {
    param([Parameter(Mandatory = $true)] [AllowEmptyCollection()] [object[]] $Packages)

    # -like is case-insensitive.
    $languagePackages = @($Packages | Where-Object {
            [string]$_.PackageState -eq 'Installed' -and (
                $_.PackageName -like '*LanguagePack*ja-JP*' -or
                $_.PackageName -like 'Microsoft-Windows-LanguageFeatures-*-ja-jp-Package*' -or
                $_.PackageName -like '*LanguageFeatures-Fonts-Jpan*'
            )
        })
    if ($languagePackages.Count -eq 0) {
        throw 'No installed Japanese language package was found.'
    }
    foreach ($package in $languagePackages) {
        Write-Host ("Language package: {0} (InstallTime: {1:o})" -f $package.PackageName, $package.InstallTime)
    }
    return ($languagePackages | Sort-Object -Property { [datetime]$_.InstallTime } -Descending | Select-Object -First 1)
}

function Get-KbNumberFromText {
    param([string] $Text)

    if ([string]::IsNullOrEmpty($Text)) {
        return $null
    }
    $match = [regex]::Match($Text, 'KB(\d+)', 'IgnoreCase')
    if ($match.Success) {
        return $match.Groups[1].Value
    }
    $match = [regex]::Match($Text, 'kbid\s*=\s*"?(\d+)', 'IgnoreCase')
    if ($match.Success) {
        return $match.Groups[1].Value
    }
    return $null
}

function Get-LcuKbNumber {
    param([Parameter(Mandatory = $true)] [string] $PackageName)

    $detail = Get-WindowsPackage -Online -PackageName $PackageName

    $kb = Get-KbNumberFromText -Text ([string]$detail.Description)
    if ($kb) {
        Write-Host "KB found in package Description: $($detail.Description)"
        return $kb
    }

    # Fall back to the other properties, including CustomProperties entries.
    $candidates = New-Object System.Collections.Generic.List[string]
    foreach ($property in $detail.PSObject.Properties) {
        if ($property.Name -eq 'Description' -or $null -eq $property.Value) {
            continue
        }
        if ($property.Value -is [string]) {
            $candidates.Add($property.Value)
        }
        elseif ($property.Value -is [System.Collections.IEnumerable]) {
            foreach ($item in $property.Value) {
                if ($null -eq $item) {
                    continue
                }
                if ($item -is [string]) {
                    $candidates.Add($item)
                }
                else {
                    foreach ($itemProperty in $item.PSObject.Properties) {
                        if ($null -ne $itemProperty.Value) {
                            $candidates.Add(('{0}={1}' -f $itemProperty.Name, $itemProperty.Value))
                        }
                    }
                    $candidates.Add([string]$item)
                }
            }
        }
        else {
            $candidates.Add([string]$property.Value)
        }
    }
    foreach ($text in $candidates) {
        $kb = Get-KbNumberFromText -Text $text
        if ($kb) {
            Write-Host "KB found in package property text: $text"
            return $kb
        }
    }

    throw "Could not determine the KB number of LCU package $PackageName (Description: '$($detail.Description)')."
}

function Find-InstalledUpdateByKb {
    param(
        [Parameter(Mandatory = $true)] $Session,
        [Parameter(Mandatory = $true)] [string] $Kb
    )

    $searcher = $Session.CreateUpdateSearcher()
    $criteria = "IsInstalled=1 and Type='Software'"
    Write-Host "Searching Windows Update: $criteria"
    $searchResult = $searcher.Search($criteria)
    Write-Host ("Search returned {0} installed update(s) (ResultCode: {1})" -f $searchResult.Updates.Count, $searchResult.ResultCode)
    # The exactly-one-match check below guards correctness, so SucceededWithErrors is tolerated here.
    if (@($OrcSucceeded, $OrcSucceededWithErrors) -notcontains [int]$searchResult.ResultCode) {
        throw ("Windows Update search failed (ResultCode: {0})." -f $searchResult.ResultCode)
    }

    $found = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $searchResult.Updates.Count; $i++) {
        $update = $searchResult.Updates.Item($i)
        foreach ($id in $update.KBArticleIDs) {
            # KBArticleIDs normally holds bare numbers; strip a 'KB' prefix just in case.
            $normalized = (([string]$id).Trim()) -replace '^KB', ''
            if ($normalized -eq $Kb) {
                $found.Add($update)
                break
            }
        }
    }

    if ($found.Count -ne 1) {
        $titles = if ($found.Count -eq 0) { '(none)' } else { ($found | ForEach-Object { $_.Title }) -join '; ' }
        throw ("Expected exactly one installed update for KB{0}, found {1}: {2}" -f $Kb, $found.Count, $titles)
    }
    return $found[0]
}

function Assert-OperationResult {
    param(
        [Parameter(Mandatory = $true)] [string] $Operation,
        [Parameter(Mandatory = $true)] $Result,
        [Parameter(Mandatory = $true)] [int[]] $AcceptedCodes
    )

    $updateResult = $Result.GetUpdateResult(0)
    Write-Host ("{0} result: ResultCode={1}, HResult={2}; update ResultCode={3}, HResult={4}" -f `
            $Operation, $Result.ResultCode, (Format-HResult $Result.HResult),
        $updateResult.ResultCode, (Format-HResult $updateResult.HResult))

    if ($AcceptedCodes -notcontains [int]$Result.ResultCode) {
        throw ("{0} failed: ResultCode={1}, HResult={2}" -f $Operation, $Result.ResultCode, (Format-HResult $Result.HResult))
    }
    if ($AcceptedCodes -notcontains [int]$updateResult.ResultCode) {
        throw ("{0} failed for the update: ResultCode={1}, HResult={2}" -f $Operation, $updateResult.ResultCode, (Format-HResult $updateResult.HResult))
    }
}

try {
    Write-Host 'Collecting installed packages'
    $packages = @(Get-WindowsPackage -Online)

    $lcu = Get-LatestInstalledLcu -Packages $packages
    $lcuInstallTime = [datetime]$lcu.InstallTime
    Write-Host ("Newest LCU: {0} (InstallTime: {1:o})" -f $lcu.PackageName, $lcuInstallTime)

    $language = Get-LatestJapaneseLanguagePackage -Packages $packages
    $languageInstallTime = [datetime]$language.InstallTime
    Write-Host ("Newest Japanese language package: {0} (InstallTime: {1:o})" -f $language.PackageName, $languageInstallTime)

    $forced = Test-Path -LiteralPath $ForceFlagPath -PathType Leaf
    if ($forced) {
        Write-Host "Force flag $ForceFlagPath found; reapplying the LCU regardless of install times"
    }
    elseif ($lcuInstallTime -lt $languageInstallTime) {
        Write-Host "The LCU was installed before the language packages; reapplying it"
    }
    else {
        Write-Host "The LCU was installed after the language packages; nothing to do"
        exit 0
    }

    # Resolve the KB only on the reapply path, so a lookup problem cannot fail a build that
    # has nothing to do.
    $kb = Get-LcuKbNumber -PackageName $lcu.PackageName
    Write-Host "LCU KB: KB$kb"

    # NoAutoUpdate=1 set by Initialize-VM.ps1 does not block explicit WUA API calls.
    $session = New-Object -ComObject Microsoft.Update.Session
    $session.ClientApplicationID = $ClientApplicationId

    # IsForced requires the update to be installed and available, hence IsInstalled=1.
    $update = Find-InstalledUpdateByKb -Session $session -Kb $kb
    Write-Host ("Update: {0} (MaxDownloadSize: {1:N0} bytes)" -f $update.Title, [decimal]$update.MaxDownloadSize)

    $collection = New-Object -ComObject Microsoft.Update.UpdateColl
    $collection.Add($update) | Out-Null

    Write-Host "Downloading KB$kb"
    $downloader = $session.CreateUpdateDownloader()
    $downloader.Updates = $collection
    $downloader.IsForced = $true
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $downloadResult = $downloader.Download()
    $stopwatch.Stop()
    Write-Host ("Download finished in {0}" -f $stopwatch.Elapsed)
    Assert-OperationResult -Operation 'Download' -Result $downloadResult -AcceptedCodes @($OrcSucceeded, $OrcSucceededWithErrors)

    if (-not $update.EulaAccepted) {
        Write-Host 'Accepting EULA'
        $update.AcceptEula()
    }

    Write-Host "Installing KB$kb"
    $installer = $session.CreateUpdateInstaller()
    $installer.Updates = $collection
    $installer.IsForced = $true
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $installResult = $installer.Install()
    $stopwatch.Stop()
    Write-Host ("Install finished in {0}" -f $stopwatch.Elapsed)
    # A partially installed LCU is not acceptable, so only Succeeded passes.
    Assert-OperationResult -Operation 'Install' -Result $installResult -AcceptedCodes @($OrcSucceeded)
    Write-Host ("RebootRequired: {0}" -f $installResult.RebootRequired)

    Write-Host "LCU KB$kb reapplied; a restart is required (the template restarts next)"

    if (Test-Path -LiteralPath $ForceFlagPath) {
        Remove-Item -LiteralPath $ForceFlagPath -Force
        Write-Host "Removed force flag $ForceFlagPath"
    }
    exit 0
}
catch {
    # Log and exit non-zero explicitly so the customizer fails in both
    # -File and -Command invocation modes.
    Write-Host "ERROR: $($_.Exception.Message)"
    Write-Host $_.ScriptStackTrace
    exit 1
}
