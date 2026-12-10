// https://learn.microsoft.com/en-us/azure/virtual-machines/linux/image-builder-json?tabs=bicep%2Cazure-powershell
param location string = resourceGroup().location
param aibName string = 'aib-${resourceGroup().name}'
param buildMaxTimeout int = 240
param identityType string = 'UserAssigned'
param vmSize string = 'Standard_D4_v4'
param sourceValidationFlag bool = false
param sharedImageRegion string = location
param gallaryImageName string = 'sig${resourceGroup().name}ws2025'
param imageTemplateName string = 'imageTemplate${resourceGroup().name}ws2025'
param AzureComputingGallery string = 'sig_windows_jpimages'
// Base URI the customizer scripts are downloaded from. Point it at a branch to test unmerged
// scripts; each script is still pinned by its sha256Checksum.
param scriptBaseUri string = 'https://raw.githubusercontent.com/kkamegawa/windowsjpimagebuilder/main'
// Test-only: reinstall the cumulative update even when it is newer than the language packages.
param forceLcuReapply bool = false
// Test-only: keep the gallery image version this build publishes out of 'latest'.
param excludeFromLatest bool = false

var imageFolder = 'c:\\images'

resource aibManagedID 'Microsoft.ManagedIdentity/userAssignedIdentities@2025-01-31-preview' existing = {
  name: aibName
}

var userIdentityID = aibManagedID.id

resource gal 'Microsoft.Compute/galleries/images@2024-03-03' existing = {
  name: '${AzureComputingGallery}/${gallaryImageName}'
}

param date string = utcNow('yyyy.MM.ddHHmm')

var galleyImageVersion = '${gal.id}/versions/${date}'

