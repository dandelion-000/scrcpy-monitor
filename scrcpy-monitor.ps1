$ErrorActionPreference = 'Stop'

$scrcpy = 'scrcpy'
$scanInterval = 2
$loopSleepMs = 500
$firstDelay = 10
$nextDelay = 3
$relaunchCooldown = 5

$script:stopRequested = $false
$script:isShuttingDown = $false
$script:shutdownNoticePrinted = $false
$script:nextScanAt = Get-Date
$script:nextAllowedLaunchAt = Get-Date
$script:hasEverLaunched = $false

$script:consoleLock = New-Object object
$script:managedProcesses = @{}
$script:lastLaunchTime = @{}
$script:queued = @{}
$script:queue = [System.Collections.Generic.Queue[string]]::new()

$logRoot = Join-Path $PSScriptRoot 'logs'
$null = New-Item -ItemType Directory -Force -Path $logRoot

$commonArgs = @(
    '-Sw'
    '--no-audio'
    '--window-borderless'
    '--window-x', '0'
    '--window-y', '0'
    '-m', '900'
)

function Write-SafeLine {
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Text = ''
    )

    [System.Threading.Monitor]::Enter($script:consoleLock)
    try {
        Write-Host $Text
    }
    finally {
        [System.Threading.Monitor]::Exit($script:consoleLock)
    }
}

function Write-MonitorLog {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message
    )

    $time = Get-Date -Format 'HH:mm:ss'
    Write-SafeLine "[$time] [Monitor] $Message"
}

function Write-MonitorBlock {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message
    )

    $time = Get-Date -Format 'HH:mm:ss'
    Write-SafeLine ''
    Write-SafeLine '============================================================'
    Write-SafeLine "[$time] [Monitor] $Message"
    Write-SafeLine '============================================================'
    Write-SafeLine ''
}

function Write-DeviceLog {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Serial,

        [Parameter(Mandatory = $true)]
        [string]$Line
    )

    $time = Get-Date -Format 'HH:mm:ss'
    Write-SafeLine "[$time] [$Serial Log] $Line"
}

function Test-CommandExists {
    param([string]$Name)
    return [bool](Get-Command $Name -ErrorAction SilentlyContinue)
}

function Get-AdbDeviceSerials {
    $lines = & adb devices
    foreach ($line in ($lines | Select-Object -Skip 1)) {
        if ($line -match '^\s*(\S+)\s+device\s*$') {
            $matches[1]
        }
    }
}

function Get-ExistingScrcpySerials {
    $result = @{}
    $procs = Get-CimInstance Win32_Process -Filter "Name = 'scrcpy.exe'" -ErrorAction SilentlyContinue

    foreach ($proc in $procs) {
        $cmd = [string]$proc.CommandLine
        if (-not $cmd) {
            continue
        }

        if ($cmd -match '(?:^|\s)(?:-s|--serial)\s+("([^"]+)"|''([^'']+)''|(\S+))') {
            $serial = $matches[2]
            if (-not $serial) { $serial = $matches[3] }
            if (-not $serial) { $serial = $matches[4] }

            if ($serial) {
                $result[$serial] = $true
            }
        }
    }

    return $result
}

function Flush-DeviceLogFile {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Serial,

        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [long]$Offset,

        [Parameter(Mandatory = $false)]
        [string]$Remainder = ''
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        return @{
            Offset = $Offset
            Remainder = $Remainder
        }
    }

    $fs = $null

    try {
        $fs = [System.IO.File]::Open(
            $Path,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::ReadWrite
        )

        if ($fs.Length -lt $Offset) {
            $Offset = 0
            $Remainder = ''
        }

        $null = $fs.Seek($Offset, [System.IO.SeekOrigin]::Begin)
        $remaining = $fs.Length - $Offset

        if ($remaining -le 0) {
            return @{
                Offset = [int64]$fs.Length
                Remainder = $Remainder
            }
        }

        $buffer = New-Object byte[] ([int]$remaining)
        $readCount = $fs.Read($buffer, 0, [int]$remaining)
        $newOffset = [int64]$fs.Position

        if ($readCount -le 0) {
            return @{
                Offset = $newOffset
                Remainder = $Remainder
            }
        }

        $text = $Remainder + [System.Text.Encoding]::UTF8.GetString($buffer, 0, $readCount)
        $parts = [regex]::Split($text, "`r`n|`n")
        $endsWithNewline = $text.EndsWith("`n")

        if ($endsWithNewline) {
            $complete = @($parts | Where-Object { $_ -ne '' })
            $newRemainder = ''
        }
        else {
            if ($parts.Count -gt 1) {
                $complete = @($parts[0..($parts.Count - 2)] | Where-Object { $_ -ne '' })
            }
            else {
                $complete = @()
            }
            $newRemainder = $parts[-1]
        }

        foreach ($line in $complete) {
            Write-DeviceLog -Serial $Serial -Line $line
        }

        return @{
            Offset = $newOffset
            Remainder = $newRemainder
        }
    }
    finally {
        if ($fs) {
            $fs.Dispose()
        }
    }
}

