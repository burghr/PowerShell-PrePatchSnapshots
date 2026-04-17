<#
.SYNOPSIS
Takes VMware snapshots for servers in a WSUS patch group before patching begins.

.DESCRIPTION
Connects to one or more vCenter servers, retrieves the list of computers from a
specified WSUS target group, and creates a pre-patching snapshot for each VM.
Physical servers and VMs with existing snapshots are logged and skipped.

After completion, sends an email report with three categories:
  - Successfully snapshotted VMs
  - Skipped VMs (already had a snapshot or likely physical)
  - Failed VMs (snapshot creation errored)

Designed to run as a scheduled task before each patch window.

.PARAMETER PatchGroup
The name of the WSUS computer target group to snapshot.

.PARAMETER VCenterServers
Array of vCenter server hostnames to connect to.

.PARAMETER VCenterCredentialPath
Path to an Export-CliXml credential file for vCenter authentication.
If not specified, uses the current session credentials.

.PARAMETER WSUSServer
Hostname of the WSUS server. Defaults to the local machine.

.PARAMETER SmtpServer
SMTP server for sending the report email.

.PARAMETER EmailFrom
Sender address for the report email.

.PARAMETER EmailTo
Array of recipient addresses for the report email.

.PARAMETER SnapshotRetentionDays
Number of days before the snapshot should be reviewed for deletion.
Used in the snapshot name for tracking purposes. Defaults to 3.

.PARAMETER WhatIf
Preview mode -- lists what would be snapshotted without creating any snapshots.

.EXAMPLE
.\Invoke-PrePatchSnapshot.ps1 -PatchGroup "Servers_Patch_Group_1" -VCenterServers "vcenter01.corp.local","vcenter02.corp.local" -VCenterCredentialPath ".\vcenter-cred.xml"

.EXAMPLE
.\Invoke-PrePatchSnapshot.ps1 -PatchGroup "SQL_Servers" -VCenterServers "vcenter01.corp.local" -WhatIf
Preview what VMs would be snapshotted.

.NOTES
Requires:
  - VMware PowerCLI module (Install-Module VMware.PowerCLI)
  - WSUS administration assembly (included with WSUS server tools)
  - Network access to vCenter and WSUS servers
#>
[CmdletBinding(SupportsShouldProcess)]
Param(
    [Parameter(Mandatory, Position = 0)]
    [string]$PatchGroup,

    [Parameter(Mandatory)]
    [string[]]$VCenterServers,

    [Parameter()]
    [string]$VCenterCredentialPath,

    [Parameter()]
    [string]$WSUSServer = $env:COMPUTERNAME,

    [Parameter()]
    [string]$SmtpServer,

    [Parameter()]
    [string]$EmailFrom,

    [Parameter()]
    [string[]]$EmailTo,

    [Parameter()]
    [ValidateRange(1, 30)]
    [int]$SnapshotRetentionDays = 3
)

# -------------------------------------------------------------------
# Connect to vCenter
# -------------------------------------------------------------------
Write-Host "`n=== Pre-Patch Snapshot Manager ===" -ForegroundColor Cyan
Write-Host "Patch Group : $PatchGroup"
Write-Host "vCenters    : $($VCenterServers -join ', ')"
Write-Host "WSUS Server : $WSUSServer"
Write-Host ""

# Import VMware PowerCLI
try {
    Import-Module VMware.PowerCLI -ErrorAction Stop
    Set-PowerCLIConfiguration -InvalidCertificateAction Ignore -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
}
catch {
    Write-Error "VMware PowerCLI module not found. Install with: Install-Module VMware.PowerCLI"
    exit 1
}

# Build credential splat
$viSplat = @{}
if ($VCenterCredentialPath) {
    if (-not (Test-Path $VCenterCredentialPath)) {
        Write-Error "Credential file not found: $VCenterCredentialPath"
        exit 1
    }
    $cred = Import-CliXml $VCenterCredentialPath
    $viSplat.User = $cred.UserName
    $viSplat.Password = $cred.GetNetworkCredential().Password
}

# Connect to each vCenter
foreach ($vc in $VCenterServers) {
    Write-Host "Connecting to vCenter: $vc" -ForegroundColor Gray
    try {
        Connect-VIServer -Server $vc @viSplat -Force -ErrorAction Stop | Out-Null
    }
    catch {
        Write-Warning "Failed to connect to $vc -- $($_.Exception.Message)"
    }
}

if ($global:DefaultVIServers.Count -eq 0) {
    Write-Error "No vCenter connections established. Exiting."
    exit 1
}

Write-Host "Connected to $($global:DefaultVIServers.Count) vCenter(s)" -ForegroundColor Green

# -------------------------------------------------------------------
# Get VMs from WSUS patch group
# -------------------------------------------------------------------
Write-Host "`nRetrieving computers from WSUS group '$PatchGroup'..." -ForegroundColor Gray

