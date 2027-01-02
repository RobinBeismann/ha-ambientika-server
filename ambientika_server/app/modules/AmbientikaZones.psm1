<#
    Own zones: decides from the sensors of several rooms how the air has to flow and
    moves the units with nothing but the modes intake, extraction and off. The rhythm
    of the reversing fans comes from here as well, so the units need no native zones.
#>
Set-StrictMode -Version 3.0

$script:Speeds = @('low', 'medium', 'high')
# 'quiet' is the presence mode; the key kept its first name so that settings and entities stay the same.
$script:Periods = @('day', 'twilight', 'dark', 'quiet')
$script:Programs = @('auto', 'pendulum', 'off', 'manual')
$script:Reasons = @('starting', 'manual', 'off', 'pendulum', 'humidity', 'humidity_hot', 'humidity_pause', 'humid_outside', 'air_quality',
    'heat_protection', 'cooling', 'dry', 'cold', 'predrying', 'precooling')
$script:Texts = @{
    de = @{
        starting = 'Startet'
        manual = 'Lüfter werden einzeln bedient'
        off = 'Ausgeschaltet'
        pendulum = 'Pendelt mit Wärmerückgewinnung'
        humidity = 'Entfeuchtet, Abluft: {0}'
        humidity_hot = 'Entfeuchtet pendelnd, weil es draußen wärmer ist'
        humidity_pause = 'Pendelt 30 min nach langem Entfeuchten'
        humid_outside = 'Zu feucht, aber draußen ist die Luft noch feuchter'
        air_quality = 'Lüftet stärker wegen schlechter Luft'
        heat_protection = 'Pausiert, weil es draußen wärmer ist'
        cooling = 'Kühlt mit Außenluft'
        dry = 'Lüftet schwach, weil die Luft trocken ist'
        cold = 'Pendelt, weil ein Raum zu kalt für direkte Außenluft ist'
        predrying = 'Trocknet vor, weil es draußen feuchter wird, Abluft: {0}'
        precooling = 'Kühlt vor, weil es heiß wird'
        wish_off = 'Aus, wie für diese Zeit gewünscht'
        now = 'jetzt: {0}'; period_day = 'Tag'; period_twilight = 'Dämmerung'; period_dark = 'Nacht'; period_quiet = 'Anwesenheit'
    }
    en = @{
        starting = 'Starting'
        manual = 'Units are controlled one by one'
        off = 'Switched off'
        pendulum = 'Reversing with heat recovery'
        humidity = 'Drying, extraction: {0}'
        humidity_hot = 'Drying while reversing, because it is warmer outside'
        humidity_pause = 'Reversing for 30 min after drying for long'
        humid_outside = 'Too humid, but the outdoor air is even more humid'
        air_quality = 'More air because of bad air quality'
        heat_protection = 'Paused, because it is warmer outside'
        cooling = 'Cooling with outdoor air'
        dry = 'Low speed, because the air is dry'
        cold = 'Reversing, because a room is too cold for direct outdoor air'
        predrying = 'Drying early, because the outdoor air gets more humid, extraction: {0}'
        precooling = 'Cooling early, because it gets hot'
        wish_off = 'Off, as wanted for this time'
        now = 'now: {0}'; period_day = 'Day'; period_twilight = 'Twilight'; period_dark = 'Night'; period_quiet = 'Presence'
    }
}
$script:SettingDefaults = [ordered]@{
    light_entity = 'sun.sun'; twilight_below = 0; dark_below = -6
    outdoor_temperature_entity = ''; outdoor_humidity_entity = ''
    half_cycle = 70; summer_temperature = 23; min_temperature = 16; house_id = 0
    reconnect_action = 'auto'; reconnect_after = 5; language = ''
    forecast = $false; weather_entity = ''
}
$script:ZoneDefaults = [ordered]@{
    id = ''; name = ''; program = 'auto'; quiet_entities = @(); quiet_on_delay = 0; quiet_off_delay = 0; light_entity = ''; twilight_below = 0; dark_below = -6; boost = $true; cooling = $true; air_limit = 1000; half_cycle = 0
}
$script:UnitDefaults = [ordered]@{ serial = ''; humidity_entities = @(); temperature_entity = ''; air_entity = ''; outdoor_temperature_entity = ''; outdoor_humidity_entity = ''; humidity_on = 65; humidity_off = 58 }
$script:SpeedDefaults = [ordered]@{ day = 'medium'; twilight = 'low'; dark = 'low'; quiet = 'low' }

function Get-AmbZoneOption {
    param([Parameter(Mandatory)][ValidateSet('programs', 'reasons', 'periods')][string]$Name)
    return [string[]]@{ programs = $script:Programs; reasons = $script:Reasons; periods = $script:Periods }[$Name]
}

#region configuration

function ConvertTo-AmbEntity {
    <# "sensor.x" or "weather.home#humidity". Sun and weather keep their values in attributes, so these are filled in. #>
    param([AllowNull()][AllowEmptyString()][string]$Text, [string]$Attribute = '')
    $clean = "$Text".Trim().ToLowerInvariant()
    if (-not $clean) { return '' }
    if ($clean -notmatch '^[a-z0-9_]+\.[a-z0-9_]+(#[a-z0-9_]+)?$') { throw "Invalid entity '$Text'" }
    if ($clean -eq 'sun.sun') { return 'sun.sun#elevation' }
    if ($clean -match '^weather\.[^#]+$' -and $Attribute) { return "$clean#$Attribute" }
    return $clean
}

function ConvertTo-AmbEntityList {
    param([AllowNull()][object]$Value)
    return , [string[]]@(@($Value) -split '[,;\s]+' -ne '' | ForEach-Object { ConvertTo-AmbEntity $_ } | Select-Object -Unique)
}

function ConvertTo-AmbNumber {
    param([AllowNull()][object]$Value, [double]$Min, [double]$Max, [string]$Name)
    $number = 0.0
    if (-not [double]::TryParse([string]::Format([cultureinfo]::InvariantCulture, '{0}', $Value), 'Float', [cultureinfo]::InvariantCulture, [ref]$number) -or
        $number -lt $Min -or $number -gt $Max) { throw "$Name must be between $Min and $Max" }
    return $number
}

