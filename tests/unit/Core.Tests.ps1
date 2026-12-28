BeforeDiscovery {
    # Same table as in SoftwareSchmied/ha-ambientika-ventilation (MODE_WRITABLE_FIELDS)
    $speedModes = 'heat_recovery', 'extraction', 'intake', 'master_slave_flow', 'slave_master_flow'
    $otherModes = 'smart', 'auto', 'night', 'away', 'surveillance', 'timed_extraction'
}
BeforeAll {
    $modules = "$PSScriptRoot/../../ambientika_server/app/modules"
    foreach ($m in 'Protocol', 'Mqtt', 'Core', 'Zones') { Import-Module "$modules/Ambientika$m.psm1" -Force -Global }
    Add-Type -TypeDefinition @'
public class FakeResponse {
    public System.Collections.Generic.List<byte[]> Sent = new System.Collections.Generic.List<byte[]>();
    public string Fail = "";
    public System.Threading.Tasks.Task<bool> Write(byte[] data, bool flush) {
        if (Fail == "throw") throw new System.IO.IOException("broken pipe");
        if (Fail == "false") return System.Threading.Tasks.Task.FromResult(false);
        Sent.Add(data); return System.Threading.Tasks.Task.FromResult(true);
    }
}
'@
    $script:fwNew = '0320001122334455 01010e 01010e 02040200'
    function StatusFrame {
        param([int]$Mode = 2, [int]$Speed = 0, [int]$Humidity = 1, [int]$Filter = 0, [int]$Role = 0, [int]$Last = 1, [int]$Light = 2, [int]$Schedule = 1, [int]$Length = 22, [int]$Header = 0x20)
        $b = [byte[]](@(1, $Header, 0x00, 0x11, 0x22, 0x33, 0x44, 0x55, $Mode, $Speed, $Humidity, 22, 48, 1, 0, $Filter, 0, $Role, $Last, $Light, 0xD0, $Schedule))
        , [byte[]]$b[0..($Length - 1)]
    }
    function NewState([hashtable]$Config = @{}) {
        $s = New-AmbState -Config (@{ data_path = "$TestDrive"; log_level = 'error' } + $Config)
        $s.MqttOnline = $true
        $s
    }
    function Connect([hashtable]$State, [hashtable]$Status = @{}, [string]$Id = 'c1') {
        $r = [FakeResponse]::new()
        Receive-AmbData $State -ConnectionId $Id -Data (StatusFrame @Status) -Response $r -Address '10.0.0.5'
        @{ Device = $State.Devices['001122334455']; Response = $r }
    }
    function Flush([hashtable]$State) {
        $m = $null; $out = [ordered]@{}
        while ($State.Outbox.TryDequeue([ref]$m)) { $out[$m.Topic] = $m.Payload }
        $out
    }
    function Say([hashtable]$State, [string]$Field, [string]$Payload, [bool]$Retain) {
        Invoke-AmbMessage $State "ambientika/001122334455/set/$Field" $Payload $Retain
        Invoke-AmbPending $State -Force
    }
    function LastHex([FakeResponse]$r) { if ($r.Sent.Count) { ConvertTo-AmbHex $r.Sent[$r.Sent.Count - 1] } }
}

