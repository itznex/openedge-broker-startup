<#
.SYNOPSIS
    Start Progress OpenEdge brokers with intelligent AdminService management.

.DESCRIPTION
    This script manages Progress OpenEdge broker startup in a controlled manner:

    - Uses a state file and a fingerprint (hash) of ubroker.properties to decide between:
         DISCOVERY mode: ubroker.properties changed since last run.
         STEADY-STATE mode: ubroker.properties unchanged since last run.

    - In DISCOVERY mode:
         1. Parses ubroker.properties for [UBroker.AS.*] sections where autoStart=1.
         2. Derives DB and AppService names.
         3. Completely rebuilds DBNames.txt and AppServiceNames.txt.
         4. Flips brokers' autoStart=1 to autoStart=0 (takes manual control).
         5. Saves ubroker.properties and updates state file.

    - In STEADY-STATE mode:
         1. Uses existing DBNames.txt and AppServiceNames.txt.
         2. Does not change ubroker.properties.

    - Service Preflight:
         - Stops AdminService and verifies port 20931 is released (force-kills stuck Java processes).
         - Starts AdminService and verifies RMI interface is ready.
         - Optionally stops custom services that depend on brokers.

    - Broker Startup:
         - For each broker: starts with asbman, waits for ACTIVE status.
         - Optionally starts corresponding custom Windows service.

.PARAMETER CustomServicePattern
    Template for custom service names that depend on brokers. Use {0} as placeholder for database name.
    Default: 'RQUEUE-{0}' (creates services like RQUEUE-production, RQUEUE-test).
    Set to empty string to disable custom service management.
    Examples: 'MyApp-{0}', '{0}Queue', 'Custom_{0}'

.PARAMETER SkipCustomServices
    If specified, skips all custom service management (cleanup and startup).
    Use this if you only want AdminService and broker management.

.EXAMPLE
    .\Start-OpenEdgeBrokers.ps1
    Runs with default settings (manages RQUEUE-* services).

.EXAMPLE
    .\Start-OpenEdgeBrokers.ps1 -SkipCustomServices
    Only manages AdminService and brokers (no custom services).

.EXAMPLE
    .\Start-OpenEdgeBrokers.ps1 -CustomServicePattern 'MyApp-{0}'
    Manages custom services named MyApp-production, MyApp-test, etc.

.LOGGING
    Logging is controlled by $EnableLogging in the configuration section.
    When enabled, messages are written to console and log file.
#>

[CmdletBinding()]
param(
    [Parameter()]
    [string]$CustomServicePattern = 'RQUEUE-{0}',

    [Parameter()]
    [switch]$SkipCustomServices
)

# ==========================
# Configuration
# ==========================

# Full path to ubroker.properties
$UbrokerPropertiesPath = 'C:\Progress\OpenEdge\properties\ubroker.properties'

# Paths to the DB and AppService name lists (used as the managed set)
$DatabaseNamesFilePath   = 'C:\ProgramData\RQStartup\DBNames.txt'
$AppServiceNamesFilePath = 'C:\ProgramData\RQStartup\AppServiceNames.txt'

# Path to the state file (fingerprint storage)
$StateFilePath = 'C:\ProgramData\RQStartup\rqstartup.state.json'

# Path to asbman (bat or exe)
$AsbmanPath = 'C:\Progress\OpenEdge\bin\asbman.bat'

# AdminService Windows service name
$AdminServiceName = 'AdminService11.7(64-bit)'
# DAS Windows service name (to stop at preflight and start last)
$DasServiceName   = 'DAS'
# AdminServer RMI port (defaults to 20931 if not set explicitly)
$AdminServerPort  = 20931

# Backup directory for ubroker.properties snapshots
$UbrokerBackupDirectory = 'C:\ProgramData\RQStartup\backups'

# Timeout (seconds) for waiting for a broker to become ACTIVE
$BrokerWaitTimeoutSeconds   = 60
# Poll interval (seconds) for checking broker status
$BrokerPollIntervalSeconds  = 5
# Wait budgets for AdminService transitions
$AdminServiceStopWaitSeconds  = 60
$AdminServiceStartWaitSeconds = 60

# Logging configuration
$EnableLogging   = $true   # Set to $false to disable file logging
$LogDirectory    = 'C:\ProgramData\RQStartup\logs'
# Monthly log file (one per year-month)
$LogFileName     = "rqstartup_{0:yyyyMM}.log" -f (Get-Date)
$LogFilePath     = Join-Path $LogDirectory $LogFileName

# ==========================
# Logging Helper
# ==========================

function Write-Log {
    <#
    .SYNOPSIS
        Write a timestamped message to console and, if enabled, to a log file.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,

        [Parameter()]
        [ValidateSet('INFO', 'WARN', 'ERROR', 'DEBUG')]
        [string]$Level = 'INFO'
    )

    $timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $formatted = "[{0}] [{1}] {2}" -f $timestamp, $Level, $Message

    # Always write to console
    switch ($Level) {
        'INFO'   { Write-Host    $formatted }
        'WARN'   { Write-Warning $formatted }
        'ERROR'  { Write-Error   $formatted }
        'DEBUG'  { Write-Host    $formatted }
    }

    if ($EnableLogging) {
        try {
            if (-not (Test-Path -LiteralPath $LogDirectory)) {
                New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null
            }
            Add-Content -LiteralPath $LogFilePath -Value $formatted
        }
        catch {
            # Do not let logging failures break the main script.
        }
    }
}

# ==========================
# Helper Functions
# ==========================

function Get-UbrokerFileHash {
    <#
    .SYNOPSIS
        Compute a hash fingerprint of ubroker.properties.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "ubroker.properties file not found: $Path"
    }

    $fileHash = Get-FileHash -Path $Path -Algorithm SHA256
    return $fileHash.Hash
}

