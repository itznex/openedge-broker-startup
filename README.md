# Progress OpenEdge Broker Startup Script

A robust PowerShell script for managing Progress OpenEdge broker startup with intelligent AdminService management, port verification, and optional custom service integration.

## Overview

This script solves a common problem with Progress OpenEdge environments: ensuring brokers start in the correct order with proper verification at each step. It also supports starting custom Windows services that depend on brokers (such as queue services, custom middleware, etc.).

### Key Features

- **Intelligent Mode Detection**: Automatically detects changes to `ubroker.properties` and rebuilds broker lists
- **Port Verification**: Ensures AdminService fully releases port 20931 before restart (solves race condition issues)
- **Force-Kill Safety Net**: Automatically recovers from stuck Java processes
- **RMI Health Checks**: Verifies AdminService RMI interface is responding before starting brokers
- **Retry Logic**: Built-in retry mechanisms for transient failures
- **Comprehensive Logging**: Timestamped logs with INFO/WARN/ERROR levels

## Problem Solved

Progress OpenEdge AdminService runs as a Java process that binds to port 20931 (RMI). When stopping and restarting the service, Windows reports the service as "Stopped" but the underlying Java process can take additional time to release the port binding. This causes startup failures when the new AdminService instance tries to bind to the same port.

**This script solves that problem** by:
1. Polling for port release after service stop (up to 120 seconds)
2. Automatically force-killing stuck Java processes after timeout
3. Verifying port is freed before starting AdminService
4. Testing RMI interface readiness before starting brokers

### Deployment Results

Tested on 70 production servers with 97% success rate on first deployment. The 3% edge case (stuck Java processes) is now handled automatically with force-kill logic.

## Architecture

### Two Operating Modes

#### Discovery Mode
Triggered when `ubroker.properties` has changed since last run:
- Parses `ubroker.properties` for `[UBroker.AS.*]` sections with `autoStart=1`
- Derives database and AppService names
- Rebuilds `DBNames.txt` and `AppServiceNames.txt`
- Flips `autoStart=1` to `autoStart=0` (takes manual control)
- Creates timestamped backup of `ubroker.properties`

#### Steady-State Mode
Triggered when `ubroker.properties` is unchanged:
- Loads existing `DBNames.txt` and `AppServiceNames.txt`
- Skips file parsing and modification
- Proceeds directly to service startup

### Startup Flow

```
1. Service Preflight
   ├── Stop AdminService + verify port 20931 released (120s timeout)
   │   └── Force-kill stuck Java process if timeout
   ├── Start AdminService
   ├── Verify port binding (10s timeout)
   └── Test RMI interface with asbman -query (120s timeout)

2. Custom Service Cleanup (optional)
   └── Stop all dependent services and set to Manual
   └── Example: Services like RQUEUE-*, MyApp-*, etc.

3. Broker Startup (for each broker)
   ├── Start broker with asbman -start
   ├── Poll until "Broker Status : ACTIVE" (60s timeout, 3 retries)
   └── Start corresponding custom service (if configured)

4. Final Steps
   └── Start DAS service (if present)
```

## Custom Service Integration

**Important:** This script includes support for managing custom Windows services that depend on brokers. This is **optional** and can be customized or removed based on your environment.

### Example Use Case: RQUEUE Services

The script includes an example where services named `RQUEUE-<dbname>` are started after their corresponding broker becomes ACTIVE. This pattern can be adapted for:

- Queue management services
- Custom middleware services
- Integration services
- Monitoring agents
- Any service that requires a broker to be running first

### Customizing Service Names

**Easy way (using parameters):**

```powershell
# Default pattern (RQUEUE-*)
.\Start-OpenEdgeBrokers.ps1

# Custom pattern - MyApp-*
.\Start-OpenEdgeBrokers.ps1 -CustomServicePattern 'MyApp-{0}'
# Creates: MyApp-production, MyApp-test, etc.

# Custom pattern - *Queue
.\Start-OpenEdgeBrokers.ps1 -CustomServicePattern '{0}Queue'
# Creates: productionQueue, testQueue, etc.

# Disable custom services entirely
.\Start-OpenEdgeBrokers.ps1 -SkipCustomServices
```

**Advanced way (editing script default):**

Change line 62 in the script to set a different default:

```powershell
[Parameter()]
[string]$CustomServicePattern = 'MyApp-{0}',  # Your default pattern
```

## Configuration

Edit the configuration section at the top of the script:

```powershell
# Full path to ubroker.properties
$UbrokerPropertiesPath = 'C:\Progress\OpenEdge\properties\ubroker.properties'

# Paths to the DB and AppService name lists
$DatabaseNamesFilePath   = 'C:\ProgramData\RQStartup\DBNames.txt'
$AppServiceNamesFilePath = 'C:\ProgramData\RQStartup\AppServiceNames.txt'

# Path to the state file (fingerprint storage)
$StateFilePath = 'C:\ProgramData\RQStartup\rqstartup.state.json'

# Path to asbman (bat or exe)
$AsbmanPath = 'C:\Progress\OpenEdge\bin\asbman.bat'

# AdminService Windows service name (check your services.msc)
$AdminServiceName = 'AdminService11.7(64-bit)'

# DAS Windows service name
$DasServiceName = 'DAS'

# AdminServer RMI port (default is 20931)
$AdminServerPort = 20931

# Backup directory for ubroker.properties snapshots
$UbrokerBackupDirectory = 'C:\ProgramData\RQStartup\backups'

# Timeouts (in seconds)
$BrokerWaitTimeoutSeconds     = 60   # Wait for broker to become ACTIVE
$BrokerPollIntervalSeconds    = 5    # Poll interval for broker status
$AdminServiceStopWaitSeconds  = 120  # Wait for port release (before force-kill)
$AdminServiceStartWaitSeconds = 60   # Wait for service to reach Running

# Logging
$EnableLogging = $true
$LogDirectory  = 'C:\ProgramData\RQStartup\logs'
```

### Broker Naming Convention

The script derives database names from broker names using this regex pattern:

```powershell
# Example: "rproduction01" → database "production"
$nameMatch = [regex]::Match($appServiceName, '^r(?<dbname>[a-z0-9]+?)[0-9]+$', 'IgnoreCase')
```

**Customize this pattern** in the `New-BrokerListsFromUbrokerProperties` function to match your naming convention.

## Installation

### 1. Initial Setup

```powershell
# Create required directories
New-Item -ItemType Directory -Path "C:\ProgramData\RQStartup" -Force
New-Item -ItemType Directory -Path "C:\ProgramData\RQStartup\logs" -Force
New-Item -ItemType Directory -Path "C:\ProgramData\RQStartup\backups" -Force

# Copy script to a permanent location
Copy-Item "Start-OpenEdgeBrokers.ps1" "C:\Scripts\Start-OpenEdgeBrokers.ps1"
```

### 2. Create Scheduled Task (Run at Startup)

```powershell
# Default: includes RQUEUE service management
$action = New-ScheduledTaskAction -Execute "powershell.exe" `
    -Argument "-ExecutionPolicy Bypass -File C:\Scripts\Start-OpenEdgeBrokers.ps1"

# Or skip custom services (brokers only)
$action = New-ScheduledTaskAction -Execute "powershell.exe" `
    -Argument "-ExecutionPolicy Bypass -File C:\Scripts\Start-OpenEdgeBrokers.ps1 -SkipCustomServices"

$trigger = New-ScheduledTaskTrigger -AtStartup

$principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -RunLevel Highest

Register-ScheduledTask -TaskName "ProgressBrokerStartup" `
    -Action $action `
    -Trigger $trigger `
    -Principal $principal `
    -Description "Start Progress OpenEdge brokers in controlled order with AdminService verification"
```

### 3. Manual Execution (Testing)

```powershell
# Run as Administrator
powershell.exe -ExecutionPolicy Bypass -File "C:\Scripts\Start-OpenEdgeBrokers.ps1"

# Or with parameters
powershell.exe -ExecutionPolicy Bypass -File "C:\Scripts\Start-OpenEdgeBrokers.ps1" -SkipCustomServices
```

## Usage

### Basic Usage

```powershell
# Default: Manages AdminService, brokers, and RQUEUE-* services
.\Start-OpenEdgeBrokers.ps1

# Skip custom services (only manage AdminService and brokers)
.\Start-OpenEdgeBrokers.ps1 -SkipCustomServices

# Use custom service naming pattern
.\Start-OpenEdgeBrokers.ps1 -CustomServicePattern 'MyApp-{0}'
# This will manage services like: MyApp-production, MyApp-test, etc.

# Disable custom services by passing empty pattern
.\Start-OpenEdgeBrokers.ps1 -CustomServicePattern ''
```

### First Run (Discovery Mode)

On the first run, the script will:
1. Parse `ubroker.properties`
2. Create `DBNames.txt` and `AppServiceNames.txt`
3. Modify `ubroker.properties` (backup created automatically)
4. Start all discovered brokers and services

### Subsequent Runs (Steady-State Mode)