Describe 'Connecting a unit' {
    It 'announces it with the first status' {
        $s = NewState; $u = Connect $s
        $u.Device.Online | Should -BeTrue
        $m = Flush $s
        $m['ambientika/001122334455/availability'] | Should -Be 'online'
        ($m['ambientika/001122334455/state'] | ConvertFrom-Json).operating_mode | Should -Be 'heat_recovery'
        $m.Keys | Should -Contain 'homeassistant/fan/ambientika_001122334455/ventilation/config'
    }
    It 'keeps firmware data that arrives before the first status' {
        $s = NewState
        Receive-AmbData $s -ConnectionId a -Data (ConvertFrom-AmbHex $fwNew) -Response ([FakeResponse]::new()) -Address x
        $s.Devices['001122334455'].Online | Should -BeFalse
        $null = Connect $s @{} 'a'
        ((Flush $s)['ambientika/001122334455/state'] | ConvertFrom-Json).radio_firmware | Should -Be '1.1.14'
    }
    It 'sends commands over the newest connection' {
        $s = NewState; $a = Connect $s @{} 'c1'; $b = Connect $s @{} 'c2'
        Say $s operating_mode night
        $a.Response.Sent.Count | Should -Be 0
        $b.Response.Sent.Count | Should -Be 1
    }
    It 'takes names from the options' {
        $s = NewState @{ devices = @(@{ serial = '00:11:22:33:44:55'; name = 'Schlafzimmer' }) }
        (Connect $s).Device.Name | Should -Be 'Schlafzimmer'
    }
    It 'handles eight units side by side' {
        $s = NewState
        foreach ($i in 1..8) {
            $f = StatusFrame; $f[7] = $i
            Receive-AmbData $s -ConnectionId "c$i" -Data $f -Response ([FakeResponse]::new()) -Address "10.0.0.$i"
        }
        $s.Devices.Count | Should -Be 8
    }
    It 'marks silent units as offline and brings them back' {
        $s = NewState; $u = Connect $s; $null = Flush $s
        $u.Device.LastSeen = [DateTime]::UtcNow.AddSeconds(-101)
        Update-AmbHealth $s
        (Flush $s)['ambientika/001122334455/availability'] | Should -Be 'offline'
        $null = Connect $s @{} 'c2'
        (Flush $s)['ambientika/001122334455/availability'] | Should -Be 'online'
    }
    It 'goes offline when sending fails (<how>)' -ForEach @(@{ how = 'throw' }, @{ how = 'false' }) {
        $s = NewState; $u = Connect $s; $u.Response.Fail = $how
        Say $s operating_mode night
        $u.Device.Online | Should -BeFalse
    }
}