function Get-RqStartupState {
    <#
    .SYNOPSIS
        Load rqstartup state (last processed ubroker hash) from a JSON file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        return $null
    }

    try {
        $json = Get-Content -LiteralPath $Path -Raw
        if ([string]::IsNullOrWhiteSpace($json)) {
            return $null
        }

        return $json | ConvertFrom-Json
    }
    catch {
        Write-Log -Message "Failed to read or parse state file '$Path': $($_.Exception.Message)" -Level 'WARN'
        return $null
    }
}

function Save-RqStartupState {
    <#
    .SYNOPSIS
        Save rqstartup state (last processed ubroker hash) to a JSON file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$UbrokerPath,

        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$LastProcessedHash
    )

    $stateObject = [pscustomobject]@{
        UbrokerPath        = $UbrokerPath
        LastProcessedHash  = $LastProcessedHash
        LastProcessedTime  = (Get-Date).ToString('o')
    }

    $json = $stateObject | ConvertTo-Json -Depth 5
    $stateDir = Split-Path -Path $Path -Parent

    if (-not [string]::IsNullOrWhiteSpace($stateDir) -and -not (Test-Path -LiteralPath $stateDir)) {
        New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
    }

    $json | Set-Content -LiteralPath $Path -Encoding UTF8
}

function Get-PortOwnerInfo {
    <#
    .SYNOPSIS
        Get information about which process is listening on a specific TCP port.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int]$Port
    )

    try {
        $conn = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction Stop | Select-Object -First 1
        if ($null -ne $conn) {
            $proc = $null
            try { $proc = Get-Process -Id $conn.OwningProcess -ErrorAction Stop } catch {}
            return [pscustomobject]@{
                Port        = $Port
                ProcessId   = $conn.OwningProcess
                ProcessName = if ($proc) { $proc.ProcessName } else { '' }
            }
        }
    }
    catch {}
    return $null
}

