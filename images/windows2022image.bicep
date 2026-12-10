// https://learn.microsoft.com/en-us/azure/virtual-machines/linux/image-builder-json?tabs=bicep%2Cazure-powershell
param location string = resourceGroup().location
param aibName string = 'aib-${resourceGroup().name}'
param buildMaxTimeout int = 240
param identityType string = 'UserAssigned'
param vmSize string = 'Standard_D4_v4'
param sourceValidationFlag bool = false
param sharedImageRegion string = location
param gallaryImageName string = 'sig${resourceGroup().name}ws2022'
param imageTemplateName string = 'imageTemplate${resourceGroup().name}ws2022'
param AzureComputingGallery string = 'sig_windows_jpimages'
// Platform image version to build from. The pipeline passes an image older than the newest
// cumulative update: the language pack and FODs come from RTM media, and Windows Update never
// offers an installed cumulative update again, so the WindowsUpdate step must always have a
// newer one to install after them. 'latest' leaves the language components unserviced whenever
// the Marketplace image already carries the newest cumulative update.
param sourceImageVersion string = 'latest'
// Test-only: keep the gallery image version this build publishes out of 'latest'.
param excludeFromLatest bool = false

var imageFolder = 'c:\\images'

resource aibManagedID 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-07-31-preview' existing = {
  name: aibName
}

var userIdentityID = aibManagedID.id

resource gal 'Microsoft.Compute/galleries/images@2023-07-03' existing = {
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
        scriptUri: 'https://raw.githubusercontent.com/kkamegawa/windowsjpimagebuilder/main/images/common/Initialize-VM.ps1'
        sha256Checksum: '7148640bccbc7b0a99975cbc006c1087f13bc31106b9abfe21fa8a301e7ed552'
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
        scriptUri: 'https://raw.githubusercontent.com/kkamegawa/windowsjpimagebuilder/main/images/common/Install-PowerShellCore-GitHub.ps1'
        sha256Checksum: '7cabd5bcc4fd724a569977a48250198e038c5b63303a219ff48e6210455745cd'
      }
      {
        type: 'PowerShell'
        name: 'InstallLanguagePack'
        scriptUri: 'https://raw.githubusercontent.com/kkamegawa/windowsjpimagebuilder/main/images/Windows2022/install-jplangpack.ps1'
        sha256Checksum: 'a8390f8b3bf0ff80b35132820872faff3e79f5451015de9b2cbc031cfa372d99'
        runElevated: true
      }
      {
        type: 'WindowsRestart'
        restartTimeout: '5m'
      }
      {
        type: 'PowerShell'
        name: 'InstallLanguagePack'
        scriptUri: 'https://raw.githubusercontent.com/kkamegawa/windowsjpimagebuilder/main/images/Windows2022/install-languagepack.ps1'
        sha256Checksum: 'b927319850cecb2fb87827b5e4d20f997e90b12fce053192e883b9385c4efc42'
        runElevated: true
      }
      {
        type: 'WindowsRestart'
        restartTimeout: '5m'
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
      {
        name: 'FinalizeVM'
        type: 'PowerShell'
        runElevated: true
        scriptUri: 'https://raw.githubusercontent.com/kkamegawa/windowsjpimagebuilder/main/images/common/Finalize-VM.ps1'
        sha256Checksum: 'a4d93afb23f72fafa8b13285cf56c31975e62a39bb536ec80a4ab6e23b620e32'
      }
      {
        type: 'PowerShell'
        name: 'cleanup'
        runElevated: true
        inline: [
          'remove-item -path ${imageFolder} -recurse -force'
          'if (Get-Command choco -ErrorAction SilentlyContinue) { choco uninstall chocolatey -y }'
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
            baseosimg: 'windows2022'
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
      // Do not use the -hotpatch SKU. The build VM is not enrolled in hotpatch, so in hotpatch
      // months it is offered the full cumulative update, whose download fails and is retried by
      // the WindowsUpdate customizer until the build times out. A custom gallery image gains
      // little from the hotpatch SKU anyway.
      sku: '2022-datacenter-azure-edition'
      version: sourceImageVersion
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