function ConvertTo-AmbZoneConfig {
    <# Complete and check settings and zones; everything behind this function can rely on all keys. #>
    param([AllowNull()][System.Collections.IDictionary]$Data)
    if ($null -eq $Data) { $Data = @{} }
    $given = if ($Data['settings']) { $Data['settings'] } else { @{} }
    $settings = @{}
    foreach ($key in $script:SettingDefaults.Keys) { $settings[$key] = if ($null -ne $given[$key]) { $given[$key] } else { $script:SettingDefaults[$key] } }
    $settings.light_entity = ConvertTo-AmbEntity $settings.light_entity
    $settings.outdoor_temperature_entity = ConvertTo-AmbEntity $settings.outdoor_temperature_entity temperature
    $settings.outdoor_humidity_entity = ConvertTo-AmbEntity $settings.outdoor_humidity_entity humidity
    $settings.half_cycle = ConvertTo-AmbNumber $settings.half_cycle 50 600 'half_cycle'
    $settings.summer_temperature = ConvertTo-AmbNumber $settings.summer_temperature 15 35 'summer_temperature'
    $settings.min_temperature = ConvertTo-AmbNumber $settings.min_temperature 0 25 'min_temperature'
    $settings.reconnect_after = ConvertTo-AmbNumber $settings.reconnect_after 2 60 'reconnect_after'
    $settings.forecast = [bool]$settings.forecast
    $settings.weather_entity = ([string]$settings.weather_entity).Trim().ToLowerInvariant()
    if ($settings.weather_entity -notmatch '^(|weather\.[a-z0-9_]+)$') { throw 'The weather service is an entity like weather.home' }
    $settings.language = [string]$settings.language
    if ($settings.language -cnotin '', 'de', 'en') { throw 'The language is de or en' }
    $settings.reconnect_action = ([string]$settings.reconnect_action).Trim().ToLowerInvariant()
    if ($settings.reconnect_action -notmatch '^(|off|auto|script\.[a-z0-9_]+)$') { throw 'The way to reconnect is auto, off or a script like script.reconnect_unit' }
    $settings.house_id = [long](ConvertTo-AmbNumber $settings.house_id 0 4294967295 'house_id')

    $serials = [System.Collections.Generic.HashSet[string]]::new()
    $ids = [System.Collections.Generic.HashSet[string]]::new()
    $zones = foreach ($item in @($Data['zones'])) {
        if ($null -eq $item) { continue }
        $zone = @{}
        foreach ($key in $script:ZoneDefaults.Keys) { $zone[$key] = if ($null -ne $item[$key]) { $item[$key] } else { $script:ZoneDefaults[$key] } }
        $zone.name = ([string]$zone.name).Trim()
        if (-not $zone.name -or $zone.name.Length -gt 60) { throw 'Every zone needs a name with up to 60 characters' }
        if (-not $zone.id) { $zone.id = [guid]::NewGuid().ToString('N').Substring(0, 8) }
        if ($zone.id -cnotmatch '^[a-z0-9]{1,16}$' -or -not $ids.Add($zone.id)) { throw "Invalid zone id '$($zone.id)'" }
        if ($zone.program -cnotin $script:Programs) { throw "Invalid program '$($zone.program)'" }
        $zone.quiet_entities = ConvertTo-AmbEntityList $zone.quiet_entities
        foreach ($key in 'quiet_on_delay', 'quiet_off_delay') { $zone[$key] = ConvertTo-AmbNumber $zone[$key] 0 240 $key }
        $zone.light_entity = ConvertTo-AmbEntity $zone.light_entity
        $zone.boost = [bool]$zone.boost
        $zone.cooling = [bool]$zone.cooling
        # 0: as in the general settings
        $zone.half_cycle = ConvertTo-AmbNumber $zone.half_cycle 0 600 'half_cycle'
        if ($zone.half_cycle -and $zone.half_cycle -lt 50) { throw 'half_cycle must be between 50 and 600' }
        $zone.air_limit = ConvertTo-AmbNumber $zone.air_limit 400 5000 'air_limit'
        foreach ($part in $settings, $zone) {
            foreach ($key in 'twilight_below', 'dark_below') { $part[$key] = ConvertTo-AmbNumber $part[$key] -90 200000 $key }
            if ($part.dark_below -gt $part.twilight_below) { throw 'The limit for dark must not be above the one for twilight' }
        }
        $zone.units = @(foreach ($entry in @($item['units'])) {
                if ($null -eq $entry) { continue }
                $unit = @{}
                foreach ($key in $script:UnitDefaults.Keys) { $unit[$key] = if ($null -ne $entry[$key]) { $entry[$key] } else { $script:UnitDefaults[$key] } }
                $unit.serial = ([string]$unit.serial -replace '[:\-]', '').ToUpperInvariant()
                if ($unit.serial -notmatch '^[0-9A-F]{12}$') { throw "Invalid serial '$($unit.serial)'" }
                if (-not $serials.Add($unit.serial)) { throw "$($unit.serial) is used twice" }
                $unit.humidity_entities = ConvertTo-AmbEntityList $unit.humidity_entities
                $unit.temperature_entity = ConvertTo-AmbEntity $unit.temperature_entity temperature
                $unit.air_entity = ConvertTo-AmbEntity $unit.air_entity
                $unit.outdoor_temperature_entity = ConvertTo-AmbEntity $unit.outdoor_temperature_entity temperature
                $unit.outdoor_humidity_entity = ConvertTo-AmbEntity $unit.outdoor_humidity_entity humidity
                foreach ($key in 'humidity_on', 'humidity_off') { $unit[$key] = ConvertTo-AmbNumber $unit[$key] 20 95 $key }
                if ($unit.humidity_off -ge $unit.humidity_on) { throw 'Drying must end below the humidity at which it starts' }
                $wanted = if ($entry['speeds']) { $entry['speeds'] } else { @{} }
                $unit.speeds = @{}
                foreach ($period in $script:Periods) {
                    $speed = if ($wanted[$period]) { [string]$wanted[$period] } else { $script:SpeedDefaults[$period] }
                    if ($speed -cnotin (@('off') + $script:Speeds)) { throw "Invalid fan speed '$speed'" }
                    $unit.speeds[$period] = $speed
                }
                $unit
            })
        $zone
    }
    return @{ settings = $settings; zones = @($zones) }
}

function Import-AmbZone {
    param([Parameter(Mandatory)][hashtable]$State)
    $path = Join-Path $State.Config.data_path 'zones.json'
    $data = $null
    if (Test-Path -LiteralPath $path) {
        try { $data = ConvertTo-AmbZoneConfig (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable) }
        catch { Write-AmbLog $State "Zones could not be read: $($_.Exception.Message)" error }
    }
    if ($null -eq $data) { $data = ConvertTo-AmbZoneConfig $null }
    # Outdoor sensors of the options stay valid until the web page names others.
    foreach ($pair in @('outdoor_temperature_entity', 'weather_temperature_entity', 'temperature'), @('outdoor_humidity_entity', 'weather_humidity_entity', 'humidity')) {
        if (-not $data.settings[$pair[0]]) {
            try { $data.settings[$pair[0]] = ConvertTo-AmbEntity $State.Config[$pair[1]] $pair[2] } catch { Write-AmbLog $State $_.Exception.Message warning }
        }
    }
    $State.ZoneConfig = $data
}

function Set-AmbZoneConfig {
    <# Replace, save and announce the whole configuration. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][System.Collections.IDictionary]$Data)
    $new = ConvertTo-AmbZoneConfig $Data
    [System.Threading.Monitor]::Enter($State.SyncRoot)
    try {
        $old = $State.ZoneConfig
        if (-not $new.settings.house_id) { $new.settings.house_id = $old.settings.house_id }
        $path = Join-Path $State.Config.data_path 'zones.json'
        $new | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath "$path.tmp"
        Move-Item -LiteralPath "$path.tmp" -Destination $path -Force
        $State.ZoneConfig = $new
    }
    finally { [System.Threading.Monitor]::Exit($State.SyncRoot) }
    $State.ValuesNext = [DateTime]::MinValue
    $State.ForecastNext = [DateTime]::MinValue
    foreach ($zone in $old.zones) {
        if ($zone.id -in @($new.zones | ForEach-Object { $_.id })) { continue }
        foreach ($topic in (Get-AmbZoneDiscovery $State $zone).Keys) { Publish-Amb $State $topic '' -Absolute }
        $null = $State.ZoneRun.Remove($zone.id)
    }
    # Units that are no longer controlled must not keep blowing in one direction.
    $still = @($new.zones | Where-Object { $_.program -ne 'manual' } | ForEach-Object { $_.units } | ForEach-Object { $_.serial })
    foreach ($zone in $old.zones) {
        if ($zone.program -eq 'manual') { continue }
        foreach ($unit in $zone.units) { if ($unit.serial -notin $still) { Set-AmbOwnRhythm $State $unit.serial } }
    }
    foreach ($zone in $new.zones) { Publish-AmbZone $State $zone -Announce }
    foreach ($device in $State.Devices.Values) { Publish-AmbDiscovery $State $device; Publish-AmbState $State $device }
}

function Set-AmbZoneValue {
    <# Change one value: the program of a zone, or the wanted speed of a unit for one period. #>
    param([Parameter(Mandatory)][hashtable]$State, [string]$ZoneId, [string]$Program, [string]$Serial, [string]$Period, [string]$Speed)
    $copy = $State.ZoneConfig | ConvertTo-Json -Depth 8 | ConvertFrom-Json -AsHashtable
    foreach ($zone in $copy.zones) {
        if ($ZoneId -and $zone.id -eq $ZoneId) { $zone.program = $Program; Set-AmbZoneConfig $State $copy; return }
        foreach ($unit in $zone.units) {
            if ($Serial -and $unit.serial -eq $Serial) { $unit.speeds[$Period] = $Speed; Set-AmbZoneConfig $State $copy; return }
        }
    }
    throw 'unknown zone or unit'
}