function Wait-AdminServiceReady {
    <#
    .SYNOPSIS
        Poll AdminService via asbman against a probe broker until it responds or timeout elapses.
    #>
    [CmdletBinding()]
    param(
        [Parameter()]
        [ValidateNotNullOrEmpty()]
        [string]$AsbmanPath = 'asbman',

        [Parameter()]
        [ValidateRange(10, 600)]
        [int]$TimeoutSeconds = 120,

        [Parameter()]
        [ValidateRange(1, 60)]
        [int]$PollIntervalSeconds = 5,

        [Parameter()]
        [ValidateRange(0, 10)]
        [int]$MaxRestarts = 1,

        [Parameter()]
        [ValidateNotNullOrEmpty()]
        [string]$AdminServiceName,

        [Parameter()]
        [int]$AdminServerPort = 0,

        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$ProbeInstanceName
    )

    if ([string]::IsNullOrWhiteSpace($ProbeInstanceName)) {
        throw "ProbeInstanceName is required for AdminService health check."
    }

    $portArgs = @()
    if ($AdminServerPort -gt 0) {
        $portArgs += '-port'
        $portArgs += $AdminServerPort
    }

    for ($restartAttempt = 0; $restartAttempt -le $MaxRestarts; $restartAttempt++) {

        if ($restartAttempt -gt 0) {
            Write-Log -Message ("AdminService not reachable; restarting service '{0}' (attempt {1}/{2})." -f `
                $AdminServiceName, $restartAttempt, $MaxRestarts) -Level 'WARN'
            try {
                Stop-Service -Name $AdminServiceName -Force -ErrorAction Stop

                # Wait for the service to fully stop and release the port before starting again.
                $stopDeadline = (Get-Date).AddSeconds($AdminServiceStopWaitSeconds)
                do {
                    $svc = Get-Service -Name $AdminServiceName -ErrorAction SilentlyContinue
                    $portOwnerInfo = if ($AdminServerPort -gt 0) { Get-PortOwnerInfo -Port $AdminServerPort } else { $null }
                    $portHeldByOther = ($portOwnerInfo -ne $null -and $portOwnerInfo.ProcessName -and ($portOwnerInfo.ProcessName -notlike 'admsrvc*'))
                    $portHeldByAdmin = ($portOwnerInfo -ne $null -and $portOwnerInfo.ProcessName -like 'admsrvc*')

                    if (($null -eq $svc -or $svc.Status -eq 'Stopped') -and -not $portHeldByAdmin) {
                        break
                    }

                    Start-Sleep -Seconds 1
                } while ((Get-Date) -lt $stopDeadline)

                Start-Service -Name $AdminServiceName -ErrorAction Stop

                # Wait for the service to reach Running (without arbitrary sleeps)
                $startDeadline = (Get-Date).AddSeconds($AdminServiceStartWaitSeconds)
                do {
                    $svc = Get-Service -Name $AdminServiceName -ErrorAction SilentlyContinue
                    if ($svc -and $svc.Status -eq 'Running') { break }
                    Start-Sleep -Seconds 1
                } while ((Get-Date) -lt $startDeadline)
            }
            catch {
                Write-Log -Message ("Failed to restart AdminService '{0}': {1}" -f $AdminServiceName, $_.Exception.Message) -Level 'ERROR'
            }
        }

        $deadline   = (Get-Date).AddSeconds($TimeoutSeconds)
        $attempt    = 0
        $lastExit   = $null
        $lastOutput = $null

        do {
            $attempt++
            $output    = & $AsbmanPath -i $ProbeInstanceName -query @portArgs 2>&1
            $exitCode  = $LASTEXITCODE
            $lastExit   = $exitCode
            $lastOutput = $output

            if ($exitCode -eq 0) {
                Write-Log -Message ("AdminService responded to asbman -query (probe '{0}') on attempt {1} (restart {2})." -f `
                    $ProbeInstanceName, $attempt, $restartAttempt) -Level 'INFO'
                return $true
            }

            $collapsed = $output -join ' '
            Write-Log -Message ("AdminService not ready (attempt {0}, exit {1}): {2}" -f $attempt, $exitCode, $collapsed) -Level 'WARN'

            Start-Sleep -Seconds $PollIntervalSeconds
        }
        while ((Get-Date) -lt $deadline)
    }

    # Optional port tie-breaker if service stopped and port held by something else
    if ($AdminServerPort -gt 0) {
        $adminSvc = Get-Service -Name $AdminServiceName -ErrorAction SilentlyContinue
        if ($adminSvc -and $adminSvc.Status -eq 'Stopped') {
            $portOwnerInfo = Get-PortOwnerInfo -Port $AdminServerPort
            if ($portOwnerInfo -ne $null -and $portOwnerInfo.ProcessName -and ($portOwnerInfo.ProcessName -notlike 'admsrvc*')) {
                $msg = ("Port {0} is already owned by PID {1} ({2}). AdminService cannot bind. Aborting run." -f `
                    $AdminServerPort, $portOwnerInfo.ProcessId, $portOwnerInfo.ProcessName)
                Write-Log -Message $msg -Level 'ERROR'
                throw $msg
            }
        }
    }

    $collapsedLast = if ($lastOutput) { $lastOutput -join ' ' } else { '<no output>' }
    throw ("AdminService not reachable via asbman -query (probe '{0}') after {1} restart attempt(s). Last exit={2}. Last output: {3}" -f `
        $ProbeInstanceName, ($MaxRestarts + 1), $lastExit, $collapsedLast)
}

function Stop-AdminServiceAndWaitForPort {
    <#
    .SYNOPSIS
        Stop AdminService and wait for it to fully release its port.

    .DESCRIPTION
        Stops the AdminService Windows service and polls until BOTH:
        1. The service status reports 'Stopped'
        2. Port 20931 is no longer held by admsrvc*/java process

        This ensures the Java process has fully terminated and released the RMI port
        before attempting to restart AdminService.

        This function handles the race condition where the Windows service reports
        'Stopped' but the underlying Java process takes additional time to release
        the port binding. Includes automatic force-kill for stuck processes.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$ServiceName,

        [Parameter(Mandatory = $true)]
        [int]$Port,

        [Parameter()]
        [ValidateRange(10, 600)]
        [int]$TimeoutSeconds = 120
    )

    Write-Log -Message "Stopping service '$ServiceName' and waiting for port $Port release..." -Level 'INFO'

    # Stop the service forcefully
    Stop-Service -Name $ServiceName -Force -ErrorAction Stop

    # Poll until BOTH service stopped AND port released
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
        $portOwnerInfo = if ($Port -gt 0) { Get-PortOwnerInfo -Port $Port } else { $null }
        # AdminService process can be java.exe or admsrvc*.exe
        $portHeldByAdmin = ($null -ne $portOwnerInfo -and ($portOwnerInfo.ProcessName -like 'admsrvc*' -or $portOwnerInfo.ProcessName -eq 'java'))

        if (($null -eq $svc -or $svc.Status -eq 'Stopped') -and -not $portHeldByAdmin) {
            Write-Log -Message "Service '$ServiceName' stopped and port $Port released." -Level 'INFO'
            return $true
        }

        if ($portHeldByAdmin) {
            Write-Log -Message ("Port $Port still held by PID {0} ({1}), waiting..." -f `
                $portOwnerInfo.ProcessId, $portOwnerInfo.ProcessName) -Level 'DEBUG'
        }

        Start-Sleep -Seconds 1
    } while ((Get-Date) -lt $deadline)

    # Timeout reached - port still held
    $portOwnerInfo = Get-PortOwnerInfo -Port $Port

    if ($null -eq $portOwnerInfo) {
        # Port is free now, all good
        Write-Log -Message "Port $Port released after timeout deadline (edge case timing)." -Level 'INFO'
        return $true
    }

    # Port still held - determine if it's AdminService-related (java.exe or admsrvc*) or something else
    $isAdminServiceProcess = ($portOwnerInfo.ProcessName -like 'admsrvc*' -or $portOwnerInfo.ProcessName -eq 'java')

    if ($isAdminServiceProcess) {
        # AdminService java process is stuck and won't release port - force kill it
        Write-Log -Message ("Timeout: Port $Port still held by stuck AdminService process PID {0} ({1}). Force-killing process..." -f `
            $portOwnerInfo.ProcessId, $portOwnerInfo.ProcessName) -Level 'WARN'
    }
    else {
        # Unexpected process holding the port
        Write-Log -Message ("Timeout: Port $Port held by unexpected process PID {0} ({1}). Attempting to terminate..." -f `
            $portOwnerInfo.ProcessId, $portOwnerInfo.ProcessName) -Level 'WARN'
    }

    try {
        Stop-Process -Id $portOwnerInfo.ProcessId -Force -ErrorAction Stop
        Write-Log -Message ("Terminated stuck process PID {0} ({1}) to free port $Port" -f `
            $portOwnerInfo.ProcessId, $portOwnerInfo.ProcessName) -Level 'WARN'

        # Poll for up to 30 seconds to verify port is released after force-kill
        Write-Log -Message "Polling for port $Port release after force-kill..." -Level 'INFO'
        $postKillDeadline = (Get-Date).AddSeconds(30)
        do {
            Start-Sleep -Seconds 2
            $portOwnerInfo = Get-PortOwnerInfo -Port $Port
            if ($null -eq $portOwnerInfo) {
                Write-Log -Message "Port $Port successfully freed after force-kill." -Level 'INFO'
                return $true
            }
            Write-Log -Message ("Port $Port still held by PID {0} ({1}), waiting..." -f `
                $portOwnerInfo.ProcessId, $portOwnerInfo.ProcessName) -Level 'DEBUG'
        } while ((Get-Date) -lt $postKillDeadline)

        # Still held after 30 seconds - this is a serious problem
        if ($portOwnerInfo) {
            throw ("Port $Port still held by PID {0} ({1}) even after force-kill and 30-second wait. Manual intervention required." -f `
                $portOwnerInfo.ProcessId, $portOwnerInfo.ProcessName)
        }

        Write-Log -Message "Port $Port successfully freed after force-kill." -Level 'INFO'
        return $true
    }
    catch {
        throw ("Failed to free port $Port (held by PID {0} {1}): {2}" -f `
            $portOwnerInfo.ProcessId, $portOwnerInfo.ProcessName, $_.Exception.Message)
    }
}

function New-BrokerListsFromUbrokerProperties {
    <#
    .SYNOPSIS
        Parse ubroker.properties, discover [UBroker.AS.*] with autoStart=1,
        derive DB and AppService names, rebuild the DBNames/AppServiceNames
        lists, and flip autoStart=1 to autoStart=0 for those brokers.

    .DESCRIPTION
        Returns an object with:
            DatabaseNames
            AppServiceNames
            ModifiedLines
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$PropertiesPath,

        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$DatabaseNamesFilePath,

        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$AppServiceNamesFilePath
    )

    if (-not (Test-Path -LiteralPath $PropertiesPath)) {
        throw "ubroker.properties file not found: $PropertiesPath"
    }

    $fileLines = Get-Content -LiteralPath $PropertiesPath
    $databaseNames   = New-Object System.Collections.Generic.List[string]
    $appServiceNames = New-Object System.Collections.Generic.List[string]

    $autoStartLineIndices = New-Object System.Collections.Generic.List[int]

    for ($lineIndex = 0; $lineIndex -lt $fileLines.Count; $lineIndex++) {

        $lineText = $fileLines[$lineIndex]

        if ($lineText -match '^\s*\[UBroker\.AS\.(?<sectionName>[^\]]+)\]\s*$') {

            $sectionName = $Matches['sectionName'].Trim()
            $autoStartFound = $false
            $autoStartLineIndex = -1

            for ($innerIndex = $lineIndex + 1; $innerIndex -lt $fileLines.Count; $innerIndex++) {

                $innerLine = $fileLines[$innerIndex]

                if ($innerLine -match '^\s*\[') {
                    break
                }

                if ($innerLine -match '^\s*autoStart\s*=\s*(\d+)\s*$') {
                    $autoStartValue = [int]$Matches[1]
                    if ($autoStartValue -eq 1) {
                        $autoStartFound = $true
                        $autoStartLineIndex = $innerIndex
                    }
                    break
                }
            }

            if (-not $autoStartFound) {
                continue
            }

            $appServiceName = $sectionName

            $dbName = $null
            # Adjust this regex pattern to match your broker naming convention
            $nameMatch = [regex]::Match($appServiceName, '^r(?<dbname>[a-z0-9]+?)[0-9]+$', 'IgnoreCase')

            if ($nameMatch.Success) {
                $dbName = $nameMatch.Groups['dbname'].Value
            }
            else {
                $dbName = $appServiceName
                Write-Log -Message "Could not derive DB name from app service '$appServiceName'. Using '$dbName' as DB name." -Level 'WARN'
            }

            if (-not [string]::IsNullOrWhiteSpace($dbName)) {
                $databaseNames.Add($dbName)
                $appServiceNames.Add($appServiceName)
                if ($autoStartLineIndex -ge 0) {
                    $autoStartLineIndices.Add($autoStartLineIndex)
                }
            }
        }
    }

    $outDirDB  = Split-Path -Path $DatabaseNamesFilePath   -Parent
    $outDirApp = Split-Path -Path $AppServiceNamesFilePath -Parent

    if (-not [string]::IsNullOrWhiteSpace($outDirDB) -and -not (Test-Path -LiteralPath $outDirDB)) {
        New-Item -ItemType Directory -Path $outDirDB -Force | Out-Null
    }
    if (-not [string]::IsNullOrWhiteSpace($outDirApp) -and -not (Test-Path -LiteralPath $outDirApp)) {
        New-Item -ItemType Directory -Path $outDirApp -Force | Out-Null
    }

    $databaseNames   | Set-Content -LiteralPath $DatabaseNamesFilePath    -Encoding UTF8
    $appServiceNames | Set-Content -LiteralPath $AppServiceNamesFilePath  -Encoding UTF8

    Write-Log -Message "Rebuilt DBNames.txt and AppServiceNames.txt from ubroker.properties." -Level 'INFO'

    if ($autoStartLineIndices.Count -gt 0) {
        foreach ($idx in $autoStartLineIndices) {
            $origLine = $fileLines[$idx]
            $indent = ''
            if ($origLine -match '^(\s*)') {
                $indent = $Matches[1]
            }
            $fileLines[$idx] = "{0}autoStart=0" -f $indent
        }
    }

    return [pscustomobject]@{
        DatabaseNames      = $databaseNames
        AppServiceNames    = $appServiceNames
        ModifiedLines      = $fileLines
    }
}

# ==========================
# asbman helper functions
# ==========================

function Get-ProgressBrokerStatus {
    <#
    .SYNOPSIS
        Query a Progress broker using asbman and return its status.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$InstanceName,

        [Parameter()]
        [ValidateNotNullOrEmpty()]
        [string]$AsbmanPath = 'asbman'
    )

    Write-Verbose "Running asbman for instance '$InstanceName'..."
    $commandOutput = & $AsbmanPath -i $InstanceName -query 2>&1
    $exitCode = $LASTEXITCODE

    if ($exitCode -ne 0) {
        throw "asbman -query failed for instance '$InstanceName' (exit code $exitCode). Output:`n$commandOutput"
    }

    $fullOutput = $commandOutput -join [Environment]::NewLine
    $statusMatch = [regex]::Match($fullOutput, 'Broker Status\s*:\s*(\S+)')

    if (-not $statusMatch.Success) {
        Write-Verbose "No 'Broker Status' line found for instance '$InstanceName'. Marking status as UNKNOWN."

        return [pscustomobject]@{
            InstanceName = $InstanceName
            Status       = 'UNKNOWN'
            RawOutput    = $fullOutput
            QueriedAt    = Get-Date
            ExitCode     = $exitCode
        }
    }

    $statusValue = $statusMatch.Groups[1].Value

    [pscustomobject]@{
        InstanceName = $InstanceName
        Status       = $statusValue
        RawOutput    = $fullOutput
        QueriedAt    = Get-Date
        ExitCode     = $exitCode
    }
}

function Wait-ProgressBrokerActive {
    <#
    .SYNOPSIS
        Wait until a Progress broker reports Status = ACTIVE.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$InstanceName,

        [Parameter()]
        [ValidateRange(10, 3600)]
        [int]$TimeoutSeconds = 300,

        [Parameter()]
        [ValidateRange(1, 60)]
        [int]$PollIntervalSeconds = 5,

        [Parameter()]
        [ValidateNotNullOrEmpty()]
        [string]$AsbmanPath = 'asbman'
    )

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()

    while ($stopwatch.Elapsed.TotalSeconds -lt $TimeoutSeconds) {

        try {
            $statusResult = Get-ProgressBrokerStatus -InstanceName $InstanceName -AsbmanPath $AsbmanPath -Verbose:$false
        }
        catch {
            Write-Log -Message "Error querying broker '$InstanceName': $($_.Exception.Message)" -Level 'WARN'
            Start-Sleep -Seconds $PollIntervalSeconds
            continue
        }

        Write-Verbose "Broker '$InstanceName' status: '$($statusResult.Status)' at $([int]$stopwatch.Elapsed.TotalSeconds) seconds."

        if ($statusResult.Status -eq 'ACTIVE') {
            $stopwatch.Stop()

            return [pscustomobject]@{
                InstanceName = $InstanceName
                Status       = $statusResult.Status
                ElapsedSecs  = [int]$stopwatch.Elapsed.TotalSeconds
                Success      = $true
            }
        }

        Start-Sleep -Seconds $PollIntervalSeconds
    }

    $stopwatch.Stop()
    throw "Timed out waiting for broker '$InstanceName' to become ACTIVE after $TimeoutSeconds seconds."
}

function Start-ProgressBrokerAndRqueue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$InstanceName,

        [Parameter(Mandatory)]
        [string]$RqueueServiceName,

        [string]$AsbmanPath = 'C:\Progress\OpenEdge\bin\asbman.bat',

        [int]$TimeoutSeconds = 300,

        [int]$PollIntervalSeconds = 5,

        [int]$MaxStartAttempts = 3
    )

    $isActive = $false
    for ($attempt = 1; $attempt -le $MaxStartAttempts; $attempt++) {

        Write-Log -Message ("Starting broker '{0}' using '{1}' (attempt {2}/{3})." -f `
            $InstanceName, $AsbmanPath, $attempt, $MaxStartAttempts) -Level 'INFO'

        # Synchronous asbman -start, capture everything
        $startOutput = & $AsbmanPath -i $InstanceName -start 2>&1
        $startExit   = $LASTEXITCODE
        $startTextLines = @($startOutput | Select-Object -First 2)
        $startTextShort = $startTextLines -join ' '

        Write-Log -Message ("asbman start result for '{0}' attempt {1}/{2}: exit={3}; msg='{4}'" -f `
            $InstanceName, $attempt, $MaxStartAttempts, $startExit, $startTextShort) -Level 'INFO'

        if ($startExit -ne 0) {
            if ($attempt -ge $MaxStartAttempts) {
                throw "asbman -start for '$InstanceName' failed with exit $startExit after $attempt attempt(s). See log for details."
            }

            Write-Log -Message ("asbman -start for '{0}' failed with exit {1}; retrying (attempt {2}/{3})..." -f `
                $InstanceName, $startExit, $attempt + 1, $MaxStartAttempts) -Level 'WARN'
            Start-Sleep -Seconds $PollIntervalSeconds
            continue
        }

        # Poll until broker is ACTIVE (or timeout for this attempt)
        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        do {
            $queryOutput = & $AsbmanPath -i $InstanceName -query 2>&1
            $statusMatch = ($queryOutput -join [Environment]::NewLine) -match 'Broker Status\s*:\s*(\S+)'
            $statusValue = if ($statusMatch) { $Matches[1] } else { 'UNKNOWN' }

            Write-Log -Message ("asbman query status for '{0}': {1}" -f $InstanceName, $statusValue) -Level 'DEBUG'

            if ($statusValue -eq 'ACTIVE') {
                $isActive = $true
                break
            }

            Start-Sleep -Seconds $PollIntervalSeconds
        } while ((Get-Date) -lt $deadline)

        if ($isActive) {
            break
        }

        if ($attempt -lt $MaxStartAttempts) {
            Write-Log -Message ("Broker '{0}' not ACTIVE after attempt {1}/{2}; retrying start..." -f `
                $InstanceName, $attempt, $MaxStartAttempts) -Level 'WARN'
            Start-Sleep -Seconds $PollIntervalSeconds
        }
    }

    if (-not $isActive) {
        throw "Broker '$InstanceName' did not become ACTIVE after $MaxStartAttempts attempt(s), timeout per attempt ${TimeoutSeconds}s."
    }

    Write-Log -Message "Broker '$InstanceName' is ACTIVE." -Level 'INFO'

    # Start custom service if one is specified
    if (-not [string]::IsNullOrWhiteSpace($RqueueServiceName)) {
        Write-Log -Message "Starting custom service '$RqueueServiceName'..." -Level 'INFO'
        try {
            Start-Service -Name $RqueueServiceName -ErrorAction Stop
            $svc = Get-Service -Name $RqueueServiceName -ErrorAction SilentlyContinue
            Write-Log -Message "Custom service '$RqueueServiceName' status after start: $($svc.Status)" -Level 'INFO'
        }
        catch {
            Write-Log -Message "Failed to start custom service '$RqueueServiceName': $($_.Exception.Message)" -Level 'WARN'
        }
    }

    [pscustomobject]@{
        InstanceName      = $InstanceName
        RqueueServiceName = $RqueueServiceName
        BrokerActive      = $isActive
        StartExitCode     = $startExit
    }
}