On subsequent runs (if `ubroker.properties` hasn't changed):
1. Load existing broker lists from `DBNames.txt` and `AppServiceNames.txt`
2. Start brokers and services in the same order

### Forcing Discovery Mode

To force a fresh discovery (e.g., after adding new brokers):
1. Delete the state file: `C:\ProgramData\RQStartup\rqstartup.state.json`
2. Run the script again

OR

Modify `ubroker.properties` (the hash will change, triggering Discovery mode automatically)

## Logging

Logs are written to: `C:\ProgramData\RQStartup\logs\rqstartup_YYYYMM.log`

Example log entries:
```
[2025-11-26 08:15:32] [INFO] ===== rqstartup.ps1 starting =====
[2025-11-26 08:15:33] [INFO] Mode decision: SteadyState
[2025-11-26 08:15:34] [INFO] Stopping service 'AdminService11.7(64-bit)' and waiting for port 20931 release...
[2025-11-26 08:15:39] [INFO] Service 'AdminService11.7(64-bit)' stopped and port 20931 released.
[2025-11-26 08:15:40] [INFO] Starting AdminService 'AdminService11.7(64-bit)'...
[2025-11-26 08:15:45] [INFO] AdminService successfully bound to port 20931 (PID 7432: java)
[2025-11-26 08:15:55] [INFO] AdminService ready and responding to asbman queries.
[2025-11-26 08:16:10] [INFO] Broker 'rproduction01' is ACTIVE
[2025-11-26 08:16:11] [INFO] Starting custom service 'RQUEUE-production'...
```

**Note:** The custom service lines (RQUEUE in this example) are optional and depend on your configuration.

## Troubleshooting

### AdminService won't start

**Symptom**: `Port 20931 held by PID xxx (java)`

**Solution**: The script automatically handles this with force-kill after 120 seconds. If you see this message repeatedly, check for:
- Another application using port 20931
- Corrupted Java processes requiring manual cleanup

### Brokers fail to start

**Symptom**: `Broker 'xxx' did not become ACTIVE after 3 attempts`

**Solution**:
1. Check broker logs in Progress OpenEdge logs directory
2. Verify database connections are valid
3. Ensure sufficient system resources (memory, disk)
4. Check for port conflicts

### Discovery mode not detecting brokers

**Symptom**: `No database or app service names discovered`

**Solution**:
1. Verify `ubroker.properties` path is correct
2. Check that brokers have `autoStart=1` in their sections
3. Verify broker naming convention matches the regex pattern in `New-BrokerListsFromUbrokerProperties`

## Requirements

- Windows Server (tested on Server 2016+)
- PowerShell 5.1 or higher
- Progress OpenEdge 11.7+ (may work with earlier versions)
- Administrative privileges (required for service control)

## Key Functions

| Function | Purpose |
|----------|---------|
| `Stop-AdminServiceAndWaitForPort` | Stops AdminService and polls until port 20931 is released; force-kills stuck processes |
| `Wait-AdminServiceReady` | Tests AdminService RMI interface with `asbman -query` until responsive |
| `Get-PortOwnerInfo` | Identifies which process is listening on a specific port |
| `Start-ProgressBrokerAndRqueue` | Starts a broker and waits for ACTIVE status, then starts its RQUEUE service |
| `New-BrokerListsFromUbrokerProperties` | Parses ubroker.properties and builds broker lists (Discovery mode) |

## Advanced Configuration

### Custom Broker Naming

If your brokers don't follow the `r<dbname><number>` pattern, modify this section in `New-BrokerListsFromUbrokerProperties`:

```powershell
# Example: Extract DB name from broker "AppServer_Production_01" → "Production"
$nameMatch = [regex]::Match($appServiceName, '^AppServer_(?<dbname>[^_]+)_[0-9]+$', 'IgnoreCase')
```

### Timeout Tuning

Adjust timeouts based on your environment:

```powershell
# For slower servers or heavy load
$AdminServiceStopWaitSeconds  = 180  # 3 minutes before force-kill
$BrokerWaitTimeoutSeconds     = 120  # 2 minutes per broker

# For faster servers
$AdminServiceStopWaitSeconds  = 60   # 1 minute before force-kill
$BrokerWaitTimeoutSeconds     = 30   # 30 seconds per broker
```

## Contributing

Contributions are welcome! Please:
1. Fork the repository
2. Create a feature branch
3. Test thoroughly on your Progress OpenEdge environment
4. Submit a pull request with clear description of changes

## License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.

## Acknowledgments

- Developed to solve real-world Progress OpenEdge startup reliability issues
- Tested across 70+ production servers
- Built with defensive programming and robust error handling

## Support

For issues, questions, or suggestions:
- Open an issue on GitHub
- Include log excerpts and your configuration (sanitized)
- Specify your Progress OpenEdge version and Windows Server version
