<#
    Device registry, command planning, Home Assistant discovery and the worker
    that connects everything. All state lives in the hashtable created by
    New-AmbState, because every Pode runspace loads its own copy of this module.
#>
Set-StrictMode -Version 3.0

$script:Version = '0.14.0'
# Settings that the official app offers in each mode; all other modes take none.
$script:ModeSettings = @{
    smart             = @('light_sensor_level')
    auto              = @('humidity_level', 'light_sensor_level')
    heat_recovery     = @('fan_speed')
    surveillance      = @('humidity_level')
    extraction        = @('fan_speed')
    intake            = @('fan_speed')
    master_slave_flow = @('fan_speed')
    slave_master_flow = @('fan_speed')
}
$script:Speeds = @('low', 'medium', 'high')
$script:HumidityPercent = [ordered]@{ dry = 40; normal = 60; moist = 75 }
$script:LogLevels = @{ debug = 0; info = 1; warning = 2; error = 3 }

#region state and log

function New-AmbState {
    param([hashtable]$Config = @{})
    $defaults = @{
        mqtt_host = ''; mqtt_port = 1883; mqtt_username = ''; mqtt_password = ''
        base_topic = 'ambientika'; discovery_prefix = 'homeassistant'; language = 'de'
        silent_commands = $true; devices = @(); stale_timeout = 100; command_delay_ms = 300
        weather_temperature_entity = ''; weather_humidity_entity = ''
        enable_raw_commands = $false; log_level = 'info'
        dns_enabled = $false; dns_redirect_ip = ''; dns_upstream = ''; dns_name = 'app.ambientika.eu'; dns_port = 53
        air_port = 45000; setup_delay = 60
        cloud_username = ''; cloud_password = ''; cloud_url = 'https://app.ambientika.eu:4521'
        data_path = '/data'; supervisor_token = ''; supervisor_url = 'http://supervisor'
    }
    foreach ($key in @($Config.Keys)) { if ($null -ne $Config[$key]) { $defaults[$key] = $Config[$key] } }
    $state = [hashtable]::Synchronized(@{
            Config      = $defaults
            Devices     = [System.Collections.Concurrent.ConcurrentDictionary[string, hashtable]]::new()
            Connections = [System.Collections.Concurrent.ConcurrentDictionary[string, hashtable]]::new()
            Outbox      = [System.Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
            Log         = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
            Settings    = [hashtable]::Synchronized(@{})
            Cloud       = @{}
            CloudNext   = [DateTime]::MinValue
            Weather     = $null
            Air         = [hashtable]::Synchronized(@{})
            AirStatus   = 'off'
            ZoneConfig  = $null
            ZoneRun     = [hashtable]::Synchronized(@{})
            Values      = $null
            ValuesNext  = [DateTime]::MinValue
            Forecast    = $null
            ForecastNext = [DateTime]::MinValue
            Outlook     = $null
            ValuesError = ''
            Lost        = [hashtable]::Synchronized(@{})
            Warned      = [System.Collections.Concurrent.ConcurrentDictionary[string, bool]]::new()
            Outdoor     = @{ temperature = $null; humidity = $null; absolute = $null }
            MqttStatus  = 'not connected'
            MqttOnline  = $false
            DnsStatus   = 'off'
            DnsProcess  = $null
            DnsRetry    = [DateTime]::MinValue
            Heartbeat   = [DateTime]::MinValue
            Started     = [DateTime]::UtcNow
        })
    Import-AmbZone $state
    return $state
}

function Write-AmbLog {
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][string]$Message, [string]$Level = 'info')
    if ($script:LogLevels[$Level] -lt $script:LogLevels[[string]$State.Config.log_level]) { return }
    $line = '{0:yyyy-MM-dd HH:mm:ss} {1,-7} {2}' -f [DateTime]::Now, $Level.ToUpperInvariant(), $Message
    [Console]::Out.WriteLine($line)
    $State.Log.Enqueue($line)
    $drop = $null
    while ($State.Log.Count -gt 200) { $null = $State.Log.TryDequeue([ref]$drop) }
}

function Import-AmbConfig {
    <# Home Assistant writes the options to /data/options.json; plain Docker uses AMBIENTIKA_* variables. #>
    param([string]$Path = '/data/options.json', [System.Collections.IDictionary]$Environment = [Environment]::GetEnvironmentVariables())
    $config = @{}
    if (Test-Path -LiteralPath $Path) {
        $config = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable
    }
    foreach ($name in $Environment.Keys) {
        if ($name -notlike 'AMBIENTIKA_*') { continue }
        $key = $name.Substring(11).ToLowerInvariant()
        $value = [string]$Environment[$name]
        $config[$key] = switch -Regex ($key) {
            '^(silent_commands|enable_raw_commands|dns_enabled)$' { $value -in 'true', '1', 'yes' }
            '^(mqtt_port|stale_timeout|command_delay_ms|dns_port|air_port|setup_delay)$' { [int]$value }
            '^devices$' { , @($value | ConvertFrom-Json -AsHashtable) }
            default { $value }
        }
    }
    if ($Environment['SUPERVISOR_TOKEN']) { $config.supervisor_token = $Environment['SUPERVISOR_TOKEN'] }
    return $config
}

function Import-AmbSetting {
    param([Parameter(Mandatory)][hashtable]$State)
    $path = Join-Path $State.Config.data_path 'settings.json'
    if (-not (Test-Path -LiteralPath $path)) { return }
    try {
        $saved = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
        foreach ($serial in $saved.Keys) { $State.Settings[$serial] = $saved[$serial] }
    }
    catch { Write-AmbLog $State "Settings could not be read: $($_.Exception.Message)" warning }
}

function Get-AmbUnitSetting {
    <# Value from the web page first, then from the cloud of the manufacturer, then from the options. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][string]$Serial, [Parameter(Mandatory)][string]$Name)
    $saved = $State.Settings[$Serial]
    if ($saved -and $saved.ContainsKey($Name)) { return [string]$saved[$Name] }
    $cloud = $State.Cloud[$Serial]
    if ($cloud -and $cloud[$Name]) { return [string]$cloud[$Name] }
    foreach ($entry in @($State.Config.devices)) {
        if ($entry -and ([string]$entry.serial -replace '[^0-9A-Fa-f]', '') -eq $Serial -and $entry.ContainsKey($Name)) { return [string]$entry[$Name] }
    }
    return ''
}

function Get-AmbUnitName {
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][string]$Serial)
    $name = Get-AmbUnitSetting $State $Serial name
    if ($name) { return $name }
    return "Ambientika $($Serial.Substring(6))"
}

function Update-AmbUnitName {
    <# Take over a changed name and tell Home Assistant. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Device)
    $name = Get-AmbUnitName $State $Device.Serial
    if ($name -eq $Device.Name) { return }
    $Device.Name = $name
    Publish-AmbDiscovery $State $Device
}

