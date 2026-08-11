[CmdletBinding()]
param(
  [ValidateSet('start', 'stop', 'restart', 'install-task', 'remove-task')]
  [string]$Action = 'start',
  [string]$Port = '3000'
)

$ErrorActionPreference = 'Stop'

$projectDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
$distCli = Join-Path $projectDir 'dist\cli.js'
$pidFile = Join-Path $projectDir '.opencode-sync-webui.pid'
$logDir = Join-Path $projectDir 'logs'
$stdoutLog = Join-Path $logDir 'webui.stdout.log'
$stderrLog = Join-Path $logDir 'webui.stderr.log'
$taskName = 'opencode-sync-webui'
$scriptPath = Join-Path $projectDir 'webui.ps1'
$cliMarker = [System.IO.Path]::GetFullPath($distCli).Replace('/', '\').ToLowerInvariant()

# Startup configuration. Existing process environment variables take precedence;
# these defaults make the scheduled task self-contained when they are absent.
$startupStorageDir = if ([string]::IsNullOrWhiteSpace($env:OPENCODE_STORAGE_DIR)) {
  Join-Path $env:USERPROFILE '.local\share\opencode\storage'
} else {
  $env:OPENCODE_STORAGE_DIR
}
$startupSyncDir = if ([string]::IsNullOrWhiteSpace($env:OPENCODE_SYNC_DIR)) {
  Join-Path $env:USERPROFILE 'opencode-sync-data'
} else {
  $env:OPENCODE_SYNC_DIR
}
$startupCodexHome = if ([string]::IsNullOrWhiteSpace($env:CODEX_HOME)) {
  Join-Path $env:USERPROFILE '.codex'
} else {
  $env:CODEX_HOME
}

$env:OPENCODE_STORAGE_DIR = $startupStorageDir
$env:OPENCODE_SYNC_DIR = $startupSyncDir
$env:CODEX_HOME = $startupCodexHome

function Get-ManagedWebProcess {
  if (-not (Test-Path -LiteralPath $pidFile -PathType Leaf)) {
    return $null
  }

  $rawId = (Get-Content -LiteralPath $pidFile -Raw).Trim()
  if ($rawId -notmatch '^\d+$') {
    return $null
  }

  $processId = [int]$rawId
  $candidate = $null
  try {
    $candidate = Get-CimInstance Win32_Process -Filter "ProcessId = $processId" -ErrorAction Stop
  } catch {
    # Some scheduled-task contexts cannot query Win32_Process command lines.
  }

  if ($candidate -and $candidate.CommandLine) {
    $commandLine = ($candidate.CommandLine -replace '/', '\').ToLowerInvariant()
    if ($commandLine.Contains($cliMarker)) {
      return $candidate
    }
  }

  $process = Get-Process -Id $processId -ErrorAction SilentlyContinue
  if ($process -and $process.ProcessName -eq 'node') {
    $pidTimestamp = (Get-Item -LiteralPath $pidFile).LastWriteTime
    if ($process.StartTime -ge $pidTimestamp.AddMinutes(-1) -and $process.StartTime -le $pidTimestamp.AddSeconds(10)) {
      return [pscustomobject]@{ ProcessId = $process.Id }
    }
  }

  return $null
}

function Get-ListeningProcessId {
  $pattern = "^\s*TCP\s+\S+:$Port\s+\S+\s+LISTENING\s+(\d+)\s*$"
  foreach ($line in (& netstat.exe -ano -p TCP 2>$null)) {
    if ($line -match $pattern) {
      return [int]$Matches[1]
    }
  }
  return $null
}

function Test-WebUiHealthy {
  try {
    $response = Invoke-WebRequest `
      -Uri "http://127.0.0.1:$Port/api/sources" `
      -UseBasicParsing `
      -TimeoutSec 2 `
      -ErrorAction Stop
    return $response.StatusCode -eq 200 -and $response.Content.Contains('"sources"')
  } catch {
    return $false
  }
}

function Get-LogTail {
  $lines = @()
  if (Test-Path -LiteralPath $stdoutLog -PathType Leaf) {
    $lines += Get-Content -LiteralPath $stdoutLog -Tail 20
  }
  if (Test-Path -LiteralPath $stderrLog -PathType Leaf) {
    $lines += Get-Content -LiteralPath $stderrLog -Tail 20
  }
  if ($lines.Count -eq 0) {
    return '(no log output)'
  }
  return ($lines -join [Environment]::NewLine)
}

function Save-ManagedPid([int]$ProcessId) {
  Set-Content -LiteralPath $pidFile -Value $ProcessId -NoNewline
}

function Adopt-HealthyWebUi {
  if (-not (Test-WebUiHealthy)) {
    return $null
  }

  $listeningProcessId = Get-ListeningProcessId
  if ($listeningProcessId) {
    Save-ManagedPid $listeningProcessId
    return [pscustomobject]@{ ProcessId = $listeningProcessId }
  }

  return $null
}

function Wait-WebUiHealthy($WebProcess, [int]$TimeoutSeconds = 20) {
  $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
  while ([DateTime]::UtcNow -lt $deadline) {
    $WebProcess.Refresh()
    if ($WebProcess.HasExited) {
      return $false
    }
    if (Test-WebUiHealthy) {
      return $true
    }
    Start-Sleep -Milliseconds 500
  }

  return $false
}

function Stop-HealthyWebUiByPort {
  if (-not (Test-WebUiHealthy)) {
    return $false
  }

  $listeningProcessId = Get-ListeningProcessId
  if ($listeningProcessId) {
    Stop-Process -Id $listeningProcessId -Force
    Write-Output "OpenCode Sync Web UI stopped (PID $listeningProcessId)."
    return $true
  }

  return $false
}

function Get-RunningWebProcess {
  $managedProcess = Get-ManagedWebProcess
  if ($managedProcess) {
    return $managedProcess
  }

  $adoptedProcess = Adopt-HealthyWebUi
  if ($adoptedProcess) {
    return $adoptedProcess
  }

  return $null
}

function Assert-PortAvailable {
  $listeningProcessId = Get-ListeningProcessId
  if ($listeningProcessId) {
    throw "Port $Port is already occupied by PID $listeningProcessId, but it is not a healthy OpenCode Sync Web UI."
  }
}

function Remove-PidFile {
  if (Test-Path -LiteralPath $pidFile -PathType Leaf) {
    Remove-Item -LiteralPath $pidFile -Force
  }
}

function Build-Project {
  Push-Location -LiteralPath $projectDir
  try {
    & npm.cmd run build
    if ($LASTEXITCODE -ne 0) {
      throw "Build failed with exit code $LASTEXITCODE."
    }
  } finally {
    Pop-Location
  }
}

function Start-WebUi {
  if (-not (Test-Path -LiteralPath $distCli -PathType Leaf)) {
    throw "Built CLI not found: $distCli. Run npm.cmd run build first."
  }

  $managedProcess = Get-RunningWebProcess
  if ($managedProcess) {
    Write-Output "OpenCode Sync Web UI is already running (PID $($managedProcess.ProcessId))."
    return
  }

  Remove-PidFile
  Assert-PortAvailable
  New-Item -ItemType Directory -Path $logDir -Force | Out-Null

  $nodePath = (Get-Command node.exe -ErrorAction Stop).Source
  $cliArgument = '"' + $distCli + '"'
  $webProcess = Start-Process `
    -FilePath $nodePath `
    -ArgumentList @($cliArgument, 'serve', '--port', $Port) `
    -WorkingDirectory $projectDir `
    -RedirectStandardOutput $stdoutLog `
    -RedirectStandardError $stderrLog `
    -WindowStyle Hidden `
    -PassThru

  if (-not (Wait-WebUiHealthy $webProcess)) {
    $webProcess.Refresh()
    if (-not $webProcess.HasExited) {
      Stop-Process -Id $webProcess.Id -Force
    }
    throw "OpenCode Sync Web UI failed its startup health check. Logs:`n$(Get-LogTail)"
  }

  Save-ManagedPid $webProcess.Id
  Write-Output "OpenCode Sync Web UI started (PID $($webProcess.Id), port $Port)."
  Write-Output "Logs: $stdoutLog and $stderrLog"
}

function Stop-WebUi {
  $managedProcess = Get-ManagedWebProcess
  if ($managedProcess) {
    Stop-Process -Id ([int]$managedProcess.ProcessId) -Force
    Write-Output "OpenCode Sync Web UI stopped (PID $($managedProcess.ProcessId))."
  } elseif (Stop-HealthyWebUiByPort) {
    # The healthy instance was adopted by port because its PID file was stale.
  } else {
    Write-Output 'OpenCode Sync Web UI is not running or its PID file is stale.'
  }

  Remove-PidFile
}

function Install-StartupTask {
  $userId = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
  $taskArguments = "-NoProfile -ExecutionPolicy Bypass -File `"$scriptPath`" -Action start -Port $Port"
  $taskAction = New-ScheduledTaskAction -Execute 'PowerShell.exe' -Argument $taskArguments
  $taskTrigger = New-ScheduledTaskTrigger -AtLogOn -User $userId
  $taskPrincipal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Limited
  $taskSettings = New-ScheduledTaskSettingsSet -StartWhenAvailable

  Register-ScheduledTask `
    -TaskName $taskName `
    -Action $taskAction `
    -Trigger $taskTrigger `
    -Principal $taskPrincipal `
    -Settings $taskSettings `
    -Description 'Start the OpenCode Sync Web UI at user logon.' `
    -Force | Out-Null

  Write-Output "Startup task '$taskName' has been registered for $userId."
  Write-Output "It will use the user's OPENCODE_* and CODEX_HOME environment variables."
}

function Remove-StartupTask {
  Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
  Write-Output "Startup task '$taskName' has been removed if it existed."
}

switch ($Action) {
  'start' { Start-WebUi }
  'stop' { Stop-WebUi }
  'restart' {
    Build-Project
    Stop-WebUi
    Start-WebUi
  }
  'install-task' { Install-StartupTask }
  'remove-task' { Remove-StartupTask }
}