function Get-AmbUnitZone {
    <# The zone and the entry of a unit, or nothing. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][string]$Serial)
    foreach ($zone in $State.ZoneConfig.zones) {
        foreach ($unit in $zone.units) { if ($unit.serial -eq $Serial) { return @{ Zone = $zone; Unit = $unit } } }
    }
}

function Test-AmbManaged {
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][string]$Serial)
    $found = Get-AmbUnitZone $State $Serial
    return $null -ne $found -and $found.Zone.program -ne 'manual'
}

#endregion
#region values from Home Assistant

function Update-AmbValue {
    <# Read all configured entities with one request. #>
    param([Parameter(Mandatory)][hashtable]$State)
    $c = $State.Config
    $config = $State.ZoneConfig
    if (-not $c.supervisor_token -or [DateTime]::UtcNow -lt $State.ValuesNext) { return }
    $State.ValuesNext = [DateTime]::UtcNow.AddSeconds(9)
    $names = @(
        $config.settings.light_entity; $config.settings.outdoor_temperature_entity; $config.settings.outdoor_humidity_entity
        foreach ($zone in $config.zones) {
            $zone.light_entity; $zone.quiet_entities
            foreach ($unit in $zone.units) { $unit.humidity_entities; $unit.temperature_entity; $unit.air_entity; $unit.outdoor_temperature_entity; $unit.outdoor_humidity_entity }
        }
    ) -ne '' | Select-Object -Unique
    if (-not $names -or -not $config.zones.Count) { return }
    # The names were checked by ConvertTo-AmbEntity, so they cannot break out of the template.
    $parts = foreach ($name in $names) {
        $entity, $attribute = $name -split '#'
        if ($attribute) { "'$name': state_attr('$entity', '$attribute')" } else { "'$name': states('$entity')" }
    }
    # Units of measurement, to notice a humidity sensor in the field for the temperature.
    $units = foreach ($name in $names) { if ($name -notmatch '#') { "'$name': state_attr('$name', 'unit_of_measurement')" } }
    $parts = @($parts) + "'units': {$($units -join ', ')}"
    # The first weather service of Home Assistant, for everybody who has not chosen an outdoor sensor.
    $parts = @($parts) + @(foreach ($name in 'temperature', 'humidity') { "'weather#$name': states.weather | sort(attribute='entity_id') | map(attribute='attributes.$name') | select('number') | first | default(none)" })
    try {
        $answer = Invoke-RestMethod "$($c.supervisor_url)/core/api/template" -Method Post -ContentType 'application/json' -TimeoutSec 8 `
            -Headers @{ Authorization = "Bearer $($c.supervisor_token)" } -Body (@{ template = "{{ {$($parts -join ', ')} | to_json }}" } | ConvertTo-Json)
        $values = if ($answer -is [string]) { $answer | ConvertFrom-Json -AsHashtable } else { $answer | ConvertTo-Json -Depth 3 | ConvertFrom-Json -AsHashtable }
        $State.Values = @{ Time = [DateTime]::UtcNow; Data = $values }
        if ($State.ValuesError) { Write-AmbLog $State 'Sensors from Home Assistant available again'; $State.ValuesError = '' }
    }
    catch {
        $text = $_.Exception.GetBaseException().Message
        if ($text -ne $State.ValuesError) { Write-AmbLog $State "Sensors from Home Assistant not available: $text" warning; $State.ValuesError = $text }
    }
}

function Update-AmbForecast {
    <# Hourly forecast of a weather service of Home Assistant, every 30 minutes. #>
    param([Parameter(Mandatory)][hashtable]$State)
    $c = $State.Config
    $settings = $State.ZoneConfig.settings
    if (-not $settings.forecast) { $State.Forecast = $null; return }
    if (-not $c.supervisor_token -or [DateTime]::UtcNow -lt $State.ForecastNext) { return }
    $State.ForecastNext = [DateTime]::UtcNow.AddMinutes(5)
    $request = @{ Method = 'Post'; ContentType = 'application/json'; TimeoutSec = 20; Headers = @{ Authorization = "Bearer $($c.supervisor_token)" } }
    $entity = $settings.weather_entity
    try {
        if (-not $entity) {
            $entity = ([string](Invoke-RestMethod "$($c.supervisor_url)/core/api/template" @request -Body (@{ template = "{{ states.weather | map(attribute='entity_id') | sort | first | default('') }}" } | ConvertTo-Json))).Trim()
            if (-not $entity) { throw 'there is no weather service' }
        }
        $answer = Invoke-RestMethod "$($c.supervisor_url)/core/api/services/weather/get_forecasts?return_response" @request -Body (@{ entity_id = $entity; type = 'hourly' } | ConvertTo-Json)
        $hours = [object[]]@(foreach ($hour in $answer.service_response.$entity.forecast) {
                if ($null -eq $hour.temperature -or $null -eq $hour.humidity -or $hour.humidity -le 0) { continue }
                @{ time = ([DateTime]$hour.datetime).ToUniversalTime(); temperature = [double]$hour.temperature; absolute = Get-AmbAbsoluteHumidity $hour.temperature $hour.humidity }
            })
        if ($hours.Count -lt 12) { throw "$entity has no hourly forecast with temperature and humidity" }
        $State.Forecast = @{ Entity = $entity; Hours = $hours; Time = [DateTime]::UtcNow; Error = '' }
        $State.ForecastNext = [DateTime]::UtcNow.AddMinutes(30)
    }
    catch {
        $text = $_.Exception.GetBaseException().Message
        if ($entity -and $text -notlike "*$entity*") { $text = "${entity}: $text" }
        $before = $State.Forecast
        if (-not $before -or $before.Error -ne $text) { Write-AmbLog $State "Weather forecast not available: $text" warning }
        $State.Forecast = @{ Entity = $entity; Hours = $(if ($before) { $before.Hours } else { [object[]]@() }); Time = $(if ($before) { $before.Time } else { [DateTime]::MinValue }); Error = $text }
    }
}

function Get-AmbOutlook {
    <# The next 24 hours. Nothing without a forecast, or when it is older than 6 hours. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][DateTime]$Now)
    $forecast = $State.Forecast
    if (-not $State.ZoneConfig.settings.forecast -or -not $forecast -or ($Now - $forecast.Time).TotalHours -gt 6) { return }
    $hours = @($forecast.Hours | Where-Object { $_.time -gt $Now.AddHours(-1) -and $_.time -le $Now.AddHours(24) })
    if ($hours.Count -lt 12) { return }
    return @{
        temperature = ($hours | ForEach-Object { $_.temperature } | Measure-Object -Maximum).Maximum
        absolute    = [double[]]@($hours | ForEach-Object { $_.absolute })
    }
}

function Get-AmbValue {
    <# Raw state, or nothing when the entity is missing, unavailable or older than 5 minutes. #>
    param([Parameter(Mandatory)][hashtable]$State, [AllowNull()][AllowEmptyString()][string]$Entity)
    if (-not $Entity -or $null -eq $State.Values -or ([DateTime]::UtcNow - $State.Values.Time).TotalMinutes -gt 5) { return }
    $value = $State.Values.Data[$Entity]
    if ($null -eq $value -or "$value" -in '', 'unknown', 'unavailable', 'none') { return }
    return $value
}

function Get-AmbNumber {
    param([Parameter(Mandatory)][hashtable]$State, [AllowNull()][AllowEmptyString()][string]$Entity, [ValidateSet('temperature', 'humidity')][string]$Kind)
    $value = Get-AmbValue $State $Entity
    $units = if ($null -ne $value -and $Kind) { $State.Values.Data['units'] } else { $null }
    $unit = if ($units) { [string]$units[$Entity] } else { '' }
    if (($Kind -eq 'temperature' -and $unit -eq '%') -or ($Kind -eq 'humidity' -and $unit -match '^°')) {
        if ($State.Warned.TryAdd("$Entity/$Kind", $true)) { Write-AmbLog $State "$Entity measures $unit and is not used as $Kind" warning }
        return
    }
    $number = 0.0
    if ($null -ne $value -and [double]::TryParse([string]::Format([cultureinfo]::InvariantCulture, '{0}', $value), 'Float', [cultureinfo]::InvariantCulture, [ref]$number)) { return $number }
}

function Get-AmbLight {
    <# day, twilight or dark from the height of the sun, a brightness, or an on/off sensor. Nothing without a value. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Zone)
    $source = if ($Zone.light_entity) { $Zone } else { $State.ZoneConfig.settings }
    $value = Get-AmbValue $State $source.light_entity
    if ($null -eq $value) { return }
    if ("$value" -in 'on', 'true') { return 'day' }
    if ("$value" -in 'off', 'false') { return 'dark' }
    if ("$value" -cin 'day', 'twilight', 'dark') { return "$value" }
    $number = Get-AmbNumber $State $source.light_entity
    if ($null -eq $number) { return }
    if ($number -lt $source.dark_below) { return 'dark' }
    if ($number -lt $source.twilight_below) { return 'twilight' }
    return 'day'
}

function Get-AmbAir {
    <# Latest broadcast of a unit that has its own zone number. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][string]$Serial)
    $number = Get-AmbUnitSetting $State $Serial air_zone
    if ($number -eq '') { return }
    $air = $State.Air[[int]$number]
    if ($null -eq $air -or ([DateTime]::UtcNow - $air.time).TotalSeconds -gt 90) { return }
    return $air
}

function Update-AmbOwnValue {
    <#
        The sensors of a unit sit in the air stream. Only air that leaves the room tells
        something about the room; fresh air from outside would look like a dry or wet room.
    #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Device)
    $s = $Device.Status
    if (-not $s.humidity) { return }
    $air = Get-AmbAir $State $Device.Serial
    $now = [DateTime]::UtcNow
    $good = if ($air) { $air.direction -eq 'extraction' -and ($now - $air.since).TotalSeconds -ge 15 }
    else { $s.operating_mode -eq 'extraction' -and $Device.Target -and ($now - $Device.Target.At).TotalSeconds -ge 25 }
    if ($s.operating_mode -eq 'off' -or $null -eq $Device.Room) { $good = $true }
    if ($good) { $Device.Room = @{ humidity = [double]$s.humidity; temperature = [double]$s.temperature; air_quality = $s.air_quality; time = $now } }
}

function Get-AmbOutdoor {
    <#
        Outdoor air for one unit, or without a unit the general one: sensor of the unit entry,
        then the general sensor, then the weather service of Home Assistant. The units have no
        outdoor sensor: even after hours of intake their only sensor shows a mix with room air.
    #>
    param([Parameter(Mandatory)][hashtable]$State, [AllowNull()][hashtable]$Unit)
    $result = @{ temperature = $null; humidity = $null; absolute = $null; temperature_source = 'none'; humidity_source = 'none' }
    foreach ($name in 'temperature', 'humidity') {
        $key = "outdoor_${name}_entity"
        $sources = @(if ($Unit) { @{ Name = 'own'; Entity = $Unit[$key] } }; @{ Name = 'general'; Entity = $State.ZoneConfig.settings[$key] }; @{ Name = 'weather'; Entity = "weather#$name" })
        foreach ($source in $sources) {
            $value = Get-AmbNumber $State $source.Entity -Kind $name
            if ($null -eq $value -or ($name -eq 'humidity' -and ($value -le 0 -or $value -gt 100))) { continue }
            $result[$name] = $value
            $result["${name}_source"] = $source.Name
            break
        }
    }
    if ($null -ne $result.temperature -and $null -ne $result.humidity) { $result.absolute = Get-AmbAbsoluteHumidity $result.temperature $result.humidity }
    return $result
}

function Get-AmbRoom {
    <# Values of the room of one unit: Home Assistant first, otherwise the sensors of the unit. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Unit)
    $device = $null
    $null = $State.Devices.TryGetValue($Unit.serial, [ref]$device)
    $own = if ($device -and $device.Room -and ([DateTime]::UtcNow - $device.LastSeen).TotalMinutes -lt 10) { $device.Room } else { $null }
    $humidity = @(foreach ($entity in $Unit.humidity_entities) { Get-AmbNumber $State $entity -Kind humidity }) | Where-Object { $_ -gt 0 -and $_ -le 100 } | Measure-Object -Maximum
    $temperature = Get-AmbNumber $State $Unit.temperature_entity -Kind temperature
    $room = @{
        serial = $Unit.serial; humidity_on = $Unit.humidity_on; humidity_off = $Unit.humidity_off
        humidity = $null; temperature = $null; absolute = $null; air = $null; source = 'none'
        outdoor = Get-AmbOutdoor $State $Unit
    }
    if ($humidity.Count) { $room.humidity = [double]$humidity.Maximum; $room.source = 'home_assistant' }
    elseif ($own) { $room.humidity = $own.humidity; $room.source = 'unit' }
    $room.temperature = if ($null -ne $temperature) { $temperature } elseif ($own) { $own.temperature } else { $null }
    if ($null -ne $room.humidity -and $null -ne $room.temperature) { $room.absolute = Get-AmbAbsoluteHumidity $room.temperature $room.humidity }
    $room.air = Get-AmbNumber $State $Unit.air_entity
    # Without a CO2 sensor the unit only knows levels; "poor" and "bad" count as above every limit.
    if ($null -eq $room.air -and $own -and $own.air_quality -in 'poor', 'bad') { $room.air = 99999 }
    return $room
}

#endregion
#region decision

function Get-AmbZoneDecision {
    <#
        What the air of a zone has to do. Pure function apart from Memory, which keeps
        everything that needs hysteresis. Result: pattern off, pendulum or flow, the
        reason, the units that blow out (flow) and whether the speed is raised or limited.
    #>
    param(
        [Parameter(Mandatory)][hashtable]$Zone, [Parameter(Mandatory)][hashtable]$Settings,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Rooms,
        [Parameter(Mandatory)][hashtable]$Memory, [Parameter(Mandatory)][DateTime]$Now, [AllowNull()][hashtable]$Outlook
    )
    foreach ($key in 'humid', 'air', 'flags', 'useful', 'gain', 'early') { if (-not $Memory.ContainsKey($key)) { $Memory[$key] = @{} } }
    foreach ($key in 'extract', 'since', 'humid_since', 'pause_until') { if (-not $Memory.ContainsKey($key)) { $Memory[$key] = $null } }
    $flags = $Memory.flags
    $answer = { param($pattern, $reason, $speed = 'wish') $Memory.extract = $null; @{ pattern = $pattern; reason = $reason; extract = @(); speed = $speed } }
    $toggle = { param($store, $name, $start, $stop) if ($start) { $store[$name] = $true } elseif ($stop) { $store[$name] = $false }; [bool]$store[$name] }

    if ($Zone.program -in 'off', 'manual') { return & $answer $Zone.program $Zone.program }
    if ($Zone.program -eq 'pendulum') { return & $answer pendulum pendulum }

    # Rooms that need something
    $wet = @(foreach ($room in $Rooms) {
            if ($null -eq $room.humidity) { $Memory.humid[$room.serial] = $false; continue }
            if (& $toggle $Memory.humid $room.serial ($room.humidity -ge $room.humidity_on) ($room.humidity -lt $room.humidity_off)) { $room }
        })
    # Fresh air comes in through the other rooms; a unit alone reverses and takes in its own.
    foreach ($room in $Rooms) {
        $incoming = @($Rooms | Where-Object { ($Rooms.Count -eq 1 -or $_.serial -ne $room.serial) -and $null -ne $_.outdoor.absolute } | ForEach-Object { $_.outdoor.absolute } | Measure-Object -Average)
        $Memory.gain[$room.serial] = if ($null -eq $room.absolute -or -not $incoming.Count -or $null -eq $incoming[0].Average -or -not $incoming[0].Count) { $null } else { $room.absolute - $incoming[0].Average }
    }
    $humid = @(foreach ($room in $wet) {
            $gain = if ($null -eq $Memory.gain[$room.serial]) { 99 } else { $Memory.gain[$room.serial] }
            if (& $toggle $Memory.useful $room.serial ($gain -ge 0.8) ($gain -lt 0.2)) { $room }
        })
    # Rooms that are nearly humid, while the outdoor air is dry now but will be too humid for hours of the next day.
    # The forecast only adds something. It never delays what a room needs now.
    $early = @(foreach ($room in $Rooms) {
            $gain = $Memory.gain[$room.serial]
            $possible = $Outlook -and $null -ne $gain -and $null -ne $room.humidity
            $muggy = if ($possible) { @($Outlook.absolute | Where-Object { $_ -gt $room.absolute - 0.8 }).Count } else { 0 }
            if (& $toggle $Memory.early $room.serial ($possible -and $room.humidity -ge $room.humidity_on - 6 -and $gain -ge 1.5 -and $muggy -ge 6) `
                (-not $possible -or $room.humidity -lt $room.humidity_off - 6 -or $gain -lt 0.5 -or $muggy -lt 3)) { $room }
        })
    $stale = @(foreach ($room in $Rooms) {
            if (& $toggle $Memory.air $room.serial ($null -ne $room.air -and $room.air -ge $Zone.air_limit) ($null -eq $room.air -or $room.air -lt $Zone.air_limit * 0.8)) { $room }
        })
    $temperatures = @($Rooms | Where-Object { $null -ne $_.temperature } | ForEach-Object { $_.temperature })
    $inside = if ($temperatures.Count) { ($temperatures | Measure-Object -Average).Average } else { $null }
    $outsides = @($Rooms | Where-Object { $null -ne $_.outdoor.temperature } | ForEach-Object { $_.outdoor.temperature })
    $outside = if ($outsides.Count) { ($outsides | Measure-Object -Average).Average } else { $null }
    $known = $null -ne $inside -and $null -ne $outside
    $summer = $Settings.summer_temperature
    $hot = & $toggle $flags hot ($known -and $inside -ge $summer -and $outside -ge $inside + 1) (-not $known -or $inside -lt $summer - 1 -or $outside -lt $inside)
    $cooling = & $toggle $flags cooling ($Zone.cooling -and $known -and $inside -ge $summer + 1 -and $outside -le $inside - 2 -and $outside -ge 12) `
        (-not $Zone.cooling -or -not $known -or $inside -lt $summer -or $outside -gt $inside - 1 -or $outside -lt 10)
    # The night before a hot day: start 2 °C earlier, unless the night air is clearly more humid than the rooms.
    $gains = @($Memory.gain.Values | Where-Object { $null -ne $_ })
    $drier = if ($gains.Count) { ($gains | Measure-Object -Average).Average } else { 0 }
    $possible = $Zone.cooling -and $known -and $null -ne $Outlook
    $precooling = & $toggle $flags precooling ($possible -and $Outlook.temperature -ge $summer + 2 -and $inside -ge $summer - 1 -and $outside -le $inside - 2 -and $outside -ge 12 -and $drier -ge -1) `
        (-not $possible -or $Outlook.temperature -lt $summer + 1 -or $inside -lt $summer - 2 -or $outside -gt $inside - 1 -or $outside -lt 10 -or $drier -lt -2)

    # Warm air from outside only when a room really needs it, and then through the heat exchanger.
    if ($hot) {
        if ($humid.Count) { return & $answer pendulum humidity_hot boost }
        if ($stale.Count) { return & $answer pendulum air_quality boost }
        return & $answer off heat_protection
    }

    # One way flow: which units blow out?
    $extract = $null
    $reason = ''
    $dry = if ($humid.Count) { $humid } elseif ($stale.Count -or $cooling) { @() } else { $early }
    $dry = @($dry)
    $speed = if ($humid.Count) { 'boost' } else { 'wish' }
    if (-not $dry.Count) { $Memory.humid_since = $null }
    elseif ($null -eq $Memory.humid_since) { $Memory.humid_since = $Now }
    if ($dry.Count -and ($Now - $Memory.humid_since).TotalMinutes -ge 120) {
        # Something keeps the air humid. A pause also lets the sensors of the units see the other rooms again.
        $Memory.pause_until = $Now.AddMinutes(30)
        $Memory.humid_since = $null
    }
    if ($dry.Count) {
        if ($null -ne $Memory.pause_until -and $Now -lt $Memory.pause_until) { $Memory.humid_since = $null; return & $answer pendulum humidity_pause $speed }
        $reason = if ($humid.Count) { 'humidity' } else { 'predrying' }
        if ($dry.Count -lt $Rooms.Count -or $Rooms.Count -eq 1) { $extract = @($dry | ForEach-Object { $_.serial }) }
        else {
            # All rooms are humid: the driest one takes in the air. It only changes with a clear difference.
            $driest = $Rooms | Sort-Object { $_.humidity } | Select-Object -First 1
            if ($null -ne $Memory.extract) {
                $before = @($Rooms | Where-Object { $_.serial -notin $Memory.extract })
                if ($before.Count -eq 1 -and $before[0].humidity - $driest.humidity -lt 5) { $driest = $before[0] }
            }
            $extract = @($Rooms | Where-Object { $_.serial -ne $driest.serial } | ForEach-Object { $_.serial })
        }
    }
    elseif ($stale.Count) { return & $answer pendulum air_quality boost }
    elseif ($cooling -or $precooling) {
        # Cool air into the warmest rooms, without the heat exchanger.
        $reason = if ($cooling) { 'cooling' } else { 'precooling' }
        $order = @($Rooms | Sort-Object { if ($null -eq $_.temperature) { -99 } else { $_.temperature } } -Descending)
        $extract = @($order | Select-Object -Skip ([Math]::Ceiling($order.Count / 2)) | ForEach-Object { $_.serial })
        if ($null -ne $Memory.extract -and $Memory.extract.Count -eq $extract.Count) { $extract = $Memory.extract }
    }
    if ($null -ne $extract) {
        $extract = @($extract | Sort-Object)
        # A direction lasts at least 10 minutes, as long as one of the rooms it dries still needs it.
        $needed = $null -ne $Memory.extract -and @($dry | Where-Object { $_.serial -in $Memory.extract }).Count
        if ($needed -and ($Now - $Memory.since).TotalMinutes -lt 10) { $extract = $Memory.extract }
        # Do not cool down a cold room with air that skips the heat exchanger.
        $coldest = $Rooms | Where-Object { $_.serial -notin $extract -and $null -ne $_.temperature } | ForEach-Object { $_.temperature } | Measure-Object -Minimum
        $limit = $Settings.min_temperature
        if (& $toggle $flags cold ($coldest.Count -and $coldest.Minimum -lt $limit) (-not $coldest.Count -or $coldest.Minimum -ge $limit + 1)) { return & $answer pendulum cold $speed }
        if ($null -eq $Memory.extract -or ($Memory.extract -join ',') -ne ($extract -join ',')) { $Memory.since = $Now; $Memory.extract = $extract }
        return @{ pattern = 'flow'; reason = $reason; extract = $extract; speed = $speed }
    }

    if ($wet.Count) { return & $answer pendulum humid_outside low }
    $values = @($Rooms | Where-Object { $null -ne $_.humidity } | ForEach-Object { $_.humidity })
    $lowest = if ($values.Count) { ($values | Measure-Object -Minimum).Minimum } else { 50 }
    if (& $toggle $flags dry ($lowest -lt 35) ($lowest -ge 38)) { return & $answer pendulum dry low }
    return & $answer pendulum pendulum
}

