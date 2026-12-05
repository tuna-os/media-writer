# Installs, launches, activates and removes a development-signed MSIX on
# this machine, and prints one PASS, FAIL or NOT RUN line per check. The
# checks are the automatable part of the test checklist in docs/msix.md;
# the line for each manual item names its checklist number.
#
# Windows PowerShell 5.1 on purpose: the Appx module is native there,
# while PowerShell 7 reaches it only through a compatibility session.
#
# It changes the machine: it trusts the certificate in LocalMachine and
# installs the package for the current user. Run it on a disposable
# machine (a hosted runner, or a VM snapshot), never on a workstation.
param(
    [Parameter(Mandatory=$true)][string]$PackagePath,
    [Parameter(Mandatory=$true)][string]$CertificatePath,
    # The X.Y.Z that build-msix.ps1 stamped (as X.Y.Z.0).
    [Parameter(Mandatory=$true)][ValidatePattern('^\d{1,3}\.\d{1,3}\.\d{1,5}$')][string]$Version,
    [int]$StaySeconds=5
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version 3

$expectedName='EscapeHatch.EscapeHatch'
$expectedPublisher='CN=00398F6B-4DAD-4526-90A6-2903E9F842C0'
# Partner Center derives the family name from the publisher. A match
# proves the package carries the publisher the Store reserved.
$expectedFamily='EscapeHatch.EscapeHatch_fjygz19jrdjsa'
$scheme='tunaos-media-writer'
$link='tunaos-media-writer://build?target=yellowfin%3Agnome%3Alinux%2Famd64'

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
namespace EscapeHatchTest {
    [ComImport, Guid("2e941141-7f97-4756-ba1d-9decde894a3d"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IApplicationActivationManager {
        void ActivateApplication([MarshalAs(UnmanagedType.LPWStr)] string appUserModelId, [MarshalAs(UnmanagedType.LPWStr)] string arguments, int options, out uint processId);
        void ActivateForFile(IntPtr a, IntPtr b, IntPtr c, out uint d);
        void ActivateForProtocol(IntPtr a, IntPtr b, out uint c);
    }
    [ComImport, Guid("45BA127D-10A8-46EA-8AB7-56EA9078943C")]
    public class ApplicationActivationManager {}
    public static class Native {
        public static uint Activate(string aumid) {
            var manager = (IApplicationActivationManager)new ApplicationActivationManager();
            uint pid;
            manager.ActivateApplication(aumid, null, 0, out pid);
            return pid;
        }
        [DllImport("shlwapi.dll", CharSet = CharSet.Unicode)]
        private static extern int AssocQueryStringW(int flags, int str, string assoc, string extra, StringBuilder output, ref uint length);
        // ASSOCF_IS_PROTOCOL | ASSOCF_NOTRUNCATE. Returns null when the
        // scheme has no handler.
        public static string Query(string scheme, int what) {
            uint length = 1024;
            var output = new StringBuilder((int)length);
            int hr = AssocQueryStringW(0x1000 | 0x20, what, scheme, null, output, ref length);
            return hr == 0 ? output.ToString() : null;
        }
    }
}
'@

$script:failed=$false
$script:stopped=$false
function Invoke-Check {
    param([string]$Item,[string]$Name,[scriptblock]$Body)
    if ($script:stopped) { Write-Host "NOT RUN: checklist item ${Item}: $Name (an earlier check failed)"; return }
    try {
        $detail=& $Body
        if ($detail) { Write-Host "PASS: checklist item ${Item}: $Name ($detail)" } else { Write-Host "PASS: checklist item ${Item}: $Name" }
    } catch {
        Write-Host "FAIL: checklist item ${Item}: $Name ($($_.Exception.Message))"
        $script:failed=$true
        $script:stopped=$true
    }
}
function Write-Manual {
    param([string]$Item,[string]$Name)
    Write-Host "NOT RUN: manual checklist item ${Item}: $Name"
}
function Get-PackagedShell {
    param([string]$Root)
    @(Get-Process -Name 'Wootc.Shell' -ErrorAction SilentlyContinue | Where-Object {
        try { $_.Path -and $_.Path.StartsWith($Root, [StringComparison]::OrdinalIgnoreCase) } catch { $false }
    })
}
function Get-ExitText {
    param([Diagnostics.Process]$Process)
    try { "code $($Process.ExitCode)" } catch { 'an unknown code' }
}
function Wait-Window {
    param([Diagnostics.Process]$Process,[int]$Seconds=60)
    $deadline=(Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        if ($Process.HasExited) { throw "the shell exited with $(Get-ExitText $Process) before it opened a window" }
        $Process.Refresh()
        if ($Process.MainWindowHandle -ne [IntPtr]::Zero) { return }
        Start-Sleep -Milliseconds 500
    }
    throw "the shell opened no window in $Seconds seconds"
}
function Assert-StaysUp {
    param([Diagnostics.Process]$Process)
    Start-Sleep -Seconds $StaySeconds
    if ($Process.HasExited) { throw "the shell exited with $(Get-ExitText $Process) within $StaySeconds seconds" }
}
function Stop-PackagedShell {
    param([string]$Root)
    foreach ($p in (Get-PackagedShell $Root)) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue; $p.WaitForExit(15000) | Out-Null }
}

$package=$null
$root=$null
$aumid="$expectedFamily!App"

Invoke-Check 1 'trust the development certificate in LocalMachine\TrustedPeople' {
    $cert=Import-Certificate -FilePath $CertificatePath -CertStoreLocation 'Cert:\LocalMachine\TrustedPeople'
    if ($cert.Subject -ne $expectedPublisher) { throw "the certificate subject is '$($cert.Subject)'" }
    if (-not (Test-Path "Cert:\LocalMachine\TrustedPeople\$($cert.Thumbprint)")) { throw 'the certificate is not in the store' }
    "thumbprint $($cert.Thumbprint)"
}
Invoke-Check 1 'install the package with Add-AppxPackage' {
    Add-AppxPackage -Path $PackagePath
}
Invoke-Check 1 'the package is registered under the reserved identity' {
    $found=@(Get-AppxPackage -Name $expectedName)
    if ($found.Count -ne 1) { throw "Get-AppxPackage found $($found.Count) packages named $expectedName" }
    $script:package=$found[0]
    if ($package.Publisher -ne $expectedPublisher) { throw "publisher '$($package.Publisher)'" }
    if ($package.PackageFamilyName -ne $expectedFamily) { throw "family name '$($package.PackageFamilyName)'" }
    if ($package.Version -ne "$Version.0") { throw "version '$($package.Version)', not '$Version.0'" }
    $script:root=$package.InstallLocation.TrimEnd('\') + '\'
    "$($package.PackageFullName) at $($package.InstallLocation)"
}
Invoke-Check 2 'the package folder holds the shell, the engine, the helper and the bundle files' {
    foreach ($file in @('Wootc.Shell.exe','wootc-engine.exe','tunaos-media-helper.exe','tunaos-media-engine.exe','native-package.json','Branding\brand.json')) {
        if (-not (Test-Path -LiteralPath (Join-Path $root $file) -PathType Leaf)) { throw "no $file in $root" }
    }
}
Invoke-Check 2 'launch the packaged shell through its application id' {
    $id=[EscapeHatchTest.Native]::Activate($aumid)
    $process=Get-Process -Id $id
    if (-not $process.Path.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { throw "process $id runs '$($process.Path)', not the package copy" }
    Wait-Window $process
    Assert-StaysUp $process
    "process $id, window open, up after $StaySeconds seconds"
}
Invoke-Check 2 'the launch starts no engine process' {
    $engines=@(Get-Process -Name 'wootc-engine' -ErrorAction SilentlyContinue)
    if ($engines.Count -ne 0) { throw "$($engines.Count) engine process(es) run" }
}
if (-not $script:stopped) { Stop-PackagedShell $root }
Invoke-Check 3 'the manifest declares the tunaos-media-writer scheme' {
    $manifest=Get-AppxPackageManifest -Package $package.PackageFullName
    $names=@($manifest.Package.Applications.Application.Extensions.Extension |
        Where-Object { $_.Category -eq 'windows.protocol' } | ForEach-Object { $_.Protocol.Name })
    if ($names -notcontains $scheme) { throw "declared schemes: '$($names -join ', ')'" }
}
Invoke-Check 3 'Windows resolves the scheme to this package' {
    $appId=[EscapeHatchTest.Native]::Query($scheme, 21)
    if ($appId -ne $aumid) { throw "the scheme resolves to application '$appId', not '$aumid'" }
    "application $appId"
}
Invoke-Check 3 'a tunaos-media-writer link opens the packaged shell with the link' {
    $before=@(Get-PackagedShell $root | ForEach-Object { $_.Id })
    Start-Process -FilePath $link
    $deadline=(Get-Date).AddSeconds(60)
    $process=$null
    while (-not $process -and (Get-Date) -lt $deadline) {
        $process=Get-PackagedShell $root | Where-Object { $before -notcontains $_.Id } | Select-Object -First 1
        if (-not $process) { Start-Sleep -Milliseconds 500 }
    }
    if (-not $process) { throw 'no packaged shell started in 60 seconds' }
    $command=(Get-CimInstance Win32_Process -Filter "ProcessId=$($process.Id)").CommandLine
    Write-Host "Command line of process $($process.Id): $command"
    if ($command.IndexOf('tunaos-media-writer://build', [StringComparison]::OrdinalIgnoreCase) -lt 0) { throw 'the command line carries no tunaos-media-writer link' }
    if ($command -notmatch 'yellowfin(%3A|:)gnome') { throw 'the command line carries a different target' }
    Wait-Window $process
    Assert-StaysUp $process
    "process $($process.Id)"
}
if ($root) { Stop-PackagedShell $root }

Write-Manual 1 'the package appears in Settings, Apps with the name Escape Hatch (a person looks at the screen)'
Write-Manual 2 'the shell reads native-package.json and Branding\brand.json from the package folder (a person looks at the screen)'
Write-Manual 3 'the link opens from a browser, and the shell shows its target'
Write-Manual 4 'the engine starts elevated from the package folder after the UAC prompt (a hosted runner has no person to accept UAC, and the engine changes disks)'
Write-Manual 5 'the ESP and BCD write path, and the reboot into the deployer and back (needs a disposable disk and reboots)'
Write-Manual 6 'the helper writes a USB device, and the device starts a computer (needs a USB device)'

# Removal runs even after a failure, so the machine does not keep the
# package. It is a check only when every check before it passed.
$wasStopped=$script:stopped
$script:stopped=$false
if ($package) {
    if ($wasStopped) {
        try { Remove-AppxPackage -Package $package.PackageFullName } catch { Write-Host "Cleanup removal refused: $($_.Exception.Message)" }
        Write-Host 'NOT RUN: checklist item 7: remove the package (an earlier check failed; cleanup only)'
    } else {
        Invoke-Check 7 'remove the package with Remove-AppxPackage' {
            Remove-AppxPackage -Package $package.PackageFullName
            $left=@(Get-AppxPackage -Name $expectedName)
            if ($left.Count -ne 0) { throw "Get-AppxPackage still finds $($left[0].PackageFullName)" }
        }
        Invoke-Check 7 'the package folder is gone' {
            $deadline=(Get-Date).AddSeconds(60)
            while ((Test-Path -LiteralPath $root) -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 1 }
            if (Test-Path -LiteralPath $root) { throw "$root still exists after 60 seconds" }
        }
        Invoke-Check 7 'Windows no longer resolves the scheme to this package' {
            $appId=[EscapeHatchTest.Native]::Query($scheme, 21)
            if ($appId -eq $aumid) { throw "the scheme still resolves to '$appId'" }
        }
    }
} else {
    Write-Host 'NOT RUN: checklist item 7: remove the package (the package was not installed)'
}
Write-Manual 7 'the app removal flow removes C:\wootc before the package removal'
Write-Manual 8 'install a package with a higher version over this one, then check the recovery tasks (needs the recovery tasks from item 5)'

if ($failed) { Write-Host 'Result: FAIL'; exit 1 }
Write-Host 'Result: PASS for every automated check; the NOT RUN items stay manual.'
exit 0