# ==========================
# Main Script Logic
# ==========================

Write-Log -Message "===== rqstartup.ps1 starting =====" -Level 'INFO'

if (-not (Test-Path -LiteralPath $UbrokerPropertiesPath)) {
    throw "ubroker.properties not found at '$UbrokerPropertiesPath'."
}

$currentHash  = Get-UbrokerFileHash -Path $UbrokerPropertiesPath
$existingState = Get-RqStartupState -Path $StateFilePath

$mode = 'Discovery'

if ($null -ne $existingState -and
    -not [string]::IsNullOrWhiteSpace($existingState.LastProcessedHash) -and
    $existingState.LastProcessedHash -eq $currentHash) {

    $mode = 'SteadyState'
}

Write-Log -Message "Mode decision: $mode" -Level 'INFO'

$databaseNames   = $null
$appServiceNames = $null

if ($mode -eq 'Discovery') {

    Write-Log -Message "Entering DISCOVERY mode. Parsing ubroker.properties and rebuilding DB/App lists." -Level 'INFO'

    $discoveryResult = New-BrokerListsFromUbrokerProperties `
        -PropertiesPath $UbrokerPropertiesPath `
        -DatabaseNamesFilePath $DatabaseNamesFilePath `
        -AppServiceNamesFilePath $AppServiceNamesFilePath `
        -Verbose:$VerbosePreference

    $databaseNames   = $discoveryResult.DatabaseNames
    $appServiceNames = $discoveryResult.AppServiceNames

    $backupTimestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    if (-not (Test-Path -LiteralPath $UbrokerBackupDirectory)) {
        New-Item -ItemType Directory -Path $UbrokerBackupDirectory -Force | Out-Null
    }
    $backupFileName = "ubroker.properties.$backupTimestamp.bak"
    $backupPath     = Join-Path $UbrokerBackupDirectory $backupFileName
    try {
        Copy-Item -LiteralPath $UbrokerPropertiesPath -Destination $backupPath -ErrorAction Stop
        Write-Log -Message "Created ubroker.properties backup at '$backupPath'." -Level 'INFO'
    }
    catch {
        Write-Log -Message "Failed to create backup of ubroker.properties: $($_.Exception.Message)" -Level 'WARN'
    }

    $discoveryResult.ModifiedLines | Set-Content -LiteralPath $UbrokerPropertiesPath -Encoding Default
    Write-Log -Message "Updated ubroker.properties with autoStart=0 for discovered brokers." -Level 'INFO'

    $newHash = Get-UbrokerFileHash -Path $UbrokerPropertiesPath
    Save-RqStartupState -Path $StateFilePath -UbrokerPath $UbrokerPropertiesPath -LastProcessedHash $newHash
    Write-Log -Message "Saved new rqstartup state with updated ubroker fingerprint." -Level 'INFO'
}
else {
    if (-not (Test-Path -LiteralPath $DatabaseNamesFilePath)) {
        throw "Database names file not found in Steady-State mode: $DatabaseNamesFilePath"
    }
    if (-not (Test-Path -LiteralPath $AppServiceNamesFilePath)) {
        throw "App service names file not found in Steady-State mode: $AppServiceNamesFilePath"
    }

    # Load raw content (ReadAllLines guarantees we get an array even for single-line files)
    $rawDbNames   = [System.IO.File]::ReadAllLines($DatabaseNamesFilePath)
    $rawAppNames  = [System.IO.File]::ReadAllLines($AppServiceNamesFilePath)

    # Aggressively trim and drop blank/whitespace-only lines
    $databaseNames = @(
        $rawDbNames |
            ForEach-Object { $_.Trim() } |
            Where-Object   { -not [string]::IsNullOrWhiteSpace($_) }
    )

    $appServiceNames = @(
        $rawAppNames |
            ForEach-Object { $_.Trim() } |
            Where-Object   { -not [string]::IsNullOrWhiteSpace($_) }
    )

    Write-Log -Message ("Steady-State load: DBNames raw={0}, usable={1} -> [{2}]; AppServiceNames raw={3}, usable={4} -> [{5}]." -f `
        $rawDbNames.Count, $databaseNames.Count, ($databaseNames -join ', '), `
        $rawAppNames.Count, $appServiceNames.Count, ($appServiceNames -join ', ')) -Level 'INFO'

    if ($databaseNames.Count -eq 0 -or $appServiceNames.Count -eq 0) {
        Write-Log -Message "No usable DB/AppService names found after trimming. Nothing to manage this run." -Level 'WARN'
        return
    }

    if ($databaseNames.Count -ne $appServiceNames.Count) {
        throw ("After trimming blank lines: line count mismatch between DBNames ({0}) and AppServiceNames ({1})." -f `
            $databaseNames.Count, $appServiceNames.Count)
    }

    Write-Log -Message "Loaded existing DBNames and AppServiceNames in Steady-State mode (after trimming)." -Level 'INFO'
}


if ($null -eq $databaseNames -or $null -eq $appServiceNames) {
    Write-Log -Message "No database or app service names discovered. Nothing to manage." -Level 'WARN'
    return
}

if ($databaseNames.Count -ne $appServiceNames.Count) {
    throw "Line count mismatch between DBNames ($($databaseNames.Count)) and AppServiceNames ($($appServiceNames.Count))."
}

$ProbeInstanceName = $null
$BrokerMappings = for ($index = 0; $index -lt $databaseNames.Count; $index++) {

    $dbName   = $databaseNames[$index].Trim()
    $appName  = $appServiceNames[$index].Trim()

    if ([string]::IsNullOrWhiteSpace($dbName) -or [string]::IsNullOrWhiteSpace($appName)) {
        $dbLen  = if ($null -ne $dbName)  { $dbName.Length }  else { 0 }
        $appLen = if ($null -ne $appName) { $appName.Length } else { 0 }
        Write-Log -Message ("Skipping blank entry at index {0} (db='{1}' len={2}, app='{3}' len={4})." -f `
            $index, $dbName, $dbLen, $appName, $appLen) -Level 'WARN'
        continue
    }

    # Generate custom service name using parameter pattern (or null if disabled)
    $rqueueServiceName = if (-not $SkipCustomServices -and -not [string]::IsNullOrWhiteSpace($CustomServicePattern)) {
        $CustomServicePattern -f $dbName
    } else {
        $null
    }

    $mappingObject = [pscustomobject]@{
        InstanceName      = $appName
        DatabaseName      = $dbName
        RqueueServiceName = $rqueueServiceName
    }

    if (-not $ProbeInstanceName) {
        $ProbeInstanceName = $appName
    }

    $mappingObject
}

