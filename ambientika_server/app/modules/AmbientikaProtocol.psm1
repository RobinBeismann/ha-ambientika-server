<#
    Binary protocol between Ambientika Smart units and their control server.
    Pure functions only: no sockets, no shared state.

    Layout based on the public reverse engineering of
    sragas/ambientika-local-control, alexlenk/ambientika-local-control-ha-addon
    and ambientika-eu/ambientika-local-app (issue 16).
#>
Set-StrictMode -Version 3.0

$script:Modes = @('smart', 'auto', 'heat_recovery', 'night', 'away', 'surveillance', 'timed_extraction',
    'extraction', 'intake', 'master_slave_flow', 'slave_master_flow', 'off')
$script:Tables = @{
    operating_mode     = $script:Modes
    fan_speed          = @('low', 'medium', 'high', 'night')
    humidity_level     = @('dry', 'normal', 'moist')
    light_sensor_level = @('not_available', 'off', 'low', 'medium')
    filter_status      = @('good', 'medium', 'bad')
    device_role        = @('master', 'slave_equal_master', 'slave_opposite_master', 'not_configured')
    air_quality        = @('very_good', 'good', 'medium', 'poor', 'bad')
    schedule_state     = @('not_available', 'off', 'on')
}

# Trailing byte of the 14 byte mode command; "none" sends the 13 byte form.
$script:CommandFlags = [ordered]@{ none = $null; not_available = 0; schedule_off = 1; schedule_on = 2 }

function Get-AmbOption {
    param([Parameter(Mandatory)][string]$Table)
    return [string[]]$script:Tables[$Table]
}

function Get-AmbCommandFlag {
    return [string[]]$script:CommandFlags.Keys
}

function ConvertTo-AmbName {
    param([Parameter(Mandatory)][string]$Table, [Parameter(Mandatory)][int]$Code)
    $names = $script:Tables[$Table]
    if ($Code -lt 0 -or $Code -ge $names.Count) { return $null }
    return $names[$Code]
}

function ConvertTo-AmbCode {
    param([Parameter(Mandatory)][string]$Table, [AllowNull()][AllowEmptyString()][string]$Name)
    return [array]::IndexOf([string[]]$script:Tables[$Table], $Name)
}

function ConvertTo-AmbHex {
    param([AllowEmptyCollection()][byte[]]$Bytes)
    return [Convert]::ToHexString($Bytes).ToLowerInvariant()
}

function ConvertFrom-AmbHex {
    param([Parameter(Mandatory)][string]$Hex)
    $clean = $Hex -replace '[\s:-]', ''
    if ($clean -notmatch '^([0-9a-fA-F]{2})+$') { throw "Invalid hex string" }
    return , [Convert]::FromHexString($clean)
}

function ConvertTo-AmbSignedByte {
    param([Parameter(Mandatory)][int]$Value)
    if ($Value -ge 128) { return $Value - 256 }
    return $Value
}

function Get-AmbStatusLength {
    <# Status length for a radio firmware, or 0 when it is not known. #>
    param([AllowNull()][AllowEmptyString()][string]$Firmware)
    $version = $null
    if (-not [version]::TryParse($Firmware, [ref]$version)) { return 0 }
    if ($version -le [version]'0.0.11') { return 19 }
    if ($version -ge [version]'1.1.13') { return 22 }
    if ($version -ge [version]'0.0.28' -and $version -le [version]'1.1.9') { return 21 }
    return 0
}

function Test-AmbHeader {
    <# Does a (possibly cut off) device frame of this unit start at Offset? #>
    param([byte[]]$Buffer, [int]$Offset, [AllowEmptyString()][string]$Serial)
    $left = $Buffer.Length - $Offset
    if ($left -lt 1 -or $Buffer[$Offset] -notin 1, 3, 4) { return $false }
    if ($left -ge 2 -and $Buffer[$Offset + 1] -notin 0x00, 0x20) { return $false }
    if ($Serial -and $left -gt 2) {
        $n = [Math]::Min(6, $left - 2)
        $found = [Convert]::ToHexString($Buffer, $Offset + 2, $n)
        if (-not $Serial.StartsWith($found, [StringComparison]::OrdinalIgnoreCase)) { return $false }
    }
    return $true
}

function Resolve-AmbStatusLength {
    param([byte[]]$Buffer, [int]$Offset, [int]$Known)
    if ($Buffer[$Offset + 1] -eq 0x20) { return 22 }
    if ($Known) { return $Known }
    $left = $Buffer.Length - $Offset
    $serial = [Convert]::ToHexString($Buffer, $Offset + 2, 6)
    foreach ($n in 19, 21, 22) {
        if ($left -eq $n) { return $n }
        if ($left -ge $n + 2 -and (Test-AmbHeader -Buffer $Buffer -Offset ($Offset + $n) -Serial $serial)) { return $n }
    }
    if ($left -gt 22) { return 21 }
    return 0
}