Describe 'Commands' {
    It 'sends the schedule flag to new units by default' {
        $s = NewState; $u = Connect $s
        Say $s operating_mode night
        LastHex $u.Response | Should -Be '0220001122334455010300010202'
    }
    It 'sends the flag of the cloud when silent commands are switched off' {
        $s = NewState @{ silent_commands = $false }; $u = Connect $s
        Say $s operating_mode night
        LastHex $u.Response | Should -Be '0220001122334455010300010201'
    }
    It 'sends 13 bytes to older units (<n> byte status)' -ForEach @(@{ n = 19 }, @{ n = 21 }) {
        $s = NewState; $u = Connect $s @{ Length = $n; Header = 0 }
        Say $s operating_mode night
        $u.Response.Sent[0].Length | Should -Be 13
        $u.Response.Sent[0][1] | Should -Be 0
    }
    It 'uses and stores a flag chosen by the user' {
        $s = NewState; $u = Connect $s
        Say $s command_flag not_available
        Say $s operating_mode night
        $u.Response.Sent[0][13] | Should -Be 0
        $again = NewState; Import-AmbSetting $again
        $again.Settings['001122334455'].command_flag | Should -Be 'not_available'
        Set-AmbUnitSetting $s '001122334455' @{ command_flag = 'auto' }
    }
    It 'combines changes that arrive together' {
        $s = NewState; $u = Connect $s @{ Mode = 11 }
        Invoke-AmbMessage $s 'ambientika/001122334455/set/power' 'ON' $false
        Invoke-AmbMessage $s 'ambientika/001122334455/set/speed_step' '3' $false
        Invoke-AmbPending $s; $u.Response.Sent.Count | Should -Be 0
        Invoke-AmbPending $s -Force
        $u.Response.Sent.Count | Should -Be 1
        LastHex $u.Response | Should -Be '0220001122334455010202010202'
    }
    It 'turns on with the last mode' {
        $s = NewState; $u = Connect $s @{ Mode = 11; Last = 0 }
        Say $s power ON
        $u.Response.Sent[0][9] | Should -Be 0
    }
    It 'turns on with heat recovery when the last mode was off' {
        $s = NewState; $u = Connect $s @{ Mode = 11; Last = 11 }
        Say $s hvac_mode fan_only
        $u.Response.Sent[0][9] | Should -Be 2
    }
    It 'turns off (<field> <value>)' -ForEach @(@{ field = 'power'; value = 'OFF' }, @{ field = 'hvac_mode'; value = 'off' }, @{ field = 'speed_step'; value = '0' }, @{ field = 'operating_mode'; value = 'off' }) {
        $s = NewState; $u = Connect $s
        Say $s $field $value
        $u.Response.Sent[0][9] | Should -Be 11
    }
    It 'lets the last of two contradicting requests win' {
        $s = NewState; $u = Connect $s
        Invoke-AmbMessage $s 'ambientika/001122334455/set/operating_mode' 'night' $false
        Say $s power OFF
        $u.Response.Sent[0][9] | Should -Be 11
        $s = NewState; $u = Connect $s
        Invoke-AmbMessage $s 'ambientika/001122334455/set/power' 'OFF' $false
        Say $s operating_mode night
        $u.Response.Sent[0][9] | Should -Be 3
    }
    It 'sends nothing when nothing would change' {
        $s = NewState; $u = Connect $s
        Say $s operating_mode heat_recovery; Say $s power ON; Say $s speed_step 1
        $u.Response.Sent.Count | Should -Be 0
    }
    It 'keeps mode <_> when the speed changes' -ForEach $speedModes {
        $s = NewState; $code = ConvertTo-AmbCode operating_mode $_; $u = Connect $s @{ Mode = $code }
        Say $s speed_step 2
        $u.Response.Sent[0][9] | Should -Be $code
        $u.Response.Sent[0][10] | Should -Be 1
    }
    It 'changes from <_> to heat recovery when a speed is chosen' -ForEach $otherModes {
        $s = NewState; $u = Connect $s @{ Mode = (ConvertTo-AmbCode operating_mode $_) }
        Say $s speed_step 2
        $u.Response.Sent[0][9] | Should -Be 2
    }
    It 'never writes the automatic night speed back' {
        $s = NewState; $null = Connect $s @{ Speed = 1 }; $u = Connect $s @{ Mode = 3; Speed = 3 } 'c2'
        Say $s operating_mode heat_recovery
        $u.Response.Sent[0][10] | Should -Be 1
    }
    It 'maps <percent> % humidity to code <code>' -ForEach @(@{ percent = 40; code = 0 }, @{ percent = 50; code = 0 }, @{ percent = 55; code = 1 }, @{ percent = 75; code = 2 }) {
        $s = NewState; $u = Connect $s @{ Mode = 1; Humidity = $(if ($code -eq 1) { 0 } else { 1 }) }
        Say $s target_humidity $percent
        $u.Response.Sent[0][11] | Should -Be $code
    }
    It 'refuses <field>=<value> in heat recovery and reports the real state' -ForEach @(
        @{ field = 'humidity_level'; value = 'dry' }, @{ field = 'light_sensor_level'; value = 'off' }, @{ field = 'operating_mode'; value = 'turbo' }
        @{ field = 'fan_speed'; value = 'night' }, @{ field = 'speed_step'; value = '9' }, @{ field = 'speed_step'; value = 'x' }, @{ field = 'something'; value = '1' }
        @{ field = 'command_flag'; value = 'x' }
    ) {
        $s = NewState; $u = Connect $s; $null = Flush $s
        Say $s $field $value
        $u.Response.Sent.Count | Should -Be 0
        (Flush $s).Keys | Should -Contain 'ambientika/001122334455/state'
    }
    It 'ignores retained commands, unknown units and other topics' {
        $s = NewState; $u = Connect $s
        Say $s operating_mode night $true
        Invoke-AmbMessage $s 'ambientika/AABBCCDDEEFF/set/power' ON $false
        Invoke-AmbMessage $s 'other/001122334455/set/power' OFF $false
        Invoke-AmbPending $s -Force
        $u.Response.Sent.Count | Should -Be 0
    }
    It 'refuses commands for slaves' {
        $s = NewState; $u = Connect $s @{ Role = 2 }
        Say $s operating_mode night; Say $s reset_filter PRESS
        $u.Response.Sent.Count | Should -Be 0
    }
    It 'resets the filter' {
        $s = NewState; $u = Connect $s @{ Filter = 2 }
        Say $s reset_filter PRESS
        LastHex $u.Response | Should -Be '022000112233445503'
    }
    It 'repeats the current state for the beep test' {
        $s = NewState; $u = Connect $s
        Send-AmbTestCommand $s $u.Device schedule_off
        LastHex $u.Response | Should -Be '0220001122334455010200010201'
    }
}

