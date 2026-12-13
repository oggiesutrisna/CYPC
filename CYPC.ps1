#Requires -RunAsAdministrator
<#
.SYNOPSIS
    CYPC - safety-first Windows cleanup script.

.DESCRIPTION
    Cleans temporary files, GPU shader caches, browser caches, the Delivery
    Optimization cache, Windows activity history, the DNS cache and the
    Recycle Bin. Never follows junctions, symbolic links or mount points.
    See README.md for what is and is not cleaned.

.PARAMETER Force
    Skips the two privacy confirmations (activity history and Recycle Bin).
    -WhatIf always takes precedence. -Force never follows links and never
    overrides file locks.

.EXAMPLE
    .\CYPC.ps1 -WhatIf
    Shows what would be removed without changing anything.
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [switch]$Force
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Results and metrics
# ---------------------------------------------------------------------------

function New-Metrics {
    [ordered]@{
        FilesTargeted          = 0
        FilesDeleted           = 0
        FilesLocked            = 0
        FilesAccessDenied      = 0
        FilesOtherError        = 0
        FilesGone              = 0
        LinksTargeted          = 0
        LinksRemoved           = 0
        LinksFailed            = 0
        DirsRemoved            = 0
        DirsRemoveFailed       = 0
        DirsUnreadable         = 0
        AttributeRestoreFailed = 0
        WouldDelete            = 0
        ItemsDeclined          = 0
        RegistryValuesRemoved  = 0
        RegistryValuesFailed   = 0
        RecycleBinItemsRemoved = 0
    }
}

# Status: Success | Partial | Skipped | Declined | Failed | WhatIf
function New-Result {
    param(
        [string]$Name,
        [string]$Status,
        [string]$Reason = '',
        $Metrics = $null,
        $Details = $null
    )
    if ($null -eq $Metrics) { $Metrics = New-Metrics }
    $list = New-Object System.Collections.Generic.List[string]
    if ($null -ne $Details) { foreach ($d in $Details) { $list.Add([string]$d) } }
    [pscustomobject]@{
        Name    = $Name
        Status  = $Status
        Reason  = $Reason
        Metrics = $Metrics
        Details = $list
    }
}

function Get-ProblemCount {
    param($Metrics)
    $Metrics.FilesLocked + $Metrics.FilesAccessDenied + $Metrics.FilesOtherError +
    $Metrics.LinksFailed + $Metrics.DirsRemoveFailed + $Metrics.DirsUnreadable +
    $Metrics.AttributeRestoreFailed + $Metrics.ItemsDeclined + $Metrics.RegistryValuesFailed
}

function Get-ShouldProcessParams {
    param($BoundParameters, $WhatIfPref, $ConfirmPref)
    $h = @{
        WhatIf = $(if ($BoundParameters -and $BoundParameters.ContainsKey('WhatIf')) { [bool]$BoundParameters['WhatIf'] } else { [bool]$WhatIfPref })
    }
    if ($BoundParameters -and $BoundParameters.ContainsKey('Confirm')) {
        $h['Confirm'] = [bool]$BoundParameters['Confirm']
    }
    elseif (@('Low', 'Medium') -contains [string]$ConfirmPref) {
        $h['Confirm'] = $true
    }
    $h
}

function Resolve-ItemStatus {
    param($Metrics, [bool]$DryRun)
    if ($DryRun) { return 'WhatIf' }
    if ((Get-ProblemCount $Metrics) -gt 0) { return 'Partial' }
    'Success'
}

# Combines several sub-results (e.g. one per cache folder) into one line.
function Merge-Results {
    param([string]$Name, [object[]]$Results)
    $m = New-Metrics
    $details = New-Object System.Collections.Generic.List[string]
    $reasons = New-Object System.Collections.Generic.List[string]
    foreach ($r in $Results) {
        foreach ($k in @($m.Keys)) { $m[$k] += $r.Metrics[$k] }
        foreach ($d in $r.Details) { $details.Add($d) }
        if ($r.Reason -and $r.Status -ne 'Skipped') { $reasons.Add($r.Reason) }
    }
    $statuses = @($Results | ForEach-Object { $_.Status })
    if ($statuses -contains 'Failed')       { $status = 'Failed' }
    elseif ($statuses -contains 'Partial')  { $status = 'Partial' }
    elseif ($statuses -contains 'WhatIf')   { $status = 'WhatIf' }
    elseif ($statuses -contains 'Success')  { $status = 'Success' }
    elseif ($statuses -contains 'Declined') { $status = 'Declined' }
    else {
        $status = 'Skipped'
        $reasons.Clear()
        if ($Results.Count -gt 0) { $reasons.Add($Results[0].Reason) } else { $reasons.Add('NotFound') }
    }
    New-Result -Name $Name -Status $status -Reason (($reasons | Select-Object -Unique) -join '; ') -Metrics $m -Details $details
}

# ---------------------------------------------------------------------------
# Path validation
# ---------------------------------------------------------------------------

function ConvertTo-CanonicalPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'Path is empty.' }
    if ($Path.StartsWith('\\') -or $Path.StartsWith('//') -or $Path.StartsWith('\/') -or $Path.StartsWith('/\')) {
        throw "UNC and device paths are not allowed: $Path"
    }
    if ($Path -notmatch '^[A-Za-z]:[\\/]') { throw "Path must be absolute and start with a drive letter: $Path" }
    if ($Path.IndexOfAny([char[]]'*?"<>|') -ge 0 -or $Path.IndexOf(':', 2) -ge 0) {
        throw "Path contains wildcard or stream characters: $Path"
    }
    $full = [IO.Path]::GetFullPath($Path)
    $root = [IO.Path]::GetPathRoot($full)
    if ($full.Length -gt $root.Length) { $full = $full.TrimEnd([char[]]'\/') }
    $full
}

