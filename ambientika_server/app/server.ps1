<#
    Ambientika Server: control server for Ambientika Smart units, based on Pode.
      TCP 11000  units (they believe that this is app.ambientika.eu)
      UDP/TCP 53 optional dnsmasq that redirects the units (option dns_enabled)
      UDP 45000-45015 airflow broadcasts of the units, one port per zone
      HTTP 8099  web page and API (Home Assistant ingress)
#>
param(
    [int]$DevicePort = $(if ($env:DEVICE_PORT) { $env:DEVICE_PORT } else { 11000 }),
    [int]$WebPort = $(if ($env:WEB_PORT) { $env:WEB_PORT } else { 8099 }),
    [int]$DnsPort = $(if ($env:DNS_PORT) { $env:DNS_PORT } else { 53 }),
    [int]$AirPort = $(if ($env:AIR_PORT) { $env:AIR_PORT } else { 45000 }),
    [string]$OptionsPath = '/data/options.json'
)
$ErrorActionPreference = 'Stop'
Import-Module Pode -MaximumVersion 2.99.99
foreach ($name in 'Protocol', 'Mqtt', 'Core', 'Zones') { Import-Module "$PSScriptRoot/modules/Ambientika$name.psm1" -Global -Force }

# Stopping the container sends SIGTERM. The worker first hands the units over to their own heat recovery.
Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
public static class AmbExit {
    public static volatile bool Requested;
    static PosixSignalRegistration registration;
    public static void Register() { registration = PosixSignalRegistration.Create(PosixSignal.SIGTERM, c => { c.Cancel = true; Requested = true; }); }
}
'@
[AmbExit]::Register()

$config = Import-AmbConfig -Path $OptionsPath
$config.dns_port = $DnsPort
$config.air_port = $AirPort
$options = @{ DevicePort = $DevicePort; WebPort = $WebPort; Config = $config; Root = $PSScriptRoot }

Start-PodeServer -Threads 4 -RootPath $PSScriptRoot -DisableTermination -DisableConsoleInput -Quiet {
    foreach ($name in 'Protocol', 'Mqtt', 'Core', 'Zones') { Import-PodeModule -Path "$($options.Root)/modules/Ambientika$name.psm1" }
    New-PodeLoggingMethod -Terminal | Enable-PodeErrorLogging -Levels Error, Warning

    $state = New-AmbState -Config $options.Config
    $state.Root = $options.Root
    Import-AmbSetting $state
    Import-AmbCloudCache $state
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
        try { Invoke-AmbWorker $state -StopWhen { [AmbExit]::Requested } }
        catch { Write-AmbLog $state "Worker stopped: $($_.Exception.Message)" error }
        if ([AmbExit]::Requested) { [Environment]::Exit(0) }
    }
    Add-PodeTimer -Name 'worker-watch' -Interval 5 -OnStart -ScriptBlock {
        $state = Get-PodeState -Name 'amb'
        Update-AmbDns $state
        if (([DateTime]::UtcNow - $state.Heartbeat).TotalSeconds -gt 60) {
            $state.Heartbeat = [DateTime]::UtcNow
            $null = Invoke-PodeTask -Name 'worker'
        }
    }

    # Sensors from Home Assistant, also separate from the worker. (A timer named "values" would hide all others in Pode.)
    Add-PodeTimer -Name 'sensors' -Interval 10 -OnStart -ScriptBlock { Update-AmbValue (Get-PodeState -Name 'amb') }

    Add-PodeTimer -Name 'forecast' -Interval 10 -ScriptBlock { Update-AmbForecast (Get-PodeState -Name 'amb') }

    # Units that did not come back after an outage.
    Add-PodeTimer -Name 'lost' -Interval 15 -ScriptBlock {
        $state = Get-PodeState -Name 'amb'
        try { Update-AmbLostUnit $state } catch { Write-AmbLog $state "Search for missing units: $($_.Exception.Message)" warning }
    }

    # Names and zones from the cloud, separate from the worker so that a slow answer delays no command.
    Add-PodeTimer -Name 'cloud' -Interval 60 -OnStart -ScriptBlock { Update-AmbCloud (Get-PodeState -Name 'amb') }

    Add-PodeRoute -Method Get -Path '/' -EndpointName 'web' -ScriptBlock {
        Write-PodeHtmlResponse -Value ([IO.File]::ReadAllText("$((Get-PodeState -Name 'amb').Root)/web/index.html"))
    }
    Add-PodeRoute -Method Get -Path '/health' -EndpointName 'web' -ScriptBlock {
        $ok = Test-AmbHealthy (Get-PodeState -Name 'amb')
        Write-PodeJsonResponse -Value @{ healthy = $ok } -StatusCode $(if ($ok) { 200 } else { 503 })
    }
    Add-PodeRoute -Method Get -Path '/api/state' -EndpointName 'web' -ScriptBlock {
        Write-PodeJsonResponse -Value (Get-AmbOverview (Get-PodeState -Name 'amb')) -Depth 8
    }
    Add-PodeRoute -Method Get -Path '/api/entities' -EndpointName 'web' -ScriptBlock {
        try { Write-PodeJsonResponse -Value (Get-AmbEntityList (Get-PodeState -Name 'amb')) -Depth 4 }
        catch { Write-PodeJsonResponse -Value @() }
    }
    # Settings and all zones at once; the answer contains the first mistake as text.
    Add-PodeRoute -Method Post -Path '/api/zones' -EndpointName 'web' -ScriptBlock {
        if ([string]$WebEvent.Request.ContentType -notlike 'application/json*') {
            Write-PodeJsonResponse -Value @{ error = 'JSON expected' } -StatusCode 415
            return
        }
        try {
            Set-AmbZoneConfig (Get-PodeState -Name 'amb') ($WebEvent.Data | ConvertTo-Json -Depth 8 | ConvertFrom-Json -AsHashtable)
            Write-PodeJsonResponse -Value @{ ok = $true }
        }
        catch { Write-PodeJsonResponse -Value @{ error = $_.Exception.Message } -StatusCode 400 }
    }
    Add-PodeRoute -Method Post -Path '/api/reconnect/:serial' -EndpointName 'web' -ScriptBlock {
        if ([string]$WebEvent.Request.ContentType -notlike 'application/json*') {
            Write-PodeJsonResponse -Value @{ error = 'JSON expected' } -StatusCode 415
            return
        }
        try {
            Update-AmbLostUnit (Get-PodeState -Name 'amb') -Serial ([string]$WebEvent.Parameters['serial']).ToUpperInvariant()
            Write-PodeJsonResponse -Value @{ ok = $true }
        }
        catch { Write-PodeJsonResponse -Value @{ error = $_.Exception.GetBaseException().Message } -StatusCode 400 }
    }
    # Actions: command, test, settings, filter-reset, native, raw. JSON only, so that no foreign web page can submit a form here.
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
                'settings' { Set-AmbUnitSetting $state $device.Serial $data }
                'filter-reset' { Reset-AmbFilter $state $device }
                'native' { Restore-AmbNative $state $device -Role $data['role'] -Zone $data['zone'] }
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
