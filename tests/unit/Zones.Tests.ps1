BeforeAll {
    $modules = "$PSScriptRoot/../../ambientika_server/app/modules"
    foreach ($m in 'Protocol', 'Mqtt', 'Core', 'Zones') { Import-Module "$modules/Ambientika$m.psm1" -Force -Global }
    if (-not ('ZoneResponse' -as [type])) {
        Add-Type -TypeDefinition 'public class ZoneResponse { public System.Collections.Generic.List<string> Sent = new System.Collections.Generic.List<string>(); public System.Threading.Tasks.Task<bool> Write(byte[] d, bool f) { Sent.Add(System.Convert.ToHexString(d).ToLowerInvariant()); return System.Threading.Tasks.Task.FromResult(true); } }'
    }
    $script:bath, $script:office = 'AA0000000001', 'AA0000000002'
    $script:start = [DateTime]::new(2026, 7, 1, 12, 0, 0, [DateTimeKind]::Utc)

    function Config([hashtable]$Zone = @{}, [hashtable]$Settings = @{}) {
        @{ settings = $Settings; zones = @(@{ id = 'z1'; name = 'Bad und Büro'; units = @(
                        @{ serial = $bath; humidity_entities = 'sensor.bath'; speeds = @{ day = 'medium'; twilight = 'low'; dark = 'low'; quiet = 'off' } }
                        @{ serial = $office; humidity_entities = @('sensor.office', 'sensor.hall'); temperature_entity = 'sensor.office_t'; speeds = @{ day = 'high'; twilight = 'medium'; dark = 'low'; quiet = 'low' } }) } + $Zone) }
    }
    function Room([string]$Serial, $Humidity = 50, $Temperature = 21, $Air = $null) {
        $absolute = if ($null -ne $Humidity -and $null -ne $Temperature) { Get-AmbAbsoluteHumidity $Temperature $Humidity } else { $null }
        @{ serial = $Serial; humidity = $Humidity; temperature = $Temperature; absolute = $absolute; air = $Air; humidity_on = 65; humidity_off = 58; source = 'unit' }
    }
    function Outside($Temperature = $null, $Humidity = $null) {
        @{ temperature = $Temperature; humidity = $Humidity; absolute = if ($null -ne $Humidity) { Get-AmbAbsoluteHumidity $Temperature $Humidity } else { $null } }
    }
    function Decide([object[]]$Rooms, [hashtable]$Outdoor = (Outside), [hashtable]$Memory = @{}, [int]$Minute = 0, [hashtable]$Zone = @{}, [hashtable]$Outlook) {
        $c = ConvertTo-AmbZoneConfig (Config $Zone)
        foreach ($room in $Rooms) { if (-not $room.ContainsKey('outdoor')) { $room.outdoor = $Outdoor } }
        Get-AmbZoneDecision -Zone $c.zones[0] -Settings $c.settings -Rooms $Rooms -Memory $Memory -Now $start.AddMinutes($Minute) -Outlook $Outlook
    }
    # The next 24 hours: some hours with this temperature and humidity, the others cool and dry.
    function Ahead([int]$Hours = 10, $Temperature = 24, $Humidity = 85) {
        $high = Get-AmbAbsoluteHumidity $Temperature $Humidity; $low = Get-AmbAbsoluteHumidity 15 60
        @{ temperature = $Temperature; absolute = [double[]]@(1..24 | ForEach-Object { if ($_ -le $Hours) { $high } else { $low } }) }
    }
    function NewState([hashtable]$Zone = @{}, [hashtable]$Values = @{}) {
        $dir = Join-Path $TestDrive ([guid]::NewGuid()); $null = New-Item -ItemType Directory $dir
        $s = New-AmbState -Config @{ data_path = $dir; log_level = 'error'; setup_delay = 0 }
        $s.MqttOnline = $true
        Set-AmbZoneConfig $s (Config $Zone)
        $s.Values = @{ Time = [DateTime]::UtcNow; Data = $Values }
        $s
    }
    function Status([hashtable]$State, [string]$Serial, [int]$Mode = 8, [int]$Speed = 1, [int]$Humidity = 50, [int]$Role = 0, $Response) {
        $b = [byte[]](@(1, 0) + [Convert]::FromHexString($Serial) + @($Mode, $Speed, 2, 21, $Humidity, 0, 0, 0, 0, $Role, 1, 1, 0xD0, 2))
        Receive-AmbData $State -ConnectionId $Serial -Data $b -Response $Response -Address '10.0.0.5'
    }
    function OwnZone([hashtable]$State) { Set-AmbUnitSetting $State $bath @{ air_zone = 13 }; Set-AmbUnitSetting $State $office @{ air_zone = 14 } }
    # Middle of a half cycle in which the first unit takes in air
    function Even { [DateTime]::UnixEpoch.AddSeconds(140 * [Math]::Floor(([DateTime]::UtcNow - [DateTime]::UnixEpoch).TotalSeconds / 140) + 30) }
}