function Read-AmbFrame {
    <#
        Split received bytes into frames. TCP keeps no message borders, so frames
        can arrive glued together or cut in half; the incomplete tail is returned
        as Rest and must be put in front of the next chunk.
    #>
    param(
        [AllowEmptyCollection()][byte[]]$Buffer,
        [AllowEmptyString()][string]$Serial = '',
        [int]$StatusLength = 0
    )
    $frames = [System.Collections.Generic.List[byte[]]]::new()
    $junk = [System.Collections.Generic.List[byte]]::new()
    $pos = 0
    while ($pos -lt $Buffer.Length) {
        if (-not (Test-AmbHeader -Buffer $Buffer -Offset $pos -Serial $Serial)) {
            $junk.Add($Buffer[$pos]); $pos++; continue
        }
        $left = $Buffer.Length - $pos
        if ($left -lt 8) { break }
        $length = switch ($Buffer[$pos]) {
            1 { Resolve-AmbStatusLength -Buffer $Buffer -Offset $pos -Known $StatusLength }
            3 { 18 }
            4 { 8 }
        }
        if ($length -eq 0 -or $left -lt $length) { break }
        $frame = [byte[]]::new($length)
        [Array]::Copy($Buffer, $pos, $frame, 0, $length)
        $frames.Add($frame)
        if (-not $Serial) { $Serial = [Convert]::ToHexString($frame, 2, 6) }
        if ($frame[0] -eq 3) { $StatusLength = Get-AmbStatusLength -Firmware ($frame[8..10] -join '.') }
        $pos += $length
    }
    $rest = [byte[]]::new($Buffer.Length - $pos)
    [Array]::Copy($Buffer, $pos, $rest, 0, $rest.Length)
    return @{ Frames = $frames; Rest = $rest; Junk = $junk.ToArray(); Serial = $Serial; StatusLength = $StatusLength }
}

function Get-AmbDewPoint {
    param([double]$Temperature, [double]$Humidity)
    if ($Humidity -le 0 -or $Humidity -gt 100) { return $null }
    $g = [Math]::Log($Humidity / 100) + (17.62 * $Temperature) / (243.12 + $Temperature)
    return [Math]::Round(243.12 * $g / (17.62 - $g), 1)
}

function Get-AmbAbsoluteHumidity {
    param([double]$Temperature, [double]$Humidity)
    if ($Humidity -le 0 -or $Humidity -gt 100) { return $null }
    $vapour = 6.112 * [Math]::Exp(17.62 * $Temperature / (243.12 + $Temperature)) * $Humidity / 100
    return [Math]::Round(216.7 * $vapour / (273.15 + $Temperature), 1)
}

function ConvertFrom-AmbStatus {
    param([Parameter(Mandatory)][byte[]]$Frame)
    if ($Frame.Length -notin 19, 21, 22 -or $Frame[0] -ne 1) { throw "Not a status frame ($($Frame.Length) bytes)" }
    $temperature = ConvertTo-AmbSignedByte $Frame[11]
    $modern = $Frame.Length -ge 21
    return @{
        serial              = [Convert]::ToHexString($Frame, 2, 6)
        header              = [int]$Frame[1]
        length              = $Frame.Length
        operating_mode      = ConvertTo-AmbName operating_mode $Frame[8]
        fan_speed           = ConvertTo-AmbName fan_speed $Frame[9]
        humidity_level      = ConvertTo-AmbName humidity_level $Frame[10]
        temperature         = $temperature
        humidity            = [int]$Frame[12]
        # The raw value is 1-based; 0 means that the sensor has no reading yet.
        air_quality         = ConvertTo-AmbName air_quality ($Frame[13] - 1)
        humidity_alarm      = $Frame[14] -ne 0
        filter_status       = ConvertTo-AmbName filter_status $Frame[15]
        night               = $Frame[16] -ne 0
        device_role         = if ($Frame[17] -eq 0xFF) { 'not_configured' } else { ConvertTo-AmbName device_role $Frame[17] }
        last_operating_mode = ConvertTo-AmbName operating_mode $Frame[18]
        light_sensor_level  = if ($modern) { ConvertTo-AmbName light_sensor_level $Frame[19] } else { 'not_available' }
        signal_strength     = if ($modern) { ConvertTo-AmbSignedByte $Frame[20] } else { $null }
        schedule_state      = if ($Frame.Length -eq 22) { ConvertTo-AmbName schedule_state $Frame[21] } else { $null }
        dew_point           = Get-AmbDewPoint $temperature $Frame[12]
        absolute_humidity   = Get-AmbAbsoluteHumidity $temperature $Frame[12]
    }
}

