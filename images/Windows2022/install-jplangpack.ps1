# Installs the Japanese language pack and the Japanese language Features on Demand (FODs)
# on Windows Server 2022, then sets the time zone to Tokyo.
#
# The FODs are installed from CAB files range-downloaded from the Languages and Optional
# Features (LOF) ISO instead of using Add-WindowsCapability. Add-WindowsCapability failed
# with 0x800f0950 because Windows Update is not a usable FOD source in the build VM
# (see issue #24).
#
# The offsets below are absolute byte offsets of each CAB file inside the ISO, taken from
# the ISO's UDF file system. They (and the sizes and hashes) must be recomputed if the ISO
# URL changes.

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

function Invoke-IsoFileRangeDownload
{
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string] $IsoUri,

        [Parameter(Mandatory = $true)]
        [long] $OffsetInIsoFile,

        [Parameter(Mandatory = $true)]
        [long] $FileSize,

        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string] $FileHash,

        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string] $DestinationFilePath,

        [int] $MaxAttempts = 3
    )

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            Write-Host ('Downloading "{0}" (attempt {1}/{2}, {3} bytes at offset 0x{4:x})' -f $DestinationFilePath, $attempt, $MaxAttempts, $FileSize, $OffsetInIsoFile)

            $request = [System.Net.HttpWebRequest]::Create($IsoUri)
            $request.Method = 'GET'
            # Request only the byte range of the target file inside the ISO.
            $request.AddRange('bytes', $OffsetInIsoFile, $OffsetInIsoFile + $FileSize - 1)

            $response = $null
            $responseStream = $null
            $fileStream = $null
            try {
                $response = $request.GetResponse()
                # Guard against a server that ignores the range and returns the whole ISO.
                if ($response.StatusCode -ne [System.Net.HttpStatusCode]::PartialContent) {
                    throw ('Expected HTTP 206 Partial Content but received {0}.' -f [int] $response.StatusCode)
                }
                if ($response.ContentLength -ne $FileSize) {
                    throw ('Expected Content-Length {0} but received {1}.' -f $FileSize, $response.ContentLength)
                }

                $responseStream = $response.GetResponseStream()
                $fileStream = [System.IO.File]::Create($DestinationFilePath)
                # CopyTo loops until the end of the stream, unlike a single Read call.
                $responseStream.CopyTo($fileStream)
            }
            finally {
                if ($null -ne $fileStream) { $fileStream.Dispose() }
                if ($null -ne $responseStream) { $responseStream.Dispose() }
                if ($null -ne $response) { $response.Dispose() }
            }

            # Verify the size and integrity of the downloaded file.
            $actualSize = (Get-Item -LiteralPath $DestinationFilePath).Length
            if ($actualSize -ne $FileSize) {
                throw ('The size of "{0}" is {1} bytes, expected {2} bytes.' -f $DestinationFilePath, $actualSize, $FileSize)
            }
            $actualHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $DestinationFilePath).Hash
            if ($actualHash -ne $FileHash) {
                throw ('The SHA256 hash of "{0}" is {1}, expected {2}.' -f $DestinationFilePath, $actualHash, $FileHash)
            }

            Write-Host ('Downloaded and verified "{0}".' -f $DestinationFilePath)
            return
        }
        catch {
            Remove-Item -LiteralPath $DestinationFilePath -Force -ErrorAction SilentlyContinue
            if ($attempt -ge $MaxAttempts) {
                throw ('Failed to download "{0}" after {1} attempts: {2}' -f $DestinationFilePath, $MaxAttempts, $_.Exception.Message)
            }
            Write-Host ('Download attempt {0} failed: {1}' -f $attempt, $_.Exception.Message)
            Start-Sleep -Seconds (10 * $attempt)
        }
    }
}

function Install-IsoCabPackage
{
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string] $IsoUri,

        [Parameter(Mandatory = $true)]
        [hashtable] $Package
    )

    $cabFilePath = Join-Path -Path $env:TEMP -ChildPath $Package.FileName
    try {
        $params = @{
            IsoUri              = $IsoUri
            OffsetInIsoFile     = $Package.Offset
            FileSize            = $Package.Size
            FileHash            = $Package.Sha256
            DestinationFilePath = $cabFilePath
        }
        Invoke-IsoFileRangeDownload @params

        Write-Host ('Installing "{0}".' -f $Package.FileName)
        Add-WindowsPackage -Online -NoRestart -PackagePath $cabFilePath -Verbose | Out-Null
        Write-Host ('Installed "{0}".' -f $Package.FileName)
    }
    finally {
        Remove-Item -LiteralPath $cabFilePath -Force -ErrorAction SilentlyContinue
    }
}

# Windows Server 2022 Languages and Optional Features ISO.
#
# Reference:
# - Windows Server 2022 - Evaluation Center
#   https://www.microsoft.com/en-us/evalcenter/evaluate-windows-server-2022
$lofIsoUri = 'https://software-static.download.prss.microsoft.com/pr/download/20348.1.210507-1500.fe_release_amd64fre_SERVER_LOF_PACKAGES_OEM.iso'