Describe 'Outdoor weather' {
    It 'answers a request once per minute' {
        $s = NewState; $u = Connect $s
        $ping = ConvertFrom-AmbHex '0420001122334455'
        Receive-AmbData $s c1 $ping $u.Response x
        $u.Response.Sent.Count | Should -Be 0
        $s.Weather = @{ Temperature = 17.12; Humidity = 89; Time = [DateTime]::UtcNow }
        1..3 | ForEach-Object { Receive-AmbData $s c1 $ping $u.Response x }
        $u.Response.Sent.Count | Should -Be 1
        LastHex $u.Response | Should -Be '022000112233445504b0065901'
    }
    It 'never sends outdated weather' {
        $s = NewState; $u = Connect $s
        $s.Weather = @{ Temperature = 1; Humidity = 89; Time = [DateTime]::UtcNow.AddHours(-4) }
        Receive-AmbData $s c1 (ConvertFrom-AmbHex '0420001122334455') $u.Response x
        $u.Response.Sent.Count | Should -Be 0
    }
}

Describe 'Home Assistant discovery' {
    BeforeAll { $s = NewState; $master = Get-AmbDiscovery $s (Connect $s).Device }
    It 'offers the entities of ha-ambientika-ventilation' {
        $expected = 'climate/climate', 'fan/ventilation', 'select/operating_mode', 'select/humidity_level', 'select/light_sensor_level', 'button/reset_filter',
        'sensor/temperature', 'sensor/humidity', 'sensor/air_quality', 'sensor/filter_status', 'sensor/fan_speed', 'sensor/dew_point', 'sensor/absolute_humidity',
        'sensor/last_operating_mode', 'sensor/device_role', 'sensor/radio_firmware', 'sensor/micro_firmware', 'sensor/radio_at_firmware',
        'binary_sensor/humidity_alarm', 'binary_sensor/filter_problem', 'binary_sensor/night', 'binary_sensor/schedule', 'binary_sensor/power'
        $found = $master.Keys | ForEach-Object { $p = $_ -split '/'; "$($p[1])/$($p[3])" }
        foreach ($e in $expected) { $found | Should -Contain $e }
    }
    It 'gives every entity a unique id and valid JSON' {
        $ids = $master.Values | ForEach-Object { ($_ | ConvertTo-Json -Depth 6 | ConvertFrom-Json).unique_id }
        @($ids | Sort-Object -Unique).Count | Should -Be @($master.Values | Where-Object { $_ }).Count
    }
    It 'only uses values that exist in the state' {
        $keys = (Get-AmbStatePayload $s $s.Devices['001122334455']).Keys
        foreach ($m in [regex]::Matches(($master | ConvertTo-Json -Depth 6), 'value_json\.(\w+)')) { $keys | Should -Contain $m.Groups[1].Value }
    }
    It 'removes the controls when a master becomes a slave' {
        $s2 = NewState; $null = Connect $s2; $null = Flush $s2; $null = Connect $s2 @{ Role = 1 }
        $m = Flush $s2
        $m['homeassistant/fan/ambientika_001122334455/ventilation/config'] | Should -Be ''
        $m['homeassistant/sensor/ambientika_001122334455/temperature/config'] | Should -Not -BeNullOrEmpty
    }
    It 'offers the twilight sensor only to units that have one' {
        $s2 = NewState; $null = Connect $s2 @{ Light = 0 }
        (Flush $s2)['homeassistant/select/ambientika_001122334455/light_sensor_level/config'] | Should -Be ''
        $null = Connect $s2 @{ Light = 1 }
        (Flush $s2)['homeassistant/select/ambientika_001122334455/light_sensor_level/config'] | Should -Not -BeNullOrEmpty
    }
    It 'speaks English on request' {
        $e = NewState @{ language = 'en' }
        (Get-AmbDiscovery $e (Connect $e).Device)['homeassistant/fan/ambientika_001122334455/ventilation/config'].name | Should -Be 'Ventilation'
    }
    It 'publishes everything again when Home Assistant starts' {
        $s2 = NewState; $null = Connect $s2; $null = Flush $s2
        Invoke-AmbMessage $s2 'homeassistant/status' 'online' $false
        (Flush $s2).Count | Should -BeGreaterThan 25
    }
    It 'queues nothing without a broker' {
        $s2 = NewState; $s2.MqttOnline = $false; $null = Connect $s2
        $s2.Outbox.Count | Should -Be 0
    }
}

