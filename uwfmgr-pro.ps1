#requires -Version 5.1
<#
.SYNOPSIS
    WMI-based Unified Write Filter manager ("uwfmgr" replacement) that works on Windows Pro.

.DESCRIPTION
    On Windows Pro, the inbox uwfmgr.exe exits silently with 0x80070005 because the
    UnifiedWriteFilter CSP and the EmbeddedFeature-UnifiedWriteFilter-Enabled edition
    policy are not licensed/enabled for Pro. The UWF WMI provider
    (root/StandardCimv2/Embedded) is present and functional, so this script maps the
    familiar uwfmgr.exe command tree onto that provider.

    Unlike uwfmgr.exe on Pro, this script always prints either a result or an explicit
    error message and sets a meaningful exit code.

    Write operations require an elevated (Run as administrator) prompt.

.EXAMPLE
    uwfmgr-pro.cmd get-config
    uwfmgr-pro.cmd filter enable
    uwfmgr-pro.cmd volume protect C:
    uwfmgr-pro.cmd volume get-config all
    uwfmgr-pro.cmd overlay get-config
    uwfmgr-pro.cmd overlay set-size 2048
    uwfmgr-pro.cmd file add-exclusion C:\Users\Public\Documents
    uwfmgr-pro.cmd registry add-exclusion HKLM\SOFTWARE\MyApp
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0, ValueFromRemainingArguments = $true)]
    [string[]]$CommandArgs
)

$ErrorActionPreference = 'Stop'

$script:Ns        = 'root/StandardCimv2/Embedded'
$script:ToolName  = 'uwfmgr-pro'
$script:ToolVer   = '1.0'

# ---------------------------------------------------------------------------
# Generic helpers
# ---------------------------------------------------------------------------