# Install order matters: the language pack first, then Language.Basic before the other
# language FODs. Required packages fail the build; optional ones only emit a warning.
$packages = @(
    @{
        FileName   = 'Microsoft-Windows-Server-Language-Pack_x64_ja-jp.cab'
        Offset     = 0x107d35800L
        Size       = 54130307
        Sha256     = 'CB4A3BBF0D037E88DE6CCF77535D4D27979E07F02F6C41052FE8FAA5728D03EC'
        Capability = $null
        Required   = $true
    }
    @{
        FileName   = 'Microsoft-Windows-LanguageFeatures-Basic-ja-jp-Package~31bf3856ad364e35~amd64~~.cab'
        Offset     = 0x1ebb3800L
        Size       = 60271171
        Sha256     = 'E549520135D7E0BD7BB0BE240A954CFE630D81DFF14ECFE14533B7A631525C3F'
        Capability = 'Language.Basic~~~ja-JP~0.0.1.0'
        Required   = $true
    }
    @{
        FileName   = 'Microsoft-Windows-LanguageFeatures-Fonts-Jpan-Package~31bf3856ad364e35~amd64~~.cab'
        Offset     = 0x44c89800L
        Size       = 53168551
        Sha256     = '0BD23E42D12655905AC00245ED59A63CC74A922CA45A28D585B506748AC40B7E'
        Capability = 'Language.Fonts.Jpan~~~und-JPAN~0.0.1.0'
        Required   = $true
    }
    @{
        FileName   = 'Microsoft-Windows-LanguageFeatures-OCR-ja-jp-Package~31bf3856ad364e35~amd64~~.cab'
        Offset     = 0x5ccae000L
        Size       = 1527579
        Sha256     = 'BF1ACE4BD952288721AED993B3743B54E54D2A494F2D9B04AB343C8764A9AAB6'
        Capability = 'Language.OCR~~~ja-JP~0.0.1.0'
        Required   = $false
    }
    @{
        FileName   = 'Microsoft-Windows-LanguageFeatures-Handwriting-ja-jp-Package~31bf3856ad364e35~amd64~~.cab'
        Offset     = 0x4e352000L
        Size       = 23911780
        Sha256     = '88BF41AA5FE2D17DBFB1275B1F6149AA458A0409581821F839F4C4853799617E'
        Capability = 'Language.Handwriting~~~ja-JP~0.0.1.0'
        Required   = $false
    }
    # Language.Speech depends on Language.TextToSpeech, so TextToSpeech goes first.
    @{
        FileName   = 'Microsoft-Windows-LanguageFeatures-TextToSpeech-ja-jp-Package~31bf3856ad364e35~amd64~~.cab'
        Offset     = 0x9d990000L
        Size       = 35541865
        Sha256     = '2F2E6706475BC2EED20B2D1A9DE6D86FE3254C8C110856A6C776DFCCBC72DA96'
        Capability = 'Language.TextToSpeech~~~ja-JP~0.0.1.0'
        Required   = $false
    }
    @{
        FileName   = 'Microsoft-Windows-LanguageFeatures-Speech-ja-jp-Package~31bf3856ad364e35~amd64~~.cab'
        Offset     = 0x6f6d9000L
        Size       = 39946570
        Sha256     = '1ADEA343B672B6AE2D4295521F2EF29530AF16CF2266CD6380172DEE5E411C75'
        Capability = 'Language.Speech~~~ja-JP~0.0.1.0'
        Required   = $false
    }
)

foreach ($package in $packages) {
    if ($package.Required) {
        Install-IsoCabPackage -IsoUri $lofIsoUri -Package $package
    }
    else {
        try {
            Install-IsoCabPackage -IsoUri $lofIsoUri -Package $package
        }
        catch {
            Write-Warning ('Optional package "{0}" was not installed: {1}' -f $package.FileName, $_.Exception.Message)
        }
    }
}

# Report the state of the Japanese language capabilities.
$capabilities = Get-WindowsCapability -Online | Where-Object { $_.Name -like '*ja-JP*' -or $_.Name -like '*und-JPAN*' }
foreach ($capability in $capabilities) {
    Write-Host ('Capability {0}: {1}' -f $capability.Name, $capability.State)
}

# Fail the build if a required capability is missing. Right after Add-WindowsPackage
# -NoRestart the state can be 'InstallPending' until the next reboot, so it counts as success.
$requiredCapabilityNames = $packages | Where-Object { $_.Required -and $_.Capability } | ForEach-Object { $_.Capability }
foreach ($name in $requiredCapabilityNames) {
    $capability = $capabilities | Where-Object { $_.Name -eq $name }
    $state = if ($null -ne $capability) { [string] $capability.State } else { 'NotFound' }
    if ($state -notin @('Installed', 'InstallPending')) {
        throw ('Required capability "{0}" is in state "{1}".' -f $name, $state)
    }
}

# Set the time zone for the current computer.
Set-TimeZone -Id 'Tokyo Standard Time' -Verbose
