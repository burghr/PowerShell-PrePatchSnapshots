<#
.SYNOPSIS
Removes VMware snapshots created by Invoke-PrePatchSnapshot that are past their retention period.

.DESCRIPTION
Scans all VMs for snapshots matching the "PrePatch" naming pattern and removes any
that are older than the specified retention period. Designed to run as a follow-up
scheduled task after patching is complete.

.PARAMETER VCenterServers
Array of vCenter server hostnames to connect to.

.PARAMETER VCenterCredentialPath
Path to an Export-CliXml credential file for vCenter authentication.

.PARAMETER RetentionDays
Remove snapshots older than this many days. Defaults to 3.

.PARAMETER SnapshotNamePattern
Wildcard pattern to match snapshot names. Defaults to "PrePatch*".

.PARAMETER WhatIf
Preview mode -- lists what would be removed without deleting anything.

.EXAMPLE
.\Remove-ExpiredSnapshots.ps1 -VCenterServers "vcenter01.corp.local" -VCenterCredentialPath ".\vcenter-cred.xml"

.EXAMPLE
.\Remove-ExpiredSnapshots.ps1 -VCenterServers "vcenter01.corp.local" -RetentionDays 5 -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
Param(
    [Parameter(Mandatory)]
    [string[]]$VCenterServers,

    [Parameter()]
    [string]$VCenterCredentialPath,

    [Parameter()]
    [int]$RetentionDays = 3,

    [Parameter()]
    [string]$SnapshotNamePattern = "PrePatch*"
)

Import-Module VMware.PowerCLI -ErrorAction Stop
Set-PowerCLIConfiguration -InvalidCertificateAction Ignore -Confirm:$false -ErrorAction SilentlyContinue | Out-Null

$viSplat = @{}
if ($VCenterCredentialPath) {
    $cred = Import-CliXml $VCenterCredentialPath
    $viSplat.User = $cred.UserName
    $viSplat.Password = $cred.GetNetworkCredential().Password
}

foreach ($vc in $VCenterServers) {
    Connect-VIServer -Server $vc @viSplat -Force -ErrorAction Stop | Out-Null
}

$cutoff = (Get-Date).AddDays(-$RetentionDays)

Write-Host "`n=== Snapshot Cleanup ===" -ForegroundColor Cyan
Write-Host "Pattern   : $SnapshotNamePattern"
Write-Host "Older than: $($cutoff.ToString('yyyy-MM-dd'))"
Write-Host ""

$snapshots = Get-VM | Get-Snapshot |
    Where-Object { $_.Name -like $SnapshotNamePattern -and $_.Created -lt $cutoff }

if (-not $snapshots -or $snapshots.Count -eq 0) {
    Write-Host "No expired snapshots found." -ForegroundColor Green
    Disconnect-VIServer -Server * -Force -Confirm:$false -ErrorAction SilentlyContinue
    exit 0
}

$removed = 0
foreach ($snap in $snapshots) {
    $label = "$($snap.VM.Name) -- '$($snap.Name)' (created $($snap.Created.ToString('yyyy-MM-dd')))"
    if ($PSCmdlet.ShouldProcess($label, "Remove snapshot")) {
        try {
            Remove-Snapshot -Snapshot $snap -Confirm:$false -RunAsync -ErrorAction Stop | Out-Null
            Write-Host "  Removed: $label" -ForegroundColor Green
            $removed++
        }
        catch {
            Write-Warning "  Failed: $label -- $($_.Exception.Message)"
        }
    }
}

Write-Host "`nRemoved $removed snapshot(s)" -ForegroundColor Cyan
Disconnect-VIServer -Server * -Force -Confirm:$false -ErrorAction SilentlyContinue