function Flush-ManagedProcessLogs {
    param(
        [Parameter(Mandatory = $false)]
        [string]$Serial
    )

    $serials = if ($Serial) { @($Serial) } else { @($script:managedProcesses.Keys) }

    foreach ($s in $serials) {
        if (-not $script:managedProcesses.ContainsKey($s)) {
            continue
        }

        $entry = $script:managedProcesses[$s]

        $outResult = Flush-DeviceLogFile -Serial $s -Path $entry.OutPath -Offset $entry.OutOffset -Remainder $entry.OutRemainder
        $entry.OutOffset = $outResult.Offset
        $entry.OutRemainder = $outResult.Remainder

        $errResult = Flush-DeviceLogFile -Serial $s -Path $entry.ErrPath -Offset $entry.ErrOffset -Remainder $entry.ErrRemainder
        $entry.ErrOffset = $errResult.Offset
        $entry.ErrRemainder = $errResult.Remainder
    }
}

function Cleanup-ExitedManagedProcesses {
    $serials = @($script:managedProcesses.Keys)

    foreach ($serial in $serials) {
        if (-not $script:managedProcesses.ContainsKey($serial)) {
            continue
        }

        Flush-ManagedProcessLogs -Serial $serial

        $entry = $script:managedProcesses[$serial]
        $proc = $entry.Process

        if ($proc -and $proc.HasExited) {
            Write-MonitorBlock "设备 $serial 的投屏进程已退出，ExitCode=$($proc.ExitCode)"
            try { $proc.Dispose() } catch {}
            $script:managedProcesses.Remove($serial)
        }
    }
}

function Start-ScrcpyManaged {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Serial
    )

    $deviceLogDir = Join-Path $logRoot $Serial
    $null = New-Item -ItemType Directory -Force -Path $deviceLogDir

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $outLog = Join-Path $deviceLogDir "$stamp.out.log"
    $errLog = Join-Path $deviceLogDir "$stamp.err.log"

    $args = @('-s', $Serial) + $commonArgs + @('--window-title', $Serial)

    $proc = Start-Process `
        -FilePath $scrcpy `
        -ArgumentList $args `
        -RedirectStandardOutput $outLog `
        -RedirectStandardError $errLog `
        -NoNewWindow `
        -PassThru

    $script:managedProcesses[$Serial] = @{
        Process = $proc
        OutPath = $outLog
        ErrPath = $errLog
        OutOffset = 0L
        ErrOffset = 0L
        OutRemainder = ''
        ErrRemainder = ''
    }

    $script:lastLaunchTime[$Serial] = Get-Date
}

function Stop-AllScrcpy {
    try {
        Get-Process -Name scrcpy -ErrorAction SilentlyContinue | Stop-Process -Force
    }
    catch {}
}

if (-not (Test-CommandExists 'adb')) {
    Write-Host '未找到 adb，请先把 adb 加入 PATH。'
    return
}

if (-not (Test-CommandExists $scrcpy)) {
    Write-Host '未找到 scrcpy，请先把 scrcpy 加入 PATH。'
    return
}

$cancelHandler = [ConsoleCancelEventHandler]{
    param($sender, $eventArgs)

    $eventArgs.Cancel = $true
    $script:stopRequested = $true
    $script:isShuttingDown = $true

    $script:queue = [System.Collections.Generic.Queue[string]]::new()
    $script:queued = @{}

    $script:nextScanAt = [datetime]::MaxValue
    $script:nextAllowedLaunchAt = [datetime]::MaxValue
}

[Console]::add_CancelKeyPress($cancelHandler)