try {
    [void][reflection.assembly]::LoadWithPartialName("Microsoft.UpdateServices.Administration")
    $wsus = [Microsoft.UpdateServices.Administration.AdminProxy]::GetUpdateServer($WSUSServer, $false)
    $targetGroup = $wsus.GetComputerTargetGroups() | Where-Object { $_.Name -eq $PatchGroup }

    if (-not $targetGroup) {
        Write-Error "WSUS group '$PatchGroup' not found."
        exit 1
    }

    $computers = $targetGroup.GetComputerTargets() | Select-Object -ExpandProperty FullDomainName
    Write-Host "Found $($computers.Count) computers in group" -ForegroundColor Green
}
catch {
    Write-Error "Failed to query WSUS: $($_.Exception.Message)"
    exit 1
}

# -------------------------------------------------------------------
# Get all powered-on VMs
# -------------------------------------------------------------------
Write-Host "Retrieving VM inventory..." -ForegroundColor Gray
$allVMs = Get-VM | Where-Object { $_.PowerState -eq "PoweredOn" }
$vmNames = $allVMs.Name
Write-Host "Found $($allVMs.Count) powered-on VMs" -ForegroundColor Green

# -------------------------------------------------------------------
# Create snapshots
# -------------------------------------------------------------------
Write-Host "`nProcessing snapshots..." -ForegroundColor Cyan

$snapshotted = @()
$skippedExisting = @()
$likelyPhysical = @()
$failed = @()

$snapshotName = "PrePatch $(Get-Date -Format 'yyyy-MM-dd HH:mm') (delete after $SnapshotRetentionDays days)"

foreach ($computer in $computers) {
    # Extract short name (strip domain)
    $shortName = if ($computer -like "*.*") { $computer.Split('.')[0] } else { $computer }

    if ($vmNames -contains $shortName) {
        try {
            # Check for existing snapshots
            $existingSnaps = Get-VM $shortName | Get-Snapshot
            if ($existingSnaps) {
                Write-Host "  SKIP (existing snapshot): $shortName" -ForegroundColor Yellow
                $skippedExisting += $shortName
                continue
            }

            if ($PSCmdlet.ShouldProcess($shortName, "Create snapshot")) {
                New-Snapshot -VM $shortName -Name $snapshotName -Description "Automated pre-patch snapshot" -ErrorAction Stop | Out-Null
                Write-Host "  OK: $shortName" -ForegroundColor Green
            }
            $snapshotted += $shortName
        }
        catch {
            Write-Host "  FAIL: $shortName -- $($_.Exception.Message)" -ForegroundColor Red
            $failed += $shortName
        }
    }
    else {
        Write-Host "  SKIP (not a VM): $computer" -ForegroundColor DarkGray
        $likelyPhysical += $computer
    }
}

# -------------------------------------------------------------------
# Summary
# -------------------------------------------------------------------
Write-Host "`n--- Summary ---" -ForegroundColor Cyan
Write-Host "Snapshotted     : $($snapshotted.Count)" -ForegroundColor Green
Write-Host "Skipped (exists): $($skippedExisting.Count)" -ForegroundColor Yellow
Write-Host "Skipped (phys)  : $($likelyPhysical.Count)" -ForegroundColor DarkGray
Write-Host "Failed          : $($failed.Count)" -ForegroundColor $(if ($failed.Count -gt 0) { "Red" } else { "Green" })

# -------------------------------------------------------------------
# Email report
# -------------------------------------------------------------------
if ($SmtpServer -and $EmailTo) {
    $body = "<h2>Pre-Patch Snapshot Report: $PatchGroup</h2>"
    $body += "<p><b>Date:</b> $(Get-Date -Format 'yyyy-MM-dd HH:mm')</p>"

    if ($snapshotted) {
        $body += "<h3 style='color:green'>Snapshotted ($($snapshotted.Count))</h3><ul>"
        $snapshotted | ForEach-Object { $body += "<li>$_</li>" }
        $body += "</ul>"
    }

    if ($skippedExisting) {
        $body += "<h3 style='color:orange'>Skipped - Existing Snapshot ($($skippedExisting.Count))</h3><ul>"
        $skippedExisting | ForEach-Object { $body += "<li>$_</li>" }
        $body += "</ul>"
    }

    if ($likelyPhysical) {
        $body += "<h3 style='color:gray'>Skipped - Not a VM ($($likelyPhysical.Count))</h3><ul>"
        $likelyPhysical | ForEach-Object { $body += "<li>$_</li>" }
        $body += "</ul>"
    }

    if ($failed) {
        $body += "<h3 style='color:red'>Failed ($($failed.Count))</h3><ul>"
        $failed | ForEach-Object { $body += "<li>$_</li>" }
        $body += "</ul>"
    }

    try {
        Send-MailMessage -From $EmailFrom -To $EmailTo -Subject "Pre-Patch Snapshots: $PatchGroup" `
            -SmtpServer $SmtpServer -BodyAsHtml $body -ErrorAction Stop
        Write-Host "`nReport emailed to: $($EmailTo -join ', ')" -ForegroundColor Green
    }
    catch {
        Write-Warning "Failed to send email report: $($_.Exception.Message)"
    }
}

# -------------------------------------------------------------------
# Disconnect
# -------------------------------------------------------------------
Disconnect-VIServer -Server * -Force -Confirm:$false -ErrorAction SilentlyContinue
Write-Host ""