Describe 'Configuration' {
    It 'reads the options of Home Assistant' {
        '{"mqtt_host":"h","silent_commands":false,"devices":[{"serial":"1","name":"a"}]}' | Set-Content "$TestDrive/o.json"
        $c = Import-AmbConfig "$TestDrive/o.json" @{ SUPERVISOR_TOKEN = 't' }
        $c.mqtt_host | Should -Be 'h'; $c.silent_commands | Should -BeFalse; $c.devices[0].name | Should -Be 'a'; $c.supervisor_token | Should -Be 't'
    }
    It 'reads environment variables' {
        $c = Import-AmbConfig '/none' @{ AMBIENTIKA_MQTT_PORT = '1884'; AMBIENTIKA_SILENT_COMMANDS = 'false'; AMBIENTIKA_DEVICES = '[{"serial":"1","name":"a"}]'; OTHER = 'x' }
        $c.mqtt_port | Should -Be 1884; $c.silent_commands | Should -BeFalse; $c.devices[0].name | Should -Be 'a'; $c.Count | Should -Be 3
    }
    It 'survives a broken settings file' {
        New-Item -ItemType Directory "$TestDrive/b" | Out-Null; '{' | Set-Content "$TestDrive/b/settings.json"
        { Import-AmbSetting (New-AmbState @{ data_path = "$TestDrive/b"; log_level = 'error' }) } | Should -Not -Throw
    }
    It 'asks the Supervisor for the broker' {
        Mock Invoke-RestMethod -ModuleName AmbientikaCore { [pscustomobject]@{ data = [pscustomobject]@{ host = 'core-mosquitto'; port = 1883; username = 'u'; password = 'p'; ssl = $false } } }
        $b = Get-AmbMqttSetting (NewState @{ supervisor_token = 't' })
        $b.HostName | Should -Be 'core-mosquitto'; $b.Password | Should -Be 'p'
        { Get-AmbMqttSetting (NewState) } | Should -Throw
    }
    It 'reads outdoor weather from Home Assistant' {
        Mock Invoke-RestMethod -ModuleName AmbientikaCore { [pscustomobject]@{ state = if ($Uri -like '*temp*') { '3.5' } else { '81' } } }
        $s = NewState @{ supervisor_token = 't'; weather_temperature_entity = 'sensor.temp'; weather_humidity_entity = 'sensor.hum' }
        Update-AmbWeather $s
        $s.Weather.Temperature | Should -Be 3.5; $s.Weather.Humidity | Should -Be 81
    }
    It 'ignores weather that is not a number' {
        Mock Invoke-RestMethod -ModuleName AmbientikaCore { [pscustomobject]@{ state = 'unavailable' } }
        $s = NewState @{ supervisor_token = 't'; weather_temperature_entity = 'a'; weather_humidity_entity = 'b' }
        Update-AmbWeather $s
        $s.Weather | Should -BeNullOrEmpty
    }
}

