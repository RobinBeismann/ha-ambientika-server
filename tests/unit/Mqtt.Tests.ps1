BeforeAll {
    Import-Module "$PSScriptRoot/../../ambientika_server/app/modules/AmbientikaMqtt.psm1" -Force
    function Hex([byte[]]$b) { [Convert]::ToHexString($b).ToLower() }
    function List([byte[]]$b) { $l = [System.Collections.Generic.List[byte]]::new(); $l.AddRange($b); , $l }
}
Describe 'Packets' {
    It 'builds CONNECT with login and last will' {
        $p = New-MqttConnect -ClientId ab -Username u -Password p -WillTopic t -WillPayload x -KeepAlive 60
        Hex $p | Should -Be '101a00044d51545404e6003c0002616200017400017800017500017 0'.Replace(' ', '')
    }
    It 'builds CONNECT without login' { Hex (New-MqttConnect -ClientId ab) | Should -Be '100e00044d5154540402003c00026162' }
    It 'builds PUBLISH' {
        Hex (New-MqttPublish -Topic a/b -Payload hi -Retain $true) | Should -Be '31070003612f626869'
        Hex (New-MqttPublish -Topic a) | Should -Be '3003000161'
    }
    It 'builds SUBSCRIBE' { Hex (New-MqttSubscribe -Topic a, b) | Should -Be '820a000100016100000162 00'.Replace(' ', '') }
    It 'encodes a payload of <size> bytes and reads it back' -ForEach @(@{ size = 0 }, @{ size = 120 }, @{ size = 130 }, @{ size = 20000 }) {
        $text = 'ü' * ($size / 2)
        $buffer = List (New-MqttPublish -Topic 'tür' -Payload $text)
        $packet = Read-MqttPacket -Buffer $buffer
        $packet.Topic | Should -Be 'tür'
        $packet.Payload | Should -BeExactly $text
        $buffer.Count | Should -Be 0
    }
}
Describe 'Stream' {
    It 'waits for the whole packet at every cut' {
        $data = New-MqttPublish -Topic abc -Payload ('x' * 200) -Retain $true
        foreach ($cut in 1..($data.Length - 1)) { Read-MqttPacket -Buffer (List $data[0..($cut - 1)]) | Should -BeNullOrEmpty }
        (Read-MqttPacket -Buffer (List $data)).Retain | Should -BeTrue
    }
    It 'reads several packets in order' {
        $buffer = List ([byte[]]((New-MqttPublish -Topic a -Payload 1) + [byte[]](0xD0, 0) + (New-MqttPublish -Topic b -Payload 2)))
        (Read-MqttPacket $buffer).Payload | Should -Be '1'
        (Read-MqttPacket $buffer).Type | Should -Be 13
        (Read-MqttPacket $buffer).Topic | Should -Be 'b'
    }
    It 'skips the packet id of QoS 1 messages' {
        (Read-MqttPacket (List ([byte[]](0x32, 6, 0, 1, 0x61, 0, 9, 0x35)))).Payload | Should -Be '5'
    }
    It 'refuses a malformed length' { { Read-MqttPacket (List ([byte[]](0x30, 0xFF, 0xFF, 0xFF, 0xFF, 1))) } | Should -Throw }
}