# True when $Path equals $Parent or is located inside it.
function Test-PathWithin {
    param([string]$Path, [string]$Parent)
    $c = ConvertTo-CanonicalPath $Path
    $p = ConvertTo-CanonicalPath $Parent
    if ([string]::Equals($c, $p, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    if (-not $p.EndsWith('\')) { $p = $p + '\' }
    $c.StartsWith($p, [StringComparison]::OrdinalIgnoreCase)
}

function Get-ProtectedPaths {
    $list = @(
        $(if ($env:SystemDrive) { ($env:SystemDrive + '\') }),
        $env:windir,
        $(if ($env:windir) { Join-Path $env:windir 'System32' }),
        $(if ($env:SystemDrive) { ($env:SystemDrive + '\Users') }),
        $env:USERPROFILE,
        $env:APPDATA,
        $env:LOCALAPPDATA,
        $env:ProgramData,
        $env:ProgramFiles,
        ${env:ProgramFiles(x86)}
    )
    @($list | Where-Object { $_ })
}

function Test-IsReparsePoint {
    param([IO.FileSystemInfo]$Item)
    [bool]($Item.Attributes -band [IO.FileAttributes]::ReparsePoint)
}

# Decides whether a directory may be used as a cleanup root. No side effects.
function Test-SafeCleanupRoot {
    param([string]$Path, [string[]]$ProtectedPaths = (Get-ProtectedPaths))
    $out = [pscustomobject]@{ Ok = $false; Exists = $false; Reason = ''; Path = $Path }
    try { $p = ConvertTo-CanonicalPath $Path } catch { $out.Reason = $_.Exception.Message; return $out }
    $out.Path = $p

    $di = New-Object IO.DirectoryInfo $p
    if (-not $di.Exists) {
        if ([IO.File]::Exists($p)) { $out.Reason = 'Path is a file, not a folder'; return $out }
        $out.Reason = 'NotFound'
        return $out
    }
    $out.Exists = $true

    $driveRoot = [IO.Path]::GetPathRoot($p)
    $drive = New-Object IO.DriveInfo $driveRoot
    if ($drive.DriveType -ne [IO.DriveType]::Fixed) { $out.Reason = "Drive $driveRoot is not a fixed local drive"; return $out }
    if ([string]::Equals($p, $driveRoot, [StringComparison]::OrdinalIgnoreCase)) { $out.Reason = 'Path is a drive root'; return $out }

    if (Test-IsReparsePoint $di) { $out.Reason = 'Path is a junction, symbolic link or mount point'; return $out }
    $cur = $di.Parent
    while ($null -ne $cur) {
        if (Test-IsReparsePoint $cur) { $out.Reason = "Parent folder is a link: $($cur.FullName)"; return $out }
        $cur = $cur.Parent
    }

    foreach ($q in $ProtectedPaths) {
        try { $qc = ConvertTo-CanonicalPath $q } catch { continue }
        if (Test-PathWithin -Path $qc -Parent $p) { $out.Reason = "Path is or contains a protected location: $qc"; return $out }
    }

    $out.Ok = $true
    $out
}

# User TEMP must be ...\Temp or ...\Temp\<number> (RDP sessions).
function Test-TempPathShape {
    param([string]$Path)
    try { $p = ConvertTo-CanonicalPath $Path } catch { return $false }
    $leaf = Split-Path -Path $p -Leaf
    if ($leaf -ieq 'Temp') { return $true }
    $parent = Split-Path -Path $p -Parent
    if ($leaf -match '^\d+$' -and $parent -and ((Split-Path -Path $parent -Leaf) -ieq 'Temp')) { return $true }
    $false
}

# ---------------------------------------------------------------------------
# Safe tree cleanup
# ---------------------------------------------------------------------------

function Get-InnerException {
    param([Exception]$Exception)
    $ex = $Exception
    while (($ex -is [System.Management.Automation.MethodInvocationException] -or
            $ex -is [System.Management.Automation.RuntimeException]) -and $null -ne $ex.InnerException) {
        $ex = $ex.InnerException
    }
    $ex
}

# Returns Gone | Locked | AccessDenied | Other
function Get-FileErrorKind {
    param([Exception]$Exception)
    $ex = Get-InnerException $Exception
    if ($ex -is [IO.FileNotFoundException] -or $ex -is [IO.DirectoryNotFoundException]) { return 'Gone' }
    if ($ex -is [UnauthorizedAccessException]) { return 'AccessDenied' }
    if ($ex -is [IO.IOException]) {
        # 0x80070020 ERROR_SHARING_VIOLATION, 0x80070021 ERROR_LOCK_VIOLATION
        if ($ex.HResult -eq -2147024864 -or $ex.HResult -eq -2147024863) { return 'Locked' }
    }
    'Other'
}

function Add-Detail {
    param($List, [string]$Text)
    if ($List.Count -lt 200) { $List.Add($Text) }
}

# Inspects the entry itself via Win32 GetFileAttributesExW (does not follow reparse points).
function Test-EntryPresent {
    param([string]$LiteralPath)
    try {
        [void][IO.File]::GetAttributes($LiteralPath)
        return $true
    }
    catch {
        if ((Get-FileErrorKind $_.Exception) -eq 'Gone') { return $false }
        return $true
    }
}

function Set-FileAttributes {
    param([string]$LiteralPath, [IO.FileAttributes]$Attributes)
    [IO.File]::SetAttributes($LiteralPath, $Attributes)
}

# Empties a folder without ever following junctions, symbolic links or mount
# points. Links are removed as links; their targets are never opened.
# The root folder itself is kept.
# Note: [IO.File]::Delete does not throw on absent files, so existence is
# checked before and after deletion. Concurrent deletions by other processes
# between those two checks cannot be distinguished from CYPC's own deletion.
function Invoke-SafeTreeCleanup {
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Root,
        [string]$FileFilter = '*',
        [switch]$TopLevelOnly,
        [string[]]$ProtectedPaths = (Get-ProtectedPaths)
    )
    $isDryRun = [bool]$WhatIfPreference
    $m = New-Metrics
    $details = New-Object System.Collections.Generic.List[string]

    $check = Test-SafeCleanupRoot -Path $Root -ProtectedPaths $ProtectedPaths
    if (-not $check.Exists -and $check.Reason -eq 'NotFound') { return New-Result $Name 'Skipped' 'NotFound' $m }
    if (-not $check.Ok) { return New-Result $Name 'Failed' "Unsafe folder refused: $($check.Reason) ($($check.Path))" $m }

    $pattern = New-Object System.Management.Automation.WildcardPattern -ArgumentList $FileFilter, ([System.Management.Automation.WildcardOptions]::IgnoreCase)
    $removeEmptyDirs = ($FileFilter -eq '*')
    $stack = New-Object System.Collections.Stack
    $stack.Push([pscustomobject]@{ Dir = (New-Object IO.DirectoryInfo $check.Path); Expanded = $false; IsRoot = $true })

    while ($stack.Count -gt 0) {
        $frame = $stack.Pop()
        $dir = $frame.Dir

        if (-not $frame.Expanded) {
            # Re-check right before enumerating: the entry may have changed since it was listed.
            try { $dir.Refresh(); $exists = $dir.Exists; $attrs = $dir.Attributes }
            catch { $m.DirsUnreadable++; Add-Detail $details "Unreadable: $($dir.FullName): $((Get-InnerException $_.Exception).Message)"; continue }
            if (-not $exists) {
                if ($frame.IsRoot) { return New-Result $Name 'Failed' 'Folder disappeared during cleanup' $m $details }
                continue
            }
            if ($attrs -band [IO.FileAttributes]::ReparsePoint) {
                if ($frame.IsRoot) { return New-Result $Name 'Failed' 'Folder became a link during cleanup' $m $details }
                if (-not $pattern.IsMatch($dir.Name)) { continue }
                $m.LinksTargeted++
                if ($PSCmdlet.ShouldProcess($dir.FullName, 'Remove link (target is not touched)')) {
                    if (-not (Test-EntryPresent $dir.FullName)) { continue }
                    try {
                        [IO.Directory]::Delete($dir.FullName, $false)
                        if (Test-EntryPresent $dir.FullName) {
                            $m.LinksFailed++
                            Add-Detail $details "Link still present after delete: $($dir.FullName)"
                        }
                        else { $m.LinksRemoved++ }
                    }
                    catch { $m.LinksFailed++; Add-Detail $details "Link not removed: $($dir.FullName): $((Get-InnerException $_.Exception).Message)" }
                }
                elseif ($isDryRun) { $m.WouldDelete++ }
                else { $m.ItemsDeclined++ }
                continue
            }

            $frame.Expanded = $true
            $stack.Push($frame)

            try { $entries = $dir.GetFileSystemInfos() }
            catch {
                $msg = (Get-InnerException $_.Exception).Message
                if ($frame.IsRoot) { return New-Result $Name 'Failed' "Cannot read folder: $msg" $m $details }
                $m.DirsUnreadable++
                Add-Detail $details "Unreadable: $($dir.FullName): $msg"
                continue
            }

            foreach ($e in $entries) {
                $isDir = $e -is [IO.DirectoryInfo]
                $isLink = Test-IsReparsePoint $e

                if ($isDir -and $TopLevelOnly) { continue }               # folders and folder links are never touched
                if ($isDir -and -not $isLink) {
                    $stack.Push([pscustomobject]@{ Dir = $e; Expanded = $false; IsRoot = $false })
                    continue
                }
                if (-not $pattern.IsMatch($e.Name)) { continue }          # filter applies before deleting any link or file

                if ($isLink) {
                    $m.LinksTargeted++
                    if ($PSCmdlet.ShouldProcess($e.FullName, 'Remove link (target is not touched)')) {
                        if (-not (Test-EntryPresent $e.FullName)) { continue }
                        try {
                            if ($isDir) { [IO.Directory]::Delete($e.FullName, $false) } else { [IO.File]::Delete($e.FullName) }
                            if (Test-EntryPresent $e.FullName) {
                                $m.LinksFailed++
                                Add-Detail $details "Link still present after delete: $($e.FullName)"
                            }
                            else { $m.LinksRemoved++ }
                        }
                        catch { $m.LinksFailed++; Add-Detail $details "Link not removed: $($e.FullName): $((Get-InnerException $_.Exception).Message)" }
                    }
                    elseif ($isDryRun) { $m.WouldDelete++ }
                    else { $m.ItemsDeclined++ }
                    continue
                }

                $m.FilesTargeted++
                if (-not $PSCmdlet.ShouldProcess($e.FullName, 'Delete file')) {
                    if ($isDryRun) { $m.WouldDelete++ } else { $m.ItemsDeclined++ }
                    continue
                }
                if (-not (Test-EntryPresent $e.FullName)) { $m.FilesGone++; continue }

                $original = $e.Attributes
                $cleared = $false
                try {
                    if ($original -band [IO.FileAttributes]::ReadOnly) {
                        Set-FileAttributes -LiteralPath $e.FullName -Attributes ([IO.FileAttributes]($original -band (-bnot [int][IO.FileAttributes]::ReadOnly)))
                        $cleared = $true
                    }
                    [IO.File]::Delete($e.FullName)
                    if (Test-EntryPresent $e.FullName) {
                        $m.FilesOtherError++
                        Add-Detail $details "File still present after delete: $($e.FullName)"
                    }
                    else {
                        $m.FilesDeleted++
                    }
                }
                catch {
                    $kind = Get-FileErrorKind $_.Exception
                    $msg = (Get-InnerException $_.Exception).Message
                    switch ($kind) {
                        'Gone'         { $m.FilesGone++ }
                        'Locked'       { $m.FilesLocked++ }
                        'AccessDenied' { $m.FilesAccessDenied++; Add-Detail $details "Access denied: $($e.FullName)" }
                        default        { $m.FilesOtherError++; Add-Detail $details "Error: $($e.FullName): $msg" }
                    }
                    if ($cleared -and (Test-EntryPresent $e.FullName)) {
                        try { Set-FileAttributes -LiteralPath $e.FullName -Attributes $original }
                        catch {
                            $m.AttributeRestoreFailed++
                            Add-Detail $details "Could not restore attributes: $($e.FullName): $((Get-InnerException $_.Exception).Message)"
                        }
                    }
                }
            }
        }
        else {
            # Post-order: remove the folder only when FileFilter is '*' and it is now empty. The root is kept.
            if ($frame.IsRoot -or -not $removeEmptyDirs) { continue }
            try {
                $dir.Refresh()
                if (-not $dir.Exists -or (Test-IsReparsePoint $dir)) { continue }
                if ($dir.GetFileSystemInfos().Length -gt 0) { continue }
            }
            catch { continue }
            if ($PSCmdlet.ShouldProcess($dir.FullName, 'Remove empty folder')) {
                try {
                    [IO.Directory]::Delete($dir.FullName, $false)
                    if (Test-EntryPresent $dir.FullName) {
                        $m.DirsRemoveFailed++
                        Add-Detail $details "Folder still present after delete: $($dir.FullName)"
                    }
                    else {
                        $m.DirsRemoved++
                    }
                }
                catch {
                    if ((Get-FileErrorKind $_.Exception) -ne 'Gone') {
                        $m.DirsRemoveFailed++
                        Add-Detail $details "Folder not removed: $($dir.FullName): $((Get-InnerException $_.Exception).Message)"
                    }
                }
            }
            elseif ($isDryRun) { $m.WouldDelete++ }
            else { $m.ItemsDeclined++ }
        }
    }

    $status = Resolve-ItemStatus $m $isDryRun
    $reason = ''
    if ($m.FilesLocked -gt 0) { $reason = "$($m.FilesLocked) file(s) in use" }
    New-Result $Name $status $reason $m $details
}

# ---------------------------------------------------------------------------
# Cleanup operations
# ---------------------------------------------------------------------------

function Clear-UserTemp {
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
    param([string]$Path = $env:TEMP, [string[]]$ProtectedPaths = (Get-ProtectedPaths))
    $sp = Get-ShouldProcessParams -BoundParameters $PSBoundParameters -WhatIfPref $WhatIfPreference -ConfirmPref $ConfirmPreference
    if (-not (Test-TempPathShape $Path)) {
        return New-Result 'User temp' 'Failed' "TEMP does not look like a temp folder, refused: $Path"
    }
    Invoke-SafeTreeCleanup @sp -Name 'User temp' -Root $Path -ProtectedPaths $ProtectedPaths
}

function Clear-WindowsTemp {
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
    param([string[]]$ProtectedPaths = (Get-ProtectedPaths))
    $sp = Get-ShouldProcessParams -BoundParameters $PSBoundParameters -WhatIfPref $WhatIfPreference -ConfirmPref $ConfirmPreference
    Invoke-SafeTreeCleanup @sp -Name 'Windows temp' -Root (Join-Path $env:windir 'Temp') -ProtectedPaths $ProtectedPaths
}

function Clear-GpuCaches {
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
    param(
        [string[]]$Roots = @(
            (Join-Path $env:LOCALAPPDATA 'D3DSCache'),
            (Join-Path $env:LOCALAPPDATA 'NVIDIA\GLCache'),
            (Join-Path $env:LOCALAPPDATA 'NVIDIA\DXCache'),
            (Join-Path $env:LOCALAPPDATA 'NVIDIA Corporation\NV_Cache'),
            (Join-Path $env:ProgramData 'NVIDIA Corporation\NV_Cache'),
            (Join-Path $env:LOCALAPPDATA 'AMD\DxCache')
        ),
        [string[]]$ProtectedPaths = (Get-ProtectedPaths)
    )
    $sp = Get-ShouldProcessParams -BoundParameters $PSBoundParameters -WhatIfPref $WhatIfPreference -ConfirmPref $ConfirmPreference
    $results = foreach ($r in $Roots) { Invoke-SafeTreeCleanup @sp -Name $r -Root $r -ProtectedPaths $ProtectedPaths }
    Merge-Results 'GPU shader caches' @($results)
}

function Test-ProcessRunning {
    param([string[]]$Name)
    [bool](@(Get-Process -Name $Name -ErrorAction SilentlyContinue).Count)
}

function Clear-ChromiumCache {
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
    param(
        [string]$Name,
        [string]$UserDataPath,
        [string[]]$ProcessName,
        [string[]]$ProtectedPaths = (Get-ProtectedPaths)
    )
    $sp = Get-ShouldProcessParams -BoundParameters $PSBoundParameters -WhatIfPref $WhatIfPreference -ConfirmPref $ConfirmPreference
    $base = Test-SafeCleanupRoot -Path $UserDataPath -ProtectedPaths $ProtectedPaths
    if (-not $base.Exists -and $base.Reason -eq 'NotFound') { return New-Result $Name 'Skipped' 'NotFound' }
    if (Test-ProcessRunning $ProcessName) {
        return New-Result $Name 'Skipped' 'BrowserRunning'
    }
    if (-not $base.Ok) { return New-Result $Name 'Failed' "Unsafe folder refused: $($base.Reason)" }

    $results = New-Object System.Collections.Generic.List[object]
    $profiles = @((New-Object IO.DirectoryInfo $base.Path).GetDirectories() | Where-Object {
            -not (Test-IsReparsePoint $_) -and [IO.File]::Exists((Join-Path $_.FullName 'Preferences'))
        })
    foreach ($p in $profiles) {
        foreach ($leaf in 'Cache', 'Code Cache', 'GPUCache') {
            $root = Join-Path $p.FullName $leaf
            if (-not (Test-PathWithin -Path $root -Parent $base.Path)) { continue }
            $results.Add((Invoke-SafeTreeCleanup @sp -Name "$($p.Name)\$leaf" -Root $root -ProtectedPaths $ProtectedPaths))
        }
    }
    if ($results.Count -eq 0) { return New-Result $Name 'Skipped' 'NotFound' }
    Merge-Results $Name $results.ToArray()
}

function Clear-FirefoxCache {
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
    param(
        [string]$ProfilesPath = (Join-Path $env:LOCALAPPDATA 'Mozilla\Firefox\Profiles'),
        [string[]]$ProcessName = @('firefox'),
        [string[]]$ProtectedPaths = (Get-ProtectedPaths)
    )
    $sp = Get-ShouldProcessParams -BoundParameters $PSBoundParameters -WhatIfPref $WhatIfPreference -ConfirmPref $ConfirmPreference
    $base = Test-SafeCleanupRoot -Path $ProfilesPath -ProtectedPaths $ProtectedPaths
    if (-not $base.Exists -and $base.Reason -eq 'NotFound') { return New-Result 'Firefox cache' 'Skipped' 'NotFound' }
    if (Test-ProcessRunning $ProcessName) { return New-Result 'Firefox cache' 'Skipped' 'BrowserRunning' }
    if (-not $base.Ok) { return New-Result 'Firefox cache' 'Failed' "Unsafe folder refused: $($base.Reason)" }

    $results = New-Object System.Collections.Generic.List[object]
    foreach ($p in (New-Object IO.DirectoryInfo $base.Path).GetDirectories()) {
        if (Test-IsReparsePoint $p) { continue }
        $root = Join-Path $p.FullName 'cache2'
        $results.Add((Invoke-SafeTreeCleanup @sp -Name "$($p.Name)\cache2" -Root $root -ProtectedPaths $ProtectedPaths))
    }
    if ($results.Count -eq 0) { return New-Result 'Firefox cache' 'Skipped' 'NotFound' }
    Merge-Results 'Firefox cache' $results.ToArray()
}

function Clear-DeliveryOptimization {
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
    param([string]$CommandName = 'Delete-DeliveryOptimizationCache')
    $name = 'Delivery Optimization'
    if (-not (Get-Command -Name $CommandName -ErrorAction SilentlyContinue)) {
        return New-Result $name 'Skipped' 'CmdletUnavailable'
    }
    if ($PSCmdlet.ShouldProcess('Delivery Optimization cache', "Run $CommandName -Force")) {
        try {
            & $CommandName -Force -ErrorAction Stop | Out-Null
            return New-Result $name 'Success'
        }
        catch { return New-Result $name 'Failed' (Get-InnerException $_.Exception).Message }
    }
    if ($WhatIfPreference) { return New-Result $name 'WhatIf' }
    New-Result $name 'Declined' 'Declined by user'
}

function Clear-ActivityHistory {
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
    param(
        [string]$RecentPath = (Join-Path $env:APPDATA 'Microsoft\Windows\Recent'),
        [string[]]$RegistryKeys = @(
            'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\RunMRU',
            'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\TypedPaths'
        ),
        [string[]]$ProtectedPaths = (Get-ProtectedPaths)
    )
    $sp = Get-ShouldProcessParams -BoundParameters $PSBoundParameters -WhatIfPref $WhatIfPreference -ConfirmPref $ConfirmPreference
    $isDryRun = [bool]$sp['WhatIf']

    # Only top-level *.lnk files. Jump Lists (AutomaticDestinations, CustomDestinations) and desktop.ini are kept.
    $recent = Invoke-SafeTreeCleanup @sp -Name 'Recent shortcuts' -Root $RecentPath -FileFilter '*.lnk' -TopLevelOnly -ProtectedPaths $ProtectedPaths

    $m = New-Metrics
    $details = New-Object System.Collections.Generic.List[string]
    $failedKey = $false
    foreach ($key in $RegistryKeys) {
        if (-not (Test-Path -LiteralPath $key)) { continue }
        try { $names = @((Get-Item -LiteralPath $key).Property) }
        catch { $failedKey = $true; Add-Detail $details "Cannot read $key : $($_.Exception.Message)"; continue }
        foreach ($n in $names) {
            if ([string]::IsNullOrEmpty($n) -or $n -eq '(default)') { continue }
            if ($PSCmdlet.ShouldProcess("$key [$n]", 'Remove registry value')) {
                try {
                    Remove-ItemProperty -LiteralPath $key -Name $n -ErrorAction Stop -WhatIf:$false -Confirm:$false
                    $m.RegistryValuesRemoved++
                }
                catch { $m.RegistryValuesFailed++; Add-Detail $details "Registry value not removed: $key [$n]" }
            }
            elseif ($isDryRun) { $m.WouldDelete++ }
            else { $m.ItemsDeclined++ }
        }
    }
    if ($failedKey) { $registry = New-Result 'Registry history' 'Failed' 'Could not read a history key' $m $details }
    else { $registry = New-Result 'Registry history' (Resolve-ItemStatus $m $isDryRun) '' $m $details }

    Merge-Results 'Activity history' @($recent, $registry)
}

function Get-RecycleBinItemCount {
    try { [int](New-Object -ComObject Shell.Application).NameSpace(10).Items().Count }
    catch { $null }
}

function Clear-RecycleBinSafe {
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
    param()
    $name = 'Recycle Bin'
    $m = New-Metrics
    $before = Get-RecycleBinItemCount
    if ($null -eq $before) { return New-Result $name 'Failed' 'Could not read the Recycle Bin' }
    if ($before -eq 0) { return New-Result $name 'Success' 'Already empty' $m }

    if ($PSCmdlet.ShouldProcess("Recycle Bin ($before item(s), all drives)", 'Empty permanently')) {
        $err = $null
        # Note: Clear-RecycleBin -Force overrides that cmdlet's native -WhatIf and -Confirm,
        # so it must only be invoked inside this helper's own successful ShouldProcess branch.
        try { Clear-RecycleBin -Force -ErrorAction Stop }
        catch { $err = (Get-InnerException $_.Exception).Message }
        $after = Get-RecycleBinItemCount
        if ($null -eq $after) { return New-Result $name 'Failed' 'Could not re-read the Recycle Bin after emptying' $m }
        $m.RecycleBinItemsRemoved = [Math]::Max(0, $before - $after)
        if ($after -eq 0) { return New-Result $name 'Success' '' $m }
        if ($m.RecycleBinItemsRemoved -gt 0) { return New-Result $name 'Partial' "$after item(s) remain. $err" $m }
        return New-Result $name 'Failed' "Nothing was removed. $err" $m
    }
    if ($WhatIfPreference) { return New-Result $name 'WhatIf' "$before item(s) would be removed" $m }
    New-Result $name 'Declined' 'Declined by user' $m
}

function Clear-DnsCacheSafe {
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
    param()
    $name = 'DNS cache'
    if ($PSCmdlet.ShouldProcess('DNS client cache', 'Flush')) {
        try { Clear-DnsClientCache -ErrorAction Stop -Confirm:$false; return New-Result $name 'Success' }
        catch { return New-Result $name 'Failed' (Get-InnerException $_.Exception).Message }
    }
    if ($WhatIfPreference) { return New-Result $name 'WhatIf' }
    New-Result $name 'Declined' 'Declined by user'
}

# ---------------------------------------------------------------------------
# Consent
# ---------------------------------------------------------------------------

function Request-PrivacyConsent {
    [CmdletBinding()]
    param([string]$Question, [switch]$Force)
    if ($Force) { return $true }
    $PSCmdlet.ShouldContinue($Question, 'CYPC confirmation')
}

# -WhatIf always wins over -Force: in a dry run the action previews and no prompt is shown.
function Invoke-ConsentGatedStep {
    param([string]$Name, [string]$Question, [scriptblock]$Action, [bool]$DryRun, [bool]$Force)
    if ($DryRun) { return (& $Action) }
    try { $ok = Request-PrivacyConsent -Question $Question -Force:$Force }
    catch { return New-Result $Name 'Declined' 'Could not show the confirmation prompt (non-interactive). Use -Force to allow it.' }
    if ($ok) { return (& $Action) }
    New-Result $Name 'Declined' 'Declined by user'
}

# ---------------------------------------------------------------------------
# Reporting
# ---------------------------------------------------------------------------

# Returns DryRun | Failed | Warning | Declined | Success
function Get-OverallStatus {
    param([object[]]$Results, [bool]$DryRun)
    if ($DryRun) { return 'DryRun' }
    $warnReasons = @('BrowserRunning', 'CmdletUnavailable')
    if (@($Results | Where-Object { $_.Status -eq 'Failed' }).Count) { return 'Failed' }
    if (@($Results | Where-Object { $_.Status -eq 'Partial' -or ($_.Status -eq 'Skipped' -and $warnReasons -contains $_.Reason) }).Count) { return 'Warning' }
    if (@($Results | Where-Object { $_.Status -eq 'Declined' }).Count) { return 'Declined' }
    'Success'
}

function Format-Bytes {
    param([double]$Bytes)
    $sign = ''
    if ($Bytes -lt 0) { $sign = '-'; $Bytes = -$Bytes }
    if ($Bytes -ge 1GB) { return '{0}{1:N2} GB' -f $sign, ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0}{1:N1} MB' -f $sign, ($Bytes / 1MB) }
    '{0}{1:N0} KB' -f $sign, ($Bytes / 1KB)
}

function Get-FreeSpaceSnapshot {
    param([string[]]$DriveRoots)
    $h = [ordered]@{}
    foreach ($d in $DriveRoots) {
        try { $h[$d] = (New-Object IO.DriveInfo $d).AvailableFreeSpace } catch { $h[$d] = $null }
    }
    $h
}

$script:BannerWidth = 53

function Write-BannerLine {
    param([string]$Text = '', [string]$Color = 'White')
    $w = $script:BannerWidth
    if (-not $Text) { Write-Host ('=' * $w) -ForegroundColor $Color; return }
    $inner = $w - 6
    if ($Text.Length -gt $inner) { $Text = $Text.Substring(0, $inner) }
    $left = [int][Math]::Floor(($inner - $Text.Length) / 2)
    $line = '===' + (' ' * $left) + $Text + (' ' * ($inner - $Text.Length - $left)) + '==='
    Write-Host $line -ForegroundColor $Color
}

function Write-StepResult {
    param($Result)
    $color = switch ($Result.Status) {
        'Success'  { 'Green' }
        'WhatIf'   { 'Cyan' }
        'Partial'  { 'Yellow' }
        'Skipped'  { if (@('BrowserRunning', 'CmdletUnavailable') -contains $Result.Reason) { 'Yellow' } else { 'Gray' } }
        'Declined' { 'Gray' }
        'Failed'   { 'Red' }
        default    { 'White' }
    }
    $m = $Result.Metrics
    $files = ''
    if ($m.FilesTargeted -gt 0) { $files = " files $($m.FilesDeleted)/$($m.FilesTargeted)" }
    if ($m.RecycleBinItemsRemoved -gt 0) { $files += " items $($m.RecycleBinItemsRemoved)" }
    if ($m.RegistryValuesRemoved -gt 0) { $files += " values $($m.RegistryValuesRemoved)" }
    if ($m.WouldDelete -gt 0) { $files += " would remove $($m.WouldDelete)" }
    $extra = @()
    if ($m.FilesLocked)            { $extra += "$($m.FilesLocked) in use" }
    if ($m.FilesAccessDenied)      { $extra += "$($m.FilesAccessDenied) access denied" }
    if ($m.FilesOtherError)        { $extra += "$($m.FilesOtherError) errors" }
    if ($m.FilesGone)              { $extra += "$($m.FilesGone) already gone" }
    if ($m.LinksRemoved)           { $extra += "$($m.LinksRemoved) links removed" }
    if ($m.LinksFailed)            { $extra += "$($m.LinksFailed) links failed" }
    if ($m.DirsUnreadable)         { $extra += "$($m.DirsUnreadable) folders unreadable" }
    if ($m.DirsRemoveFailed)       { $extra += "$($m.DirsRemoveFailed) folders not removed" }
    if ($m.AttributeRestoreFailed) { $extra += "$($m.AttributeRestoreFailed) attr restore failed" }
    if ($m.RegistryValuesFailed)   { $extra += "$($m.RegistryValuesFailed) values failed" }
    if ($m.ItemsDeclined)          { $extra += "$($m.ItemsDeclined) declined" }
    $reason = switch ($Result.Reason) {
        'NotFound'          { 'not present' }
        'BrowserRunning'    { 'browser is running; close it fully (check the system tray) and run CYPC again' }
        'CmdletUnavailable' { 'Delete-DeliveryOptimizationCache is not available on this Windows version' }
        default             { $Result.Reason }
    }
    if ($reason) { $extra += $reason }
    $note = ''
    if ($extra.Count) { $note = ' (' + ($extra -join ', ') + ')' }
    Write-Host ('    {0,-9} {1}{2}{3}' -f "[$($Result.Status)]", $Result.Name, $files, $note) -ForegroundColor $color
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

$Rhino = @'
              _                  __
      __.--**"""**--...__..--**""""*-.
    .'                                 `-.
  .'                          _           \
 /                          .'        .    \   _._
:                          :         :`*.  :-'.' ;
;    `                     ;          `.) \   /.-'
:     `                              ; ' -* ;
       :.    \           :        :  :        :
 ;     ; `.   `.         ;      ` |  '
 |         `.             `. -*"*\; /        :
 |    :     /`-.           `.    \/`.'  _    `.
 :    ;    :    `*-.__.-*""":`.    \ ;  'o` `. /
       ;   ;                 ;  \   ;:       ;:   ,/
  |  | |            [bug]      /`  | ,      `*-*'/
  `  : :  :                /  /    | : .    ._.-'
   \  \ ,  \               :   `.   :  \ \   .'
    :  *:   ;              :    |`*-'   `*+-* `**-*`
'@

$sp = Get-ShouldProcessParams -BoundParameters $PSBoundParameters -WhatIfPref $WhatIfPreference -ConfirmPref $ConfirmPreference
$isDryRun = [bool]$sp['WhatIf']
$protected = Get-ProtectedPaths

Clear-Host
Write-Host $Rhino -ForegroundColor White
Write-BannerLine
Write-BannerLine 'STARTING ULTIMATE WINDOWS CLEANUP'
Write-BannerLine 'Created with Love and Gawls by Oggie Sutrisna' 'DarkGray'
Write-BannerLine
if ($isDryRun) { Write-Host '    DRY RUN (-WhatIf): nothing will be changed.' -ForegroundColor Cyan }
Write-Host ''

$driveRoots = @(@(
        foreach ($p in @(($env:SystemDrive + '\'), $env:TEMP, $env:windir, $env:LOCALAPPDATA, $env:APPDATA, $env:ProgramData)) {
            try { [IO.Path]::GetPathRoot((ConvertTo-CanonicalPath $p)).ToUpperInvariant() } catch { }
        }
    ) | Select-Object -Unique)
$freeBefore = Get-FreeSpaceSnapshot $driveRoots

$results = New-Object System.Collections.Generic.List[object]
$steps = @(
    @{ Title = 'User temp files';            Run = { Clear-UserTemp @sp -ProtectedPaths $protected } },
    @{ Title = 'Windows temp files';         Run = { Clear-WindowsTemp @sp -ProtectedPaths $protected } },
    @{ Title = 'GPU shader caches';          Run = { Clear-GpuCaches @sp -ProtectedPaths $protected } },
    @{ Title = 'Google Chrome cache';        Run = { Clear-ChromiumCache @sp -Name 'Chrome cache' -UserDataPath (Join-Path $env:LOCALAPPDATA 'Google\Chrome\User Data') -ProcessName 'chrome' -ProtectedPaths $protected } },
    @{ Title = 'Microsoft Edge cache';       Run = { Clear-ChromiumCache @sp -Name 'Edge cache' -UserDataPath (Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\User Data') -ProcessName 'msedge' -ProtectedPaths $protected } },
    @{ Title = 'Firefox cache';              Run = { Clear-FirefoxCache @sp -ProtectedPaths $protected } },
    @{ Title = 'Delivery Optimization cache'; Run = { Clear-DeliveryOptimization @sp } },
    @{ Title = 'Activity history';           Run = {
            Invoke-ConsentGatedStep -Name 'Activity history' -DryRun $isDryRun -Force $Force.IsPresent `
                -Question 'Clear Recent file shortcuts, Run box history and Explorer typed paths? Jump Lists and pinned items are kept.' `
                -Action { Clear-ActivityHistory @sp -ProtectedPaths $protected }
        }
    },
    @{ Title = 'DNS cache';                  Run = { Clear-DnsCacheSafe @sp } },
    @{ Title = 'Recycle Bin';                Run = {
            Invoke-ConsentGatedStep -Name 'Recycle Bin' -DryRun $isDryRun -Force $Force.IsPresent `
                -Question 'Permanently delete everything in the Recycle Bin? This cannot be undone.' `
                -Action { Clear-RecycleBinSafe @sp }
        }
    }
)

foreach ($step in $steps) {
    Write-Host "[-] $($step.Title)..." -ForegroundColor Yellow
    try { $r = & $step.Run }
    catch { $r = New-Result $step.Title 'Failed' "Unexpected error: $((Get-InnerException $_.Exception).Message)" }
    foreach ($one in @($r)) { $results.Add($one); Write-StepResult $one }
}

$freeAfter = Get-FreeSpaceSnapshot $driveRoots

# Summary
$all = $results.ToArray()
$sum = New-Metrics
foreach ($r in $all) { foreach ($k in @($sum.Keys)) { $sum[$k] += $r.Metrics[$k] } }
$warnReasons = @('BrowserRunning', 'CmdletUnavailable')
$countFailed   = @($all | Where-Object { $_.Status -eq 'Failed' }).Count
$countPartial  = @($all | Where-Object { $_.Status -eq 'Partial' }).Count
$countSkipWarn = @($all | Where-Object { $_.Status -eq 'Skipped' -and $warnReasons -contains $_.Reason }).Count
$countSkipNone = @($all | Where-Object { $_.Status -eq 'Skipped' -and $warnReasons -notcontains $_.Reason }).Count
$countDeclined = @($all | Where-Object { $_.Status -eq 'Declined' }).Count

Write-Host ''
Write-BannerLine
Write-BannerLine 'SUMMARY'
Write-BannerLine
foreach ($d in $driveRoots) {
    $b = $freeBefore[$d]; $a = $freeAfter[$d]
    if ($null -eq $b -or $null -eq $a) { Write-Host "    Free space $d : unavailable"; continue }
    Write-Host ('    Free space {0}  before {1}  after {2}  change {3}' -f $d, (Format-Bytes $b), (Format-Bytes $a), (Format-Bytes ($a - $b)))
}
if ($isDryRun) {
    Write-Host "    Items that would be removed: $($sum.WouldDelete)"
}
else {
    Write-Host "    Files deleted: $($sum.FilesDeleted) of $($sum.FilesTargeted) targeted   Already gone: $($sum.FilesGone)"
    Write-Host "    Files in use: $($sum.FilesLocked)   Access denied: $($sum.FilesAccessDenied)   Other file errors: $($sum.FilesOtherError)"
    Write-Host "    Folders not removed: $($sum.DirsRemoveFailed)   Attribute restores failed: $($sum.AttributeRestoreFailed)   Unreadable folders: $($sum.DirsUnreadable)"
    Write-Host "    Links removed: $($sum.LinksRemoved)   Registry values removed: $($sum.RegistryValuesRemoved)   Recycle Bin items removed: $($sum.RecycleBinItemsRemoved)"
}
Write-Host "    Operations failed: $countFailed   Partial: $countPartial   Skipped (warning): $countSkipWarn   Skipped (not present): $countSkipNone   Declined: $countDeclined"

$detailLines = @($all | ForEach-Object { $_.Details } | Where-Object { $_ })
if ($detailLines.Count) {
    Write-Host ''
    Write-Host '    Details:' -ForegroundColor DarkYellow
    $detailLines | Select-Object -First 10 | ForEach-Object { Write-Host "      $_" -ForegroundColor DarkYellow }
    if ($detailLines.Count -gt 10) { Write-Host "      ...and $($detailLines.Count - 10) more" -ForegroundColor DarkYellow }
}

$overall = Get-OverallStatus -Results $all -DryRun $isDryRun
Write-Host ''
$exitCode = 0
switch ($overall) {
    'DryRun'   { Write-BannerLine 'DRY RUN COMPLETE - NOTHING WAS CHANGED' 'Cyan' }
    'Failed'   { Write-BannerLine 'CLEANUP FINISHED WITH ERRORS' 'Red'; $exitCode = 1 }
    'Warning'  { Write-BannerLine 'CLEANUP FINISHED WITH WARNINGS' 'Yellow' }
    'Declined' {
        Write-BannerLine 'CLEANUP FINISHED' 'White'
        $names = (@($all | Where-Object { $_.Status -eq 'Declined' } | ForEach-Object { $_.Name }) -join ', ')
        Write-Host "    Optional steps were declined: $names" -ForegroundColor Gray
    }
    'Success'  { Write-BannerLine 'PC SEBERSIH CCLEANER & SIAP DIGUNAKAN!' 'Green' }
}
Write-Host ''

if (-not $isDryRun -and -not $Force) {
    Read-Host -Prompt 'Press ENTER to close this window' | Out-Null
}
exit $exitCode