function ConvertFrom-AmbCloudHouse {
    <#
        Names and masters from the answer of /House/houses-info. Units are searched at
        any depth, because rooms and zones are nested differently between versions.
    #>
    param([AllowNull()][object]$Houses)
    $units = @{}
    $index = 0
    foreach ($house in @($Houses)) {
        $index++
        $queue = [System.Collections.Generic.Queue[object]]::new()
        $queue.Enqueue($house)
        while ($queue.Count) {
            $item = $queue.Dequeue()
            if ($item -is [System.Collections.IDictionary]) {
                if ($item['serialNumber']) {
                    $serial = ([string]$item['serialNumber'] -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
                    if ($serial.Length -ne 12) { continue }
                    if (-not $units.ContainsKey($serial)) { $units[$serial] = @{ name = ''; zone = ''; role = '' } }
                    if ($item['name']) { $units[$serial].name = ([string]$item['name']).Trim() }
                    if ($null -ne $item['zoneIndex']) { $units[$serial].zone = "$index/$($item['zoneIndex'])" }
                    if ($null -ne $item['role']) { $units[$serial].role = [string]$item['role'] }
                    continue
                }
                foreach ($value in $item.Values) { if ($null -ne $value) { $queue.Enqueue($value) } }
            }
            elseif ($item -is [System.Collections.IList]) { foreach ($value in $item) { if ($null -ne $value) { $queue.Enqueue($value) } } }
        }
    }
    $masters = @{}
    foreach ($serial in $units.Keys) {
        $unit = $units[$serial]
        if ($unit.zone -and $unit.role -in 'Master', '0') { $masters[$unit.zone] = $serial }
    }
    $result = @{}
    foreach ($serial in $units.Keys) {
        $unit = $units[$serial]
        $master = if ($unit.zone -and $unit.role -notin 'Master', '0' -and $masters.ContainsKey($unit.zone)) { $masters[$unit.zone] } else { '' }
        $result[$serial] = @{ name = $unit.name; master = $master; zone = ($unit.zone -split '/')[-1] }
    }
    return $result
}

function Import-AmbCloudCache {
    param([Parameter(Mandatory)][hashtable]$State)
    $path = Join-Path $State.Config.data_path 'cloud.json'
    if (-not $State.Config.cloud_username -or -not (Test-Path -LiteralPath $path)) { return }
    try { $State.Cloud = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable }
    catch { Write-AmbLog $State "Saved cloud names could not be read: $($_.Exception.Message)" warning }
}

function Update-AmbCloud {
    <# Read names and zones from the cloud every 6 hours. Only reads; nothing is ever changed there. #>
    param([Parameter(Mandatory)][hashtable]$State)
    $c = $State.Config
    if (-not ($c.cloud_username -and $c.cloud_password) -or [DateTime]::UtcNow -lt $State.CloudNext) { return }
    $State.CloudNext = [DateTime]::UtcNow.AddHours(6)
    try {
        $login = Invoke-RestMethod "$($c.cloud_url)/Users/authenticate" -Method Post -ContentType 'application/json' -TimeoutSec 20 `
            -Body (@{ username = $c.cloud_username; password = $c.cloud_password } | ConvertTo-Json)
        if (-not $login.jwtToken) { throw 'no token received' }
        $answer = Invoke-WebRequest "$($c.cloud_url)/House/houses-info" -Headers @{ Authorization = "Bearer $($login.jwtToken)" } -TimeoutSec 20
        $units = ConvertFrom-AmbCloudHouse ($answer.Content | ConvertFrom-Json -AsHashtable -NoEnumerate)
        if (-not $units.Count) { throw 'the account contains no units' }
        $State.Cloud = $units
        Write-AmbLog $State "Cloud: names of $($units.Count) units loaded"
    }
    catch {
        $response = $_.Exception.PSObject.Properties['Response']
        $code = if ($response -and $response.Value) { [int]$response.Value.StatusCode } else { 0 }
        # Never repeat a refused login quickly, the account could be locked.
        if ($code -in 400, 401, 403) { Write-AmbLog $State "Cloud: login refused ($code), check user name and password" warning; return }
        $State.CloudNext = [DateTime]::UtcNow.AddMinutes(10)
        Write-AmbLog $State "Cloud: names not available: $($_.Exception.Message)" warning
        return
    }
    foreach ($device in $State.Devices.Values) { Update-AmbUnitName $State $device }
    try { $State.Cloud | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $c.data_path 'cloud.json') }
    catch { Write-AmbLog $State "Cloud names could not be saved: $($_.Exception.Message)" warning }
}

function Set-AmbUnitSetting {
    <# Change and save command_flag, name, master (serial of the master that a slave follows, empty for none), air_zone (own zone number) and the native role and zone from before. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][string]$Serial, [Parameter(Mandatory)][hashtable]$Values)
    $clean = @{}
    foreach ($key in $Values.Keys) {
        $value = ([string]$Values[$key]).Trim()
        switch ($key) {
            'command_flag' { if ($value -ne 'auto' -and $value -notin (Get-AmbCommandFlag)) { throw "Invalid command flag '$value'" } }
            'name' { if ($value.Length -gt 60) { throw 'The name can have up to 60 characters' } }
            'master' {
                $value = ($value -replace '[:\-]', '').ToUpperInvariant()
                if ($value -and $value -notmatch '^[0-9A-F]{12}$') { throw "Invalid serial '$value'" }
                if ($value -eq $Serial) { throw 'A unit cannot follow itself' }
            }
            { $_ -in 'air_zone', 'native_zone' } { if ($value -notmatch '^([0-9]|1[0-5])?$') { throw 'A zone number goes from 0 to 15' } }
            'native_role' { if ($value -and $value -notin (Get-AmbOption device_role)) { throw "Invalid role '$value'" } }
            default { throw "Unknown setting '$key'" }
        }
        $clean[$key] = $value
    }
    $path = Join-Path $State.Config.data_path 'settings.json'
    [System.Threading.Monitor]::Enter($State.Settings.SyncRoot)
    try {
        $new = if ($State.Settings[$Serial]) { $State.Settings[$Serial].Clone() } else { @{} }
        foreach ($key in $clean.Keys) { $new[$key] = $clean[$key] }
        # An empty name goes back to the one from the cloud or the options.
        if ($new.ContainsKey('name') -and -not $new.name) { $new.Remove('name') }
        $State.Settings[$Serial] = $new
        $State.Settings | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath "$path.tmp"
        Move-Item -LiteralPath "$path.tmp" -Destination $path -Force
    }
    catch { Write-AmbLog $State "Settings could not be saved: $($_.Exception.Message)" warning }
    finally { [System.Threading.Monitor]::Exit($State.Settings.SyncRoot) }
    $device = $null
    if (-not $State.Devices.TryGetValue($Serial, [ref]$device)) { return }
    Update-AmbUnitName $State $device
    Publish-AmbState $State $device
}

function Get-AmbCommandFlagFor {
    <# "auto" uses the schedule flag only for units that are known to understand 14 byte commands. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Device)
    $flag = Get-AmbUnitSetting $State $Device.Serial command_flag
    if ($flag -and $flag -ne 'auto') { return $flag }
    if ($null -eq $Device.Status -or $Device.Status.length -lt 22) { return 'none' }
    if ($State.Config.silent_commands) { return 'schedule_on' }
    return 'schedule_off'
}

#endregion
#region units

function Get-AmbDevice {
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][string]$Serial)
    $device = $null
    if ($State.Devices.TryGetValue($Serial, [ref]$device)) { return $device }
    $name = Get-AmbUnitName $State $Serial
    $device = [hashtable]::Synchronized(@{
            Serial = $Serial; Name = $name; Header = 0; Status = $null; Firmware = $null
            Response = $null; ConnectionId = $null; Online = $false; LastSeen = [DateTime]::MinValue
            LastSpeed = 'low'; Pending = $null; PendingSince = $null; Awaiting = $null; AwaitingSince = $null
            LightSensor = $false; Announced = $null; Address = $null; WeatherSent = [DateTime]::MinValue
            Room = $null; Target = $null; SetupNext = [DateTime]::MinValue
        })
    return $State.Devices.GetOrAdd($Serial, $device)
}

function Test-AmbMaster {
    param([Parameter(Mandatory)][hashtable]$Device)
    return $null -ne $Device.Status -and $Device.Status.device_role -eq 'master'
}

function Send-AmbFrame {
    <# Response is Pode's TCP response object of the connection; tests pass their own object with a Write method. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Device, [Parameter(Mandatory)][byte[]]$Frame)
    if (-not $Device.Online -or $null -eq $Device.Response) { throw "$($Device.Name) is not connected" }
    [System.Threading.Monitor]::Enter($Device.SyncRoot)
    try {
        $task = $Device.Response.Write($Frame, $true)
        if ($task -is [System.Threading.Tasks.Task]) {
            if (-not $task.Wait(5000)) { throw 'timeout' }
            # Newer Pode versions report a failed write as false instead of throwing.
            $result = $task.PSObject.Properties['Result']
            if ($result -and $result.Value -is [bool] -and -not $result.Value) { throw 'connection closed' }
        }
    }
    catch {
        Set-AmbOffline $State $Device "sending failed: $($_.Exception.GetBaseException().Message)"
        throw "$($Device.Name): sending failed"
    }
    finally { [System.Threading.Monitor]::Exit($Device.SyncRoot) }
    Write-AmbLog $State "-> $($Device.Serial) $(ConvertTo-AmbHex $Frame)" debug
}

function Set-AmbOffline {
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Device, [string]$Reason)
    if (-not $Device.Online) { return }
    $Device.Online = $false
    $Device.Response = $null
    Write-AmbLog $State "$($Device.Name) ($($Device.Serial)) offline: $Reason" warning
    Publish-Amb $State "$($Device.Serial)/availability" 'offline'
}

function Receive-AmbData {
    <# Handle one received chunk of a connection. #>
    param(
        [Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][string]$ConnectionId,
        [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Data, [object]$Response, [string]$Address
    )
    $connection = $State.Connections.GetOrAdd($ConnectionId, @{ Buffer = [byte[]]@(); Serial = ''; StatusLength = 0; LastSeen = [DateTime]::UtcNow })
    $connection.LastSeen = [DateTime]::UtcNow
    $read = Read-AmbFrame -Buffer ([byte[]]($connection.Buffer + $Data)) -Serial $connection.Serial -StatusLength $connection.StatusLength
    $connection.Buffer = $read.Rest
    $connection.Serial = $read.Serial
    $connection.StatusLength = $read.StatusLength
    if ($read.Junk.Length) {
        $shown = $read.Junk[0..([Math]::Min(47, $read.Junk.Length - 1))]
        Write-AmbLog $State "Unknown bytes from ${Address}: $(ConvertTo-AmbHex $shown)" warning
    }
    foreach ($frame in $read.Frames) {
        Write-AmbLog $State "<- $($read.Serial) $(ConvertTo-AmbHex $frame)" debug
        $device = Get-AmbDevice $State ([Convert]::ToHexString($frame, 2, 6))
        $device.Header = [int]$frame[1]
        $device.LastSeen = [DateTime]::UtcNow
        $device.Response = $Response
        $device.Address = $Address
        if ($device.ConnectionId -ne $ConnectionId) {
            $device.ConnectionId = $ConnectionId
            Write-AmbLog $State "$($device.Name) ($($device.Serial)) connected from $Address"
        }
        switch ($frame[0]) {
            1 { Update-AmbStatus $State $device (ConvertFrom-AmbStatus $frame) }
            3 {
                $device.Firmware = ConvertFrom-AmbFirmware $frame
                Write-AmbLog $State "$($device.Name): radio $($device.Firmware.radio), micro $($device.Firmware.micro), AT $($device.Firmware.radio_at)"
                if ($device.Status) { Publish-AmbState $State $device }
            }
            4 {
                if ($device.Online) { Send-AmbWeather $State $device }
            }
        }
    }
}

function Update-AmbStatus {
    param([hashtable]$State, [hashtable]$Device, [hashtable]$Status)
    $wasOnline = $Device.Online
    $Device.Status = $Status
    $Device.Online = $true
    if ($Status.fan_speed -in $script:Speeds) { $Device.LastSpeed = $Status.fan_speed }
    if ($Device.Awaiting -and $Device.Awaiting -eq $Status.operating_mode) {
        Write-AmbLog $State "$($Device.Name): $($Status.operating_mode) confirmed"
        $Device.Awaiting = $null
    }
    if ($Status.light_sensor_level -notin $null, 'not_available') { $Device.LightSensor = $true }
    Update-AmbOwnValue $State $Device
    if ($Device.Announced -ne (Get-AmbAnnounceKey $State $Device)) { Publish-AmbDiscovery $State $Device }
    if (-not $wasOnline) { Publish-Amb $State "$($Device.Serial)/availability" 'online' }
    Publish-AmbState $State $Device
}

function Send-AmbWeather {
    param([hashtable]$State, [hashtable]$Device)
    $weather = $State.Weather
    if ($null -eq $weather -or ([DateTime]::UtcNow - $weather.Time).TotalHours -gt 3) { return }
    # Units ask every few seconds; one answer per minute is enough.
    if (([DateTime]::UtcNow - $Device.WeatherSent).TotalSeconds -lt 60) { return }
    $Device.WeatherSent = [DateTime]::UtcNow
    $frame = New-AmbWeather -Serial $Device.Serial -Header $Device.Header -Temperature $weather.Temperature -Humidity $weather.Humidity
    try { Send-AmbFrame $State $Device $frame } catch { Write-AmbLog $State $_.Exception.Message warning }
}

#endregion
#region commands

function Test-AmbSetting {
    param([AllowNull()][string]$Mode, [string]$Setting)
    return $script:ModeSettings.ContainsKey([string]$Mode) -and $Setting -in $script:ModeSettings[[string]$Mode]
}

function Get-AmbHumidityLevel {
    <# Closest of the three levels; a tie goes to the drier one. #>
    param([Parameter(Mandatory)][double]$Percent)
    $best = 'dry'
    foreach ($level in $script:HumidityPercent.Keys) {
        if ([Math]::Abs($script:HumidityPercent[$level] - $Percent) -lt [Math]::Abs($script:HumidityPercent[$best] - $Percent)) { $best = $level }
    }
    return $best
}

function Get-AmbPlan {
    <#
        Turn requested changes into the complete state a unit expects.
        Fields: power (on/off), operating_mode, fan_speed, humidity_level, light_sensor_level.
        Returns nothing when there is nothing to send.
    #>
    param([Parameter(Mandatory)][hashtable]$Device, [Parameter(Mandatory)][hashtable]$Fields)
    $status = $Device.Status
    $current = [string]$status.operating_mode
    $speed = $Fields['fan_speed']
    $mode = $Fields['operating_mode']
    $explicit = [bool]$mode
    if ($Fields['power'] -eq 'off') { $mode = 'off'; $explicit = $true }
    if (-not $mode) {
        $mode = $current
        if ($current -eq 'off' -and ($speed -or $Fields['power'] -eq 'on')) {
            $mode = if ($status.last_operating_mode -and $status.last_operating_mode -ne 'off') { $status.last_operating_mode } else { 'heat_recovery' }
        }
        # A speed needs a mode that accepts one.
        if ($speed -and -not (Test-AmbSetting $mode fan_speed)) { $mode = 'heat_recovery' }
    }
    if (-not $mode) { throw 'the current mode of the unit is unknown' }
    foreach ($name in 'fan_speed', 'humidity_level', 'light_sensor_level') {
        if ($Fields[$name] -and -not (Test-AmbSetting $mode $name)) {
            if (-not $explicit) { throw "$name cannot be changed in mode $mode" }
            $Fields.Remove($name)
        }
    }
    $speed = $Fields['fan_speed']
    if ($speed -and $speed -notin $script:Speeds) { throw "fan speed $speed cannot be selected" }
    $plan = @{
        OperatingMode    = $mode
        FanSpeed         = if ($speed) { $speed } elseif ($status.fan_speed -in $script:Speeds) { $status.fan_speed } else { $Device.LastSpeed }
        HumidityLevel    = if ($Fields['humidity_level']) { $Fields['humidity_level'] }
        elseif ($mode -eq 'away' -and $explicit) { 'normal' }
        elseif ($status.humidity_level) { $status.humidity_level } else { 'normal' }
        LightSensorLevel = if ($Fields['light_sensor_level']) { $Fields['light_sensor_level'] }
        elseif ($status.length -eq 19 -or -not $status.light_sensor_level) { 'off' } else { $status.light_sensor_level }
    }
    # Repeating a state would only make the unit beep.
    $same = $mode -eq $current -and $plan.HumidityLevel -eq $status.humidity_level -and
    (-not $Fields['fan_speed'] -or $plan.FanSpeed -eq $status.fan_speed) -and
    (-not $Fields['light_sensor_level'] -or $plan.LightSensorLevel -eq $status.light_sensor_level)
    if ($same) { return }
    return $plan
}

function Add-AmbCommand {
    <# Collect changes for a moment, so that several of them become one command. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Device, [Parameter(Mandatory)][hashtable]$Fields)
    foreach ($name in $Fields.Keys) {
        $valid = switch ($name) {
            'power' { @('on', 'off') }
            'fan_speed' { $script:Speeds }
            'operating_mode' { Get-AmbOption operating_mode }
            'humidity_level' { Get-AmbOption humidity_level }
            'light_sensor_level' { @('off', 'low', 'medium') }
            default { throw "Unknown field '$name'" }
        }
        if ($Fields[$name] -cnotin $valid) { throw "Invalid value '$($Fields[$name])' for $name" }
    }
    if (-not $Device.Online) { throw "$($Device.Name) is not connected" }
    if (-not (Test-AmbMaster $Device)) { throw "$($Device.Name) is a slave and follows its master" }
    if (Test-AmbManaged $State $Device.Serial) { throw "$($Device.Name) is controlled by its zone; set the zone to manual first" }
    [System.Threading.Monitor]::Enter($Device.SyncRoot)
    try {
        if ($null -eq $Device.Pending) { $Device.Pending = @{}; $Device.PendingSince = [DateTime]::UtcNow }
        # The last of several contradicting power/mode requests wins.
        if ($Fields.ContainsKey('operating_mode')) { $Device.Pending.Remove('power') }
        if ($Fields['power'] -eq 'off') { $Device.Pending.Clear() }
        elseif ($Device.Pending['power'] -eq 'off') { $Device.Pending.Remove('power') }
        foreach ($name in $Fields.Keys) { $Device.Pending[$name] = $Fields[$name] }
    }
    finally { [System.Threading.Monitor]::Exit($Device.SyncRoot) }
}

function Invoke-AmbPending {
    <# Send the collected commands of all units whose waiting time is over. #>
    param([Parameter(Mandatory)][hashtable]$State, [switch]$Force)
    foreach ($device in $State.Devices.Values) {
        if ($null -eq $device.Pending) { continue }
        if (-not $Force -and ([DateTime]::UtcNow - $device.PendingSince).TotalMilliseconds -lt $State.Config.command_delay_ms) { continue }
        [System.Threading.Monitor]::Enter($device.SyncRoot)
        try { $fields = $device.Pending; $device.Pending = $null }
        finally { [System.Threading.Monitor]::Exit($device.SyncRoot) }
        try {
            $plan = Get-AmbPlan $device $fields
            if ($plan) {
                Send-AmbCommand $State $device $plan (Get-AmbCommandFlagFor $State $device)
            }
            else { Publish-AmbState $State $device }
        }
        catch {
            Write-AmbLog $State "$($device.Name): command refused: $($_.Exception.Message)" warning
            # Home Assistant goes back to the real value.
            if ($device.Online) { Publish-AmbState $State $device }
        }
    }
}

function Send-AmbCommand {
    param([hashtable]$State, [hashtable]$Device, [hashtable]$Plan, [string]$Flag)
    $frame = New-AmbModeCommand -Serial $Device.Serial -Header $Device.Header -Flag $Flag @Plan
    Send-AmbFrame $State $Device $frame
    $Device.Awaiting = $Plan.OperatingMode
    $Device.AwaitingSince = [DateTime]::UtcNow
    Write-AmbLog $State "$($Device.Name): sent $($Plan.OperatingMode), speed $($Plan.FanSpeed), flag $Flag"
}

function Send-AmbTestCommand {
    <# Repeat the current state with a given flag, to find out which one does not beep. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Device, [Parameter(Mandatory)][string]$Flag, [string]$OperatingMode)
    if (-not (Test-AmbMaster $Device)) { throw "$($Device.Name) is not a connected master" }
    if (Test-AmbManaged $State $Device.Serial) { throw "$($Device.Name) is controlled by its zone; set the zone to manual first" }
    $fields = @{ operating_mode = if ($OperatingMode) { $OperatingMode } else { [string]$Device.Status.operating_mode } }
    $status = $Device.Status
    $plan = Get-AmbPlan $Device $fields
    if (-not $plan) {
        $plan = @{
            OperatingMode = $fields.operating_mode; HumidityLevel = $status.humidity_level
            FanSpeed = if ($status.fan_speed -in $script:Speeds) { $status.fan_speed } else { $Device.LastSpeed }
            LightSensorLevel = if ($status.length -eq 19) { 'off' } else { $status.light_sensor_level }
        }
    }
    Send-AmbCommand $State $Device $plan $Flag
}

function Reset-AmbFilter {
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Device)
    if (-not (Test-AmbMaster $Device)) { throw "$($Device.Name) is not a connected master" }
    Send-AmbFrame $State $Device (New-AmbFilterReset -Serial $Device.Serial -Header $Device.Header)
    Write-AmbLog $State "$($Device.Name): filter reset sent"
}

#endregion
#region Home Assistant

function Publish-Amb {
    param([hashtable]$State, [string]$Topic, [AllowEmptyString()][string]$Payload, [switch]$Absolute, [bool]$Retain = $true)
    # Without a connection nothing is queued: everything is published again after connecting.
    if (-not $State.MqttOnline) { return }
    if (-not $Absolute) { $Topic = "$($State.Config.base_topic)/$Topic" }
    $State.Outbox.Enqueue(@{ Topic = $Topic; Payload = $Payload; Retain = $Retain })
}

function Get-AmbStatePayload {
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Device)
    $s = $Device.Status
    $on = $s.operating_mode -ne 'off'
    $speedMode = Test-AmbSetting $s.operating_mode fan_speed
    $flag = Get-AmbUnitSetting $State $Device.Serial command_flag
    $air = Get-AmbAir $State $Device.Serial
    $found = Get-AmbUnitZone $State $Device.Serial
    $payload = [ordered]@{
        power               = if ($on) { 'ON' } else { 'OFF' }
        operating_mode      = $s.operating_mode
        last_operating_mode = $s.last_operating_mode
        speed_step          = if ($speedMode -and $s.fan_speed -in $script:Speeds) { 1 + [array]::IndexOf($script:Speeds, $s.fan_speed) } else { $null }
        fan_preset          = if ($s.operating_mode -eq 'night') { 'night' } else { $null }
        hvac_mode           = if ($on) { 'fan_only' } else { 'off' }
        climate_preset      = if ($on) { $s.operating_mode } else { $null }
        fan_speed           = $s.fan_speed
        humidity_level      = $s.humidity_level
        target_humidity     = if ($s.humidity_level) { $script:HumidityPercent[$s.humidity_level] } else { $null }
        light_sensor_level  = $s.light_sensor_level
        temperature         = $s.temperature
        humidity            = $s.humidity
        dew_point           = $s.dew_point
        absolute_humidity   = $s.absolute_humidity
        air_quality         = $s.air_quality
        filter_status       = $s.filter_status
        filter_problem      = if ($s.filter_status -ne 'good') { 'ON' } else { 'OFF' }
        humidity_alarm      = if ($s.humidity_alarm) { 'ON' } else { 'OFF' }
        night               = if ($s.night) { 'ON' } else { 'OFF' }
        schedule            = if ($null -eq $s.schedule_state) { $null } elseif ($s.schedule_state -eq 'on') { 'ON' } else { 'OFF' }
        signal_strength     = $s.signal_strength
        device_role         = $s.device_role
        radio_firmware      = if ($Device.Firmware) { $Device.Firmware.radio } else { $null }
        micro_firmware      = if ($Device.Firmware) { $Device.Firmware.micro } else { $null }
        radio_at_firmware   = if ($Device.Firmware) { $Device.Firmware.radio_at } else { $null }
        command_flag        = if ($flag) { $flag } else { 'auto' }
        address             = $Device.Address
        airflow             = if ($air) { $air.direction } else { $null }
    }
    $payload.status_text = if ($found) { Get-AmbStatusText $State $found.Zone $found.Unit } else { $null }
    if ($found) { foreach ($period in $found.Unit.speeds.Keys) { $payload["speed_$period"] = $found.Unit.speeds[$period] } }
    return $payload
}

function Publish-AmbState {
    param([hashtable]$State, [hashtable]$Device)
    if ($null -eq $Device.Status) { return }
    Publish-Amb $State "$($Device.Serial)/state" (Get-AmbStatePayload $State $Device | ConvertTo-Json -Compress)
}

function Get-AmbDiscovery {
    <# Discovery topic -> configuration for one unit. $null removes an entity again. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Device)
    $config = $State.Config
    $serial = $Device.Serial
    $base = "$($config.base_topic)/$serial"
    $german = (Get-AmbLanguage $State) -eq 'de'
    $managed = Test-AmbManaged $State $serial
    $isMaster = Test-AmbMaster $Device
    # Units in an own zone are controlled there and not by hand.
    $master = $isMaster -and -not $managed
    $own = (Get-AmbUnitSetting $State $serial air_zone) -ne ''
    $modes = Get-AmbOption operating_mode
    $value = { param($key) "{{ value_json.$key }}" }
    $deviceInfo = [ordered]@{
        identifiers = @("ambientika_$serial"); name = $Device.Name; manufacturer = 'Südwind'; model = 'Ambientika Smart'
        serial_number = $serial; connections = @(, @('mac', (($serial -split '(..)' -ne '') -join ':').ToLowerInvariant()))
    }
    if ($Device.Firmware) { $deviceInfo.sw_version = $Device.Firmware.micro }
    $availability = @(
        @{ topic = "$($config.base_topic)/bridge/status" }
        @{ topic = "$base/availability" }
    )

    # platform, key, German name, English name, condition ($true: controllable by hand), configuration
    $entities = @(
        , @('climate', 'climate', $null, $null, $true, @{
                modes = @('off', 'fan_only'); mode_state_topic = "$base/state"; mode_state_template = & $value hvac_mode
                mode_command_topic = "$base/set/hvac_mode"
                preset_modes = @($modes -ne 'off'); preset_mode_state_topic = "$base/state"; preset_mode_value_template = & $value climate_preset
                preset_mode_command_topic = "$base/set/operating_mode"
                fan_modes = @('low', 'medium', 'high', 'night'); fan_mode_state_topic = "$base/state"; fan_mode_state_template = & $value fan_speed
                fan_mode_command_topic = "$base/set/fan_speed"
                current_temperature_topic = "$base/state"; current_temperature_template = & $value temperature
                current_humidity_topic = "$base/state"; current_humidity_template = & $value humidity
                target_humidity_state_topic = "$base/state"; target_humidity_state_template = & $value target_humidity
                target_humidity_command_topic = "$base/set/target_humidity"
                min_humidity = 40; max_humidity = 75; temperature_unit = 'C'
            })
        , @('fan', 'ventilation', 'Lüftung', 'Ventilation', $true, @{
                state_topic = "$base/state"; state_value_template = & $value power; command_topic = "$base/set/power"
                percentage_state_topic = "$base/state"; percentage_value_template = & $value speed_step
                percentage_command_topic = "$base/set/speed_step"; speed_range_min = 1; speed_range_max = 3
                preset_modes = @('night'); preset_mode_state_topic = "$base/state"; preset_mode_value_template = & $value fan_preset
                preset_mode_command_topic = "$base/set/operating_mode"
            })
        , @('select', 'operating_mode', 'Betriebsart', 'Operating mode', $true, @{ options = $modes; icon = 'mdi:hvac'; command_topic = "$base/set/operating_mode" })
        , @('select', 'humidity_level', 'Feuchteziel', 'Humidity target', $true, @{ options = Get-AmbOption humidity_level; icon = 'mdi:water-percent'; command_topic = "$base/set/humidity_level" })
        , @('select', 'light_sensor_level', 'Dämmerungssensor', 'Twilight sensor', $true, @{ options = @('off', 'low', 'medium'); icon = 'mdi:theme-light-dark'; command_topic = "$base/set/light_sensor_level" })
        , @('select', 'command_flag', 'Befehlskennung', 'Command flag', 'master', @{ options = @('auto') + (Get-AmbCommandFlag); icon = 'mdi:volume-off'; entity_category = 'config'; command_topic = "$base/set/command_flag" })
        , @('button', 'reset_filter', 'Filterstatus zurücksetzen', 'Reset filter status', 'master', @{ icon = 'mdi:air-filter'; command_topic = "$base/set/reset_filter" })
        , @('sensor', 'temperature', 'Temperatur', 'Temperature', $false, @{ device_class = 'temperature'; unit_of_measurement = '°C'; state_class = 'measurement' })
        , @('sensor', 'humidity', 'Luftfeuchtigkeit', 'Humidity', $false, @{ device_class = 'humidity'; unit_of_measurement = '%'; state_class = 'measurement' })
        , @('sensor', 'dew_point', 'Taupunkt', 'Dew point', $false, @{ device_class = 'temperature'; unit_of_measurement = '°C'; state_class = 'measurement' })
        , @('sensor', 'absolute_humidity', 'Absolute Feuchte', 'Absolute humidity', $false, @{ device_class = 'absolute_humidity'; unit_of_measurement = 'g/m³'; state_class = 'measurement' })
        , @('sensor', 'air_quality', 'Luftqualität', 'Air quality', $false, @{ device_class = 'enum'; options = Get-AmbOption air_quality; icon = 'mdi:air-filter' })
        , @('sensor', 'filter_status', 'Filterstatus', 'Filter status', $false, @{ device_class = 'enum'; options = Get-AmbOption filter_status; icon = 'mdi:air-filter' })
        , @('sensor', 'fan_speed', 'Lüfterstufe', 'Fan speed', $false, @{ device_class = 'enum'; options = Get-AmbOption fan_speed; icon = 'mdi:fan' })
        , @('sensor', 'operating_mode_reported', 'Betriebsart (gemeldet)', 'Operating mode (reported)', $false, @{ value_template = & $value operating_mode; device_class = 'enum'; options = $modes; enabled_by_default = -not $master })
        , @('sensor', 'last_operating_mode', 'Letzte Betriebsart', 'Last operating mode', $false, @{ device_class = 'enum'; options = $modes; entity_category = 'diagnostic'; enabled_by_default = $false })
        , @('sensor', 'signal_strength', 'Signalstärke', 'Signal strength', $false, @{ device_class = 'signal_strength'; unit_of_measurement = 'dBm'; state_class = 'measurement'; entity_category = 'diagnostic' })
        , @('sensor', 'device_role', 'Geräterolle', 'Device role', $false, @{ device_class = 'enum'; options = Get-AmbOption device_role; entity_category = 'diagnostic' })
        , @('sensor', 'radio_firmware', 'Funk-Firmware', 'Radio firmware', $false, @{ entity_category = 'diagnostic'; enabled_by_default = $false })
        , @('sensor', 'micro_firmware', 'Controller-Firmware', 'Controller firmware', $false, @{ entity_category = 'diagnostic'; enabled_by_default = $false })
        , @('sensor', 'radio_at_firmware', 'Funk-AT-Firmware', 'Radio AT firmware', $false, @{ entity_category = 'diagnostic'; enabled_by_default = $false })
        , @('sensor', 'status_text', 'Status', 'Status', 'zoned', @{ icon = 'mdi:text-box-outline' })
        , @('sensor', 'airflow', 'Luftrichtung', 'Airflow', 'own', @{ device_class = 'enum'; options = @('stopped', 'extraction', 'intake', 'unknown'); icon = 'mdi:swap-horizontal' })
        , @('select', 'speed_day', 'Wunschstufe Tag', 'Wanted speed by day', 'managed', @{ options = @('off') + $script:Speeds; icon = 'mdi:weather-sunny'; entity_category = 'config'; command_topic = "$base/set/speed_day" })
        , @('select', 'speed_twilight', 'Wunschstufe Dämmerung', 'Wanted speed at twilight', 'managed', @{ options = @('off') + $script:Speeds; icon = 'mdi:weather-sunset'; entity_category = 'config'; command_topic = "$base/set/speed_twilight" })
        , @('select', 'speed_dark', 'Wunschstufe Nacht', 'Wanted speed at night', 'managed', @{ options = @('off') + $script:Speeds; icon = 'mdi:weather-night'; entity_category = 'config'; command_topic = "$base/set/speed_dark" })
        , @('select', 'speed_quiet', 'Wunschstufe Anwesenheit', 'Wanted speed in presence mode', 'managed', @{ options = @('off') + $script:Speeds; icon = 'mdi:account-check'; entity_category = 'config'; command_topic = "$base/set/speed_quiet" })
        , @('binary_sensor', 'power', 'Eingeschaltet', 'Power', $false, @{ device_class = 'power' })
        , @('binary_sensor', 'humidity_alarm', 'Feuchtealarm', 'Humidity alarm', $false, @{ device_class = 'problem' })
        , @('binary_sensor', 'filter_problem', 'Filter prüfen', 'Check filter', $false, @{ device_class = 'problem' })
        , @('binary_sensor', 'night', 'Nacht erkannt', 'Night detected', $false, @{ icon = 'mdi:weather-night' })
        , @('binary_sensor', 'schedule', 'Zeitplan', 'Schedule', $false, @{ icon = 'mdi:calendar-clock'; entity_category = 'diagnostic' })
        , @('binary_sensor', 'connection', 'Lokale Verbindung', 'Local connection', $false, @{ device_class = 'connectivity'; entity_category = 'diagnostic'; state_topic = "$base/availability"; payload_on = 'online'; payload_off = 'offline' })
    )
    $result = [ordered]@{}
    foreach ($entity in $entities) {
        $platform, $key, $de, $en, $condition, $extra = $entity
        $wanted = switch ([string]$condition) { 'True' { $master } 'master' { $isMaster } 'managed' { $managed } 'own' { $own } 'zoned' { $null -ne (Get-AmbUnitZone $State $serial) } default { $true } }
        $topic = "$($config.discovery_prefix)/$platform/ambientika_$serial/$key/config"
        if (-not $wanted -or ($key -eq 'light_sensor_level' -and -not $Device.LightSensor)) { $result[$topic] = $null; continue }
        $payload = [ordered]@{
            name = if ($german) { $de } else { $en }; unique_id = "ambientika_${serial}_$key"; device = $deviceInfo
            availability = if ($key -eq 'connection') { @($availability[0]) } else { $availability }; availability_mode = 'all'
            origin = @{ name = 'Ambientika Server'; sw_version = $script:Version; support_url = 'https://github.com/RobinBeismann/ha-ambientika-server' }
        }
        if ($platform -in 'select', 'sensor', 'binary_sensor') {
            $payload.state_topic = "$base/state"
            if ($key -ne 'connection') { $payload.value_template = & $value $key }
        }
        foreach ($name in $extra.Keys) { $payload[$name] = $extra[$name] }
        $result[$topic] = $payload
    }
    return $result
}

function Get-AmbAnnounceKey {
    <# Everything that decides which entities a unit has. #>
    param([hashtable]$State, [hashtable]$Device)
    return "$($Device.Status.device_role)/$($Device.LightSensor)/$(Test-AmbManaged $State $Device.Serial)/$($null -ne (Get-AmbUnitZone $State $Device.Serial))/$((Get-AmbUnitSetting $State $Device.Serial air_zone) -ne '')"
}

function Publish-AmbDiscovery {
    param([hashtable]$State, [hashtable]$Device)
    if ($null -eq $Device.Status -or -not $State.MqttOnline) { return }
    $entities = Get-AmbDiscovery $State $Device
    foreach ($topic in $entities.Keys) {
        $payload = if ($null -eq $entities[$topic]) { '' } else { $entities[$topic] | ConvertTo-Json -Depth 6 -Compress }
        Publish-Amb $State $topic $payload -Absolute
    }
    $Device.Announced = Get-AmbAnnounceKey $State $Device
}

function Publish-AmbAll {
    param([Parameter(Mandatory)][hashtable]$State)
    Publish-Amb $State 'bridge/status' 'online'
    foreach ($zone in $State.ZoneConfig.zones) { Publish-AmbZone $State $zone -Announce }
    # The broker still has "online" from before the start for units that have not come back.
    $known = @($State.Settings.Keys) + @($State.ZoneConfig.zones | ForEach-Object { $_.units } | ForEach-Object { $_.serial }) | Select-Object -Unique
    foreach ($serial in $known) {
        $device = $null
        if (-not $State.Devices.TryGetValue($serial, [ref]$device) -or $null -eq $device.Status) { Publish-Amb $State "$serial/availability" 'offline' }
    }
    foreach ($device in $State.Devices.Values) {
        if ($null -eq $device.Status) { continue }
        Publish-AmbDiscovery $State $device
        Publish-Amb $State "$($device.Serial)/availability" $(if ($device.Online) { 'online' } else { 'offline' })
        Publish-AmbState $State $device
    }
}

function Invoke-AmbMessage {
    <# Handle one message from Home Assistant. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][string]$Topic, [AllowEmptyString()][string]$Payload, [bool]$Retain)
    if ($Topic -eq "$($State.Config.discovery_prefix)/status") {
        if ($Payload -eq 'online') { Publish-AmbAll $State }
        return
    }
    # A retained command would be executed again after every restart.
    if ($Retain) { return }
    $prefix = [regex]::Escape($State.Config.base_topic)
    if ($Topic -cmatch "^$prefix/zone_([a-z0-9]+)/set/program$") {
        $id = $Matches[1]
        try { Set-AmbZoneValue $State -ZoneId $id -Program $Payload } catch { Write-AmbLog $State "Zone ${id}: $Payload refused: $($_.Exception.Message)" warning }
        return
    }
    if ($Topic -notmatch "^$prefix/([0-9A-F]{12})/set/([a-z_]+)$") { return }
    $serial, $field = $Matches[1], $Matches[2]
    $device = $null
    if (-not $State.Devices.TryGetValue($serial, [ref]$device)) {
        Write-AmbLog $State "Command for unknown unit $serial ignored" warning
        return
    }
    try {
        switch ($field) {
            'power' { Add-AmbCommand $State $device @{ power = $Payload.ToLowerInvariant() } }
            'hvac_mode' { Add-AmbCommand $State $device @{ power = if ($Payload -eq 'off') { 'off' } else { 'on' } } }
            'speed_step' {
                $step = [int]$Payload
                if ($step -eq 0) { Add-AmbCommand $State $device @{ power = 'off' } }
                elseif ($step -in 1..3) { Add-AmbCommand $State $device @{ fan_speed = $script:Speeds[$step - 1] } }
                else { throw "Invalid speed $step" }
            }
            'target_humidity' {
                $percent = [double]::Parse($Payload, [cultureinfo]::InvariantCulture)
                Add-AmbCommand $State $device @{ humidity_level = Get-AmbHumidityLevel $percent }
            }
            'reset_filter' { Reset-AmbFilter $State $device }
            'command_flag' { Set-AmbUnitSetting $State $serial @{ command_flag = $Payload } }
            { $_ -like 'speed_*' } { Set-AmbZoneValue $State -Serial $serial -Period ($field -replace '^speed_') -Speed $Payload }
            default { Add-AmbCommand $State $device @{ $field = $Payload } }
        }
    }
    catch {
        Write-AmbLog $State "$($device.Name): $field=$Payload refused: $($_.Exception.Message)" warning
        Publish-AmbState $State $device
    }
}

#endregion
#region worker

function Get-AmbMqttSetting {
    <# Own settings first, otherwise the broker that the Home Assistant Supervisor knows. #>
    param([Parameter(Mandatory)][hashtable]$State)
    $c = $State.Config
    if ($c.mqtt_host) {
        return @{ HostName = $c.mqtt_host; Port = [int]$c.mqtt_port; Username = $c.mqtt_username; Password = $c.mqtt_password }
    }
    if (-not $c.supervisor_token) { throw 'no MQTT broker configured (option mqtt_host)' }
    try {
        $answer = Invoke-RestMethod "$($c.supervisor_url)/services/mqtt" -Headers @{ Authorization = "Bearer $($c.supervisor_token)" } -TimeoutSec 10
    }
    catch { throw 'Home Assistant knows no MQTT broker; install the Mosquitto app or set mqtt_host' }
    $d = $answer.data
    return @{ HostName = $d.host; Port = [int]$d.port; Username = [string]$d.username; Password = [string]$d.password }
}

function Update-AmbWeather {
    param([Parameter(Mandatory)][hashtable]$State)
    $c = $State.Config
    if (-not ($c.weather_temperature_entity -and $c.weather_humidity_entity -and $c.supervisor_token)) { return }
    try {
        $values = foreach ($entity in $c.weather_temperature_entity, $c.weather_humidity_entity) {
            $answer = Invoke-RestMethod "$($c.supervisor_url)/core/api/states/$entity" -Headers @{ Authorization = "Bearer $($c.supervisor_token)" } -TimeoutSec 5
            [double]::Parse([string]$answer.state, [cultureinfo]::InvariantCulture)
        }
        $State.Weather = @{ Temperature = $values[0]; Humidity = $values[1]; Time = [DateTime]::UtcNow }
    }
    catch { Write-AmbLog $State "Outdoor weather not available: $($_.Exception.Message)" warning }
}

function Update-AmbHealth {
    <# Notice units that went silent and commands that were never confirmed. #>
    param([Parameter(Mandatory)][hashtable]$State)
    $now = [DateTime]::UtcNow
    foreach ($device in $State.Devices.Values) {
        if ($device.Online -and ($now - $device.LastSeen).TotalSeconds -gt $State.Config.stale_timeout) {
            Set-AmbOffline $State $device "no data for $($State.Config.stale_timeout) s"
        }
        if ($device.Awaiting -and ($now - $device.AwaitingSince).TotalSeconds -gt 45) {
            Write-AmbLog $State "$($device.Name) did not confirm mode $($device.Awaiting)" warning
            $device.Awaiting = $null
        }
    }
    $removed = $null
    foreach ($id in $State.Connections.Keys) {
        if (($now - $State.Connections[$id].LastSeen).TotalSeconds -gt 600) { $null = $State.Connections.TryRemove($id, [ref]$removed) }
    }
}

function Open-AmbAir {
    <# One socket per possible zone for the broadcasts of the masters. #>
    param([Parameter(Mandatory)][hashtable]$State)
    $sockets = [System.Collections.Generic.List[System.Net.Sockets.UdpClient]]::new()
    if (-not $State.Config.air_port) { return , $sockets }
    try {
        foreach ($zone in 0..15) {
            $socket = [System.Net.Sockets.UdpClient]::new([System.Net.Sockets.AddressFamily]::InterNetwork)
            $sockets.Add($socket)
            $socket.Client.SetSocketOption('Socket', 'ReuseAddress', $true)
            $socket.Client.Bind([System.Net.IPEndPoint]::new([System.Net.IPAddress]::Any, $State.Config.air_port + $zone))
        }
        $State.AirStatus = 'waiting for the first broadcast'
    }
    catch {
        $State.AirStatus = "not available: $($_.Exception.GetBaseException().Message)"
        Write-AmbLog $State "Broadcasts of the units: $($State.AirStatus)" warning
    }
    return , $sockets
}

function Receive-AmbAir {
    <# Read all waiting broadcasts. A master repeats its own every 27 s and sends every change at once. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][AllowEmptyCollection()][object]$Sockets)
    foreach ($socket in $Sockets) {
        while ($socket.Client.IsBound -and $socket.Available) {
            $from = [System.Net.IPEndPoint]::new([System.Net.IPAddress]::Any, 0)
            $data = $socket.Receive([ref]$from)
            $air = ConvertFrom-AmbBroadcast $data
            Write-AmbLog $State "<~ $from $(ConvertTo-AmbHex $data)$(if ($air) { " zone $($air.zone) $($air.direction) $($air.stage)" })" debug
            if (-not $air) { continue }
            $air.address = [string]$from.Address
            $air.time = [DateTime]::UtcNow
            $old = $State.Air[$air.zone]
            $air.since = if ($old -and $old.direction -eq $air.direction) { $old.since } else { $air.time }
            $State.Air[$air.zone] = $air
            $State.AirStatus = 'receiving'
            if (-not $old -or $old.direction -ne $air.direction) {
                foreach ($device in $State.Devices.Values) { if ((Get-AmbUnitSetting $State $device.Serial air_zone) -eq "$($air.zone)") { Publish-AmbState $State $device } }
            }
        }
    }
}

function Invoke-AmbWorker {
    <# Endless loop: MQTT in and out, collected commands, housekeeping. #>
    param([Parameter(Mandatory)][hashtable]$State, [scriptblock]$StopWhen = { $false })
    $client = $null
    $nextConnect = $nextHealth = $nextWeather = $nextZone = [DateTime]::MinValue
    $lastError = ''
    $sockets = Open-AmbAir $State
    try {
        while (-not (& $StopWhen)) {
            $now = [DateTime]::UtcNow
            $State.Heartbeat = $now
            try {
                if ($null -eq $client -and $now -ge $nextConnect) {
                    $nextConnect = $now.AddSeconds(5)
                    $broker = Get-AmbMqttSetting $State
                    $base = $State.Config.base_topic
                    $client = Connect-Mqtt @broker -ClientId "ambientika-server-$([guid]::NewGuid().ToString('N').Substring(0, 8))" `
                        -WillTopic "$base/bridge/status" -WillPayload 'offline' `
                        -Subscribe "$base/+/set/+", "$($State.Config.discovery_prefix)/status"
                    $State.Outbox.Clear()
                    $State.MqttOnline = $true
                    $State.MqttStatus = "connected to $($broker.HostName):$($broker.Port)"
                    $lastError = ''
                    Write-AmbLog $State "MQTT $($State.MqttStatus)"
                    Publish-AmbAll $State
                }
                if ($client) {
                    foreach ($packet in @(Receive-Mqtt $client)) {
                        if ($packet.Type -eq 3) { Invoke-AmbMessage $State $packet.Topic $packet.Payload $packet.Retain }
                    }
                    $message = $null
                    while ($State.Outbox.TryDequeue([ref]$message)) {
                        Send-Mqtt $client (New-MqttPublish -Topic $message.Topic -Payload $message.Payload -Retain $message.Retain)
                    }
                    Update-MqttKeepAlive $client
                }
            }
            catch {
                $State.MqttOnline = $false
                if ($client) { $client.Tcp.Dispose(); $client = $null; $nextConnect = $now.AddSeconds(5) }
                $text = $_.Exception.GetBaseException().Message
                $State.MqttStatus = "not connected: $text"
                if ($text -ne $lastError) { Write-AmbLog $State "MQTT: $text" warning; $lastError = $text }
            }
            try {
                Receive-AmbAir $State $sockets
                Invoke-AmbPending $State
                if ($now -ge $nextZone) { $nextZone = $now.AddMilliseconds(500); Update-AmbZone $State }
                if ($now -ge $nextHealth) { $nextHealth = $now.AddSeconds(5); Update-AmbHealth $State }
                if ($now -ge $nextWeather) { $nextWeather = $now.AddMinutes(10); Update-AmbWeather $State }
            }
            catch { Write-AmbLog $State "Worker: $($_.Exception.Message)" error }
            Start-Sleep -Milliseconds 50
        }
    }
    finally {
        Stop-AmbZone $State
        $State.MqttOnline = $false
        foreach ($socket in $sockets) { $socket.Dispose() }
        if ($client) {
            try { Send-Mqtt $client (New-MqttPublish -Topic "$($State.Config.base_topic)/bridge/status" -Payload 'offline' -Retain $true) } catch { $null = $_ }
            Disconnect-Mqtt $client
        }
    }
}

function Get-AmbDnsArgument {
    <# Command line of dnsmasq: one redirected name, everything else goes to one DNS server. #>
    param([Parameter(Mandatory)][hashtable]$Config)
    foreach ($name in 'dns_redirect_ip', 'dns_upstream') { if (-not $Config[$name]) { throw "option $name is missing" } }
    '--keep-in-foreground', '--conf-file=/dev/null', '--no-resolv', '--no-hosts', '--user=root', '--pid-file=', '--log-facility=-'
    "--port=$($Config.dns_port)"
    "--server=$($Config.dns_upstream -replace ':', '#')"
    "--address=/$($Config.dns_name)/$($Config.dns_redirect_ip)"
    # Other record types of this name (IPv6) must not reveal the real server.
    "--local=/$($Config.dns_name)/"
    if ($Config.log_level -eq 'debug') { '--log-queries' }
}

function Update-AmbDns {
    <# Keep dnsmasq running; called regularly. Its messages go straight to the log of the app. #>
    param([Parameter(Mandatory)][hashtable]$State)
    $c = $State.Config
    if (-not $c.dns_enabled) { return }
    if ($State.DnsProcess -and -not $State.DnsProcess.HasExited) {
        if ($State.DnsStatus -like 'starting*') {
            $State.DnsStatus = "$($c.dns_name) -> $($c.dns_redirect_ip), everything else -> $($c.dns_upstream)"
            Write-AmbLog $State "DNS server: $($State.DnsStatus)"
        }
        return
    }
    if ($State.DnsProcess) {
        Write-AmbLog $State "dnsmasq ended with code $($State.DnsProcess.ExitCode), next attempt in 30 s" warning
        $State.DnsProcess = $null
        $State.DnsStatus = 'not running, see log'
        $State.DnsRetry = [DateTime]::UtcNow.AddSeconds(30)
    }
    if ([DateTime]::UtcNow -lt $State.DnsRetry) { return }
    try {
        $start = [System.Diagnostics.ProcessStartInfo]::new('dnsmasq')
        foreach ($argument in Get-AmbDnsArgument $c) { $start.ArgumentList.Add($argument) }
        $State.DnsProcess = [System.Diagnostics.Process]::Start($start)
        $State.DnsStatus = 'starting'
    }
    catch {
        $State.DnsStatus = "not running: $($_.Exception.GetBaseException().Message)"
        $State.DnsRetry = [DateTime]::UtcNow.AddSeconds(30)
        Write-AmbLog $State "DNS server $($State.DnsStatus)" warning
    }
}

function Get-AmbOverview {
    <# Everything the web page shows. #>
    param([Parameter(Mandatory)][hashtable]$State)
    return @{
        version      = $script:Version
        language     = Get-AmbLanguage $State
        mqtt         = $State.MqttStatus
        dns          = $State.DnsStatus
        control      = Get-AmbZoneOverview $State
        air          = @{ status = $State.AirStatus; zones = @($State.Air.Values) }
        raw_commands = [bool]$State.Config.enable_raw_commands
        flags        = @(Get-AmbCommandFlag)
        modes        = @(Get-AmbOption operating_mode)
        mode_settings = $script:ModeSettings
        log          = @($State.Log.ToArray())
        devices      = @(foreach ($d in ($State.Devices.Values | Sort-Object { $_.Name })) {
                @{
                    serial = $d.Serial; name = $d.Name; online = $d.Online; master = Test-AmbMaster $d; light_sensor = $d.LightSensor
                    follows = if (Test-AmbMaster $d) { '' } else { ((Get-AmbUnitSetting $State $d.Serial master) -replace '[^0-9A-Fa-f]', '').ToUpperInvariant() }
                    active_flag = Get-AmbCommandFlagFor $State $d
                    native = @{ role = Get-AmbUnitSetting $State $d.Serial native_role; zone = Get-AmbUnitSetting $State $d.Serial native_zone; own = Get-AmbUnitSetting $State $d.Serial air_zone }
                    managed = Test-AmbManaged $State $d.Serial
                    last_seen = $d.LastSeen.ToString('o'); state = if ($d.Status) { Get-AmbStatePayload $State $d } else { $null }
                }
            })
    }
}

function Test-AmbHealthy {
    param([Parameter(Mandatory)][hashtable]$State)
    return ([DateTime]::UtcNow - $State.Heartbeat).TotalSeconds -lt 60
}

#endregion

Export-ModuleMember -Function *-Amb*