# ==========================
# Phase: Service Preflight
# ==========================

if (-not $BrokerMappings -or $BrokerMappings.Count -eq 0) {
    Write-Log -Message "No broker mappings could be constructed after loading DB/App lists. Nothing to start this run." -Level 'WARN'
    return
}

Write-Log -Message "===== Service Preflight: AdminService and RQUEUE cleanup =====" -Level 'INFO'

try {
    $adminService = Get-Service -Name $AdminServiceName -ErrorAction Stop

    # Always ensure startup type is Manual so Windows does not auto-start it on boot.
    Write-Log -Message "Ensuring AdminService '$AdminServiceName' startup type is Manual..." -Level 'INFO'
    Set-Service -Name $AdminServiceName -StartupType Manual

    # Refresh to get current status after potential startup type change
    $adminService.Refresh()

    if ($adminService.Status -ne 'Stopped') {
        # Service is Running (or some non-stopped state) – stop it cleanly with port verification
        Write-Log -Message "AdminService '$AdminServiceName' is in state '$($adminService.Status)'. Stopping cleanly with port verification..." -Level 'INFO'

        # Use port-aware stop function instead of blind 30-second wait
        Stop-AdminServiceAndWaitForPort `
            -ServiceName $AdminServiceName `
            -Port $AdminServerPort `
            -TimeoutSeconds $AdminServiceStopWaitSeconds
    }

    # At this point, service is Stopped and port is released – start it in our controlled window
    Write-Log -Message "Starting AdminService '$AdminServiceName'..." -Level 'INFO'
    Start-Service -Name $AdminServiceName -ErrorAction Stop

    # Wait for service to reach Running state and for port binding
    $startDeadline = (Get-Date).AddSeconds($AdminServiceStartWaitSeconds)
    $serviceRunning = $false
    do {
        $svc = Get-Service -Name $AdminServiceName -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -eq 'Running') {
            $serviceRunning = $true
            break
        }
        Start-Sleep -Seconds 1
    } while ((Get-Date) -lt $startDeadline)

    if (-not $serviceRunning) {
        throw "AdminService failed to reach 'Running' state within $AdminServiceStartWaitSeconds seconds."
    }

    # Wait for AdminService to bind port (poll for up to 10 seconds)
    Write-Log -Message "Waiting for AdminService to bind port $AdminServerPort..." -Level 'INFO'
    $portBindDeadline = (Get-Date).AddSeconds(10)
    $portOwnerInfo = $null
    do {
        Start-Sleep -Seconds 1
        $portOwnerInfo = Get-PortOwnerInfo -Port $AdminServerPort
        # AdminService runs as java.exe or admsrvc*.exe depending on version
        if ($portOwnerInfo -and ($portOwnerInfo.ProcessName -like 'admsrvc*' -or $portOwnerInfo.ProcessName -eq 'java')) {
            break  # Port successfully bound by AdminService
        }
    } while ((Get-Date) -lt $portBindDeadline)
    if ($null -eq $portOwnerInfo) {
        throw "AdminService started but port $AdminServerPort is not bound to any process after 10 seconds. AdminService may have failed to initialize."
    }
    # Accept both java.exe and admsrvc*.exe as valid AdminService processes
    if ($portOwnerInfo.ProcessName -notlike 'admsrvc*' -and $portOwnerInfo.ProcessName -ne 'java') {
        throw ("AdminService started but port $AdminServerPort is bound to unexpected process PID {0} ({1}). Expected admsrvc* or java process." -f `
            $portOwnerInfo.ProcessId, $portOwnerInfo.ProcessName)
    }
    Write-Log -Message ("AdminService successfully bound to port $AdminServerPort (PID {0}: {1})" -f `
        $portOwnerInfo.ProcessId, $portOwnerInfo.ProcessName) -Level 'INFO'

    # Verify AdminService RMI interface is ready before starting brokers
    if ($ProbeInstanceName) {
        Write-Log -Message "Verifying AdminService RMI interface is ready (using probe instance '$ProbeInstanceName')..." -Level 'INFO'
        Wait-AdminServiceReady `
            -AsbmanPath $AsbmanPath `
            -TimeoutSeconds 120 `
            -PollIntervalSeconds 5 `
            -MaxRestarts 3 `
            -AdminServiceName $AdminServiceName `
            -AdminServerPort $AdminServerPort `
            -ProbeInstanceName $ProbeInstanceName

        Write-Log -Message "AdminService '$AdminServiceName' is ready and responding to asbman queries." -Level 'INFO'

        # Additional settle time after RMI is ready to ensure AdminService is fully initialized for broker operations
        Write-Log -Message "Allowing AdminService 10 seconds to fully initialize for broker operations..." -Level 'INFO'
        Start-Sleep -Seconds 10
    }
    else {
        Write-Log -Message "No probe instance available for RMI verification. Using service status check only." -Level 'WARN'
        # Longer settle time if we can't verify RMI readiness
        Start-Sleep -Seconds 30
    }
}
catch {
    Write-Log -Message "AdminService preflight failed: $($_.Exception.Message)" -Level 'ERROR'
    throw
}