Describe 'Zone configuration' {
    It 'fills in everything that is missing' {
        $c = ConvertTo-AmbZoneConfig @{ zones = @(@{ name = 'A'; units = @(@{ serial = 'aa:00:00:00:00:01' }) }) }
        $c.settings.half_cycle | Should -Be 70
        $c.settings.light_entity | Should -Be 'sun.sun#elevation'
        $c.zones[0].program | Should -Be 'auto'
        $c.zones[0].id | Should -Match '^[a-z0-9]{8}$'
        $c.zones[0].units[0].serial | Should -Be $bath
        $c.zones[0].units[0].speeds.Keys | Sort-Object | Should -Be 'dark', 'day', 'quiet', 'twilight'
    }
    It 'survives saving and loading' {
        $s = NewState
        $before = $s.ZoneConfig | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        Import-AmbZone $s
        $after = $s.ZoneConfig | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        $after.zones[0].units[1].humidity_entities | Should -Be $before.zones[0].units[1].humidity_entities
        $after.zones[0].units[1].speeds.day | Should -Be 'high'
        $s.ZoneConfig.zones[0].units[0].humidity_entities.Count | Should -Be 1
    }
    It 'refuses <Name>' -ForEach @(
        @{ Name = 'a unit in two zones'; Data = @{ zones = @(@{ name = 'A'; units = @(@{ serial = 'AA0000000001' }) }, @{ name = 'B'; units = @(@{ serial = 'AA0000000001' }) }) } }
        @{ Name = 'a zone without a name'; Data = @{ zones = @(@{ units = @() }) } }
        @{ Name = 'an unknown speed'; Data = @{ zones = @(@{ name = 'A'; units = @(@{ serial = 'AA0000000001'; speeds = @{ day = 'turbo' } }) }) } }
        @{ Name = 'an unknown program'; Data = @{ zones = @(@{ name = 'A'; program = 'smart' }) } }
        @{ Name = 'template code as entity'; Data = @{ zones = @(@{ name = 'A'; units = @(@{ serial = 'AA0000000001'; temperature_entity = "a.b') }}{{ x" }) }) } }
        @{ Name = 'drying that never ends'; Data = @{ zones = @(@{ name = 'A'; units = @(@{ serial = 'AA0000000001'; humidity_on = 50; humidity_off = 60 }) }) } }
        @{ Name = 'dark above twilight'; Data = @{ settings = @{ dark_below = 5 } ; zones = @(@{ name = 'A' }) } }
    ) { { ConvertTo-AmbZoneConfig $Data } | Should -Throw }
    It 'keeps the old zones when the new ones are wrong' {
        $s = NewState
        { Set-AmbZoneConfig $s @{ zones = @(@{ name = '' }) } } | Should -Throw
        $s.ZoneConfig.zones[0].name | Should -Be 'Bad und Büro'
    }
}

Describe 'Decision' {
    It 'reverses normally' { (Decide @((Room $bath), (Room $office))).pattern | Should -Be 'pendulum' }
    It 'blows out of <Wet> when it is humid there' -ForEach @(@{ Wet = 'AA0000000001'; Dry = 'AA0000000002' }, @{ Wet = 'AA0000000002'; Dry = 'AA0000000001' }) {
        $d = Decide @((Room $Wet 70), (Room $Dry 50))
        $d.pattern, $d.reason | Should -Be 'flow', 'humidity'
        $d.extract | Should -Be $Wet
    }
    It 'ends below the lower limit, not at the upper one' {
        $m = @{}
        (Decide @((Room $bath 66), (Room $office)) -Memory $m).pattern | Should -Be 'flow'
        (Decide @((Room $bath 60), (Room $office)) -Memory $m -Minute 20).pattern | Should -Be 'flow'
        (Decide @((Room $bath 57), (Room $office)) -Memory $m -Minute 30).pattern | Should -Be 'pendulum'
        (Decide @((Room $bath 60), (Room $office)) -Memory $m -Minute 40).pattern | Should -Be 'pendulum'
    }
    It 'blows out of the more humid room when both are humid and does not flutter' {
        $m = @{}
        (Decide @((Room $bath 80), (Room $office 70)) -Memory $m).extract | Should -Be $bath
        (Decide @((Room $bath 71), (Room $office 73)) -Memory $m -Minute 15).extract | Should -Be $bath
        (Decide @((Room $bath 67), (Room $office 73)) -Memory $m -Minute 20).extract | Should -Be $office
        (Decide @((Room $bath 80), (Room $office 73)) -Memory $m -Minute 22).extract | Should -Be $office -Because 'a direction lasts at least 10 minutes'
        (Decide @((Room $bath 80), (Room $office 73)) -Memory $m -Minute 31).extract | Should -Be $bath
    }
    It 'turns at once when the first room is dry and the other one is humid' {
        $m = @{}
        (Decide @((Room $bath 70), (Room $office 50)) -Memory $m).extract | Should -Be $bath
        (Decide @((Room $bath 50), (Room $office 70)) -Memory $m -Minute 2).extract | Should -Be $office
    }
    It 'pauses after two hours of drying' {
        $m = @{}; $rooms = @((Room $bath 90), (Room $office))
        $null = Decide $rooms -Memory $m
        (Decide $rooms -Memory $m -Minute 119).pattern | Should -Be 'flow'
        (Decide $rooms -Memory $m -Minute 121).reason | Should -Be 'humidity_pause'
        (Decide $rooms -Memory $m -Minute 152).pattern | Should -Be 'flow'
    }
    It 'does not dry with outdoor air that contains more water' {
        $d = Decide @((Room $bath 70 20), (Room $office 50 20)) (Outside 24 90)
        $d.pattern, $d.reason, $d.speed | Should -Be 'pendulum', 'humid_outside', 'low'
    }
    It 'dries with cold humid winter air' { (Decide @((Room $bath 70 20), (Room $office 50 20)) (Outside 2 97)).reason | Should -Be 'humidity' }
    It 'judges the air where it comes in' {
        $wet, $dry = (Room $bath 70 20), (Room $office 50 20)
        $wet.outdoor = Outside 30 80; $dry.outdoor = Outside 15 50
        (Decide @($wet, $dry)).reason | Should -Be 'humidity'
        $wet.outdoor, $dry.outdoor = $dry.outdoor, $wet.outdoor
        (Decide @($wet, $dry)).reason | Should -Be 'humid_outside'
    }
    It 'stops when it is warmer outside in summer' { (Decide @((Room $bath 50 25), (Room $office 50 25)) (Outside 31 30)).pattern | Should -Be 'off' }
    It 'still dries on a hot day, through the heat exchanger' {
        $d = Decide @((Room $bath 75 25), (Room $office 50 25)) (Outside 31 30)
        $d.pattern, $d.reason | Should -Be 'pendulum', 'humidity_hot'
    }
    It 'welcomes warm air when the rooms are not warm' { (Decide @((Room $bath 50 19), (Room $office 50 19)) (Outside 24 30)).reason | Should -Be 'pendulum' }
    It 'cools with outdoor air, into the warmest room' {
        $d = Decide @((Room $bath 50 24), (Room $office 50 27)) (Outside 17 60)
        $d.pattern, $d.reason | Should -Be 'flow', 'cooling'
        $d.extract | Should -Be $bath
        (Decide @((Room $bath 50 24), (Room $office 50 27)) (Outside 17 60) -Zone @{ cooling = $false }).pattern | Should -Be 'pendulum'
    }
    It 'never cools in winter, even in a heated room' { (Decide @((Room $bath 50 25), (Room $office 50 27)) (Outside 9 80)).reason | Should -Be 'pendulum' }
    It 'does not flutter when the outdoor air is nearly as humid' {
        $m = @{}
        $absolute = (Room $bath 70 20).absolute
        $reasons = foreach ($gain in 0.6, 0.9, 0.5, 0.1, 0.5) {
            $o = @{ temperature = 15; humidity = 80; absolute = $absolute - $gain }
            (Decide @((Room $bath 70 20), (Room $office 50 20)) $o -Memory $m).reason
        }
        $reasons | Should -Be 'humid_outside', 'humidity', 'humidity', 'humid_outside', 'humid_outside'
    }
    It 'raises the speed for bad air' {
        $d = Decide @((Room $bath), (Room $office 50 21 1300))
        $d.pattern, $d.reason, $d.speed | Should -Be 'pendulum', 'air_quality', 'boost'
    }
    It 'does not blow cold air into a cold room' { (Decide @((Room $bath 75 20), (Room $office 50 15)) (Outside -5 80)).reason | Should -Be 'cold' }
    It 'slows down in dry air' { (Decide @((Room $bath 40), (Room $office 30))).speed | Should -Be 'low' }
    It 'works without any values' { (Decide @((Room $bath $null $null), (Room $office $null $null))).pattern | Should -Be 'pendulum' }
    It 'works with one unit alone' { (Decide @(, (Room $bath 70))).extract | Should -Be $bath }
    It 'lets one of three rooms blow out and two take in' { (Decide @((Room $bath 70), (Room $office), (Room 'AA0000000003'))).extract | Should -Be $bath }
    It 'follows the program <_>' -ForEach 'off', 'manual', 'pendulum' {
        (Decide @((Room $bath 90), (Room $office)) -Zone @{ program = $_ }).pattern | Should -Be $_
    }
}