Describe 'DNS server' {
    It 'builds the command line of dnsmasq' {
        $a = Get-AmbDnsArgument (New-AmbState @{ dns_redirect_ip = '192.168.1.10'; dns_upstream = '192.168.1.1:5353' }).Config
        $a | Should -Contain '--address=/app.ambientika.eu/192.168.1.10'
        $a | Should -Contain '--local=/app.ambientika.eu/'
        $a | Should -Contain '--server=192.168.1.1#5353'
        $a | Should -Contain '--port=53'
        $a | Should -Not -Contain '--log-queries'
    }
    It 'reports a missing option instead of starting' {
        $s = NewState @{ dns_enabled = $true; dns_redirect_ip = '192.168.1.10' }
        Update-AmbDns $s
        $s.DnsStatus | Should -Match 'dns_upstream is missing'
        $s.DnsProcess | Should -BeNullOrEmpty
    }
    It 'does nothing when switched off' { $s = NewState; Update-AmbDns $s; $s.DnsStatus | Should -Be 'off' }
}

Describe 'Names and groups' {
    It 'keeps all settings of a unit when one changes' {
        $s = NewState; $u = Connect $s @{ Role = 2 }
        Set-AmbUnitSetting $s '001122334455' @{ command_flag = 'none' }
        Set-AmbUnitSetting $s '001122334455' @{ master = 'aa:bb:cc:dd:ee:ff' }
        Set-AmbUnitSetting $s '001122334455' @{ name = ' Speisekammer ' }
        $again = NewState; Import-AmbSetting $again; $v = Connect $again @{ Role = 2 }
        $v.Device.Name | Should -Be 'Speisekammer'
        $shown = (Get-AmbOverview $again).devices[0]
        $shown.follows | Should -Be 'AABBCCDDEEFF'
        $shown.active_flag | Should -Be 'none'
        Remove-Item "$TestDrive/settings.json"
    }
    It 'publishes a new name to Home Assistant' {
        $s = NewState; $null = Connect $s; $null = Flush $s
        Set-AmbUnitSetting $s '001122334455' @{ name = 'Bad' }
        ((Flush $s)['homeassistant/fan/ambientika_001122334455/ventilation/config'] | ConvertFrom-Json).device.name | Should -Be 'Bad'
        Remove-Item "$TestDrive/settings.json"
    }
    It 'reads name and master from the options, the web page wins' {
        $s = NewState @{ devices = @(@{ serial = '00:11:22:33:44:55'; name = 'A'; master = 'AA-BB-CC-DD-EE-01' }) }
        $u = Connect $s @{ Role = 1 }
        $u.Device.Name | Should -Be 'A'
        (Get-AmbOverview $s).devices[0].follows | Should -Be 'AABBCCDDEE01'
        Set-AmbUnitSetting $s '001122334455' @{ master = '' }
        (Get-AmbOverview $s).devices[0].follows | Should -Be ''
        Remove-Item "$TestDrive/settings.json"
    }
    It 'never shows a master as follower' {
        $s = NewState @{ devices = @(@{ serial = '001122334455'; master = 'AABBCCDDEE01' }) }; $null = Connect $s
        (Get-AmbOverview $s).devices[0].follows | Should -Be ''
    }
    It 'refuses <label>' -ForEach @(
        @{ label = 'a long name'; v = @{ name = 'x' * 61 } }, @{ label = 'a wrong serial'; v = @{ master = '12' } }
        @{ label = 'itself as master'; v = @{ master = '001122334455' } }, @{ label = 'unknown settings'; v = @{ x = '1' } }
    ) { { Set-AmbUnitSetting (NewState) '001122334455' $v } | Should -Throw }
}