function Get-AmbUnitTarget {
    <# Mode and speed of one unit at this moment. #>
    param(
        [Parameter(Mandatory)][hashtable]$Decision, [Parameter(Mandatory)][hashtable]$Zone, [Parameter(Mandatory)][hashtable]$Unit,
        [Parameter(Mandatory)][int]$Index, [Parameter(Mandatory)][string]$Period, [Parameter(Mandatory)][double]$HalfCycle, [Parameter(Mandatory)][DateTime]$Now
    )
    $speed = $Unit.speeds[$Period]
    if ($Decision.pattern -eq 'off' -or $speed -eq 'off') { return @{ Mode = 'off'; Speed = 'low' } }
    if ($Decision.speed -eq 'low') { $speed = 'low' }
    # Louder than wanted only by day.
    elseif ($Decision.speed -eq 'boost' -and $Zone.boost -and $Period -eq 'day') { $speed = $script:Speeds[[Math]::Min(2, [array]::IndexOf($script:Speeds, $speed) + 1)] }
    if ($Decision.pattern -eq 'flow') { return @{ Mode = $(if ($Unit.serial -in $Decision.extract) { 'extraction' } else { 'intake' }); Speed = $speed } }
    # The rhythm follows the clock, so it stays the same after a restart and in all units.
    $half = [long][Math]::Floor(($Now - [DateTime]::UnixEpoch).TotalSeconds / $HalfCycle)
    return @{ Mode = $(if (($half + $Index) % 2) { 'extraction' } else { 'intake' }); Speed = $speed }
}