Describe 'Ventilating ahead' {
    It 'dries a nearly humid room before humid weather, at the wanted speed' {
        $d = Decide @((Room $bath 61 22), (Room $office 50 22)) (Outside 15 60) -Outlook (Ahead)
        $d.pattern, $d.reason, $d.speed, $d.extract | Should -Be 'flow', 'predrying', 'wish', $bath
    }
    It 'does nothing early <Name>' -ForEach @(
        @{ Name = 'without a forecast'; Humidity = 61; Out = 60; Next = { $null } }
        @{ Name = 'when the humid weather is short'; Humidity = 61; Out = 60; Next = { Ahead 3 } }
        @{ Name = 'when it stays dry'; Humidity = 61; Out = 60; Next = { Ahead 0 } }
        @{ Name = 'when the room is dry enough'; Humidity = 56; Out = 60; Next = { Ahead } }
        @{ Name = 'when the outdoor air is hardly drier'; Humidity = 61; Out = 90; Next = { Ahead } }
        @{ Name = 'without a humidity'; Humidity = $null; Out = 60; Next = { Ahead } }
    ) { (Decide @((Room $bath $Humidity 22), (Room $office 50 22)) (Outside 15 $Out) -Outlook (& $Next)).reason | Should -Be 'pendulum' }
    It 'ends early drying 6 % below the lower limit' {
        $m = @{}
        $shown = foreach ($step in @(0, 61), @(20, 55), @(40, 52.5), @(60, 51), @(80, 55)) { (Decide @((Room $bath $step[1] 22), (Room $office 45 22)) (Outside 15 60) $m $step[0] -Outlook (Ahead)).reason }
        $shown | Should -Be 'predrying', 'predrying', 'predrying', 'pendulum', 'pendulum'
    }
    It 'never holds back what a room needs now' {
        (Decide @((Room $bath 70 22), (Room $office 61 22)) (Outside 15 60) -Outlook (Ahead)).reason | Should -Be 'humidity'
        (Decide @((Room $bath 70 22), (Room $office 50 22)) (Outside 15 60) -Outlook (Ahead 0)).reason | Should -Be 'humidity'
        (Decide @((Room $bath 61 22 1500), (Room $office 50 22)) (Outside 15 60) -Outlook (Ahead)).reason | Should -Be 'air_quality'
    }
    It 'changes nothing in winter' { (Decide @((Room $bath 62 21), (Room $office 50 21)) (Outside 2 97) -Outlook (Ahead 24 4 98)).reason | Should -Be 'pendulum' }
    It 'protects cold rooms while drying early' { (Decide @((Room $bath 61 22), (Room $office 50 15)) (Outside 12 60) -Outlook (Ahead)).reason | Should -Be 'cold' }
    It 'cools in the night before a hot day' {
        $rooms = { @((Room $bath 50 22), (Room $office 50 23)) }
        $d = Decide (& $rooms) (Outside 16 60) -Outlook (Ahead 8 31 40)
        $d.reason, $d.extract | Should -Be 'precooling', $bath
        (Decide (& $rooms) (Outside 16 60)).reason | Should -Be 'pendulum'
        (Decide (& $rooms) (Outside 16 60) -Outlook (Ahead 8 22 40)).reason | Should -Be 'pendulum'
        (Decide (& $rooms) (Outside 9 60) -Outlook (Ahead 8 31 40)).reason | Should -Be 'pendulum'
        (Decide (& $rooms) (Outside 16 60) -Zone @{ cooling = $false } -Outlook (Ahead 8 31 40)).reason | Should -Be 'pendulum'
        (Decide @((Room $bath 35 22), (Room $office 40 23)) (Outside 19 95) -Outlook (Ahead 8 31 30)).reason | Should -Be 'pendulum'
    }
    It 'ends early cooling 2 °C below the summer temperature' {
        $m = @{}
        $shown = foreach ($step in @(0, 22), @(60, 21.2), @(120, 20.9), @(180, 21.5)) { (Decide @((Room $bath 50 $step[1]), (Room $office 50 $step[1])) (Outside 15 60) $m $step[0] -Outlook (Ahead 8 31 40)).reason }
        $shown | Should -Be 'precooling', 'precooling', 'pendulum', 'pendulum'
    }
    It 'keeps the real summer rules first' { (Decide @((Room $bath 50 25), (Room $office 50 25)) (Outside 31 40) -Outlook (Ahead 8 33 40)).reason | Should -Be 'heat_protection' }
    It 'looks at the next 24 hours only and forgets an old forecast' {
        $s = NewState
        Set-AmbZoneConfig $s (Config @{} @{ forecast = $true })
        $now = [DateTime]::UtcNow
        $hours = @(0..47 | ForEach-Object { @{ time = $now.AddHours($_); temperature = [double]$_; absolute = 10.0 } })
        $s.Forecast = @{ Entity = 'weather.home'; Hours = $hours; Time = $now; Error = '' }
        (Get-AmbOutlook $s $now).temperature | Should -Be 24
        (Get-AmbOutlook $s $now).absolute.Count | Should -Be 25
        Get-AmbOutlook $s $now.AddHours(7) | Should -BeNullOrEmpty
        $s.Forecast.Hours = $hours[0..5]; Get-AmbOutlook $s $now | Should -BeNullOrEmpty
        $s.Forecast.Hours = $hours; Set-AmbZoneConfig $s (Config); Get-AmbOutlook $s $now | Should -BeNullOrEmpty
    }
    It 'refuses <_> as weather service' -ForEach 'sensor.rain', "weather.x') }}" { { Set-AmbZoneConfig (NewState) (Config @{} @{ weather_entity = $_ }) } | Should -Throw }
}

