BeforeDiscovery {
    $known = Get-Content "$PSScriptRoot/../fixtures/known_frames.json" -Raw | ConvertFrom-Json -AsHashtable
    $statusFrames = $known.frames | Where-Object { $_.name -like 'status*' }
    $firmwareFrames = $known.frames | Where-Object { $_.name -like 'firmware*' }
    $commands = $known.commands
    $allFrames = $known.frames
}
BeforeAll {
    Import-Module "$PSScriptRoot/../../ambientika_server/app/modules/AmbientikaProtocol.psm1" -Force
    $script:known = Get-Content "$PSScriptRoot/../fixtures/known_frames.json" -Raw | ConvertFrom-Json -AsHashtable
    function Bytes([string]$hex) { , (ConvertFrom-AmbHex $hex) }
    $script:fw = '0320001122334455 01010e 01010e 02040200'
    $script:new = '0120001122334455 020001163000000000000202d001'
    $script:old = '0100abcdefabcdef 010201143702010000000103c3'
    $script:legacy = '0100aabbccddeeff 0301011b35000000010003'
}

Describe 'Published frames' {
    It 'decodes <name>' -ForEach $statusFrames {
        $status = ConvertFrom-AmbStatus (Bytes $hex)
        foreach ($key in $expect.Keys) { $status[$key] | Should -Be $expect[$key] -Because $key }
    }
    It 'decodes <name>' -ForEach $firmwareFrames {
        $firmware = ConvertFrom-AmbFirmware (Bytes $hex)
        foreach ($key in $expect.Keys) { $firmware[$key] | Should -Be $expect[$key] }
    }
    It 'builds the same bytes as <name>' -ForEach $commands {
        $frame = New-AmbModeCommand -Serial $serial -OperatingMode $mode -FanSpeed $speed -HumidityLevel $humidity -LightSensorLevel $light -Flag $flag -Header $header
        ConvertTo-AmbHex $frame | Should -Be ($hex -replace ' ')
    }
    It 'finds <name> as exactly one frame' -ForEach $allFrames {
        $read = Read-AmbFrame -Buffer (Bytes $hex)
        $read.Frames.Count | Should -Be 1
        $read.Rest.Length | Should -Be 0
        $read.Junk.Length | Should -Be 0
    }
}

Describe 'Framing' {
    It 'splits glued frames of <label>' -ForEach @(
        @{ label = 'new firmware'; hex = 'fw+new+new'; count = 3; size = 22 }
        @{ label = '21 byte units'; hex = 'old+old'; count = 2; size = 21 }
        @{ label = '19 byte units'; hex = 'legacy+legacy+legacy'; count = 3; size = 19 }
    ) {
        $data = -join ($hex -split '\+' | ForEach-Object { Get-Variable $_ -Scope Script -ValueOnly })
        $read = Read-AmbFrame -Buffer (Bytes $data)
        $read.Frames.Count | Should -Be $count
        $read.Frames[-1].Length | Should -Be $size
        $read.Junk.Length | Should -Be 0
    }
    It 'gives the same frames wherever the stream is cut' {
        $data = Bytes ($fw + $new + '0420001122334455' + $new)
        foreach ($cut in 1..($data.Length - 1)) {
            $first = Read-AmbFrame -Buffer ([byte[]]$data[0..($cut - 1)])
            $second = Read-AmbFrame -Buffer ([byte[]]($first.Rest + $data[$cut..($data.Length - 1)])) -Serial $first.Serial -StatusLength $first.StatusLength
            ($first.Frames.Count + $second.Frames.Count) | Should -Be 4 -Because "cut at $cut"
            $second.Rest.Length | Should -Be 0
        }
    }
    It 'reads a stream that arrives byte by byte' {
        $rest = [byte[]]@(); $serial = ''; $length = 0; $count = 0
        foreach ($b in (Bytes ($fw + $new + $new))) {
            $read = Read-AmbFrame -Buffer ([byte[]]($rest + $b)) -Serial $serial -StatusLength $length
            $rest = $read.Rest; $serial = $read.Serial; $length = $read.StatusLength; $count += $read.Frames.Count
        }
        $count | Should -Be 3
    }
    It 'skips unknown bytes and continues with the next frame' {
        $read = Read-AmbFrame -Buffer (Bytes ('ff0102' + $new)) -Serial '001122334455'
        $read.Frames.Count | Should -Be 1
        ConvertTo-AmbHex $read.Junk | Should -Be 'ff0102'
    }
    It 'ignores a frame of another unit on the same connection' {
        (Read-AmbFrame -Buffer (Bytes $old) -Serial '001122334455').Frames.Count | Should -Be 0
    }
    It 'survives random data' {
        $random = [Random]::new(1)
        foreach ($i in 1..300) {
            $bytes = [byte[]]::new($random.Next(1, 80)); $random.NextBytes($bytes)
            { $read = Read-AmbFrame -Buffer $bytes; $read.Rest.Length | Should -BeLessThan 25 } | Should -Not -Throw
        }
    }
    It 'returns nothing for an empty buffer' {
        (Read-AmbFrame -Buffer ([byte[]]@())).Frames.Count | Should -Be 0
    }
    It 'knows the status length of firmware <v>' -ForEach @(
        @{ v = '0.0.11'; n = 19 }, @{ v = '0.0.21'; n = 0 }, @{ v = '0.0.28'; n = 21 }, @{ v = '1.1.9'; n = 21 }
        @{ v = '1.1.13'; n = 22 }, @{ v = '1.1.14'; n = 22 }, @{ v = '2.0.0'; n = 22 }, @{ v = ''; n = 0 }, @{ v = 'x'; n = 0 }
    ) { Get-AmbStatusLength $v | Should -Be $n }
}