function Test-IsAdmin {
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Line {
    param([string]$Text = '', [string]$Color = '')
    if ($Color) { Write-Host $Text -ForegroundColor $Color } else { Write-Host $Text }
}

function Exit-Error {
    param([string]$Message, [int]$Code = 1)
    [Console]::Error.WriteLine("Error: $Message")
    exit $Code
}

function Assert-Admin {
    if (-not (Test-IsAdmin)) {
        Exit-Error 'Access is denied. Run this command from an elevated prompt (Run as administrator).' 5
    }
}

function Exit-CimError {
    param($ErrorRecord, [string]$Context = '')
    $msg = $ErrorRecord.Exception.Message
    if (-not (Test-IsAdmin)) {
        Exit-Error ("Access is denied while accessing the UWF WMI provider ({0}). Run this command from an elevated prompt (Run as administrator)." -f $msg) 5
    }
    if ($Context) { Exit-Error ("{0}: {1}" -f $Context, $msg) 1 }
    Exit-Error $msg 1
}

function Format-Bool {
    param($Value)
    if ([bool]$Value) { return 'Enabled' } else { return 'Disabled' }
}

function Normalize-Drive {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    $v = $Value.Trim()
    if ($v -match '^[A-Za-z]$') { return ($v.ToUpperInvariant() + ':') }
    if ($v -match '^[A-Za-z]:$') { return ($v.Substring(0, 1).ToUpperInvariant() + ':') }
    return $v
}

function Get-OverlayTypeName {
    param($Type)
    switch ([int]$Type) {
        0 { return 'RAM' }
        1 { return 'DISK' }
        default { return ("Unknown ({0})" -f $Type) }
    }
}

function Invoke-UwfMethod {
    param(
        [Parameter(Mandatory = $true)] $InputObject,
        [Parameter(Mandatory = $true)] [string]$Method,
        [hashtable]$Arguments = $null
    )
    $className = ''
    try { $className = [string]$InputObject.CimClass.CimClassName } catch { $className = 'UWF' }
    try {
        if ($Arguments -and $Arguments.Count -gt 0) {
            return Invoke-CimMethod -InputObject $InputObject -MethodName $Method -Arguments $Arguments -ErrorAction Stop
        }
        return Invoke-CimMethod -InputObject $InputObject -MethodName $Method -ErrorAction Stop
    } catch {
        if (-not (Test-IsAdmin)) {
            Exit-Error 'Access is denied. Run this command from an elevated prompt (Run as administrator).' 5
        }
        Exit-Error ("{0}.{1} failed: {2}" -f $className, $Method, $_.Exception.Message) 1
    }
}

function Assert-UwfReturn {
    param($Result, [string]$Action)
    $rv = $null
    if ($null -ne $Result -and ($Result.PSObject.Properties.Name -contains 'ReturnValue')) {
        $rv = $Result.ReturnValue
    }
    if ($null -eq $rv -or [uint32]$rv -ne 0) {
        $u = if ($null -eq $rv) { 0 } else { [uint32]$rv }
        Exit-Error ("{0} failed (WMI return value {1} / 0x{1:X8})." -f $Action, $u) 1
    }
}

function Get-UwfFilter {
    try { return Get-CimInstance -Namespace $script:Ns -ClassName UWF_Filter -ErrorAction Stop }
    catch { Exit-CimError $_ 'Unable to read UWF_Filter' }
}

function Get-UwfVolumes {
    try { return @(Get-CimInstance -Namespace $script:Ns -ClassName UWF_Volume -ErrorAction Stop) }
    catch { Exit-CimError $_ 'Unable to read UWF_Volume' }
}

function Get-SessionInstances {
    param([string]$ClassName, [bool]$CurrentSession)
    try {
        $all = @(Get-CimInstance -Namespace $script:Ns -ClassName $ClassName -ErrorAction Stop)
    } catch {
        Exit-CimError $_ ("Unable to read {0}" -f $ClassName)
    }
    return @($all | Where-Object { ([bool]$_.CurrentSession) -eq $CurrentSession })
}

function Get-NextSessionInstance {
    param([string]$ClassName)
    $list = @(Get-SessionInstances -ClassName $ClassName -CurrentSession $false)
    if ($list.Count -eq 0) { Exit-Error ("No next-session instance of {0} was found." -f $ClassName) 1 }
    return $list[0]
}

function Find-VolumeEntry {
    param([string]$Drive, [bool]$CurrentSession)
    foreach ($v in (Get-UwfVolumes)) {
        if (([bool]$v.CurrentSession) -ne $CurrentSession) { continue }
        $dl = Normalize-Drive ([string]$v.DriveLetter)
        if ($dl -and ($dl -ieq $Drive)) { return $v }
    }
    return $null
}

function Get-VolumeNameForDrive {
    param([string]$Drive)
    try {
        $wv = Get-CimInstance -ClassName Win32_Volume -Filter ("DriveLetter='{0}'" -f $Drive) -ErrorAction Stop
    } catch {
        Exit-Error ("Unable to query Win32_Volume for {0}: {1}" -f $Drive, $_.Exception.Message) 1
    }
    if (-not $wv) { return $null }
    $id = [string]$wv.DeviceID
    if ($id.StartsWith('\\?\')) { $id = $id.Substring(4) }
    return $id.TrimEnd('\')
}

function New-UwfVolumeEntryClassic {
    param([string]$Drive, [string]$VolumeName)
    Add-Type -AssemblyName System.Management -ErrorAction SilentlyContinue
    $scope = New-Object System.Management.ManagementScope ("\\.\" + ($script:Ns -replace '/', '\'))
    $scope.Connect()
    $path = New-Object System.Management.ManagementPath 'UWF_Volume'
    $cls = New-Object System.Management.ManagementClass ($scope, $path, $null)
    $obj = $cls.CreateInstance()
    $obj['DriveLetter'] = $Drive
    $obj['VolumeName'] = $VolumeName
    $obj['CurrentSession'] = $false
    $obj['BindByDriveLetter'] = $false
    $obj['CommitPending'] = $false
    $opt = New-Object System.Management.PutOptions
    $opt.Type = [System.Management.PutType]::CreateOnly
    $obj.Put($opt) | Out-Null
}

function Ensure-NextVolume {
    param([string]$Drive)
    $v = Find-VolumeEntry -Drive $Drive -CurrentSession $false
    if ($v) { return $v }

    $volName = Get-VolumeNameForDrive -Drive $Drive
    if (-not $volName) { Exit-Error ("Volume {0} was not found on this system." -f $Drive) 2 }

    # As a fallback, match an existing next-session entry by volume name (no drive letter yet).
    foreach ($x in (Get-UwfVolumes)) {
        if (([bool]$x.CurrentSession) -eq $false) {
            $xn = ([string]$x.VolumeName).TrimEnd('\')
            if ($xn -and ($xn -ieq $volName)) { return $x }
        }
    }

    Write-Line ("Creating next-session UWF_Volume entry for {0} ({1})..." -f $Drive, $volName)
    $created = $false
    $firstError = $null
    try {
        $props = @{
            CurrentSession    = $false
            DriveLetter       = $Drive
            VolumeName        = $volName
            BindByDriveLetter = $false
            Protected         = $false
        }
        $null = New-CimInstance -Namespace $script:Ns -ClassName UWF_Volume -Property $props -ErrorAction Stop
        $created = $true
    } catch {
        $firstError = $_
    }

    if (-not $created) {
        try {
            New-UwfVolumeEntryClassic -Drive $Drive -VolumeName $volName
            $created = $true
        } catch {
            $second = $_
            if (-not (Test-IsAdmin)) {
                Exit-Error 'Access is denied. Run this command from an elevated prompt (Run as administrator).' 5
            }
            Exit-Error ("Could not create a next-session UWF_Volume entry for {0}. New-CimInstance: {1} / System.Management: {2}" -f $Drive, $firstError.Exception.Message, $second.Exception.Message) 1
        }
    }

    $v = Find-VolumeEntry -Drive $Drive -CurrentSession $false
    if (-not $v) { Exit-Error ("The UWF_Volume entry for {0} was created but could not be read back." -f $Drive) 1 }
    return $v
}

# ---------------------------------------------------------------------------
# Help
# ---------------------------------------------------------------------------

function Show-Help {
    Write-Line @"
$script:ToolName $script:ToolVer - Unified Write Filter manager for Windows Pro (WMI provider)

This tool drives the UWF WMI provider (root\StandardCimv2\Embedded) directly, because the
inbox uwfmgr.exe is license-gated on Windows Pro and exits silently there.

Usage:
  $script:ToolName.cmd help | ?
  $script:ToolName.cmd version
  $script:ToolName.cmd get-config

  $script:ToolName.cmd filter enable | disable | reset-settings | restart | shutdown | help
  $script:ToolName.cmd volume get-config <volume>|all
  $script:ToolName.cmd volume protect <volume>|all
  $script:ToolName.cmd volume unprotect <volume>
  $script:ToolName.cmd file get-exclusions <volume>|all
  $script:ToolName.cmd file add-exclusion <file>
  $script:ToolName.cmd file remove-exclusion <file>
  $script:ToolName.cmd file commit <file>
  $script:ToolName.cmd file commit-delete <file>
  $script:ToolName.cmd registry get-exclusions
  $script:ToolName.cmd registry add-exclusion <key>
  $script:ToolName.cmd registry remove-exclusion <key>
  $script:ToolName.cmd registry commit <key> [<value>]
  $script:ToolName.cmd registry commit-delete <key> [<value>]
  $script:ToolName.cmd overlay get-config | get-available-space | get-consumption
  $script:ToolName.cmd overlay set-size <MB>
  $script:ToolName.cmd overlay set-type RAM|DISK
  $script:ToolName.cmd overlay set-warning-threshold <MB>
  $script:ToolName.cmd overlay set-critical-threshold <MB>
  $script:ToolName.cmd servicing enable | disable | update-windows | get-config

Notes:
  * Read-only commands generally work without elevation, except volume details.
  * Configuration changes require an elevated prompt (Run as administrator).
  * filter/volume/overlay/servicing changes take effect after the next restart unless
    noted otherwise.
"@
}

function Show-FilterHelp {
    Write-Line @"
Usage: $script:ToolName filter <command>
  enable          Enable UWF for the next session (restart required)
  disable         Disable UWF for the next session (restart required)
  reset-settings  Reset UWF settings to the original state
  restart         Restart the system immediately (UWF_Filter.RestartSystem)
  shutdown        Shut down the system immediately (UWF_Filter.ShutdownSystem)
"@
}

function Show-VolumeHelp {
    Write-Line @"
Usage: $script:ToolName volume <command>
  get-config <volume>|all   Show UWF_Volume entries for current/next session
  protect <volume>|all      Protect volume(s) after the next restart
  unprotect <volume>        Stop protecting a volume after the next restart
Examples: $script:ToolName volume protect C:
"@
}

# ---------------------------------------------------------------------------
# get-config
# ---------------------------------------------------------------------------

function Write-VolumeSection {
    param([string]$DriveFilter = 'all')
    $vols = $null
    try {
        $vols = @(Get-CimInstance -Namespace $script:Ns -ClassName UWF_Volume -ErrorAction Stop)
    } catch {
        Write-Line 'Volumes'
        if (-not (Test-IsAdmin)) {
            Write-Line '  (UWF_Volume details require administrator rights. Run from an elevated prompt.)'
        } else {
            Write-Line ("  (unavailable: {0})" -f $_.Exception.Message)
        }
        return
    }

    Write-Line 'Volumes'
    foreach ($sess in @($true, $false)) {
        $label = if ($sess) { 'Current session' } else { 'Next session' }
        $list = @($vols | Where-Object { ([bool]$_.CurrentSession) -eq $sess })
        if ($DriveFilter -and ($DriveFilter -ine 'all')) {
            $list = @($list | Where-Object { (Normalize-Drive ([string]$_.DriveLetter)) -ieq $DriveFilter })
        }
        if ($list.Count -eq 0) {
            if ($DriveFilter -and ($DriveFilter -ine 'all')) {
                Write-Line ("  {0} : (no entry for {1})" -f $label, $DriveFilter)
            } else {
                Write-Line ("  {0} : (none)" -f $label)
            }
            continue
        }
        Write-Line ("  {0} :" -f $label)
        foreach ($v in ($list | Sort-Object DriveLetter)) {
            $dl = [string]$v.DriveLetter
            if ([string]::IsNullOrEmpty($dl)) { $dl = '(no drive letter)' }
            Write-Line ("    {0}  Protected={1}  BindByDriveLetter={2}  CommitPending={3}  VolumeName={4}" -f $dl, [bool]$v.Protected, [bool]$v.BindByDriveLetter, [bool]$v.CommitPending, [string]$v.VolumeName)
        }
    }
}

function Show-GetConfig {
    $filter = Get-UwfFilter
    $ocs = @()
    try { $ocs = @(Get-CimInstance -Namespace $script:Ns -ClassName UWF_OverlayConfig -ErrorAction Stop) } catch { }
    $ov = $null
    try { $ov = Get-CimInstance -Namespace $script:Ns -ClassName UWF_Overlay -ErrorAction Stop } catch { }
    $servs = @()
    try { $servs = @(Get-CimInstance -Namespace $script:Ns -ClassName UWF_Servicing -ErrorAction Stop) } catch { }

    Write-Line 'Unified Write Filter configuration (WMI provider: root\StandardCimv2\Embedded)'
    Write-Line ''
    Write-Line 'Filter'
    Write-Line ("  Current session : {0}" -f (Format-Bool $filter.CurrentEnabled))
    $nextFilterText = Format-Bool $filter.NextEnabled
    if (([bool]$filter.CurrentEnabled) -ne ([bool]$filter.NextEnabled)) { $nextFilterText += ' (takes effect after restart)' }
    Write-Line ("  Next session    : {0}" -f $nextFilterText)
    Write-Line ("  HORM enabled    : {0}" -f (Format-Bool $filter.HORMEnabled))
    Write-Line ("  Shutdown pending: {0}" -f [bool]$filter.ShutdownPending)
    Write-Line ''

    Write-Line 'Overlay'
    foreach ($sess in @($true, $false)) {
        $label = if ($sess) { 'Current session' } else { 'Next session' }
        $cfg = @($ocs | Where-Object { ([bool]$_.CurrentSession) -eq $sess })
        if ($cfg.Count -gt 0) {
            $c = $cfg[0]
            Write-Line ("  {0} : type={1}, maximum size={2} MB" -f $label, (Get-OverlayTypeName $c.Type), $c.MaximumSize)
        } else {
            Write-Line ("  {0} : (not available)" -f $label)
        }
    }
    if ($ov) {
        Write-Line ("  Usage           : {0} MB used, {1} MB available (warning threshold={2} MB, critical threshold={3} MB)" -f $ov.OverlayConsumption, $ov.AvailableSpace, $ov.WarningOverlayThreshold, $ov.CriticalOverlayThreshold)
    }
    Write-Line ''

    Write-VolumeSection
    Write-Line ''

    Write-Line 'Servicing'
    foreach ($sess in @($true, $false)) {
        $label = if ($sess) { 'Current session' } else { 'Next session' }
        $cfg = @($servs | Where-Object { ([bool]$_.CurrentSession) -eq $sess })
        if ($cfg.Count -gt 0) {
            Write-Line ("  {0} : {1}" -f $label, (Format-Bool $cfg[0].ServicingEnabled))
        } else {
            Write-Line ("  {0} : (not available)" -f $label)
        }
    }
}

# ---------------------------------------------------------------------------
# filter
# ---------------------------------------------------------------------------

function Invoke-FilterCommand {
    param([string[]]$Rest)
    $sub = ''
    if ($Rest.Count -ge 1) { $sub = $Rest[0].ToLowerInvariant() }

    switch ($sub) {
        ''      { Show-FilterHelp; return }
        'help'  { Show-FilterHelp; return }
        '?'     { Show-FilterHelp; return }
        'enable' {
            Assert-Admin
            $f = Get-UwfFilter
            $wasCurrent = [bool]$f.CurrentEnabled
            if ([bool]$f.NextEnabled) {
                if ($wasCurrent) { Write-Line 'UWF is already enabled.' }
                else { Write-Line 'UWF is already set to be enabled after the next restart.' }
                return
            }
            $r = Invoke-UwfMethod -InputObject $f -Method 'Enable'
            Assert-UwfReturn $r 'UWF_Filter.Enable'
            $f2 = Get-UwfFilter
            if (-not [bool]$f2.NextEnabled) { Exit-Error 'UWF_Filter.Enable() returned success, but NextEnabled is still False.' 1 }
            if ($wasCurrent) { Write-Line 'Pending disable was cancelled. UWF remains enabled after the next restart.' }
            else { Write-Line 'UWF is now enabled for the next session. Restart the computer to apply.' }
            return
        }
        'disable' {
            Assert-Admin
            $f = Get-UwfFilter
            if (-not [bool]$f.NextEnabled) {
                if ([bool]$f.CurrentEnabled) { Write-Line 'UWF is already set to be disabled after the next restart.' }
                else { Write-Line 'UWF is already disabled.' }
                return
            }
            $r = Invoke-UwfMethod -InputObject $f -Method 'Disable'
            Assert-UwfReturn $r 'UWF_Filter.Disable'
            $f2 = Get-UwfFilter
            if ([bool]$f2.NextEnabled) { Exit-Error 'UWF_Filter.Disable() returned success, but NextEnabled is still True.' 1 }
            Write-Line 'UWF is now disabled for the next session. Restart the computer to apply.'
            return
        }
        'reset-settings' {
            Assert-Admin
            $f = Get-UwfFilter
            $r = Invoke-UwfMethod -InputObject $f -Method 'ResetSettings'
            Assert-UwfReturn $r 'UWF_Filter.ResetSettings'
            Write-Line 'UWF settings were reset to their original state. Restart the computer to apply.'
            return
        }
        'restart' {
            Assert-Admin
            $f = Get-UwfFilter
            $r = Invoke-UwfMethod -InputObject $f -Method 'RestartSystem'
            Assert-UwfReturn $r 'UWF_Filter.RestartSystem'
            Write-Line 'Restart requested.'
            return
        }
        'shutdown' {
            Assert-Admin
            $f = Get-UwfFilter
            $r = Invoke-UwfMethod -InputObject $f -Method 'ShutdownSystem'
            Assert-UwfReturn $r 'UWF_Filter.ShutdownSystem'
            Write-Line 'Shutdown requested.'
            return
        }
        default { Exit-Error ("Unknown filter command '{0}'. Run '{1} filter help'." -f $Rest[0], $script:ToolName) 2 }
    }
}

# ---------------------------------------------------------------------------
# volume
# ---------------------------------------------------------------------------

function Protect-OneVolume {
    param([string]$Drive)
    $v = Ensure-NextVolume -Drive $Drive
    if ([bool]$v.Protected) {
        Write-Line ("Volume {0} is already set to be protected after the next restart." -f $Drive)
        return
    }
    $r = Invoke-UwfMethod -InputObject $v -Method 'Protect'
    Assert-UwfReturn $r ("UWF_Volume.Protect ({0})" -f $Drive)
    $v2 = Find-VolumeEntry -Drive $Drive -CurrentSession $false
    if ($null -eq $v2 -or -not [bool]$v2.Protected) {
        Exit-Error ("UWF_Volume.Protect({0}) returned success, but the next-session entry is not Protected." -f $Drive) 1
    }
    Write-Line ("Volume {0} will be protected after the next restart (if UWF filtering is enabled)." -f $Drive)
}

function Get-AllFixedDrives {
    $result = @()
    try {
        $wvs = @(Get-CimInstance -ClassName Win32_Volume -ErrorAction Stop | Where-Object {
            $_.DriveLetter -and ($_.DriveType -eq 3) -and ($_.FileSystem -match '^(NTFS|ReFS|exFAT|FAT32|FAT)$')
        })
    } catch {
        Exit-Error ("Unable to enumerate volumes: {0}" -f $_.Exception.Message) 1
    }
    foreach ($wv in ($wvs | Sort-Object DriveLetter)) {
        $d = Normalize-Drive ([string]$wv.DriveLetter)
        if ($d) { $result += $d }
    }
    return $result
}

function Invoke-VolumeCommand {
    param([string[]]$Rest)
    $sub = ''
    if ($Rest.Count -ge 1) { $sub = $Rest[0].ToLowerInvariant() }

    switch ($sub) {
        ''      { Show-VolumeHelp; return }
        'help'  { Show-VolumeHelp; return }
        '?'     { Show-VolumeHelp; return }
        'get-config' {
            if ($Rest.Count -lt 2) { Exit-Error ("Usage: {0} volume get-config <volume>|all" -f $script:ToolName) 2 }
            $target = $Rest[1]
            if ($target -ine 'all') {
                $target = Normalize-Drive $target
                if (-not $target) { Exit-Error ("Invalid volume '{0}'. Specify a drive letter (for example C:) or 'all'." -f $Rest[1]) 2 }
            }
            Write-VolumeSection -DriveFilter $target
            return
        }
        'protect' {
            Assert-Admin
            if ($Rest.Count -lt 2) { Exit-Error ("Usage: {0} volume protect <volume>|all" -f $script:ToolName) 2 }
            $target = $Rest[1]
            if ($target -ieq 'all') {
                $drives = @(Get-AllFixedDrives)
                if ($drives.Count -eq 0) { Exit-Error 'No protectable fixed volumes were found.' 1 }
                foreach ($d in $drives) { Protect-OneVolume -Drive $d }
            } else {
                $drive = Normalize-Drive $target
                if (-not $drive) { Exit-Error ("Invalid volume '{0}'. Specify a drive letter (for example C:) or 'all'." -f $target) 2 }
                Protect-OneVolume -Drive $drive
            }
            return
        }
        'unprotect' {
            Assert-Admin
            if ($Rest.Count -lt 2) { Exit-Error ("Usage: {0} volume unprotect <volume>" -f $script:ToolName) 2 }
            $drive = Normalize-Drive $Rest[1]
            if (-not $drive) { Exit-Error ("Invalid volume '{0}'. Specify a drive letter (for example C:)." -f $Rest[1]) 2 }
            $v = Find-VolumeEntry -Drive $drive -CurrentSession $false
            if ($null -eq $v) { Exit-Error ("No next-session UWF_Volume entry was found for {0}." -f $drive) 1 }
            if (-not [bool]$v.Protected) {
                Write-Line ("Volume {0} is already set to be unprotected after the next restart." -f $drive)
                return
            }
            $r = Invoke-UwfMethod -InputObject $v -Method 'Unprotect'
            Assert-UwfReturn $r ("UWF_Volume.Unprotect ({0})" -f $drive)
            $v2 = Find-VolumeEntry -Drive $drive -CurrentSession $false
            if ($null -eq $v2 -or [bool]$v2.Protected) {
                Exit-Error ("UWF_Volume.Unprotect({0}) returned success, but the next-session entry is still Protected." -f $drive) 1
            }
            Write-Line ("Volume {0} will be unprotected after the next restart." -f $drive)
            return
        }
        default { Exit-Error ("Unknown volume command '{0}'. Run '{1} volume help'." -f $Rest[0], $script:ToolName) 2 }
    }
}

# ---------------------------------------------------------------------------
# file exclusions / commit
# ---------------------------------------------------------------------------

function Split-VolumePath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { Exit-Error 'A file path is required.' 2 }
    $p = $Path.Trim().Trim('"')
    if ($p -match '^([A-Za-z]):(.*)$') {
        $drive = $Matches[1].ToUpperInvariant() + ':'
        $rel = $Matches[2]
        if ([string]::IsNullOrEmpty($rel)) { $rel = '\' }
        if (-not $rel.StartsWith('\')) { $rel = '\' + $rel }
        return @{ Drive = $drive; Relative = $rel }
    }
    Exit-Error ("File path must include a drive letter (for example C:\folder\file.txt): {0}" -f $Path) 2
}

function Get-ExclusionItems {
    param($Result, [string]$PropertyName)
    if ($null -eq $Result) { return @() }
    $items = $null
    if ($Result.PSObject.Properties.Name -contains $PropertyName) { $items = $Result.$PropertyName }
    if ($null -eq $items) { return @() }
    return @($items)
}

function Show-FileExclusions {
    param([string]$Target)
    $vols = @(Get-UwfVolumes)
    foreach ($sess in @($true, $false)) {
        $label = if ($sess) { 'Current session' } else { 'Next session' }
        $list = @($vols | Where-Object { ([bool]$_.CurrentSession) -eq $sess })
        if ($Target -ine 'all') {
            $list = @($list | Where-Object { (Normalize-Drive ([string]$_.DriveLetter)) -ieq $Target })
        }
        Write-Line ("File exclusions ({0}):" -f $label)
        if ($list.Count -eq 0) { Write-Line '  (none)'; continue }
        $any = $false
        foreach ($v in ($list | Sort-Object DriveLetter)) {
            $r = Invoke-UwfMethod -InputObject $v -Method 'GetExclusions'
            Assert-UwfReturn $r ("UWF_Volume.GetExclusions ({0})" -f $v.DriveLetter)
            $items = @(Get-ExclusionItems -Result $r -PropertyName 'ExcludedFiles')
            foreach ($it in $items) {
                $name = ''
                if ($it -is [string]) { $name = $it } elseif ($it.PSObject.Properties.Name -contains 'FileName') { $name = [string]$it.FileName } else { $name = [string]$it }
                if ($name) { Write-Line ("  {0}{1}" -f [string]$v.DriveLetter, $name); $any = $true }
            }
        }
        if (-not $any) { Write-Line '  (none)' }
    }
}

function Invoke-FileCommand {
    param([string[]]$Rest)
    $sub = ''
    if ($Rest.Count -ge 1) { $sub = $Rest[0].ToLowerInvariant() }

    switch ($sub) {
        ''      { Write-Line ("Usage: {0} file get-exclusions <volume>|all | add-exclusion <file> | remove-exclusion <file> | commit <file> | commit-delete <file>" -f $script:ToolName); return }
        'help'  { Write-Line ("Usage: {0} file get-exclusions <volume>|all | add-exclusion <file> | remove-exclusion <file> | commit <file> | commit-delete <file>" -f $script:ToolName); return }
        '?'     { Write-Line ("Usage: {0} file get-exclusions <volume>|all | add-exclusion <file> | remove-exclusion <file> | commit <file> | commit-delete <file>" -f $script:ToolName); return }
        'get-exclusions' {
            if ($Rest.Count -lt 2) { Exit-Error ("Usage: {0} file get-exclusions <volume>|all" -f $script:ToolName) 2 }
            $target = $Rest[1]
            if ($target -ine 'all') {
                $target = Normalize-Drive $target
                if (-not $target) { Exit-Error ("Invalid volume '{0}'. Specify a drive letter (for example C:) or 'all'." -f $Rest[1]) 2 }
            }
            Show-FileExclusions -Target $target
            return
        }
        'add-exclusion' {
            Assert-Admin
            if ($Rest.Count -lt 2) { Exit-Error ("Usage: {0} file add-exclusion <file>" -f $script:ToolName) 2 }
            $p = Split-VolumePath $Rest[1]
            $v = Ensure-NextVolume -Drive $p.Drive
            $r = Invoke-UwfMethod -InputObject $v -Method 'AddExclusion' -Arguments @{ FileName = $p.Relative }
            Assert-UwfReturn $r ("UWF_Volume.AddExclusion ({0}{1})" -f $p.Drive, $p.Relative)
            Write-Line ("Added file exclusion {0}{1} (takes effect after the next restart)." -f $p.Drive, $p.Relative)
            return
        }
        'remove-exclusion' {
            Assert-Admin
            if ($Rest.Count -lt 2) { Exit-Error ("Usage: {0} file remove-exclusion <file>" -f $script:ToolName) 2 }
            $p = Split-VolumePath $Rest[1]
            $v = Ensure-NextVolume -Drive $p.Drive
            $r = Invoke-UwfMethod -InputObject $v -Method 'RemoveExclusion' -Arguments @{ FileName = $p.Relative }
            Assert-UwfReturn $r ("UWF_Volume.RemoveExclusion ({0}{1})" -f $p.Drive, $p.Relative)
            Write-Line ("Removed file exclusion {0}{1} (takes effect after the next restart)." -f $p.Drive, $p.Relative)
            return
        }
        'commit' {
            Assert-Admin
            if ($Rest.Count -lt 2) { Exit-Error ("Usage: {0} file commit <file>" -f $script:ToolName) 2 }
            $p = Split-VolumePath $Rest[1]
            $v = Find-VolumeEntry -Drive $p.Drive -CurrentSession $true
            if ($null -eq $v) { $v = Find-VolumeEntry -Drive $p.Drive -CurrentSession $false }
            if ($null -eq $v) { Exit-Error ("No UWF_Volume entry was found for {0}." -f $p.Drive) 1 }
            $r = Invoke-UwfMethod -InputObject $v -Method 'CommitFile' -Arguments @{ FileName = $p.Relative }
            Assert-UwfReturn $r ("UWF_Volume.CommitFile ({0}{1})" -f $p.Drive, $p.Relative)
            Write-Line ("Committed {0}{1} to the physical volume." -f $p.Drive, $p.Relative)
            return
        }
        'commit-delete' {
            Assert-Admin
            if ($Rest.Count -lt 2) { Exit-Error ("Usage: {0} file commit-delete <file>" -f $script:ToolName) 2 }
            $p = Split-VolumePath $Rest[1]
            $v = Find-VolumeEntry -Drive $p.Drive -CurrentSession $true
            if ($null -eq $v) { $v = Find-VolumeEntry -Drive $p.Drive -CurrentSession $false }
            if ($null -eq $v) { Exit-Error ("No UWF_Volume entry was found for {0}." -f $p.Drive) 1 }
            $r = Invoke-UwfMethod -InputObject $v -Method 'CommitFileDeletion' -Arguments @{ FileName = $p.Relative }
            Assert-UwfReturn $r ("UWF_Volume.CommitFileDeletion ({0}{1})" -f $p.Drive, $p.Relative)
            Write-Line ("Committed deletion of {0}{1} to the physical volume." -f $p.Drive, $p.Relative)
            return
        }
        default { Exit-Error ("Unknown file command '{0}'. Run '{1} file help'." -f $Rest[0], $script:ToolName) 2 }
    }
}

# ---------------------------------------------------------------------------
# registry
# ---------------------------------------------------------------------------

function Normalize-RegistryKey {
    param([string]$Key)
    if ([string]::IsNullOrWhiteSpace($Key)) { Exit-Error 'A registry key is required.' 2 }
    $k = $Key.Trim().Trim('"')
    if ($k -match '^(?i)HKLM\\(.*)$') { return 'HKEY_LOCAL_MACHINE\' + $Matches[1] }
    if ($k -match '^(?i)HKU\\(.*)$') { Exit-Error 'Only keys under HKEY_LOCAL_MACHINE can be excluded by UWF.' 2 }
    if ($k -notmatch '^(?i)HKEY_LOCAL_MACHINE\\.+') { Exit-Error ("Registry key must be a full path under HKEY_LOCAL_MACHINE (for example HKLM\SOFTWARE\MyApp): {0}" -f $Key) 2 }
    return $k
}

function Show-RegistryExclusionsSection {
    $cfg = @(Get-SessionInstances -ClassName 'UWF_RegistryFilter' -CurrentSession $true)
    if ($cfg.Count -eq 0) { Exit-Error 'Unable to read UWF_RegistryFilter.' 1 }
    $sessions = @(
        @{ Label = 'Current session'; Obj = $cfg[0] },
        @{ Label = 'Next session';    Obj = (Get-NextSessionInstance -ClassName 'UWF_RegistryFilter') }
    )
    foreach ($s in $sessions) {
        Write-Line ("Registry exclusions ({0}):" -f $s.Label)
        $r = Invoke-UwfMethod -InputObject $s.Obj -Method 'GetExclusions'
        Assert-UwfReturn $r 'UWF_RegistryFilter.GetExclusions'
        $items = @(Get-ExclusionItems -Result $r -PropertyName 'ExcludedKeys')
        if ($items.Count -eq 0) { Write-Line '  (none)'; continue }
        foreach ($it in $items) {
            $name = ''
            if ($it -is [string]) { $name = $it } elseif ($it.PSObject.Properties.Name -contains 'RegistryKey') { $name = [string]$it.RegistryKey } else { $name = [string]$it }
            if ($name) { Write-Line ("  {0}" -f $name) }
        }
    }
}

function Invoke-RegistryCommand {
    param([string[]]$Rest)
    $sub = ''
    if ($Rest.Count -ge 1) { $sub = $Rest[0].ToLowerInvariant() }

    switch ($sub) {
        ''     { Write-Line ("Usage: {0} registry get-exclusions | add-exclusion <key> | remove-exclusion <key> | commit <key> [<value>] | commit-delete <key> [<value>]" -f $script:ToolName); return }
        'help' { Write-Line ("Usage: {0} registry get-exclusions | add-exclusion <key> | remove-exclusion <key> | commit <key> [<value>] | commit-delete <key> [<value>]" -f $script:ToolName); return }
        '?'    { Write-Line ("Usage: {0} registry get-exclusions | add-exclusion <key> | remove-exclusion <key> | commit <key> [<value>] | commit-delete <key> [<value>]" -f $script:ToolName); return }
        'get-exclusions' {
            Show-RegistryExclusionsSection
            return
        }
        'add-exclusion' {
            Assert-Admin
            if ($Rest.Count -lt 2) { Exit-Error ("Usage: {0} registry add-exclusion <key>" -f $script:ToolName) 2 }
            $key = Normalize-RegistryKey $Rest[1]
            $obj = Get-NextSessionInstance -ClassName 'UWF_RegistryFilter'
            $r = Invoke-UwfMethod -InputObject $obj -Method 'AddExclusion' -Arguments @{ RegistryKey = $key }
            Assert-UwfReturn $r ("UWF_RegistryFilter.AddExclusion ({0})" -f $key)
            Write-Line ("Added registry exclusion {0} (takes effect after the next restart)." -f $key)
            return
        }
        'remove-exclusion' {
            Assert-Admin
            if ($Rest.Count -lt 2) { Exit-Error ("Usage: {0} registry remove-exclusion <key>" -f $script:ToolName) 2 }
            $key = Normalize-RegistryKey $Rest[1]
            $obj = Get-NextSessionInstance -ClassName 'UWF_RegistryFilter'
            $r = Invoke-UwfMethod -InputObject $obj -Method 'RemoveExclusion' -Arguments @{ RegistryKey = $key }
            Assert-UwfReturn $r ("UWF_RegistryFilter.RemoveExclusion ({0})" -f $key)
            Write-Line ("Removed registry exclusion {0} (takes effect after the next restart)." -f $key)
            return
        }
        'commit' {
            Assert-Admin
            if ($Rest.Count -lt 2) { Exit-Error ("Usage: {0} registry commit <key> [<value>]" -f $script:ToolName) 2 }
            $key = Normalize-RegistryKey $Rest[1]
            $val = ''
            if ($Rest.Count -ge 3) { $val = $Rest[2] }
            $obj = Get-SessionInstances -ClassName 'UWF_RegistryFilter' -CurrentSession $true
            if (@($obj).Count -eq 0) { Exit-Error 'Unable to read UWF_RegistryFilter.' 1 }
            $r = Invoke-UwfMethod -InputObject (@($obj)[0]) -Method 'CommitRegistry' -Arguments @{ RegistryKey = $key; ValueName = $val }
            Assert-UwfReturn $r ("UWF_RegistryFilter.CommitRegistry ({0})" -f $key)
            Write-Line ("Committed registry key {0} to the physical registry." -f $key)
            return
        }
        'commit-delete' {
            Assert-Admin
            if ($Rest.Count -lt 2) { Exit-Error ("Usage: {0} registry commit-delete <key> [<value>]" -f $script:ToolName) 2 }
            $key = Normalize-RegistryKey $Rest[1]
            $val = ''
            if ($Rest.Count -ge 3) { $val = $Rest[2] }
            $obj = Get-SessionInstances -ClassName 'UWF_RegistryFilter' -CurrentSession $true
            if (@($obj).Count -eq 0) { Exit-Error 'Unable to read UWF_RegistryFilter.' 1 }
            $r = Invoke-UwfMethod -InputObject (@($obj)[0]) -Method 'CommitRegistryDeletion' -Arguments @{ RegistryKey = $key; ValueName = $val }
            Assert-UwfReturn $r ("UWF_RegistryFilter.CommitRegistryDeletion ({0})" -f $key)
            Write-Line ("Committed deletion of registry key {0} to the physical registry." -f $key)
            return
        }
        default { Exit-Error ("Unknown registry command '{0}'. Run '{1} registry help'." -f $Rest[0], $script:ToolName) 2 }
    }
}

# ---------------------------------------------------------------------------
# overlay
# ---------------------------------------------------------------------------

function Show-OverlayConfig {
    $ocs = @()
    try { $ocs = @(Get-CimInstance -Namespace $script:Ns -ClassName UWF_OverlayConfig -ErrorAction Stop) } catch { Exit-CimError $_ 'Unable to read UWF_OverlayConfig' }
    $ov = $null
    try { $ov = Get-CimInstance -Namespace $script:Ns -ClassName UWF_Overlay -ErrorAction Stop } catch { }
    Write-Line 'Overlay configuration'
    foreach ($sess in @($true, $false)) {
        $label = if ($sess) { 'Current session' } else { 'Next session' }
        $cfg = @($ocs | Where-Object { ([bool]$_.CurrentSession) -eq $sess })
        if ($cfg.Count -gt 0) {
            $c = $cfg[0]
            Write-Line ("  {0} : type={1}, maximum size={2} MB" -f $label, (Get-OverlayTypeName $c.Type), $c.MaximumSize)
        } else {
            Write-Line ("  {0} : (not available)" -f $label)
        }
    }
    if ($ov) {
        Write-Line ''
        Write-Line 'Overlay status'
        Write-Line ("  Consumption        : {0} MB" -f $ov.OverlayConsumption)
        Write-Line ("  Available space    : {0} MB" -f $ov.AvailableSpace)
        Write-Line ("  Warning threshold  : {0} MB" -f $ov.WarningOverlayThreshold)
        Write-Line ("  Critical threshold : {0} MB" -f $ov.CriticalOverlayThreshold)
    }
}

function Parse-NonNegativeInt {
    param([string]$Text, [string]$Name)
    $n = 0
    if (-not [int]::TryParse($Text, [ref]$n) -or $n -lt 0) { Exit-Error ("{0} must be a non-negative integer: {1}" -f $Name, $Text) 2 }
    return $n
}

function Invoke-OverlayCommand {
    param([string[]]$Rest)
    $sub = ''
    if ($Rest.Count -ge 1) { $sub = $Rest[0].ToLowerInvariant() }

    switch ($sub) {
        ''      { Write-Line ("Usage: {0} overlay get-config | get-available-space | get-consumption | set-size <MB> | set-type RAM|DISK | set-warning-threshold <MB> | set-critical-threshold <MB>" -f $script:ToolName); return }
        'help'  { Write-Line ("Usage: {0} overlay get-config | get-available-space | get-consumption | set-size <MB> | set-type RAM|DISK | set-warning-threshold <MB> | set-critical-threshold <MB>" -f $script:ToolName); return }
        '?'     { Write-Line ("Usage: {0} overlay get-config | get-available-space | get-consumption | set-size <MB> | set-type RAM|DISK | set-warning-threshold <MB> | set-critical-threshold <MB>" -f $script:ToolName); return }
        'get-config' {
            Show-OverlayConfig
            return
        }
        'get-available-space' {
            $ov = Get-CimInstance -Namespace $script:Ns -ClassName UWF_Overlay -ErrorAction Stop
            Write-Line ("Available overlay space: {0} MB" -f $ov.AvailableSpace)
            return
        }
        'get-consumption' {
            $ov = Get-CimInstance -Namespace $script:Ns -ClassName UWF_Overlay -ErrorAction Stop
            Write-Line ("Overlay consumption: {0} MB" -f $ov.OverlayConsumption)
            return
        }
        'set-size' {
            Assert-Admin
            if ($Rest.Count -lt 2) { Exit-Error ("Usage: {0} overlay set-size <MB>" -f $script:ToolName) 2 }
            $size = Parse-NonNegativeInt $Rest[1] 'Overlay size'
            $f = Get-UwfFilter
            if ([bool]$f.CurrentEnabled) { Exit-Error 'UWF must be disabled in the current session before the overlay size can be changed (run "filter disable" and restart).' 1 }
            $next = Get-NextSessionInstance -ClassName 'UWF_OverlayConfig'
            $r = Invoke-UwfMethod -InputObject $next -Method 'SetMaximumSize' -Arguments @{ size = [uint32]$size }
            Assert-UwfReturn $r ("UWF_OverlayConfig.SetMaximumSize({0})" -f $size)
            $next2 = Get-NextSessionInstance -ClassName 'UWF_OverlayConfig'
            if ([int]$next2.MaximumSize -ne $size) { Exit-Error ("SetMaximumSize({0}) returned success, but the next-session value is {1}." -f $size, $next2.MaximumSize) 1 }
            Write-Line ("Overlay maximum size set to {0} MB for the next session." -f $size)
            return
        }
        'set-type' {
            Assert-Admin
            if ($Rest.Count -lt 2) { Exit-Error ("Usage: {0} overlay set-type RAM|DISK" -f $script:ToolName) 2 }
            $t = $null
            switch ($Rest[1].ToLowerInvariant()) {
                'ram'  { $t = 0 }
                'disk' { $t = 1 }
                default { Exit-Error ("Overlay type must be RAM or DISK: {0}" -f $Rest[1]) 2 }
            }
            $f = Get-UwfFilter
            if ([bool]$f.CurrentEnabled) { Exit-Error 'UWF must be disabled in the current session before the overlay type can be changed (run "filter disable" and restart).' 1 }
            $next = Get-NextSessionInstance -ClassName 'UWF_OverlayConfig'
            $r = Invoke-UwfMethod -InputObject $next -Method 'SetType' -Arguments @{ type = [uint32]$t }
            Assert-UwfReturn $r ("UWF_OverlayConfig.SetType({0})" -f $t)
            $next2 = Get-NextSessionInstance -ClassName 'UWF_OverlayConfig'
            if ([int]$next2.Type -ne $t) { Exit-Error ("SetType({0}) returned success, but the next-session value is {1}." -f $t, $next2.Type) 1 }
            Write-Line ("Overlay type set to {0} for the next session." -f (Get-OverlayTypeName $t))
            return
        }
        'set-warning-threshold' {
            Assert-Admin
            if ($Rest.Count -lt 2) { Exit-Error ("Usage: {0} overlay set-warning-threshold <MB>" -f $script:ToolName) 2 }
            $size = Parse-NonNegativeInt $Rest[1] 'Warning threshold'
            $ov = Get-CimInstance -Namespace $script:Ns -ClassName UWF_Overlay -ErrorAction Stop
            $r = Invoke-UwfMethod -InputObject $ov -Method 'SetWarningThreshold' -Arguments @{ size = [uint32]$size }
            Assert-UwfReturn $r ("UWF_Overlay.SetWarningThreshold({0})" -f $size)
            Write-Line ("Overlay warning threshold set to {0} MB for the current session." -f $size)
            return
        }
        'set-critical-threshold' {
            Assert-Admin
            if ($Rest.Count -lt 2) { Exit-Error ("Usage: {0} overlay set-critical-threshold <MB>" -f $script:ToolName) 2 }
            $size = Parse-NonNegativeInt $Rest[1] 'Critical threshold'
            $ov = Get-CimInstance -Namespace $script:Ns -ClassName UWF_Overlay -ErrorAction Stop
            $r = Invoke-UwfMethod -InputObject $ov -Method 'SetCriticalThreshold' -Arguments @{ size = [uint32]$size }
            Assert-UwfReturn $r ("UWF_Overlay.SetCriticalThreshold({0})" -f $size)
            Write-Line ("Overlay critical threshold set to {0} MB for the current session." -f $size)
            return
        }
        default { Exit-Error ("Unknown overlay command '{0}'. Run '{1} overlay help'." -f $Rest[0], $script:ToolName) 2 }
    }
}

# ---------------------------------------------------------------------------
# servicing
# ---------------------------------------------------------------------------

function Show-ServicingConfig {
    $list = @()
    try { $list = @(Get-CimInstance -Namespace $script:Ns -ClassName UWF_Servicing -ErrorAction Stop) } catch { Exit-CimError $_ 'Unable to read UWF_Servicing' }
    Write-Line 'Servicing configuration'
    foreach ($sess in @($true, $false)) {
        $label = if ($sess) { 'Current session' } else { 'Next session' }
        $cfg = @($list | Where-Object { ([bool]$_.CurrentSession) -eq $sess })
        if ($cfg.Count -gt 0) { Write-Line ("  {0} : {1}" -f $label, (Format-Bool $cfg[0].ServicingEnabled)) }
        else { Write-Line ("  {0} : (not available)" -f $label) }
    }
}

function Invoke-ServicingCommand {
    param([string[]]$Rest)
    $sub = ''
    if ($Rest.Count -ge 1) { $sub = $Rest[0].ToLowerInvariant() }

    switch ($sub) {
        ''     { Write-Line ("Usage: {0} servicing enable | disable | update-windows | get-config" -f $script:ToolName); return }
        'help' { Write-Line ("Usage: {0} servicing enable | disable | update-windows | get-config" -f $script:ToolName); return }
        '?'    { Write-Line ("Usage: {0} servicing enable | disable | update-windows | get-config" -f $script:ToolName); return }
        'get-config' {
            Show-ServicingConfig
            return
        }
        'enable' {
            Assert-Admin
            $next = Get-NextSessionInstance -ClassName 'UWF_Servicing'
            $r = Invoke-UwfMethod -InputObject $next -Method 'Enable'
            Assert-UwfReturn $r 'UWF_Servicing.Enable'
            Write-Line 'Servicing mode is enabled for the next session. Restart the computer to enter servicing mode.'
            return
        }
        'disable' {
            Assert-Admin
            $next = Get-NextSessionInstance -ClassName 'UWF_Servicing'
            $r = Invoke-UwfMethod -InputObject $next -Method 'Disable'
            Assert-UwfReturn $r 'UWF_Servicing.Disable'
            Write-Line 'Servicing mode is disabled for the next session. Restart the computer to leave servicing mode.'
            return
        }
        'update-windows' {
            Assert-Admin
            $cur = @(Get-SessionInstances -ClassName 'UWF_Servicing' -CurrentSession $true)
            if ($cur.Count -eq 0) { Exit-Error 'Unable to read UWF_Servicing.' 1 }
            $r = Invoke-UwfMethod -InputObject $cur[0] -Method 'UpdateWindows'
            Assert-UwfReturn $r 'UWF_Servicing.UpdateWindows'
            $status = $null
            if ($r.PSObject.Properties.Name -contains 'UpdateStatus') { $status = $r.UpdateStatus }
            Write-Line ("UpdateWindows completed (UpdateStatus={0})." -f $status)
            return
        }
        default { Exit-Error ("Unknown servicing command '{0}'. Run '{1} servicing help'." -f $Rest[0], $script:ToolName) 2 }
    }
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

if ($null -eq $CommandArgs -or $CommandArgs.Count -eq 0) {
    Show-Help
    exit 0
}

$c0 = $CommandArgs[0].ToLowerInvariant()
$rest = @()
if ($CommandArgs.Count -gt 1) { $rest = @($CommandArgs[1..($CommandArgs.Count - 1)]) }

switch ($c0) {
    'help'       { Show-Help; exit 0 }
    '?'          { Show-Help; exit 0 }
    '-h'         { Show-Help; exit 0 }
    '--help'     { Show-Help; exit 0 }
    'version'    { Write-Line ("{0} {1} (WMI-based Unified Write Filter manager, namespace {2})" -f $script:ToolName, $script:ToolVer, $script:Ns); exit 0 }
    'get-config' { Show-GetConfig; exit 0 }
    'filter'     { Invoke-FilterCommand -Rest $rest; exit 0 }
    'volume'     { Invoke-VolumeCommand -Rest $rest; exit 0 }
    'file'       { Invoke-FileCommand -Rest $rest; exit 0 }
    'registry'   { Invoke-RegistryCommand -Rest $rest; exit 0 }
    'overlay'    { Invoke-OverlayCommand -Rest $rest; exit 0 }
    'servicing'  { Invoke-ServicingCommand -Rest $rest; exit 0 }
    default      { Exit-Error ("Unknown command '{0}'. Run '{1} help' for usage." -f $CommandArgs[0], $script:ToolName) 2 }
}