Describe 'Rhythm and speed' {
    BeforeAll {
        $c = ConvertTo-AmbZoneConfig (Config); $zone = $c.zones[0]
        function Target([int]$Index, [string]$Period = 'day', [double]$Second = 0, [hashtable]$Decision = @{ pattern = 'pendulum'; speed = 'wish'; extract = @() }) {
            Get-AmbUnitTarget -Decision $Decision -Zone $zone -Unit $zone.units[$Index] -Index $Index -Period $Period -HalfCycle 70 -Now ([DateTime]::UnixEpoch.AddSeconds(1400 + $Second))
        }
    }
    It 'always lets both units blow in opposite directions and changes every 70 s' {
        foreach ($second in 0, 69, 70, 139, 140) { (Target 0 day $second).Mode | Should -Not -Be (Target 1 day $second).Mode }
        (Target 0 day 0).Mode | Should -Be 'intake'; (Target 0 day 69).Mode | Should -Be 'intake'
        (Target 0 day 70).Mode | Should -Be 'extraction'; (Target 0 day 140).Mode | Should -Be 'intake'
    }
    It 'uses the wanted speed of unit <Index> for <Period>' -ForEach @(
        @{ Index = 0; Period = 'day'; Speed = 'medium' }, @{ Index = 1; Period = 'day'; Speed = 'high' }, @{ Index = 1; Period = 'twilight'; Speed = 'medium' }
        @{ Index = 1; Period = 'dark'; Speed = 'low' }, @{ Index = 1; Period = 'quiet'; Speed = 'low' }
    ) { (Target $Index $Period).Speed | Should -Be $Speed }
    It 'switches a unit off when that is wanted' { (Target 0 quiet).Mode | Should -Be 'off' }
    It 'is only louder than wanted by day' {
        $d = @{ pattern = 'flow'; speed = 'boost'; extract = @($bath) }
        (Target 0 day 0 $d).Speed | Should -Be 'high'; (Target 0 dark 0 $d).Speed | Should -Be 'low'; (Target 1 day 0 $d).Speed | Should -Be 'high'
    }
}

Describe 'Values of a room' {
    It 'prefers Home Assistant and takes the highest of several sensors' {
        $s = NewState @{} @{ 'sensor.office' = '55.5'; 'sensor.hall' = '61'; 'sensor.office_t' = '20' }
        Status $s $office -Humidity 90 -Response ([ZoneResponse]::new())
        $r = Get-AmbRoom $s $s.ZoneConfig.zones[0].units[1]
        $r.humidity, $r.temperature, $r.source | Should -Be 61, 20, 'home_assistant'
    }
    It 'uses the unit when the sensor is <_>' -ForEach 'unavailable', 'unknown', $null {
        $s = NewState @{} @{ 'sensor.bath' = $_ }
        Status $s $bath -Humidity 72 -Response ([ZoneResponse]::new())
        $r = Get-AmbRoom $s $s.ZoneConfig.zones[0].units[0]
        $r.humidity, $r.source | Should -Be 72, 'unit'
    }
    It 'ignores a humidity sensor in the field for the temperature' {
        $s = NewState @{} @{ 'sensor.office_t' = '49'; 'sensor.office' = '49'; units = @{ 'sensor.office_t' = '%'; 'sensor.office' = '%' } }
        Status $s $office -Response ([ZoneResponse]::new())
        $r = Get-AmbRoom $s $s.ZoneConfig.zones[0].units[1]
        $r.temperature, $r.humidity | Should -Be 21, 49
    }
    It 'uses the unit when Home Assistant has been silent for a while' {
        $s = NewState @{} @{ 'sensor.bath' = '50' }
        Status $s $bath -Humidity 72 -Response ([ZoneResponse]::new())
        $s.Values.Time = [DateTime]::UtcNow.AddMinutes(-6)
        (Get-AmbRoom $s $s.ZoneConfig.zones[0].units[0]).source | Should -Be 'unit'
    }
    It 'ignores the sensor of a unit while it takes in outdoor air' {
        $s = NewState; OwnZone $s; $r = [ZoneResponse]::new()
        $now = [DateTime]::UtcNow
        $s.Air[13] = @{ zone = 13; direction = 'extraction'; since = $now.AddSeconds(-30); time = $now; house_id = 1 }
        Status $s $bath -Humidity 70 -Response $r
        $s.Air[13] = @{ zone = 13; direction = 'intake'; since = $now.AddSeconds(-30); time = $now; house_id = 1 }
        Status $s $bath -Humidity 95 -Response $r
        $s.Devices[$bath].Room.humidity | Should -Be 70
    }
    It 'reads all entities with one request' {
        $s = NewState; $s.Config.supervisor_token = 't'
        Mock Invoke-RestMethod { [pscustomobject]@{ 'sensor.bath' = '71'; 'sun.sun#elevation' = -3.5 } } -ModuleName AmbientikaZones
        Update-AmbValue $s
        Get-AmbNumber $s 'sensor.bath' | Should -Be 71
        Get-AmbLight $s $s.ZoneConfig.zones[0] | Should -Be 'twilight'
        Should -Invoke Invoke-RestMethod -ModuleName AmbientikaZones -Times 1 -Exactly -ParameterFilter { $Body -match "state_attr\('sun.sun', 'elevation'\)" -and $Body -match "states\('sensor.hall'\)" }
    }
    It 'tells the time of day from <Value>' -ForEach @(
        @{ Value = 12; Light = 'day' }, @{ Value = -1; Light = 'twilight' }, @{ Value = -10; Light = 'dark' }, @{ Value = 'on'; Light = 'day' }
        @{ Value = 'off'; Light = 'dark' }, @{ Value = 'twilight'; Light = 'twilight' }, @{ Value = 'unavailable'; Light = $null }
    ) {
        $s = NewState @{} @{ 'sun.sun#elevation' = $Value }
        Get-AmbLight $s $s.ZoneConfig.zones[0] | Should -Be $Light
    }
    It 'prefers the brightness sensor of the zone' {
        $s = NewState @{ light_entity = 'sensor.lux'; twilight_below = 50; dark_below = 5 } @{ 'sun.sun#elevation' = 40; 'sensor.lux' = '20' }
        Get-AmbLight $s $s.ZoneConfig.zones[0] | Should -Be 'twilight'
    }
}