# DAS preflight: ensure stopped and Manual so we can start it last.
try {
    $dasService = Get-Service -Name $DasServiceName -ErrorAction Stop

    Write-Log -Message "Ensuring DAS service '$DasServiceName' startup type is Manual..." -Level 'INFO'
    Set-Service -Name $DasServiceName -StartupType Manual

    $dasService.Refresh()
    if ($dasService.Status -ne 'Stopped') {
        Write-Log -Message "DAS service '$DasServiceName' is in state '$($dasService.Status)'. Stopping it for a clean, last-step start..." -Level 'INFO'
        Stop-Service -Name $DasServiceName -Force -ErrorAction Stop
    }
}
catch {
    Write-Log -Message "DAS service '$DasServiceName' not found or could not be controlled: $($_.Exception.Message)" -Level 'WARN'
}


# Custom service cleanup (only if enabled)
if (-not $SkipCustomServices) {
    foreach ($mapping in $BrokerMappings) {

        $rqueueServiceName = $mapping.RqueueServiceName

        # Skip if no custom service name was generated
        if ([string]::IsNullOrWhiteSpace($rqueueServiceName)) {
            continue
        }

        try {
            $rqService = Get-Service -Name $rqueueServiceName -ErrorAction Stop

            if ($rqService.Status -ne 'Stopped') {
                Write-Log -Message "Stopping custom service '$rqueueServiceName'..." -Level 'INFO'
                Stop-Service -Name $rqueueServiceName -Force -ErrorAction Stop
            }

            Write-Log -Message "Setting custom service '$rqueueServiceName' startup type to Manual..." -Level 'INFO'
            Set-Service -Name $rqueueServiceName -StartupType Manual
        }
        catch {
            Write-Log -Message "Custom service '$rqueueServiceName' not found or could not be controlled: $($_.Exception.Message)" -Level 'WARN'
        }
    }
} else {
    Write-Log -Message "Skipping custom service cleanup (SkipCustomServices parameter specified)." -Level 'INFO'
}