try {
    Write-MonitorBlock "守护已启动，扫描间隔 ${scanInterval}s。按 Ctrl+C 停止。"

    while (-not $script:stopRequested) {
        Cleanup-ExitedManagedProcesses
        Flush-ManagedProcessLogs

        if ($script:isShuttingDown -and -not $script:shutdownNoticePrinted) {
            $script:shutdownNoticePrinted = $true
            Write-MonitorBlock '检测到 Ctrl+C，停止调度并准备关闭全部 scrcpy...'
        }

        if ($script:stopRequested) {
            break
        }

        if ((-not $script:isShuttingDown) -and ((Get-Date) -ge $script:nextScanAt)) {
            $now = Get-Date
            $online = @(Get-AdbDeviceSerials)
            $running = Get-ExistingScrcpySerials

            foreach ($serial in $online) {
                if ($script:stopRequested) {
                    break
                }

                if ($running.ContainsKey($serial)) {
                    continue
                }

                if ($script:managedProcesses.ContainsKey($serial)) {
                    continue
                }

                if ($script:queued.ContainsKey($serial)) {
                    continue
                }

                if ($script:lastLaunchTime.ContainsKey($serial)) {
                    $elapsed = ($now - $script:lastLaunchTime[$serial]).TotalSeconds
                    if ($elapsed -lt $relaunchCooldown) {
                        continue
                    }
                }

                $script:queue.Enqueue($serial)
                $script:queued[$serial] = $true
                Write-MonitorLog "发现未投屏设备，已入队：$serial"
            }

            $script:nextScanAt = (Get-Date).AddSeconds($scanInterval)
        }

        if ($script:stopRequested) {
            break
        }

        if ((-not $script:isShuttingDown) -and $script:queue.Count -gt 0 -and (Get-Date) -ge $script:nextAllowedLaunchAt) {
            while ($script:queue.Count -gt 0) {
                if ($script:stopRequested) {
                    break
                }

                $candidate = $script:queue.Dequeue()
                $script:queued.Remove($candidate) | Out-Null

                $onlineNow = (@(Get-AdbDeviceSerials) -contains $candidate)
                $runningNow = (Get-ExistingScrcpySerials).ContainsKey($candidate) -or $script:managedProcesses.ContainsKey($candidate)

                $cooldownOk = $true
                if ($script:lastLaunchTime.ContainsKey($candidate)) {
                    $elapsed = ((Get-Date) - $script:lastLaunchTime[$candidate]).TotalSeconds
                    if ($elapsed -lt $relaunchCooldown) {
                        $cooldownOk = $false
                    }
                }

                if (-not $onlineNow -or $runningNow -or -not $cooldownOk) {
                    continue
                }

                Write-MonitorBlock "开始启动设备投屏：$candidate"

                try {
                    Start-ScrcpyManaged -Serial $candidate
                }
                catch {
                    Write-MonitorBlock "启动失败：$candidate；原因：$($_.Exception.Message)"
                    $script:lastLaunchTime[$candidate] = Get-Date
                    break
                }

                if (-not $script:hasEverLaunched) {
                    $script:hasEverLaunched = $true
                    $script:nextAllowedLaunchAt = (Get-Date).AddSeconds($firstDelay)
                    Write-MonitorBlock "首次设备已发起投屏。进入首启保护期，调度器等待 $firstDelay 秒后，再处理后续设备。"
                }
                elseif ($script:queue.Count -gt 0) {
                    $script:nextAllowedLaunchAt = (Get-Date).AddSeconds($nextDelay)
                    Write-MonitorBlock "当前设备已发起投屏。调度器等待 $nextDelay 秒后，再处理下一台设备。"
                }
                else {
                    $script:nextAllowedLaunchAt = Get-Date
                }

                break
            }
        }

        if ($script:stopRequested) {
            break
        }

        Start-Sleep -Milliseconds $loopSleepMs
    }
}
catch {
    Write-MonitorBlock "脚本发生异常：$($_.Exception.Message)"
}
finally {
    $script:stopRequested = $true
    $script:isShuttingDown = $true
    $script:queue = [System.Collections.Generic.Queue[string]]::new()
    $script:queued = @{}

    [Console]::remove_CancelKeyPress($cancelHandler)
    Flush-ManagedProcessLogs
    Stop-AllScrcpy
    Write-MonitorBlock '已停止全部 scrcpy，守护退出。'
}