Describe 'Outdoor air' {
    BeforeAll {
        $values = @{ 'sensor.north' = '18'; 'sensor.garden' = '20'; 'weather#temperature' = 22; 'weather#humidity' = 60 }
        function Outdoor([string]$Own, [string]$General, [hashtable]$Data = $values) {
            $s = NewState @{} $Data
            $c = Config @{} @{ outdoor_temperature_entity = $General }; $c.zones[0].units[0].outdoor_temperature_entity = $Own
            Set-AmbZoneConfig $s $c
            $r = (Get-AmbRoom $s $s.ZoneConfig.zones[0].units[0]).outdoor
            $r.temperature, $r.temperature_source
        }
    }
    It 'prefers the sensor of the unit' { Outdoor sensor.north sensor.garden | Should -Be 18, 'own' }
    It 'then takes the general one' { Outdoor '' sensor.garden | Should -Be 20, 'general' }
    It 'then takes the weather of Home Assistant' { Outdoor '' '' | Should -Be 22, 'weather' }
    It 'goes on when a sensor has failed' { Outdoor sensor.broken sensor.garden | Should -Be 20, 'general' }
    It 'knows nothing without any source' { Outdoor '' '' @{} | Should -Be $null, 'none' }
    It 'combines temperature and humidity from different sources' {
        $s = NewState @{} $values
        $o = Get-AmbOutdoor $s @{ outdoor_temperature_entity = 'sensor.north'; outdoor_humidity_entity = '' }
        $o.temperature, $o.humidity, $o.absolute | Should -Be 18, 60, (Get-AmbAbsoluteHumidity 18 60)
    }
}