# ==========================
# Phase: Broker + RQUEUE Startup
# ==========================

Write-Log -Message "===== Starting Progress brokers and RQUEUE services =====" -Level 'INFO'

$StartupResults = @()

foreach ($mappingEntry in $BrokerMappings) {

    $instanceName      = $mappingEntry.InstanceName
    $databaseName      = $mappingEntry.DatabaseName
    $rqueueServiceName = $mappingEntry.RqueueServiceName

    Write-Log -Message "Processing broker '$instanceName' (DB '$databaseName', service '$rqueueServiceName')." -Level 'INFO'

    try {
        $result = Start-ProgressBrokerAndRqueue `
            -InstanceName $instanceName `
            -RqueueServiceName $rqueueServiceName `
            -AsbmanPath $AsbmanPath `
            -TimeoutSeconds $BrokerWaitTimeoutSeconds `
            -PollIntervalSeconds $BrokerPollIntervalSeconds `
            -Verbose:$VerbosePreference

        $StartupResults += [pscustomobject]@{
            InstanceName      = $instanceName
            DatabaseName      = $databaseName
            RqueueServiceName = $rqueueServiceName
            Success           = $true
            Message           = "Started successfully"
            WaitElapsedSecs   = $result.WaitElapsedSecs
        }
    }
    catch {
        $errorMessage = $_.Exception.Message
        Write-Log -Message "Failed for broker '$instanceName' / DB '$databaseName' / service '$rqueueServiceName': $errorMessage" -Level 'ERROR'

        $StartupResults += [pscustomobject]@{
            InstanceName      = $instanceName
            DatabaseName      = $databaseName
            RqueueServiceName = $rqueueServiceName
            Success           = $false
            Message           = $errorMessage
            WaitElapsedSecs   = $null
        }

        continue
    }
}

Write-Log -Message "===== Startup summary =====" -Level 'INFO'
$StartupResults | Format-Table -AutoSize

# Start DAS as the final step after all broker/RQUEUE work.
try {
    Write-Log -Message "Starting DAS service '$DasServiceName' as final step..." -Level 'INFO'
    Start-Service -Name $DasServiceName -ErrorAction Stop
}
catch {
    Write-Log -Message "DAS service '$DasServiceName' could not be started: $($_.Exception.Message)" -Level 'WARN'
}

Write-Log -Message "===== rqstartup.ps1 completed =====" -Level 'INFO'

# Trailing blank line to visually separate runs in the monthly log.
if ($EnableLogging) {
    Add-Content -LiteralPath $LogFilePath -Value ''
}