function ConvertFrom-AmbFirmware {
    param([Parameter(Mandatory)][byte[]]$Frame)
    if ($Frame.Length -ne 18 -or $Frame[0] -ne 3) { throw "Not a firmware frame ($($Frame.Length) bytes)" }
    return @{
        serial   = [Convert]::ToHexString($Frame, 2, 6)
        header   = [int]$Frame[1]
        radio    = $Frame[8..10] -join '.'
        micro    = $Frame[11..13] -join '.'
        radio_at = $Frame[14..17] -join '.'
    }
}

function New-AmbFrame {
    param([string]$Serial, [int]$Header, [byte[]]$Payload)
    if ($Serial -notmatch '^[0-9A-Fa-f]{12}$') { throw "Invalid serial '$Serial'" }
    if ($Header -notin 0x00, 0x20) { throw "Invalid header byte $Header" }
    return , ([byte[]](@(0x02, $Header) + [Convert]::FromHexString($Serial) + $Payload))
}

function New-AmbModeCommand {
    param(
        [Parameter(Mandatory)][string]$Serial,
        [Parameter(Mandatory)][string]$OperatingMode,
        [Parameter(Mandatory)][string]$FanSpeed,
        [Parameter(Mandatory)][string]$HumidityLevel,
        [Parameter(Mandatory)][string]$LightSensorLevel,
        [string]$Flag = 'none',
        [int]$Header = 0
    )
    $codes = @(
        ConvertTo-AmbCode operating_mode $OperatingMode
        ConvertTo-AmbCode fan_speed $FanSpeed
        ConvertTo-AmbCode humidity_level $HumidityLevel
        ConvertTo-AmbCode light_sensor_level $LightSensorLevel
    )
    if ($codes -contains -1) { throw "Invalid value in $OperatingMode/$FanSpeed/$HumidityLevel/$LightSensorLevel" }
    if (-not $script:CommandFlags.Contains($Flag)) { throw "Invalid command flag '$Flag'" }
    $payload = @(0x01) + $codes
    if ($null -ne $script:CommandFlags[$Flag]) { $payload += $script:CommandFlags[$Flag] }
    return , (New-AmbFrame -Serial $Serial -Header $Header -Payload $payload)
}

function New-AmbFilterReset {
    param([Parameter(Mandatory)][string]$Serial, [int]$Header = 0)
    return , (New-AmbFrame -Serial $Serial -Header $Header -Payload @(0x03))
}

function New-AmbWeather {
    <# Outdoor weather for the Smart mode. Air quality is 1-based; 1 is "very good". #>
    param(
        [Parameter(Mandatory)][string]$Serial,
        [Parameter(Mandatory)][ValidateRange(-60, 70)][double]$Temperature,
        [Parameter(Mandatory)][ValidateRange(0, 100)][double]$Humidity,
        [ValidateRange(1, 5)][int]$AirQuality = 1,
        [int]$Header = 0
    )
    $raw = [int16][Math]::Round($Temperature * 100)
    $payload = @(0x04, ($raw -band 0xFF), (($raw -shr 8) -band 0xFF), [int][Math]::Round($Humidity), $AirQuality)
    return , (New-AmbFrame -Serial $Serial -Header $Header -Payload $payload)
}

function New-AmbSetup {
    <#
        Role, zone and house of a unit. A master without slaves works on its own, so
        role master with an otherwise unused zone takes a unit out of its native zone.
        This overwrites the values that the app of the manufacturer has stored in the unit.
    #>
    param(
        [Parameter(Mandatory)][string]$Serial,
        [Parameter(Mandatory)][ValidateRange(0, 15)][int]$Zone,
        [Parameter(Mandatory)][ValidateRange(0, 4294967295)][long]$HouseId,
        [ValidateSet('master', 'slave_equal_master', 'slave_opposite_master')][string]$Role = 'master',
        [int]$Header = 0
    )
    $payload = @(0x00, (ConvertTo-AmbCode device_role $Role), $Zone) + (0..3 | ForEach-Object { ($HouseId -shr (8 * $_)) -band 0xFF })
    return , (New-AmbFrame -Serial $Serial -Header $Header -Payload $payload)
}

function ConvertFrom-AmbBroadcast {
    <# UDP broadcast of a master: what its fan is really doing. Returns nothing for foreign data. #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Data)
    if ($Data.Length -ne 7 -or $Data[0] -ne 0x65 -or ($Data[1] -shr 4) -ne 3) { return }
    return @{
        zone      = $Data[1] -band 0x0F
        coupling  = $Data[2] -shr 4
        direction = @('stopped', 'extraction', 'intake', 'unknown')[($Data[2] -shr 2) -band 3]
        stage     = @('night', 'low', 'medium', 'high')[$Data[2] -band 3]
        house_id  = [long](([long]$Data[3] -shl 24) + ([long]$Data[4] -shl 16) + ([long]$Data[5] -shl 8) + $Data[6])
    }
}

Export-ModuleMember -Function *-Amb*