Describe 'Control of the units' {
    BeforeEach {
        $s = NewState @{ quiet_entities = 'binary_sensor.bed' } @{ 'sun.sun#elevation' = 30; 'sensor.bath' = '50'; 'sensor.office' = '50'; 'binary_sensor.bed' = 'off' }
        OwnZone $s
        $a, $b = [ZoneResponse]::new(), [ZoneResponse]::new()
        Status $s $bath -Mode 0 -Response $a; Status $s $office -Mode 0 -Response $b
        $t = Even
    }
    It 'starts both units in opposite directions, silently and at their own speed' {
        Update-AmbZone $s $t
        $a.Sent | Should -Be '0200aa0000000001010801020102'
        $b.Sent | Should -Be '0200aa0000000002010702020102'
    }
    It 'sends nothing twice and repeats only what was not taken over' {
        Update-AmbZone $s $t; Update-AmbZone $s $t.AddSeconds(5)
        $a.Sent.Count | Should -Be 1
        Status $s $bath -Mode 8 -Speed 1 -Response $a
        Update-AmbZone $s $t.AddSeconds(30)
        $a.Sent.Count | Should -Be 1; $b.Sent.Count | Should -Be 2
    }
    It 'turns the air towards the humid room: <Wet>' -ForEach @(@{ Wet = 'bath' }, @{ Wet = 'office' }) {
        $s.Values.Data["sensor.$Wet"] = '80'
        foreach ($seconds in 0, 70) {
            Update-AmbZone $s $t.AddSeconds($seconds)
            $s.Devices[$bath].Target.Mode | Should -Be $(if ($Wet -eq 'bath') { 'extraction' } else { 'intake' })
            $s.Devices[$office].Target.Mode | Should -Be $(if ($Wet -eq 'bath') { 'intake' } else { 'extraction' })
        }
    }
    It 'uses the interval of the zone, otherwise the general one' {
        foreach ($case in @(0, 140), @(200, 200)) {
            $c = Config @{ half_cycle = $case[0] } @{ half_cycle = 140 }
            Set-AmbZoneConfig $s $c
            $begin = [DateTime]::UnixEpoch.AddSeconds(2 * $case[1] * 10000)
            $modes = foreach ($second in 1, ($case[1] - 1), ($case[1] + 1)) { Update-AmbZone $s $begin.AddSeconds($second); $s.Devices[$bath].Target.Mode }
            $modes | Should -Be 'intake', 'intake', 'extraction'
        }
        { Set-AmbZoneConfig $s (Config @{ half_cycle = 20 }) } | Should -Throw
    }
    It 'is in presence mode while at least one of several lights is on: <Lights>' -ForEach @(
        @{ Lights = 'off', 'off', 'off'; Active = $false }, @{ Lights = 'off', 'on', 'off'; Active = $true }
        @{ Lights = 'on', 'on', 'on'; Active = $true }, @{ Lights = 'unavailable', 'off', 'on'; Active = $true }
        @{ Lights = 'unavailable', $null, 'off'; Active = $false }
    ) {
        Set-AmbZoneConfig $s (Config @{ quiet_entities = @('light.a', 'light.b', 'light.c') })
        foreach ($i in 0..2) { $s.Values.Data["light.$('abc'[$i])"] = $Lights[$i] }
        Update-AmbZone $s $t
        $s.ZoneRun['z1'].Period | Should -Be $(if ($Active) { 'quiet' } else { 'day' })
        (Get-AmbZonePayload $s $s.ZoneConfig.zones[0]).quiet | Should -Be $(if ($Active) { 'ON' } else { 'OFF' })
    }
    It 'waits before presence starts and ends' {
        Set-AmbZoneConfig $s (Config @{ quiet_entities = @('light.a', 'light.b'); quiet_on_delay = 2; quiet_off_delay = 10 })
        $shown = foreach ($step in @(0, 'off', 'off'), @(1, 'on', 'off'), @(2, 'off', 'off'), @(3, 'on', 'off'), @(4.9, 'on', 'on'), @(5, 'off', 'on'),
            @(20, 'off', 'off'), @(29, 'off', 'off'), @(29.5, 'on', 'off'), @(29.7, 'off', 'off'), @(39, 'off', 'off'), @(39.8, 'off', 'off')) {
            $s.Values.Data['light.a'] = $step[1]; $s.Values.Data['light.b'] = $step[2]
            Update-AmbZone $s $t.AddMinutes($step[0])
            [int]$s.ZoneRun['z1'].Quiet
        }
        $shown -join '' | Should -Be '000001111110'
        # Without entities the mode ends at once.
        $s.Values.Data['light.a'] = 'on'; Update-AmbZone $s $t.AddMinutes(50); Update-AmbZone $s $t.AddMinutes(53)
        $s.ZoneRun['z1'].Quiet | Should -BeTrue
        Set-AmbZoneConfig $s (Config @{ quiet_off_delay = 10 })
        Update-AmbZone $s $t.AddMinutes(53.1)
        $s.ZoneRun['z1'].Quiet | Should -BeFalse
    }
    It 'takes the first presence after a start at once' {
        Set-AmbZoneConfig $s (Config @{ quiet_entities = 'light.a'; quiet_on_delay = 30 })
        # Nothing was read from Home Assistant yet.
        $values, $s.Values = $s.Values, $null
        Update-AmbZone $s $t
        $s.ZoneRun['z1'].Quiet | Should -BeFalse
        $s.Values = $values; $s.Values.Data['light.a'] = 'on'
        Update-AmbZone $s $t.AddSeconds(5)
        $s.ZoneRun['z1'].Quiet | Should -BeTrue
    }
    It 'refuses a delay of <_> minutes' -ForEach -1, 241, 'x' { { Set-AmbZoneConfig $s (Config @{ quiet_off_delay = $_ }) } | Should -Throw }
    It 'runs at the speed for presence when somebody is in bed' {
        $s.Values.Data['binary_sensor.bed'] = 'on'
        Update-AmbZone $s $t
        $s.Devices[$bath].Target.Mode | Should -Be 'off'
        $s.Devices[$office].Target.Speed | Should -Be 'low'
    }
    It 'lets a unit reverse on its own when it <Name>' -ForEach @(
        @{ Name = 'leaves the zone'; Change = { Set-AmbZoneConfig $s @{ zones = @() } } }
        @{ Name = 'gets controlled by hand'; Change = { Set-AmbZoneValue $s -ZoneId z1 -Program manual } }
    ) {
        Status $s $bath -Mode 7 -Speed 1 -Response $a
        & $Change
        $a.Sent | Should -Be '0200aa0000000001010201020102'
    }
    It 'shows rooms always as a list' {
        (Get-AmbZoneOverview (NewState)).zones[0].rooms.GetType().IsArray | Should -BeTrue
        Set-AmbZoneConfig $s @{ zones = @(@{ id = 'one'; name = 'A'; units = @(@{ serial = $bath }) }) }
        Update-AmbZone $s $t
        (Get-AmbZoneOverview $s | ConvertTo-Json -Depth 8) | Should -Match '"rooms": \['
    }
    It 'never uses smart or auto' {
        foreach ($i in 0..20) { Update-AmbZone $s $t.AddSeconds(35 * $i) }
        foreach ($hex in @($a.Sent) + @($b.Sent)) { $hex.Substring(18, 2) | Should -BeIn '07', '08', '0b' }
    }
    It 'leaves the units alone in the program manual and refuses manual commands otherwise' {
        { Add-AmbCommand $s $s.Devices[$bath] @{ fan_speed = 'low' } } | Should -Throw '*zone*'
        Set-AmbZoneValue $s -ZoneId z1 -Program manual
        Update-AmbZone $s $t
        $a.Sent.Count | Should -Be 0
        { Add-AmbCommand $s $s.Devices[$bath] @{ fan_speed = 'low' } } | Should -Not -Throw
    }
    It 'waits a minute before it believes that it is dark' {
        Update-AmbZone $s $t
        $s.Values.Data['sun.sun#elevation'] = -20
        Update-AmbZone $s $t.AddSeconds(1); $s.ZoneRun['z1'].Light | Should -Be 'day'
        Update-AmbZone $s $t.AddSeconds(62); $s.ZoneRun['z1'].Light | Should -Be 'dark'
    }
    It 'hands over to the heat recovery of the units when the app ends' {
        Status $s $bath -Mode 8 -Response $a
        Stop-AmbZone $s
        $a.Sent[-1].Substring(18, 2) | Should -Be '02'
    }
    It 'also hands over when the unit has not yet confirmed the last command' {
        Update-AmbZone $s $t
        Stop-AmbZone $s
        $a.Sent[-1].Substring(18, 2) | Should -Be '02'
    }
    It 'takes program and speeds from Home Assistant' {
        Invoke-AmbMessage $s 'ambientika/zone_z1/set/program' 'pendulum' $false
        Invoke-AmbMessage $s "ambientika/$bath/set/speed_day" 'low' $false
        $s.ZoneConfig.zones[0].program | Should -Be 'pendulum'
        $s.ZoneConfig.zones[0].units[0].speeds.day | Should -Be 'low'
        { Invoke-AmbMessage $s 'ambientika/zone_z1/set/program' 'smart' $false } | Should -Not -Throw
        $s.ZoneConfig.zones[0].program | Should -Be 'pendulum'
    }
    It 'reports units offline that have not come back after a start' {
        $s = NewState; $m = $null
        Status $s $bath -Response ([ZoneResponse]::new())
        while ($s.Outbox.TryDequeue([ref]$m)) { }
        Publish-AmbAll $s
        $all = @{}; while ($s.Outbox.TryDequeue([ref]$m)) { $all[$m.Topic] = $m.Payload }
        $all["ambientika/$office/availability"] | Should -Be 'offline'
        $all["ambientika/$bath/availability"] | Should -Be 'online'
    }
    It 'offers zone entities and removes them with the zone' {
        $m = $null; while ($s.Outbox.TryDequeue([ref]$m)) { }
        Publish-AmbAll $s
        $all = @{}; while ($s.Outbox.TryDequeue([ref]$m)) { $all[$m.Topic] = $m.Payload }
        ($all['homeassistant/select/ambientika_zone_z1/program/config'] | ConvertFrom-Json).options | Should -Contain 'auto'
        $all["homeassistant/select/ambientika_$bath/speed_quiet/config"] | Should -Not -BeNullOrEmpty
        $all["homeassistant/climate/ambientika_$bath/climate/config"] | Should -Be ''
        Set-AmbZoneConfig $s @{ zones = @() }
        $all = @{}; while ($s.Outbox.TryDequeue([ref]$m)) { $all[$m.Topic] = $m.Payload }
        $all['homeassistant/select/ambientika_zone_z1/program/config'] | Should -Be ''
        $all["homeassistant/climate/ambientika_$bath/climate/config"] | Should -Not -BeNullOrEmpty
    }
}