#endregion
#region units

function Get-AmbHouseId {
    <# Number of the house, needed to set up a unit. The units themselves broadcast it. #>
    param([Parameter(Mandatory)][hashtable]$State)
    $settings = $State.ZoneConfig.settings
    if ($settings.house_id) { return $settings.house_id }
    $seen = @($State.Air.Values | Group-Object { $_.house_id } | Sort-Object Count -Descending)
    if (-not $seen.Count) { return 0 }
    $settings.house_id = [long]$seen[0].Name
    Set-AmbZoneConfig $State ($State.ZoneConfig | ConvertTo-Json -Depth 8 | ConvertFrom-Json -AsHashtable)
    Write-AmbLog $State "House number $($settings.house_id) found"
    return $settings.house_id
}

function Set-AmbStandalone {
    <# Take a unit out of its native zone: master of a zone number that nobody else uses. Beeps once. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Device)
    $now = [DateTime]::UtcNow
    # First listen for a moment, to know the house and all zones in use.
    if (($now - $State.Started).TotalSeconds -lt $State.Config.setup_delay -or $now -lt $Device.SetupNext) { return }
    $Device.SetupNext = $now.AddMinutes(5)
    $house = Get-AmbHouseId $State
    if (-not $house) {
        # Nothing was sent, so the next broadcast may be used soon.
        $Device.SetupNext = $now.AddSeconds(10)
        if ($State.Warned.TryAdd("$($Device.Serial)/house", $true)) { Write-AmbLog $State "$($Device.Name): cannot leave its native zone, the house number is not known yet (no broadcast received)" warning }
        return
    }
    $number = Get-AmbUnitSetting $State $Device.Serial air_zone
    if ($number -eq '') {
        $used = @($State.Air.Keys) + @($State.Settings.Values | Where-Object { $_.ContainsKey('air_zone') -and $_.air_zone -ne '' } | ForEach-Object { [int]$_.air_zone })
        $free = @(15..0 | Where-Object { $_ -notin $used })
        if (-not $free.Count) { Write-AmbLog $State "$($Device.Name): all 16 zone numbers are in use" warning; return }
        $number = $free[0]
        $values = @{ air_zone = "$number" }
        if (-not (Get-AmbUnitSetting $State $Device.Serial native_role)) { $values.native_role = [string]$Device.Status.device_role; $values.native_zone = Get-AmbUnitSetting $State $Device.Serial zone }
        Set-AmbUnitSetting $State $Device.Serial $values
    }
    Send-AmbFrame $State $Device (New-AmbSetup -Serial $Device.Serial -Header $Device.Header -Zone ([int]$number) -HouseId $house)
    $Device.Target = $null
    Write-AmbLog $State "$($Device.Name): now works on its own (zone number $number, house $house)"
}