Describe 'Status details' {
    It 'reads negative temperatures' {
        $frame = Bytes $new; $frame[11] = 0xFB
        (ConvertFrom-AmbStatus $frame).temperature | Should -Be -5
    }
    It 'keeps unknown codes as empty values' {
        $frame = Bytes $new; $frame[8] = 99; $frame[9] = 9; $frame[21] = 7
        $status = ConvertFrom-AmbStatus $frame
        $status.operating_mode | Should -BeNullOrEmpty
        $status.fan_speed | Should -BeNullOrEmpty
        $status.schedule_state | Should -BeNullOrEmpty
    }
    It 'maps every operating mode code' {
        $frame = Bytes $new; $modes = Get-AmbOption operating_mode
        $modes.Count | Should -Be 12
        foreach ($i in 0..11) { $frame[8] = $i; (ConvertFrom-AmbStatus $frame).operating_mode | Should -Be $modes[$i] }
    }
    It 'refuses other lengths' {
        { ConvertFrom-AmbStatus ([byte[]](1, 0, 1)) } | Should -Throw
        { ConvertFrom-AmbFirmware ([byte[]](3, 0, 1)) } | Should -Throw
    }
    It 'calculates dew point and absolute humidity' {
        Get-AmbDewPoint 20 50 | Should -Be 9.3
        Get-AmbAbsoluteHumidity 20 50 | Should -Be 8.6
        Get-AmbDewPoint 20 0 | Should -BeNullOrEmpty
        Get-AmbAbsoluteHumidity 20 120 | Should -BeNullOrEmpty
    }
}

Describe 'Commands' {
    It 'appends flag <flag> as <byte>' -ForEach @(
        @{ flag = 'none'; byte = $null }, @{ flag = 'not_available'; byte = 0 }, @{ flag = 'schedule_off'; byte = 1 }, @{ flag = 'schedule_on'; byte = 2 }
    ) {
        $frame = New-AmbModeCommand -Serial 001122334455 -OperatingMode night -FanSpeed low -HumidityLevel normal -LightSensorLevel off -Flag $flag -Header 0x20
        $frame.Length | Should -Be $(if ($null -eq $byte) { 13 } else { 14 })
        if ($null -ne $byte) { $frame[13] | Should -Be $byte }
    }
    It 'refuses invalid <what>' -ForEach @(
        @{ what = 'mode'; change = @{ OperatingMode = 'turbo' } }, @{ what = 'speed'; change = @{ FanSpeed = 'max' } }
        @{ what = 'flag'; change = @{ Flag = 'x' } }, @{ what = 'serial'; change = @{ Serial = '12' } }, @{ what = 'header'; change = @{ Header = 5 } }
    ) {
        $p = @{ Serial = '001122334455'; OperatingMode = 'night'; FanSpeed = 'low'; HumidityLevel = 'normal'; LightSensorLevel = 'off' }
        foreach ($k in $change.Keys) { $p[$k] = $change[$k] }
        { New-AmbModeCommand @p } | Should -Throw
    }
    It 'builds the documented filter reset' {
        ConvertTo-AmbHex (New-AmbFilterReset -Serial AABBCCDDEEFF) | Should -Be '0200aabbccddeeff03'
    }
    It 'builds the documented weather frame' {
        ConvertTo-AmbHex (New-AmbWeather -Serial AABBCCDDEEFF -Temperature 17.12 -Humidity 89) | Should -Be '0200aabbccddeeff04b0065901'
    }
    It 'encodes frost' {
        ConvertTo-AmbHex (New-AmbWeather -Serial AABBCCDDEEFF -Temperature -5 -Humidity 80) | Should -Be '0200aabbccddeeff040cfe5001'
    }
    It 'refuses broken hex text' { { ConvertFrom-AmbHex 'abc' } | Should -Throw; { ConvertFrom-AmbHex 'zz' } | Should -Throw }
}

Describe 'Setup and broadcasts' {
    It 'builds the setup frame of the cloud' {
        ConvertTo-AmbHex (New-AmbSetup -Serial 8813BF1650E0 -Zone 0 -HouseId 12048) | Should -Be '02008813bf1650e0000000102f0000'
    }
    It 'keeps role, zone and header' {
        ConvertTo-AmbHex (New-AmbSetup -Serial 8813BF1650E0 -Zone 3 -HouseId 4294967295 -Role slave_opposite_master -Header 0x20) | Should -Be '02208813bf1650e0000203ffffffff'
    }
    It 'reads a broadcast' {
        $air = ConvertFrom-AmbBroadcast (ConvertFrom-AmbHex '653328000012ab')
        $air.zone, $air.coupling, $air.direction, $air.stage, $air.house_id | Should -Be 3, 2, 'intake', 'night', 4779
    }
    It 'ignores foreign data' {
        ConvertFrom-AmbBroadcast ([byte[]](1, 2, 3)) | Should -BeNullOrEmpty
        ConvertFrom-AmbBroadcast (ConvertFrom-AmbHex '664328000012ab') | Should -BeNullOrEmpty
    }
}