Describe 'Leaving native zones' {
    BeforeEach {
        $s = NewState; $r = [ZoneResponse]::new()
        Status $s $bath -Role 2 -Response $r
    }
    It 'never sends a made up house number' {
        Update-AmbZone $s
        $r.Sent.Count | Should -Be 0
        $s.ZoneConfig.settings.house_id | Should -Be 0
    }
    It 'takes the house from the broadcasts and a zone number that is free' {
        $s.Air[15] = @{ zone = 15; direction = 'intake'; since = [DateTime]::UtcNow; time = [DateTime]::UtcNow; house_id = 33272 }
        Update-AmbZone $s
        $r.Sent | Should -Be '0200aa000000000100000ef8810000'
        (Get-AmbUnitSetting $s $bath native_role) | Should -Be 'slave_opposite_master'
        Update-AmbZone $s
        $r.Sent.Count | Should -Be 1 -Because 'every setup makes the unit beep'
        Status $s $bath -Role 0 -Mode 0 -Response $r
        Update-AmbZone $s
        $r.Sent[-1].Substring(16, 2) | Should -Be '01'
    }
    It 'puts a unit back' {
        $s.Air[1] = @{ zone = 1; direction = 'intake'; since = [DateTime]::UtcNow; time = [DateTime]::UtcNow; house_id = 33272 }
        { Restore-AmbNative $s $s.Devices[$bath] -Role slave_opposite_master -Zone 3 } | Should -Throw '*zone*'
        Set-AmbZoneConfig $s @{ zones = @() }
        Restore-AmbNative $s $s.Devices[$bath] -Role slave_opposite_master -Zone 3
        $r.Sent[-1] | Should -Be '0200aa0000000001000203f8810000'
    }
}

