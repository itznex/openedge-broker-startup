# Configuration Guide

This guide explains how to customize the RQ Startup script for your Progress OpenEdge environment.

## Table of Contents

- [Quick Start](#quick-start)
- [Configuration Variables](#configuration-variables)
- [Path Configuration](#path-configuration)
- [Service Names](#service-names)
- [Timeout Settings](#timeout-settings)
- [Broker Naming Convention](#broker-naming-convention)
- [Logging Configuration](#logging-configuration)
- [Advanced Scenarios](#advanced-scenarios)

## Quick Start

### 1. Locate Your Progress OpenEdge Installation

Find these paths on your system:

```powershell
# Where is Progress OpenEdge installed?
# Common locations:
#   C:\Progress\OpenEdge
#   D:\Progress\OpenEdge
#   C:\OpenEdge
$ProgressInstallPath = "C:\Progress\OpenEdge"

# ubroker.properties location
$UbrokerPropertiesPath = "$ProgressInstallPath\properties\ubroker.properties"

# asbman location
$AsbmanPath = "$ProgressInstallPath\bin\asbman.bat"
```

### 2. Choose a Working Directory

Pick a location for state files, logs, and backups:

```powershell
# Recommended: Use ProgramData (hidden from users)
$WorkingDirectory = "C:\ProgramData\RQStartup"

# Alternative: Use a dedicated folder
$WorkingDirectory = "C:\ProgressScripts\RQStartup"

# Set paths
$DatabaseNamesFilePath   = "$WorkingDirectory\DBNames.txt"
$AppServiceNamesFilePath = "$WorkingDirectory\AppServiceNames.txt"
$StateFilePath           = "$WorkingDirectory\rqstartup.state.json"
$LogDirectory            = "$WorkingDirectory\logs"
$UbrokerBackupDirectory  = "$WorkingDirectory\backups"
```

### 3. Identify Your Service Names

Check Windows Services (`services.msc`) for exact names:

```powershell
# Find AdminService name (look for "AdminService" in services.msc)
# Common patterns:
#   AdminService11.7(64-bit)
#   AdminService12.0(64-bit)
#   AdminService
$AdminServiceName = "AdminService11.7(64-bit)"

# Find DAS service name
# Common patterns:
#   DAS
#   DataAccessService
$DasServiceName = "DAS"
```

### 4. Verify AdminServer Port

Check your Progress AdminServer port (default is 20931):

```powershell
# Check ubroker.properties for:
# [AdminServer]
# port=20931

$AdminServerPort = 20931
```

## Configuration Variables

### File Paths

| Variable | Description | Example |
|----------|-------------|---------|
| `$UbrokerPropertiesPath` | Path to Progress ubroker.properties file | `C:\Progress\OpenEdge\properties\ubroker.properties` |
| `$DatabaseNamesFilePath` | Path to DBNames.txt (managed by script) | `C:\ProgramData\RQStartup\DBNames.txt` |
| `$AppServiceNamesFilePath` | Path to AppServiceNames.txt (managed by script) | `C:\ProgramData\RQStartup\AppServiceNames.txt` |
| `$StateFilePath` | Path to state file (tracks ubroker.properties hash) | `C:\ProgramData\RQStartup\rqstartup.state.json` |
| `$AsbmanPath` | Path to asbman.bat or asbman.exe | `C:\Progress\OpenEdge\bin\asbman.bat` |
| `$UbrokerBackupDirectory` | Where to store ubroker.properties backups | `C:\ProgramData\RQStartup\backups` |
| `$LogDirectory` | Where to write log files | `C:\ProgramData\RQStartup\logs` |

### Service Configuration

| Variable | Description | Example |
|----------|-------------|---------|
| `$AdminServiceName` | Windows service name for AdminService | `AdminService11.7(64-bit)` |
| `$DasServiceName` | Windows service name for DAS | `DAS` |
| `$AdminServerPort` | TCP port for AdminServer RMI | `20931` |

### Timeout Configuration

| Variable | Description | Default | Recommended Range |
|----------|-------------|---------|-------------------|
| `$BrokerWaitTimeoutSeconds` | Max time to wait for broker to become ACTIVE | `60` | 30-300 |
| `$BrokerPollIntervalSeconds` | How often to check broker status | `5` | 2-10 |
| `$AdminServiceStopWaitSeconds` | Max time to wait for port release before force-kill | `120` | 60-300 |
| `$AdminServiceStartWaitSeconds` | Max time to wait for AdminService to start | `60` | 30-120 |

### Logging Configuration

| Variable | Description | Default |
|----------|-------------|---------|
| `$EnableLogging` | Enable/disable file logging | `$true` |
| `$LogDirectory` | Directory for log files | `C:\ProgramData\RQStartup\logs` |
| `$LogFileName` | Log file name pattern | `rqstartup_{yyyyMM}.log` |

## Path Configuration

### Example 1: Standard Installation

```powershell
# Progress OpenEdge 11.7 in default location
$UbrokerPropertiesPath = 'C:\Progress\OpenEdge\properties\ubroker.properties'
$AsbmanPath = 'C:\Progress\OpenEdge\bin\asbman.bat'

# State files in ProgramData
$DatabaseNamesFilePath   = 'C:\ProgramData\RQStartup\DBNames.txt'
$AppServiceNamesFilePath = 'C:\ProgramData\RQStartup\AppServiceNames.txt'
$StateFilePath = 'C:\ProgramData\RQStartup\rqstartup.state.json'
$UbrokerBackupDirectory = 'C:\ProgramData\RQStartup\backups'
$LogDirectory = 'C:\ProgramData\RQStartup\logs'
```

### Example 2: Custom Installation Drive

```powershell
# Progress OpenEdge on D: drive
$UbrokerPropertiesPath = 'D:\OpenEdge\properties\ubroker.properties'
$AsbmanPath = 'D:\OpenEdge\bin\asbman.bat'

# State files on same drive
$DatabaseNamesFilePath   = 'D:\Scripts\RQStartup\DBNames.txt'
$AppServiceNamesFilePath = 'D:\Scripts\RQStartup\AppServiceNames.txt'
$StateFilePath = 'D:\Scripts\RQStartup\rqstartup.state.json'
$UbrokerBackupDirectory = 'D:\Scripts\RQStartup\backups'
$LogDirectory = 'D:\Scripts\RQStartup\logs'
```

### Example 3: UNC Path (Network Share)

```powershell
# ubroker.properties on network share
$UbrokerPropertiesPath = '\\fileserver\Progress\properties\ubroker.properties'
$AsbmanPath = 'C:\Progress\OpenEdge\bin\asbman.bat'

# State files local for performance
$DatabaseNamesFilePath   = 'C:\ProgramData\RQStartup\DBNames.txt'
$AppServiceNamesFilePath = 'C:\ProgramData\RQStartup\AppServiceNames.txt'
$StateFilePath = 'C:\ProgramData\RQStartup\rqstartup.state.json'
$UbrokerBackupDirectory = 'C:\ProgramData\RQStartup\backups'
$LogDirectory = 'C:\ProgramData\RQStartup\logs'
```

## Service Names

### Finding Your Service Names

Open PowerShell as Administrator and run:

```powershell
# List all Progress-related services
Get-Service | Where-Object { $_.DisplayName -like "*Admin*" -or $_.DisplayName -like "*DAS*" }

# Example output:
# Status   Name               DisplayName
# ------   ----               -----------
# Running  AdminService11.7   AdminService11.7(64-bit)
# Running  DAS                DAS
```

### Common Service Name Patterns

#### AdminService

```powershell
# Progress 11.7
$AdminServiceName = "AdminService11.7(64-bit)"

# Progress 12.0
$AdminServiceName = "AdminService12.0(64-bit)"

# Progress 11.6
$AdminServiceName = "AdminService11.6(64-bit)"

# Older versions (32-bit)
$AdminServiceName = "AdminService"
```

#### DAS Service

```powershell
# Standard DAS service
$DasServiceName = "DAS"

# Some environments don't have DAS
$DasServiceName = ""  # Leave blank if not used
```

## Timeout Settings

### Understanding Timeouts

#### AdminServiceStopWaitSeconds (Default: 120)

**What it does**: Maximum time to wait for AdminService to stop and release port 20931 before force-killing the Java process.

**Tuning guide**:
```powershell
# Fast servers / light load
$AdminServiceStopWaitSeconds = 60    # 1 minute

# Average servers
$AdminServiceStopWaitSeconds = 120   # 2 minutes (recommended)

# Slow servers / heavy load / many brokers
$AdminServiceStopWaitSeconds = 180   # 3 minutes

# Very slow servers
$AdminServiceStopWaitSeconds = 300   # 5 minutes
```

#### AdminServiceStartWaitSeconds (Default: 60)

**What it does**: Maximum time to wait for AdminService to reach "Running" state after starting.

**Tuning guide**:
```powershell
# Fast servers
$AdminServiceStartWaitSeconds = 30   # 30 seconds

# Average servers
$AdminServiceStartWaitSeconds = 60   # 1 minute (recommended)

# Slow servers
$AdminServiceStartWaitSeconds = 120  # 2 minutes
```

#### BrokerWaitTimeoutSeconds (Default: 60)

**What it does**: Maximum time to wait for a broker to reach "ACTIVE" status per retry attempt.

**Tuning guide**:
```powershell
# Simple brokers (no DB connections)
$BrokerWaitTimeoutSeconds = 30       # 30 seconds

# Standard brokers
$BrokerWaitTimeoutSeconds = 60       # 1 minute (recommended)

# Complex brokers (large databases, slow connections)
$BrokerWaitTimeoutSeconds = 120      # 2 minutes

# Very complex brokers
$BrokerWaitTimeoutSeconds = 300      # 5 minutes
```

#### BrokerPollIntervalSeconds (Default: 5)

**What it does**: How often to check broker status during startup.

**Tuning guide**:
```powershell
# Faster feedback (more CPU usage)
$BrokerPollIntervalSeconds = 2       # Check every 2 seconds

# Balanced
$BrokerPollIntervalSeconds = 5       # Check every 5 seconds (recommended)

# Slower servers (reduce CPU usage)
$BrokerPollIntervalSeconds = 10      # Check every 10 seconds
```

### Timeout Scenarios

#### Scenario 1: Fast Development Server
```powershell
$AdminServiceStopWaitSeconds  = 60
$AdminServiceStartWaitSeconds = 30
$BrokerWaitTimeoutSeconds     = 30
$BrokerPollIntervalSeconds    = 2
```

#### Scenario 2: Production Server (Recommended)
```powershell
$AdminServiceStopWaitSeconds  = 120
$AdminServiceStartWaitSeconds = 60
$BrokerWaitTimeoutSeconds     = 60
$BrokerPollIntervalSeconds    = 5
```

#### Scenario 3: Heavily Loaded Server
```powershell
$AdminServiceStopWaitSeconds  = 180
$AdminServiceStartWaitSeconds = 120
$BrokerWaitTimeoutSeconds     = 120
$BrokerPollIntervalSeconds    = 5
```

## Broker Naming Convention

The script derives database names from broker names using a regular expression. **You must customize this** to match your naming convention.

### Default Pattern

```powershell
# Pattern: r<dbname><digits>
# Examples:
#   rproduction01 → production
#   rtest05 → test
#   rdev02 → dev

$nameMatch = [regex]::Match($appServiceName, '^r(?<dbname>[a-z0-9]+?)[0-9]+$', 'IgnoreCase')
```

### Custom Patterns

#### Pattern 1: AppServer_<dbname>_<number>

```powershell
# Examples:
#   AppServer_Production_01 → Production
#   AppServer_Test_05 → Test

$nameMatch = [regex]::Match($appServiceName, '^AppServer_(?<dbname>[^_]+)_[0-9]+$', 'IgnoreCase')
```

#### Pattern 2: <dbname>Broker<number>

```powershell
# Examples:
#   ProductionBroker01 → Production
#   TestBroker05 → Test

$nameMatch = [regex]::Match($appServiceName, '^(?<dbname>[a-z0-9]+)Broker[0-9]+$', 'IgnoreCase')
```

#### Pattern 3: <environment>_<dbname>_AS<number>

```powershell
# Examples:
#   PROD_CustomerDB_AS01 → CustomerDB
#   DEV_OrderDB_AS02 → OrderDB

$nameMatch = [regex]::Match($appServiceName, '^[A-Z]+_(?<dbname>[^_]+)_AS[0-9]+$', 'IgnoreCase')
```

#### Pattern 4: Simple (broker name = database name)

```powershell
# Examples:
#   Production → Production
#   CustomerDB → CustomerDB

# Just use the broker name as-is
$dbName = $appServiceName
```

### Where to Update the Pattern

Edit the `New-BrokerListsFromUbrokerProperties` function around line 558:

```powershell
function New-BrokerListsFromUbrokerProperties {
    # ... (earlier code)

    $dbName = $null
    # >>> CHANGE THIS LINE <<<
    $nameMatch = [regex]::Match($appServiceName, '^r(?<dbname>[a-z0-9]+?)[0-9]+$', 'IgnoreCase')

    if ($nameMatch.Success) {
        $dbName = $nameMatch.Groups['dbname'].Value
    }
    else {
        # Fallback: use broker name as database name
        $dbName = $appServiceName
        Write-Log -Message "Could not derive DB name from app service '$appServiceName'. Using '$dbName' as DB name." -Level 'WARN'
    }

    # ... (rest of function)
}
```

## Logging Configuration

### Log File Naming

```powershell
# Monthly log (one file per month)
$LogFileName = "rqstartup_{0:yyyyMM}.log" -f (Get-Date)
# Example: rqstartup_202511.log

# Daily log (one file per day)
$LogFileName = "rqstartup_{0:yyyyMMdd}.log" -f (Get-Date)
# Example: rqstartup_20251126.log

# Single log file (overwrites each run)
$LogFileName = "rqstartup.log"
```

### Log Levels

The script logs at four levels:

- **INFO**: Normal operations (service started, broker active, etc.)
- **WARN**: Warnings (retries, timeouts, fallback actions)
- **ERROR**: Errors (failures, exceptions)
- **DEBUG**: Detailed diagnostic info (port checks, polling status)

### Disabling Logging

```powershell
# Disable file logging (console output only)
$EnableLogging = $false
```

### Custom Log Location

```powershell
# Local drive
$LogDirectory = 'C:\Logs\ProgressStartup'

# Network share (not recommended - slow)
$LogDirectory = '\\fileserver\Logs\ProgressStartup'

# User profile (for testing only)
$LogDirectory = "$env:USERPROFILE\Desktop\RQLogs"
```

## Advanced Scenarios

### Multiple Progress Installations

If you have multiple Progress OpenEdge installations, create separate script copies:

```powershell
# Copy 1: Production environment
$UbrokerPropertiesPath = 'C:\Progress\Prod\properties\ubroker.properties'
$AsbmanPath = 'C:\Progress\Prod\bin\asbman.bat'
$StateFilePath = 'C:\ProgramData\RQStartup\Prod\rqstartup.state.json'

# Copy 2: Test environment
$UbrokerPropertiesPath = 'C:\Progress\Test\properties\ubroker.properties'
$AsbmanPath = 'C:\Progress\Test\bin\asbman.bat'
$StateFilePath = 'C:\ProgramData\RQStartup\Test\rqstartup.state.json'
```

### Running as Non-SYSTEM User

The script requires administrative privileges. If not running as SYSTEM:

```powershell
# Create scheduled task with specific user
$principal = New-ScheduledTaskPrincipal -UserId "DOMAIN\AdminUser" -RunLevel Highest
```

### Skipping DAS Service

If your environment doesn't use DAS:

```powershell
# Set to empty string
$DasServiceName = ''

# Or comment out the DAS sections in the script
```

### Custom RQUEUE Naming

If your RQUEUE services don't follow the `RQUEUE-<dbname>` pattern, modify this line in the main script:

```powershell
# Default pattern
$rqueueServiceName = "RQUEUE-$dbName"

# Custom pattern 1: RQ_<dbname>
$rqueueServiceName = "RQ_$dbName"

# Custom pattern 2: <dbname>_Queue
$rqueueServiceName = "${dbName}_Queue"
```

### Testing Configuration

Test your configuration without starting services:

```powershell
# Comment out all Start-Service calls
# Add -WhatIf to Stop-Service calls

Stop-Service -Name $AdminServiceName -Force -WhatIf
Start-Service -Name $AdminServiceName -WhatIf
```

## Validation Checklist

Before deploying to production:

- [ ] Verified `$UbrokerPropertiesPath` exists and is readable
- [ ] Verified `$AsbmanPath` exists and is executable
- [ ] Verified `$AdminServiceName` matches service in `services.msc`
- [ ] Verified `$AdminServerPort` matches port in ubroker.properties
- [ ] Created all required directories (logs, backups, state)
- [ ] Customized broker naming regex to match your convention
- [ ] Tested script manually as Administrator
- [ ] Reviewed log output for errors
- [ ] Verified brokers reach ACTIVE status
- [ ] Verified RQUEUE services start correctly

## Getting Help

If configuration isn't working:

1. Enable verbose logging and check log file
2. Run script manually and review console output
3. Verify all paths with `Test-Path`
4. Check Windows Event Viewer for service errors
5. Open an issue on GitHub with sanitized configuration and log excerpts
