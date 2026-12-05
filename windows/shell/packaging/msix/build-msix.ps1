#Requires -Version 7.2
# Builds the MSIX package for the Microsoft Store from a published bundle
# whose native-package.json is already written: the same bundle that
# setup.iss and the MSI package. Writes OutputDirectory/FileName and prints
# its full path. docs/msix.md describes the package and its open questions.
#
# The package layout is the bundle layout, unchanged:
#
#   <package root>\   Wootc.Shell.exe, wootc-engine.exe,
#                     tunaos-media-helper.exe, tunaos-media-engine.exe,
#                     native-package.json, Branding\, Assets\,
#                     AppxManifest.xml (the stamped Package.appxmanifest)
#
# Nothing here touches the MSI or the setup program. The bundle still
# installs per-machine into Program Files from those packages; the MSIX
# installs per-user from the Store, and the two channels do not share an
# install folder or an uninstall entry.
#
# Signing: the Store re-signs every package it distributes, so a package
# bound for the Store needs no certificate here. A package a person tests
# before submission must carry a signature Windows trusts on that machine.
# With no -CertificatePfx, this script makes a one-run self-signed
# certificate whose subject is the reserved Publisher, signs with it, and
# writes the .cer beside the .msix so the test machine can trust it. That
# certificate proves nothing about the publisher and must never ship.
# -Unsigned skips signing altogether: the package for a GitHub release,
# which a person uploads to Partner Center and the Store signs.
param(
    [Parameter(Mandatory=$true)][ValidateSet('wootc','tunaos','aurora','bazzite','bluefin')][string]$BrandId,
    [Parameter(Mandatory=$true)][string]$PackageDirectory,
    [Parameter(Mandatory=$true)][string]$OutputDirectory,
    # MSIX versions have four parts; the bundle versioning is X.Y.Z, and
    # the package revision stays 0, as the MSI's build part does.
    [Parameter(Mandatory=$true)][ValidatePattern('^\d{1,3}\.\d{1,3}\.\d{1,5}$')][string]$Version,
    [Parameter(Mandatory=$true)][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]*\.msix$')][string]$FileName,
    [Parameter(Mandatory=$false)][string]$CertificatePfx,
    [Parameter(Mandatory=$false)][string]$CertificatePassword,
    [switch]$Unsigned
)
$ErrorActionPreference='Stop'
if ($Unsigned -and $CertificatePfx) { throw '-Unsigned and -CertificatePfx exclude each other' }

# The identity Partner Center issued for the reserved name "Escape Hatch".
# The manifest in the tree must already carry it; this script refuses a
# package whose manifest names anything else, so a fork or a rebrand
# cannot silently submit under this identity.
$expectedName='EscapeHatch.EscapeHatch'
$expectedPublisher='CN=00398F6B-4DAD-4526-90A6-2903E9F842C0'

$package=[IO.Path]::GetFullPath($PackageDirectory)
$output=[IO.Path]::GetFullPath($OutputDirectory)
foreach ($required in @('native-package.json','Wootc.Shell.exe','wootc-engine.exe','tunaos-media-helper.exe','tunaos-media-engine.exe')) {
    if (-not (Test-Path -LiteralPath (Join-Path $package $required) -PathType Leaf)) { throw "The package lacks $required" }
}
$shellProject=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../Wootc.Shell'))
$manifestSource=Join-Path $shellProject 'Package.appxmanifest'
$assetsSource=Join-Path $shellProject 'Assets'
if (-not (Test-Path -LiteralPath $manifestSource -PathType Leaf)) { throw "No package manifest at $manifestSource" }
foreach ($asset in @('StoreLogo.png','Square150x150Logo.png','Square44x44Logo.png','Wide310x150Logo.png')) {
    if (-not (Test-Path -LiteralPath (Join-Path $assetsSource $asset) -PathType Leaf)) { throw "The package assets lack $asset" }
}

$kitsRoot=Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin'
$makeappx=Get-ChildItem -LiteralPath $kitsRoot -Recurse -Filter 'makeappx.exe' -File |
    Where-Object { $_.Directory.Name -eq 'x64' } | Sort-Object FullName -Descending | Select-Object -First 1