function Restore-AmbNative {
    <# Back into a zone of the manufacturer. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Device, [Parameter(Mandatory)][string]$Role, [Parameter(Mandatory)][string]$Zone)
    if (Test-AmbManaged $State $Device.Serial) { throw 'Remove the unit from its zone first, or set the zone to manual' }
    if ($Zone -notmatch '^([0-9]|1[0-5])$') { throw 'The native zone is a number from 0 to 15' }
    $house = Get-AmbHouseId $State
    if (-not $house) { throw 'The house number is not known yet' }
    Send-AmbFrame $State $Device (New-AmbSetup -Serial $Device.Serial -Header $Device.Header -Zone ([int]$Zone) -HouseId $house -Role $Role)
    Set-AmbUnitSetting $State $Device.Serial @{ air_zone = ''; native_role = ''; native_zone = '' }
    Write-AmbLog $State "$($Device.Name): back in native zone $Zone as $Role"
}

function Send-AmbTarget {
    <# Send a target once, and again when the unit does not take it over. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Device, [Parameter(Mandatory)][hashtable]$Target, [Parameter(Mandatory)][DateTime]$Now, [switch]$Always)
    $s = $Device.Status
    $reached = -not $Always -and $s.operating_mode -eq $Target.Mode -and ($Target.Mode -eq 'off' -or $s.fan_speed -eq $Target.Speed)
    $last = $Device.Target
    $same = $last -and $last.Mode -eq $Target.Mode -and $last.Speed -eq $Target.Speed
    if ($reached) {
        if (-not $same) { $Device.Target = @{ Mode = $Target.Mode; Speed = $Target.Speed; At = $Now; Tries = 0 } }
        elseif ($last.Tries) { $last.Tries = 0 }
        return
    }
    $tries = if ($same) { $last.Tries } else { 0 }
    if ($same -and ($Now - $last.At).TotalSeconds -lt [Math]::Min(300, 10 * [Math]::Pow(2, $tries - 1))) { return }
    $Device.Target = @{ Mode = $Target.Mode; Speed = $Target.Speed; At = $Now; Tries = $tries + 1 }
    if ($tries -eq 3) { Write-AmbLog $State "$($Device.Name) does not take over $($Target.Mode)/$($Target.Speed)" warning }
    $frame = New-AmbModeCommand -Serial $Device.Serial -Header $Device.Header -Flag (Get-AmbCommandFlagFor $State $Device) `
        -OperatingMode $Target.Mode -FanSpeed $Target.Speed -HumidityLevel moist -LightSensorLevel off
    Send-AmbFrame $State $Device $frame
}

function Update-AmbZone {
    <# One step for all zones; called every second or more often. #>
    param([Parameter(Mandatory)][hashtable]$State, [DateTime]$Now = [DateTime]::UtcNow)
    $config = $State.ZoneConfig
    $settings = $config.settings
    $State.Outdoor = Get-AmbOutdoor $State
    if (-not $State.Outlook -or [Math]::Abs(($Now - $State.Outlook.Time).TotalSeconds) -ge 30 -or $State.Outlook.Source -ne $State.Forecast) {
        $State.Outlook = @{ Time = $Now; Source = $State.Forecast; Data = Get-AmbOutlook $State $Now }
    }
    foreach ($zone in $config.zones) {
        if (-not $State.ZoneRun[$zone.id]) { $State.ZoneRun[$zone.id] = @{ Memory = @{}; Light = 'day'; LightNew = $null; LightSince = $Now; Quiet = $false; Present = $null; PresentSince = $Now; Reason = 'starting'; Extract = @(); Text = ''; Period = 'day'; Rooms = @(); Shown = '' } }
        $run = $State.ZoneRun[$zone.id]
        $light = Get-AmbLight $State $zone
        # A cloud or a lamp must not change the speed for a few seconds.
        if ($light -ne $run.LightNew) { $first = $null -eq $run.LightNew; $run.LightNew = $light; $run.LightSince = $Now; if ($first -and $light) { $run.Light = $light } }
        elseif ($light -and $light -ne $run.Light -and ($Now - $run.LightSince).TotalSeconds -ge 60) { $run.Light = $light }
        # One sensor is enough, whatever the others say.
        $present = [bool]@($zone.quiet_entities | Where-Object { "$(Get-AmbValue $State $_)" -in 'on', 'true', 'home', 'occupied', 'detected', '1' }).Count
        # Both delays count from the last change; the first value after a start counts at once.
        if ($null -eq $State.Values) { $present = $null }
        elseif ($present -ne $run.Present) { if ($null -eq $run.Present) { $run.Quiet = $present }; $run.Present = $present; $run.PresentSince = $Now }
        $delay = if ($present) { $zone.quiet_on_delay } else { $zone.quiet_off_delay }
        if (-not $zone.quiet_entities.Count) { $run.Quiet = $false }
        elseif ($null -ne $present -and ($Now - $run.PresentSince).TotalMinutes -ge $delay) { $run.Quiet = $present }
        $run.Period = if ($run.Quiet) { 'quiet' } else { $run.Light }
        $run.Rooms = @(foreach ($unit in $zone.units) { Get-AmbRoom $State $unit })
        $decision = Get-AmbZoneDecision -Zone $zone -Settings $settings -Rooms $run.Rooms -Memory $run.Memory -Now $Now -Outlook $State.Outlook.Data
        if ($run.Reason -ne $decision.reason) {
            $out = @($decision.extract | ForEach-Object { Get-AmbUnitName $State $_ }) -join ', '
            Write-AmbLog $State "Zone $($zone.name): $($decision.reason)$(if ($out) { ", out: $out" })"
            $run.Reason = $decision.reason
        }
        $run.Extract = @($decision.extract)
        # Everything the text depends on; the units show it as well.
        $text = Get-AmbStatusText $State $zone
        if ($run.Text -ne $text) {
            $run.Text = $text
            foreach ($unit in $zone.units) {
                $device = $null
                if ($State.Devices.TryGetValue($unit.serial, [ref]$device) -and $device.Status) { Publish-AmbState $State $device }
            }
        }
        if ($zone.program -ne 'manual') {
            for ($i = 0; $i -lt $zone.units.Count; $i++) {
                $unit = $zone.units[$i]
                $device = $null
                if (-not $State.Devices.TryGetValue($unit.serial, [ref]$device) -or -not $device.Online -or $null -eq $device.Status) { continue }
                try {
                    if ((Get-AmbUnitSetting $State $unit.serial air_zone) -eq '' -or -not (Test-AmbMaster $device)) { Set-AmbStandalone $State $device; continue }
                    Send-AmbTarget $State $device (Get-AmbUnitTarget -Decision $decision -Zone $zone -Unit $unit -Index $i -Period $run.Period -HalfCycle $(if ($zone.half_cycle) { $zone.half_cycle } else { $settings.half_cycle }) -Now $Now) $Now
                }
                catch { Write-AmbLog $State "Zone $($zone.name): $($_.Exception.Message)" warning }
            }
        }
        Publish-AmbZone $State $zone
    }
}

function Set-AmbOwnRhythm {
    <# Let a unit reverse on its own, instead of blowing in one direction until somebody notices. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][string]$Serial)
    $device = $null
    if (-not $State.Devices.TryGetValue($Serial, [ref]$device) -or -not $device.Online -or -not (Test-AmbMaster $device)) { return }
    # The last status can be older than the last command.
    if ($device.Status.operating_mode -notin 'intake', 'extraction' -and ($null -eq $device.Target -or $device.Target.Mode -notin 'intake', 'extraction')) { return }
    $speed = if ($device.Status.fan_speed -in $script:Speeds) { $device.Status.fan_speed } else { 'low' }
    try { Send-AmbTarget $State $device @{ Mode = 'heat_recovery'; Speed = $speed } ([DateTime]::UtcNow) -Always } catch { $null = $_ }
}

function Stop-AmbZone {
    <# The app ends: hand over all units. #>
    param([Parameter(Mandatory)][hashtable]$State)
    foreach ($zone in $State.ZoneConfig.zones) {
        if ($zone.program -ne 'manual') { foreach ($unit in $zone.units) { Set-AmbOwnRhythm $State $unit.serial } }
    }
}

#endregion
#region lost units

function Get-AmbLostUnit {
    <#
        Units that should be here but are not, with the time since when. After an outage they
        can stay with a dead connection or with the cloud of the manufacturer. The app cannot
        reach them, because units only ever connect by themselves.
    #>
    param([Parameter(Mandatory)][hashtable]$State)
    $serials = @($State.ZoneConfig.zones | ForEach-Object { $_.units } | ForEach-Object { $_.serial }) + @($State.Devices.Keys) | Select-Object -Unique
    foreach ($serial in $serials) {
        $device = $null
        $null = $State.Devices.TryGetValue($serial, [ref]$device)
        if ($device -and $device.Online) { $State.Lost.Remove($serial); continue }
        if (-not $State.Lost.ContainsKey($serial)) { $State.Lost[$serial] = @{ Tries = 0; Next = $null; Last = $null; Result = '' } }
        $since = if ($device -and $device.LastSeen -gt $State.Started) { $device.LastSeen } else { $State.Started }
        # Still sending broadcasts means: it has power and Wi-Fi, but talks to somebody else.
        @{ serial = $serial; since = $since; alive = $null -ne (Get-AmbAir $State $serial); entry = $State.Lost[$serial] }
    }
}

function Invoke-AmbHomeAssistant {
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][string]$Path, [AllowNull()][hashtable]$Body)
    $c = $State.Config
    if (-not $c.supervisor_token) { throw 'Home Assistant is not available' }
    $call = @{ Uri = "$($c.supervisor_url)/core/api/$Path"; Headers = @{ Authorization = "Bearer $($c.supervisor_token)" }; TimeoutSec = 20 }
    if ($null -ne $Body) { $call.Method = 'Post'; $call.ContentType = 'application/json'; $call.Body = $Body | ConvertTo-Json -Depth 5 }
    return Invoke-RestMethod @call
}

function Invoke-AmbReconnect {
    <# Let the Wi-Fi controller throw out one unit, so that it asks for the address of the server again. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][ValidatePattern('^[0-9A-F]{12}$')][string]$Serial)
    $action = $State.ZoneConfig.settings.reconnect_action
    $mac = ($Serial -split '(..)' -ne '') -join ':'
    if ($action -like 'script.*') {
        $null = Invoke-AmbHomeAssistant $State "services/script/$($action.Substring(7))" @{ mac = $mac.ToLowerInvariant(); serial = $Serial; name = [string](Get-AmbUnitName $State $Serial) }
        return $action
    }
    if ($action -ne 'auto') { throw 'reconnecting is switched off' }
    $domains = @((Invoke-AmbHomeAssistant $State 'services') | ForEach-Object { $_.domain })
    if ('unifi' -in $domains) {
        # The action wants a device of Home Assistant and only reads its MAC. The own device of the
        # unit has one, so it does not matter whether UniFi creates devices for its clients.
        $template = "{% set ns = namespace(id='') %}{% for i in ['unifi', 'mqtt'] %}{% for e in integration_entities(i) if not ns.id %}{% set d = device_id(e) %}" +
        "{% for c in (device_attr(d, 'connections') or []) if d %}{% if c[1] | lower == '$($mac.ToLowerInvariant())' %}{% set ns.id = d %}{% endif %}{% endfor %}{% endfor %}{% endfor %}{{ {'id': ns.id} | to_json }}"
        $found = Invoke-AmbHomeAssistant $State 'template' @{ template = $template }
        if ($found -is [string]) { $found = $found | ConvertFrom-Json }
        if (-not $found.id) { throw 'Home Assistant has no device with the MAC of this unit yet' }
        $null = Invoke-AmbHomeAssistant $State 'services/unifi/reconnect_client' @{ device_id = $found.id }
        return 'UniFi'
    }
    if ('tplink_omada' -in $domains) {
        $null = Invoke-AmbHomeAssistant $State 'services/tplink_omada/reconnect_client' @{ mac = $mac -replace ':', '-' }
        return 'Omada'
    }
    throw 'neither UniFi Network nor TP-Link Omada is set up in Home Assistant'
}

function Update-AmbLostUnit {
    <# One attempt per call, so that not all units leave the Wi-Fi at once. Pauses grow up to an hour. #>
    param([Parameter(Mandatory)][hashtable]$State, [DateTime]$Now = [DateTime]::UtcNow, [string]$Serial)
    $settings = $State.ZoneConfig.settings
    $lost = @(Get-AmbLostUnit $State)
    if ($Serial) { $lost = @($lost | Where-Object { $_.serial -eq $Serial }) }
    else {
        if ($settings.reconnect_action -in '', 'off' -or -not $State.Config.supervisor_token) { return }
        # Without the own DNS server a unit would only find the cloud again.
        if ($State.Config.dns_enabled -and $State.DnsStatus -notlike '*->*') { return }
        $lost = @($lost | Where-Object {
                ($Now - $_.since).TotalMinutes -ge $settings.reconnect_after -and ($null -eq $_.entry.Next -or $Now -ge $_.entry.Next)
            } | Sort-Object { $_.entry.Tries } | Select-Object -First 1)
    }
    if (-not $lost.Count) { return }
    $unit = $lost[0]
    $entry = $unit.entry
    $entry.Tries++
    $entry.Last = $Now
    $entry.Next = $Now.AddMinutes([Math]::Min(60, $settings.reconnect_after * [Math]::Pow(2, $entry.Tries - 1)))
    $name = Get-AmbUnitName $State $unit.serial
    $level = if ($entry.Tries -le 3 -or $Serial) { 'info' } else { 'debug' }
    try {
        $way = Invoke-AmbReconnect $State $unit.serial
        $entry.Result = 'ok'
        Write-AmbLog $State "$name is missing$(if ($unit.alive) { ' (it has Wi-Fi, but is not connected here)' }): disconnected from the Wi-Fi by $way, attempt $($entry.Tries)" $level
    }
    catch {
        $entry.Result = $_.Exception.GetBaseException().Message
        Write-AmbLog $State "$name is missing and could not be reconnected: $($entry.Result)" $(if ($entry.Tries -le 3) { 'warning' } else { 'debug' })
        if ($Serial) { throw }
    }
}

#endregion
#region Home Assistant

function Get-AmbLanguage {
    <# Setting of the web page, otherwise the option of the app. #>
    param([Parameter(Mandatory)][hashtable]$State)
    $language = if ($State.ZoneConfig -and $State.ZoneConfig.settings.language) { $State.ZoneConfig.settings.language } else { [string]$State.Config.language }
    if ($script:Texts.ContainsKey($language)) { return $language }
    return 'en'
}

function Get-AmbStatusText {
    <# One sentence: what a zone, or one unit of it, does and why. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Zone, [AllowNull()][hashtable]$Unit)
    $texts = $script:Texts[(Get-AmbLanguage $State)]
    $run = $State.ZoneRun[$Zone.id]
    if (-not $run) { return $texts.starting }
    $key = $run.Reason
    if ($Unit -and $Zone.program -notin 'off', 'manual' -and $Unit.speeds[$run.Period] -eq 'off') { $key = 'wish_off' }
    $names = @($run.Extract | ForEach-Object { Get-AmbUnitName $State $_ }) -join ', '
    $text = "$($texts[$key].Replace('{0}', $names)) · $($texts.now.Replace('{0}', $texts["period_$($run.Period)"]))"
    # Home Assistant takes at most 255 characters as a state.
    return $text.Substring(0, [Math]::Min(255, $text.Length))
}

function Get-AmbZonePayload {
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Zone)
    $run = $State.ZoneRun[$Zone.id]
    return [ordered]@{
        program = $Zone.program
        reason  = if ($run) { $run.Reason } else { 'starting' }
        light   = if ($run) { $run.Light } else { 'day' }
        quiet   = if ($run -and $run.Quiet) { 'ON' } else { 'OFF' }
        status_text = Get-AmbStatusText $State $Zone
    }
}

function Get-AmbZoneDiscovery {
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Zone)
    $c = $State.Config
    $german = (Get-AmbLanguage $State) -eq 'de'
    $key = "zone_$($Zone.id)"
    $base = "$($c.base_topic)/$key"
    $result = [ordered]@{}
    foreach ($entity in @(
            , @('select', 'program', 'Programm', 'Program', @{ options = $script:Programs; icon = 'mdi:hvac'; command_topic = "$base/set/program" })
            , @('sensor', 'status_text', 'Status', 'Status', @{ icon = 'mdi:text-box-outline' })
            , @('sensor', 'reason', 'Aktueller Betrieb', 'Current operation', @{ device_class = 'enum'; options = $script:Reasons; icon = 'mdi:information-outline' })
            , @('sensor', 'light', 'Tageszeit', 'Time of day', @{ device_class = 'enum'; options = @('day', 'twilight', 'dark'); icon = 'mdi:theme-light-dark' })
            , @('binary_sensor', 'quiet', 'Anwesenheitsmodus', 'Presence mode', @{ icon = 'mdi:account-check' })
        )) {
        $platform, $name, $de, $en, $extra = $entity
        $payload = [ordered]@{
            name = if ($german) { $de } else { $en }; unique_id = "ambientika_${key}_$name"; state_topic = "$base/state"; value_template = "{{ value_json.$name }}"
            device = @{ identifiers = @("ambientika_$key"); name = $(if ($german) { "Lüftungszone $($Zone.name)" } else { "Ventilation zone $($Zone.name)" }); manufacturer = 'Ambientika Server' }
            availability_topic = "$($c.base_topic)/bridge/status"
        }
        foreach ($item in $extra.Keys) { $payload[$item] = $extra[$item] }
        $result["$($c.discovery_prefix)/$platform/ambientika_$key/$name/config"] = $payload
    }
    return $result
}

function Publish-AmbZone {
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Zone, [switch]$Announce)
    if (-not $State.MqttOnline) { return }
    if ($Announce) {
        $entities = Get-AmbZoneDiscovery $State $Zone
        foreach ($topic in $entities.Keys) { Publish-Amb $State $topic ($entities[$topic] | ConvertTo-Json -Depth 6 -Compress) -Absolute }
    }
    $json = Get-AmbZonePayload $State $Zone | ConvertTo-Json -Compress
    $run = $State.ZoneRun[$Zone.id]
    if (-not $Announce -and $run -and $run.Shown -eq $json) { return }
    if ($run) { $run.Shown = $json }
    Publish-Amb $State "zone_$($Zone.id)/state" $json
}

function Get-AmbEntityList {
    <# Entities for the input fields of the web page. #>
    param([Parameter(Mandatory)][hashtable]$State)
    $c = $State.Config
    if (-not $c.supervisor_token) { return , @() }
    $template = "{% set ns = namespace(l=[]) %}{% for s in states if s.domain in ['sensor', 'binary_sensor', 'input_boolean', 'input_number', 'input_select', 'person', 'weather', 'sun', 'switch', 'schedule', 'light', 'group', 'device_tracker'] %}" +
    "{% set ns.l = ns.l + [[s.entity_id, s.name, s.attributes.device_class | default('', true)]] %}{% endfor %}{{ ns.l | to_json }}"
    $answer = Invoke-RestMethod "$($c.supervisor_url)/core/api/template" -Method Post -ContentType 'application/json' -TimeoutSec 15 `
        -Headers @{ Authorization = "Bearer $($c.supervisor_token)" } -Body (@{ template = $template } | ConvertTo-Json)
    return , @(if ($answer -is [string]) { $answer | ConvertFrom-Json -NoEnumerate } else { $answer })
}