Describe 'Units that do not come back' {
    BeforeEach {
        $s = NewState; $s.Config.supervisor_token = 't'; $s.Config.dns_enabled = $false
        $s.Started = [DateTime]::UtcNow.AddMinutes(-10)
        Status $s $bath -Response ([ZoneResponse]::new())
        $calls = [System.Collections.Generic.List[string]]::new()
        $global:reconnectCalls = $calls
        Mock Invoke-RestMethod { $global:reconnectCalls.Add("$Uri $Body"); if ($Uri -like '*/template') { [pscustomobject]@{ id = 'dev1' } } elseif ($Uri -like '*/services') { @([pscustomobject]@{ domain = 'light' }, [pscustomobject]@{ domain = 'unifi' }) } } -ModuleName AmbientikaZones
    }
    It 'throws out only the missing unit, by its own MAC' {
        Update-AmbLostUnit $s
        $calls.Count | Should -Be 3
        $calls[1] | Should -Match 'aa:00:00:00:00:02'
        $calls[2] | Should -Match '(?s)services/unifi/reconnect_client .*dev1'
    }
    It 'waits after a start and after the last sign of a unit' {
        $s.Started = [DateTime]::UtcNow.AddMinutes(-4)
        Update-AmbLostUnit $s
        $calls.Count | Should -Be 0
    }
    It 'waits longer after every attempt and forgets it when the unit is back' {
        $now = [DateTime]::UtcNow
        $tries = foreach ($minute in 0, 4, 6, 15, 17, 30, 37) { Update-AmbLostUnit $s -Now $now.AddMinutes($minute); $s.Lost[$office].Tries }
        $tries | Should -Be 1, 1, 2, 2, 3, 3, 4
        Status $s $office -Response ([ZoneResponse]::new())
        @(Get-AmbLostUnit $s).Count | Should -Be 0
        $s.Lost.ContainsKey($office) | Should -BeFalse
    }
    It 'takes one unit at a time' {
        $s.Devices[$bath].Online = $false; $s.Devices[$bath].LastSeen = [DateTime]::UtcNow.AddMinutes(-8)
        Update-AmbLostUnit $s
        ($s.Lost.Values | Measure-Object -Property { $_.Tries } -Sum).Sum | Should -Be 1
        Update-AmbLostUnit $s
        $s.Lost[$bath].Tries, $s.Lost[$office].Tries | Should -Be 1, 1
    }
    It 'does nothing while the own DNS server is down or when it is switched off' {
        $s.Config.dns_enabled = $true; $s.DnsStatus = 'not running, see log'
        Update-AmbLostUnit $s
        $s.Config.dns_enabled = $false; $s.ZoneConfig.settings.reconnect_action = 'off'
        Update-AmbLostUnit $s
        $calls.Count | Should -Be 0
    }
    It 'uses Omada when there is no UniFi' {
        Mock Invoke-RestMethod { $global:reconnectCalls.Add("$Uri $Body"); if ($Uri -like '*/template') { [pscustomobject]@{ id = '' } } elseif ($Uri -like '*/services') { @([pscustomobject]@{ domain = 'light' }, [pscustomobject]@{ domain = 'tplink_omada' }) } } -ModuleName AmbientikaZones
        Update-AmbLostUnit $s
        $calls[-1] | Should -Match '(?s)tplink_omada/reconnect_client .*AA-00-00-00-00-02'
    }
    It 'explains when nothing can disconnect the unit' {
        Mock Invoke-RestMethod { @([pscustomobject]@{ domain = 'light' }) } -ModuleName AmbientikaZones
        { Update-AmbLostUnit $s } | Should -Not -Throw
        $s.Lost[$office].Result | Should -Match 'neither UniFi'
        { Update-AmbLostUnit $s -Serial $office } | Should -Throw '*neither UniFi*'
    }
    It 'tells a unit with Wi-Fi from a dead one' {
        Set-AmbUnitSetting $s $office @{ air_zone = 14 }
        @(Get-AmbLostUnit $s)[0].alive | Should -BeFalse
        $s.Air[14] = @{ zone = 14; direction = 'intake'; since = [DateTime]::UtcNow; time = [DateTime]::UtcNow; house_id = 1 }
        @(Get-AmbLostUnit $s)[0].alive | Should -BeTrue
    }
    It 'accepts only auto, off and scripts' {
        { ConvertTo-AmbZoneConfig @{ settings = @{ reconnect_action = 'homeassistant.restart' } } } | Should -Throw
        (ConvertTo-AmbZoneConfig @{ settings = @{ reconnect_action = 'script.kick' } }).settings.reconnect_action | Should -Be 'script.kick'
    }
}

Describe 'Language and status text' {
    BeforeEach {
        $s = NewState @{ quiet_entities = 'binary_sensor.bed' } @{ 'sun.sun#elevation' = -20; 'sensor.bath' = '30'; 'sensor.office' = '40'; 'binary_sensor.bed' = 'off' }
        OwnZone $s
        Status $s $bath -Response ([ZoneResponse]::new()); Status $s $office -Response ([ZoneResponse]::new())
        Set-AmbUnitSetting $s $bath @{ name = 'Bad' }
        Update-AmbZone $s
    }
    It 'says what happens and why, in both languages' {
        $zone = $s.ZoneConfig.zones[0]
        Get-AmbStatusText $s $zone | Should -Be 'Lüftet schwach, weil die Luft trocken ist · jetzt: Nacht'
        $s.ZoneConfig.settings.language = 'en'
        Get-AmbStatusText $s $zone | Should -Be 'Low speed, because the air is dry · now: Night'
    }
    It 'names the room that blows out' {
        $s.Values.Data['sensor.bath'] = '90'
        Update-AmbZone $s
        Get-AmbStatusText $s $s.ZoneConfig.zones[0] | Should -Be 'Entfeuchtet, Abluft: Bad · jetzt: Nacht'
    }
    It 'tells when only this unit is off' {
        $s.Values.Data['binary_sensor.bed'] = 'on'
        Update-AmbZone $s
        (Get-AmbStatePayload $s $s.Devices[$bath]).status_text | Should -Be 'Aus, wie für diese Zeit gewünscht · jetzt: Anwesenheit'
        (Get-AmbStatePayload $s $s.Devices[$office]).status_text | Should -Match '^Lüftet schwach'
    }
    It 'publishes a new text for every unit at once' {
        $m = $null; while ($s.Outbox.TryDequeue([ref]$m)) { }
        $s.Values.Data['sensor.bath'] = '50'
        Update-AmbZone $s
        $all = @{}; while ($s.Outbox.TryDequeue([ref]$m)) { $all[$m.Topic] = $m.Payload }
        foreach ($serial in $bath, $office) { ($all["ambientika/$serial/state"] | ConvertFrom-Json).status_text | Should -Match '^Pendelt' }
        ($all['ambientika/zone_z1/state'] | ConvertFrom-Json).status_text | Should -Match '^Pendelt'
    }
    It 'has a text for every reason in every language' {
        foreach ($language in 'de', 'en') {
            $s.ZoneConfig.settings.language = $language
            foreach ($reason in Get-AmbZoneOption reasons) { $s.ZoneRun['z1'].Reason = $reason; Get-AmbStatusText $s $s.ZoneConfig.zones[0] | Should -Match '^.{4,} · ' }
        }
    }
    It 'renames the entities at once when the language changes' {
        $m = $null; while ($s.Outbox.TryDequeue([ref]$m)) { }
        $c = $s.ZoneConfig | ConvertTo-Json -Depth 8 | ConvertFrom-Json -AsHashtable; $c.settings.language = 'en'
        Set-AmbZoneConfig $s $c
        $all = @{}; while ($s.Outbox.TryDequeue([ref]$m)) { $all[$m.Topic] = $m.Payload }
        ($all["homeassistant/sensor/ambientika_$bath/airflow/config"] | ConvertFrom-Json).name | Should -Be 'Airflow'
        ($all['homeassistant/select/ambientika_zone_z1/program/config'] | ConvertFrom-Json).name | Should -Be 'Program'
        $all["homeassistant/sensor/ambientika_$bath/status_text/config"] | Should -Not -BeNullOrEmpty
        (Get-AmbOverview $s).language | Should -Be 'en'
        { ConvertTo-AmbZoneConfig @{ settings = @{ language = 'fr' } } } | Should -Throw
    }
}
