<#
    Ambientika Server: control server for Ambientika Smart units, based on Pode.
      TCP 11000  units (they believe that this is app.ambientika.eu)
      UDP/TCP 53 optional DNS server that redirects the units (option dns_enabled)
      HTTP 8099  web page and API (Home Assistant ingress)
#>
param(
    [int]$DevicePort = $(if ($env:DEVICE_PORT) { $env:DEVICE_PORT } else { 11000 }),
    [int]$WebPort = $(if ($env:WEB_PORT) { $env:WEB_PORT } else { 8099 }),
    [int]$DnsPort = $(if ($env:DNS_PORT) { $env:DNS_PORT } else { 53 }),
    [string]$OptionsPath = '/data/options.json'
)
$ErrorActionPreference = 'Stop'
Import-Module Pode -MaximumVersion 2.99.99
foreach ($name in 'Protocol', 'Mqtt', 'Dns', 'Core') { Import-Module "$PSScriptRoot/modules/Ambientika$name.psm1" -Global -Force }

$config = Import-AmbConfig -Path $OptionsPath
$config.dns_port = $DnsPort
$options = @{ DevicePort = $DevicePort; WebPort = $WebPort; Config = $config; Root = $PSScriptRoot }

Start-PodeServer -Threads 4 -RootPath $PSScriptRoot -DisableTermination -DisableConsoleInput -Quiet {
    foreach ($name in 'Protocol', 'Mqtt', 'Dns', 'Core') { Import-PodeModule -Path "$($options.Root)/modules/Ambientika$name.psm1" }
    New-PodeLoggingMethod -Terminal | Enable-PodeErrorLogging -Levels Error, Warning

    $state = New-AmbState -Config $options.Config
    $state.Root = $options.Root
    Import-AmbSetting $state
    $null = Set-PodeState -Name 'amb' -Value $state

    Add-PodeEndpoint -Address * -Port $options.DevicePort -Protocol Tcp -Name 'units'
    Add-PodeEndpoint -Address * -Port $options.WebPort -Protocol Http -Name 'web'

    # Units -> server. Every received chunk runs through this block, one at a time per connection.
    Add-PodeVerb -Verb '*' -EndpointName 'units' -ScriptBlock {
        $state = Get-PodeState -Name 'amb'
        try {
            $address = try { [string]$TcpEvent.Request.RemoteEndPoint.Address } catch { '' }
            if (-not $address) { $address = try { [string]$TcpEvent.Request.Handler.RemoteEndPoint.Address } catch { '' } }
            Receive-AmbData $state -ConnectionId ([string]$TcpEvent.ContextId) -Data $TcpEvent.Request.RawBody -Response $TcpEvent.Response -Address ($address -replace '^::ffff:', '')
        }
        catch { Write-AmbLog $state "Unit data: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)" error }
    }

    # MQTT and command queue run in one long task; the timer starts it again if it ever ends.
    Add-PodeTask -Name 'worker' -Timeout -1 -ScriptBlock {
        $state = Get-PodeState -Name 'amb'
        try { Invoke-AmbWorker $state }
        catch { Write-AmbLog $state "Worker stopped: $($_.Exception.Message)" error }
    }
    Add-PodeTask -Name 'dns' -Timeout -1 -ScriptBlock { Invoke-AmbDns (Get-PodeState -Name 'amb') }
    Set-PodeTaskConcurrency -Maximum 4
    Add-PodeTimer -Name 'worker-watch' -Interval 5 -OnStart -ScriptBlock {
        $state = Get-PodeState -Name 'amb'
        if ($state.Config.dns_enabled -and ([DateTime]::UtcNow - $state.DnsHeartbeat).TotalSeconds -gt 20) {
            $state.DnsHeartbeat = [DateTime]::UtcNow
            $null = Invoke-PodeTask -Name 'dns'
        }
        if (([DateTime]::UtcNow - $state.Heartbeat).TotalSeconds -gt 60) {
            $state.Heartbeat = [DateTime]::UtcNow
            $null = Invoke-PodeTask -Name 'worker'
        }
    }

    Add-PodeRoute -Method Get -Path '/' -EndpointName 'web' -ScriptBlock {
        Write-PodeHtmlResponse -Value ([IO.File]::ReadAllText("$((Get-PodeState -Name 'amb').Root)/web/index.html"))
    }
    Add-PodeRoute -Method Get -Path '/health' -EndpointName 'web' -ScriptBlock {
        $ok = Test-AmbHealthy (Get-PodeState -Name 'amb')
        Write-PodeJsonResponse -Value @{ healthy = $ok } -StatusCode $(if ($ok) { 200 } else { 503 })
    }
    Add-PodeRoute -Method Get -Path '/api/state' -EndpointName 'web' -ScriptBlock {
        Write-PodeJsonResponse -Value (Get-AmbOverview (Get-PodeState -Name 'amb')) -Depth 6
    }
    # Actions: command, test, flag, filter-reset, raw. JSON only, so that no foreign web page can submit a form here.
    Add-PodeRoute -Method Post -Path '/api/devices/:serial/:action' -EndpointName 'web' -ScriptBlock {
        $state = Get-PodeState -Name 'amb'
        if ([string]$WebEvent.Request.ContentType -notlike 'application/json*') {
            Write-PodeJsonResponse -Value @{ error = 'JSON expected' } -StatusCode 415
            return
        }
        $device = $null
        if (-not $state.Devices.TryGetValue(([string]$WebEvent.Parameters['serial']).ToUpperInvariant(), [ref]$device)) {
            Write-PodeJsonResponse -Value @{ error = 'unknown unit' } -StatusCode 404
            return
        }
        $data = @{}
        if ($WebEvent.Data) { foreach ($key in @($WebEvent.Data.Keys)) { $data[$key] = [string]$WebEvent.Data[$key] } }
        try {
            switch ($WebEvent.Parameters['action']) {
                'command' { Add-AmbCommand $state $device $data }
                'test' { Send-AmbTestCommand $state $device -Flag $data['flag'] -OperatingMode ([string]$data['operating_mode']) }
                'flag' { Set-AmbCommandFlag $state $device.Serial $data['flag'] }
                'filter-reset' { Reset-AmbFilter $state $device }
                'raw' {
                    if (-not $state.Config.enable_raw_commands) { throw 'raw commands are switched off (option enable_raw_commands)' }
                    Send-AmbFrame $state $device (ConvertFrom-AmbHex $data['hex'])
                }
                default { throw 'unknown action' }
            }
            Write-PodeJsonResponse -Value @{ ok = $true }
        }
        catch { Write-PodeJsonResponse -Value @{ error = $_.Exception.Message } -StatusCode 400 }
    }
}