function Get-AmbZoneOverview {
    param([Parameter(Mandatory)][hashtable]$State)
    return @{
        settings = $State.ZoneConfig.settings
        outdoor  = $State.Outdoor
        error    = $State.ValuesError
        forecast = $(if ($State.Forecast) {
                $next = if ($State.Outlook) { $State.Outlook.Data } else { $null }
                @{ entity = $State.Forecast.Entity; error = $State.Forecast.Error; temperature = $(if ($next) { $next.temperature } else { $null })
                    absolute = $(if ($next) { ($next.absolute | Measure-Object -Maximum).Maximum } else { $null }) }
            } else { $null })
        lost     = [object[]]@(Get-AmbLostUnit $State | ForEach-Object {
                @{ serial = $_.serial; name = [string](Get-AmbUnitName $State $_.serial); since = $_.since.ToString('o'); alive = $_.alive; tries = $_.entry.Tries
                    last = $(if ($_.entry.Last) { $_.entry.Last.ToString('o') } else { $null }); result = $_.entry.Result }
            })
        zones    = @(foreach ($zone in $State.ZoneConfig.zones) {
                $run = $State.ZoneRun[$zone.id]
                $zone + @{ state = Get-AmbZonePayload $State $zone; period = $(if ($run) { $run.Period } else { 'day' }); rooms = [object[]]@(if ($run) { $run.Rooms }) }
            })
    }
}

#endregion

Export-ModuleMember -Function *-Amb*