Describe 'Names from the cloud' {
    BeforeAll {
        # Shape of /House/houses-info; two houses use the same zone numbers.
        $script:houses = @'
[{"id":1,"name":"Haus","rooms":[
  {"id":1,"name":"Bad","devices":[{"id":1,"name":"Bad 2","serialNumber":"001122334455","role":"Master","zoneIndex":3}]},
  {"id":2,"name":"Arbeit","devices":[{"id":2,"name":" Arbeitszimmer ","serialNumber":"AABBCCDDEE01","role":"SlaveOppositeMaster","zoneIndex":3},
                                   {"id":3,"name":"Allein","serialNumber":"AABBCCDDEE02","role":"SlaveEqualMaster","zoneIndex":5}]}]},
 {"id":2,"name":"Ferienhaus","zones":[{"rooms":[{"devices":[{"name":"Fremd","serialNumber":"AABBCCDDEE03","role":1,"zoneIndex":3}]}]}]}]
'@
        function CloudState { NewState @{ cloud_username = 'u'; cloud_password = 'p' } }
    }
    AfterEach { Remove-Item "$TestDrive/cloud.json", "$TestDrive/settings.json" -ErrorAction Ignore }
    It 'finds names and the master of the same house and zone' {
        $u = ConvertFrom-AmbCloudHouse ($houses | ConvertFrom-Json -AsHashtable -NoEnumerate)
        $u.Count | Should -Be 4
        $u['001122334455'].name | Should -Be 'Bad 2'; $u['001122334455'].master | Should -Be ''
        $u['AABBCCDDEE01'].name | Should -Be 'Arbeitszimmer'; $u['AABBCCDDEE01'].master | Should -Be '001122334455'
        $u['AABBCCDDEE02'].master | Should -Be ''; $u['AABBCCDDEE03'].master | Should -Be ''
    }
    It 'renames connected units and remembers the names' {
        Mock Invoke-RestMethod -ModuleName AmbientikaCore { [pscustomobject]@{ jwtToken = 'token' } }
        Mock Invoke-WebRequest -ModuleName AmbientikaCore { [pscustomobject]@{ Content = $houses } }
        $s = CloudState; $u = Connect $s; $null = Flush $s
        Update-AmbCloud $s
        $u.Device.Name | Should -Be 'Bad 2'
        ((Flush $s)['homeassistant/fan/ambientika_001122334455/ventilation/config'] | ConvertFrom-Json).device.name | Should -Be 'Bad 2'
        Should -Invoke Invoke-WebRequest -ModuleName AmbientikaCore -ParameterFilter { $Headers.Authorization -eq 'Bearer token' } -Times 1
        Update-AmbCloud $s
        Should -Invoke Invoke-RestMethod -ModuleName AmbientikaCore -Times 1 -Exactly
        $again = CloudState; Import-AmbCloudCache $again
        (Connect $again).Device.Name | Should -Be 'Bad 2'
    }
    It 'prefers the web page over the cloud and the cloud over the options' {
        $s = NewState @{ devices = @(@{ serial = '001122334455'; name = 'Option' }) }
        Get-AmbUnitName $s '001122334455' | Should -Be 'Option'
        $s.Cloud = @{ '001122334455' = @{ name = 'Cloud'; master = '' } }
        Get-AmbUnitName $s '001122334455' | Should -Be 'Cloud'
        Set-AmbUnitSetting $s '001122334455' @{ name = 'Web' }
        Get-AmbUnitName $s '001122334455' | Should -Be 'Web'
        Set-AmbUnitSetting $s '001122334455' @{ name = '' }
        Get-AmbUnitName $s '001122334455' | Should -Be 'Cloud'
    }
    It 'keeps known names when the cloud is not reachable and tries again soon' {
        Mock Invoke-RestMethod -ModuleName AmbientikaCore { throw 'offline' }
        $s = CloudState; $s.Cloud = @{ '001122334455' = @{ name = 'Alt'; master = '' } }
        Update-AmbCloud $s
        $s.Cloud['001122334455'].name | Should -Be 'Alt'
        ($s.CloudNext - [DateTime]::UtcNow).TotalMinutes | Should -BeLessThan 11
    }
    It 'does nothing without a login' {
        Mock Invoke-RestMethod -ModuleName AmbientikaCore { throw 'must not be called' }
        Update-AmbCloud (NewState)
        Should -Invoke Invoke-RestMethod -ModuleName AmbientikaCore -Times 0 -Exactly
    }
}