if (-not $makeappx) { throw 'makeappx.exe is not on this machine' }
$signtool=Get-ChildItem -LiteralPath $kitsRoot -Recurse -Filter 'signtool.exe' -File |
    Where-Object { $_.Directory.Name -eq 'x64' } | Sort-Object FullName -Descending | Select-Object -First 1
if (-not $signtool) { throw 'signtool.exe is not on this machine' }

$layout=Join-Path ([IO.Path]::GetTempPath()) "escapehatch-msix-$([guid]::NewGuid().ToString('N'))"
try {
    [IO.Directory]::CreateDirectory($layout) | Out-Null
    Copy-Item -Path (Join-Path $package '*') -Destination $layout -Recurse -Force

    # Stamp the version into the staging copy only. The manifest in the
    # tree keeps 0.0.0.0 so no build ever inherits a stale release number.
    # The staging copy is named AppxManifest.xml: that is the name
    # makeappx requires at the package root, and the name the SDK gives
    # the manifest when it stages a packaged build itself.
    [xml]$manifest=Get-Content -LiteralPath $manifestSource -Raw
    $identity=$manifest.Package.Identity
    if ($identity.Name -ne $expectedName) { throw "The manifest names '$($identity.Name)', not the reserved '$expectedName'" }
    if ($identity.Publisher -ne $expectedPublisher) { throw "The manifest publisher is '$($identity.Publisher)', not the reserved publisher" }
    $identity.Version="$Version.0"
    $manifest.Save((Join-Path $layout 'AppxManifest.xml'))

    Copy-Item -LiteralPath $assetsSource -Destination (Join-Path $layout 'Assets') -Recurse -Force

    [IO.Directory]::CreateDirectory($output) | Out-Null
    $msix=Join-Path $output $FileName
    & $makeappx.FullName pack /d $layout /p $msix /o | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'makeappx pack refused' }

    $pfx=$CertificatePfx
    $password=$CertificatePassword
    if ($Unsigned) {
        Write-Host 'Unsigned package for Store submission: the Store signs what it distributes.'
    } elseif (-not $pfx) {
        # One-run development certificate. Exported beside the package so
        # the test machine can trust it; see the header of this script.
        $cert=New-SelfSignedCertificate -Type Custom -Subject $expectedPublisher `
            -KeyUsage DigitalSignature -KeyAlgorithm RSA -KeyLength 2048 `
            -CertStoreLocation 'Cert:\CurrentUser\My' `
            -TextExtension @('2.5.29.37={text}1.3.6.1.5.5.7.3.3')
        $password=[guid]::NewGuid().ToString('N')
        $pfx=Join-Path $layout 'dev-signing.pfx'
        Export-PfxCertificate -Cert $cert -FilePath $pfx -Password (ConvertTo-SecureString $password -AsPlainText -Force) | Out-Null
        $cer=Join-Path $output ([IO.Path]::GetFileNameWithoutExtension($FileName) + '-dev.cer')
        Export-Certificate -Cert $cert -FilePath $cer | Out-Null
        Write-Host "Development certificate $($cert.Thumbprint); trust $cer on the test machine before you install the package."
    }
    if (-not $Unsigned) {
        & $signtool.FullName sign /fd SHA256 /f $pfx /p $password $msix | Out-Host
        if ($LASTEXITCODE -ne 0) { throw 'signtool sign refused' }
    }
    if ($CertificatePfx) {
        & $signtool.FullName verify /pa /v $msix | Out-Host
        if ($LASTEXITCODE -ne 0) { throw 'signtool verify refused' }
    } elseif (-not $Unsigned) {
        # A one-run self-signed certificate chains to a root this machine
        # does not trust, so /pa verification cannot pass here by design
        # (run 47457405505: the package packed and signed, then this check
        # refused it). The chain verifies on the test machine once it
        # trusts the exported .cer, which is the install step in
        # docs/msix.md.
        Write-Host 'Development signature applied; chain verification belongs to the test machine that trusts the .cer.'
    }
} finally {
    if ([IO.Directory]::Exists($layout)) { [IO.Directory]::Delete($layout,$true) }
}
if (-not (Test-Path -LiteralPath $msix -PathType Leaf)) { throw "makeappx wrote no $FileName" }
$msix