resource ws2022ImageTemplate 'Microsoft.VirtualMachineImages/imageTemplates@2024-02-01' = {
  name: imageTemplateName
  location: location
  tags: {
    displayName: 'Image Builder'
  }
  identity: {
    type: identityType
    userAssignedIdentities: {
      '${userIdentityID}': {}
    }
  }
  properties: {
    buildTimeoutInMinutes: buildMaxTimeout
    customize: [
      {
        name: 'InitializeVM'
        type: 'PowerShell'
        runElevated: true
        scriptUri: '${scriptBaseUri}/images/common/Initialize-VM.ps1'
        sha256Checksum: '7148640bccbc7b0a99975cbc006c1087f13bc31106b9abfe21fa8a301e7ed552'
      }
      {
        type: 'PowerShell'
        name: 'Install .NET Framework 4.8.1'
        scriptUri: '${scriptBaseUri}/images/Windows2025/Install-NET481.ps1'
        sha256Checksum: 'd076779c2234ffe2c7b8a61865ef2d51ad6ba8036b92cb8861189c9ea71cc79e'
        runElevated: true
      }
      {
        type: 'PowerShell'
        name: 'Install .NET Framework 4.8.1 Language Pack'
        scriptUri: '${scriptBaseUri}/images/Windows2025/Install-NET481langpack.ps1'
        sha256Checksum: '670ea4909a9ec5f6323d6c7df50bf906861fc3abd21bc70e8a141f3db64be58c'
        runElevated: true
      }
      {
        name: 'remove 65330/udp port'
        type: 'PowerShell'
        runElevated: true
        inline: [
          'netsh int ipv4 add excludedportrange udp 65330 1 persistent'
        ]
      }
      {
        name: 'InstallPowerShellCore'
        type: 'PowerShell'
        runElevated: true
        scriptUri: '${scriptBaseUri}/images/common/Install-PowerShellCore-GitHub.ps1'
        sha256Checksum: '7cabd5bcc4fd724a569977a48250198e038c5b63303a219ff48e6210455745cd'
      }
      {
        // Wraps Install-Language with a timeout and per-capability diagnostics; a bare
        // Install-Language call has been observed burning 61 minutes before failing.
        name: 'Install Language Pack'
        type: 'PowerShell'
        runElevated: true
        scriptUri: '${scriptBaseUri}/images/Windows2025/Install-JapaneseLanguage.ps1'
        sha256Checksum: 'fa31af58fd6bc3ec814310117b02368493be514862c9cee8a24bc0c4a1362e0d'
      }
      {
        type: 'WindowsRestart'
        restartTimeout: '20m'
      }
      {
        type: 'PowerShell'
        name: 'Set ja-jp as default'
        scriptUri: '${scriptBaseUri}/images/Windows2025/install-languagepack.ps1'
        runElevated: true
        sha256Checksum: '134b68c671eea15dd969cacf135c20d3bb8287dfe10460782cd9d309697258b6'
      }
      {
        type: 'WindowsRestart'
        restartTimeout: '30m'
      }
      {
        type: 'WindowsUpdate'
        searchCriteria: 'IsInstalled=0'
        filters: [
          'exclude:$_.Title -like \'*Preview*\''
          // KB5007651 (Windows Security platform update) is installed by Defender itself and
          // is never recorded as installed by the Windows Update agent, so the WindowsUpdate
          // customizer reinstalls it and reboots in an endless loop until the build times out.
          'exclude:$_.Title -like \'*Windows Security platform*\''
          'exclude:$_.Title -like \'*KB 5007651*\''
          // Defender security intelligence (KB2267602) is refreshed daily and is about 1.5 GB
          // per download, so baking it into the image only costs build time.
          'exclude:$_.Title -like \'*KB2267602*\''
          'include:$true'
        ]
        updateLimit: 30
      }
      {
        type: 'WindowsRestart'
        restartTimeout: '40m'
      }
      // Windows Update never offers an installed cumulative update again. When the base image
      // already had the newest one, the WindowsUpdate step installed none after the language
      // was added, so reinstall it to service the language components.
      {
        name: 'ForceLcuReapplyFlag'
        type: 'PowerShell'
        runElevated: true
        inline: [
          forceLcuReapply ? 'New-Item -Path C:\\Windows\\Temp\\force-lcu-reapply.flag -ItemType File -Force | Out-Null; Write-Host "Cumulative update reinstall forced"' : 'Write-Host "Cumulative update reinstall not forced"'
        ]
      }
      {
        name: 'ReapplyLcuAfterLanguage'
        type: 'PowerShell'
        runElevated: true
        scriptUri: '${scriptBaseUri}/images/common/Update-LcuAfterLanguage.ps1'
        sha256Checksum: 'c0a080ac4ed5c7eec71ed418127aef0b954d4ae007a8344f9b173530f953ba98'
      }
      {
        type: 'WindowsRestart'
        restartTimeout: '40m'
      }
      {
        name: 'ReportLcuState'
        type: 'PowerShell'
        runElevated: true
        inline: [
          'Get-WindowsPackage -Online | Where-Object { $_.PackageName -like \'Package_for_RollupFix*\' } | ForEach-Object { Write-Host (\'{0} {1} {2:o}\' -f $_.PackageName, $_.PackageState, $_.InstallTime) }'
        ]
      }
      {
        name: 'FinalizeVM'
        type: 'PowerShell'
        runElevated: true
        scriptUri: '${scriptBaseUri}/images/common/Finalize-VM.ps1'
        sha256Checksum: 'a4d93afb23f72fafa8b13285cf56c31975e62a39bb536ec80a4ab6e23b620e32'
      }
      {
        type: 'PowerShell'
        name: 'cleanup'
        inline: [
          'remove-item -path ${imageFolder} -recurse -force'
        ]
      }
    ]
    distribute: [
      {
        type: 'SharedImage'
        galleryImageId: galleyImageVersion
        runOutputName: 'winclient01'
        excludeFromLatest: excludeFromLatest
        artifactTags: {
            source: 'azureVmImageBuilder'
            baseosimg: 'windows2025'
        }
        replicationRegions: [
          sharedImageRegion
        ]
      }
    ]
    source: {
      type: 'PlatformImage'
      publisher: 'MicrosoftWindowsServer'
      offer: 'WindowsServer'
      sku: '2025-datacenter-azure-edition'
      version: 'latest'
    }
    validate: {
      continueDistributeOnFailure: false
      inVMValidations: [
        {
          name: 'string'
          type: 'PowerShell'
          inline: [
            'Get-ChildItem -Path ${imageFolder}'
          ]
        }
      ]
      sourceValidationOnly: sourceValidationFlag
    }
    vmProfile: {
      osDiskSizeGB: 127
      userAssignedIdentities: [
      ]
      vmSize: vmSize
    }
  }
}
