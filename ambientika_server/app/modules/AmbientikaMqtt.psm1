<#
    Small MQTT 3.1.1 client (QoS 0), so that the app needs nothing besides the
    official Pode image. A client must only be used from one runspace.
#>
Set-StrictMode -Version 3.0

function ConvertTo-MqttString {
    param([AllowEmptyString()][string]$Text)
    $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
    return , ([byte[]](@(($bytes.Length -shr 8), ($bytes.Length -band 0xFF)) + $bytes))
}

function New-MqttPacket {
    param([Parameter(Mandatory)][int]$Header, [AllowEmptyCollection()][byte[]]$Body = @())
    $out = [System.Collections.Generic.List[byte]]::new()
    $out.Add($Header)
    $length = $Body.Length
    do {
        $digit = $length % 128
        $length = [Math]::Floor($length / 128)
        if ($length -gt 0) { $digit = $digit -bor 0x80 }
        $out.Add($digit)
    } while ($length -gt 0)
    $out.AddRange($Body)
    return , $out.ToArray()
}

function New-MqttConnect {
    param(
        [Parameter(Mandatory)][string]$ClientId, [string]$Username, [string]$Password,
        [string]$WillTopic, [string]$WillPayload, [int]$KeepAlive = 60
    )
    $flags = 0x02
    $body = [System.Collections.Generic.List[byte]]::new()
    $body.AddRange((ConvertTo-MqttString $ClientId))
    if ($WillTopic) {
        $flags = $flags -bor 0x24
        $body.AddRange((ConvertTo-MqttString $WillTopic))
        $body.AddRange((ConvertTo-MqttString $WillPayload))
    }
    if ($Username) {
        $flags = $flags -bor 0x80
        $body.AddRange((ConvertTo-MqttString $Username))
        if ($Password) {
            $flags = $flags -bor 0x40
            $body.AddRange((ConvertTo-MqttString $Password))
        }
    }
    $head = [byte[]]((ConvertTo-MqttString 'MQTT') + @(4, $flags, ($KeepAlive -shr 8), ($KeepAlive -band 0xFF)))
    return , (New-MqttPacket -Header 0x10 -Body ([byte[]]($head + $body.ToArray())))
}

function New-MqttPublish {
    param([Parameter(Mandatory)][string]$Topic, [AllowEmptyString()][string]$Payload = '', [bool]$Retain)
    $body = [byte[]]((ConvertTo-MqttString $Topic) + [Text.Encoding]::UTF8.GetBytes($Payload))
    return , (New-MqttPacket -Header (0x30 -bor [int]$Retain) -Body $body)
}

function New-MqttSubscribe {
    param([Parameter(Mandatory)][string[]]$Topic, [int]$PacketId = 1)
    $body = [System.Collections.Generic.List[byte]]::new()
    $body.Add($PacketId -shr 8); $body.Add($PacketId -band 0xFF)
    foreach ($t in $Topic) { $body.AddRange((ConvertTo-MqttString $t)); $body.Add(0) }
    return , (New-MqttPacket -Header 0x82 -Body $body.ToArray())
}

function Read-MqttPacket {
    <# Take one complete packet out of the buffer, or return nothing. #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[byte]]$Buffer)
    $length = 0; $factor = 1; $i = 1
    while ($true) {
        if ($i -ge $Buffer.Count) { return }
        if ($i -gt 4) { throw 'Malformed MQTT packet length' }
        $digit = $Buffer[$i]
        $length += ($digit -band 0x7F) * $factor
        $factor *= 128; $i++
        if (-not ($digit -band 0x80)) { break }
    }
    if ($Buffer.Count -lt $i + $length) { return }
    $header = $Buffer[0]
    $body = $Buffer.GetRange($i, $length).ToArray()
    $Buffer.RemoveRange(0, $i + $length)
    $packet = @{ Type = $header -shr 4; Retain = [bool]($header -band 1); Topic = $null; Payload = $null; Body = $body }
    if ($packet.Type -eq 3) {
        $n = ($body[0] -shl 8) -bor $body[1]
        $packet.Topic = [Text.Encoding]::UTF8.GetString($body, 2, $n)
        $start = 2 + $n
        if ($header -band 0x06) { $start += 2 }
        $packet.Payload = [Text.Encoding]::UTF8.GetString($body, $start, $body.Length - $start)
    }
    return $packet
}

function Connect-Mqtt {
    param(
        [Parameter(Mandatory)][string]$HostName, [int]$Port = 1883, [string]$Username, [string]$Password,
        [Parameter(Mandatory)][string]$ClientId, [string]$WillTopic, [string]$WillPayload,
        [string[]]$Subscribe, [int]$TimeoutMs = 5000
    )
    $tcp = [System.Net.Sockets.TcpClient]::new()
    try {
        if (-not $tcp.ConnectAsync($HostName, $Port).Wait($TimeoutMs)) { throw 'connection timed out' }
        $tcp.NoDelay = $true
        $tcp.SendTimeout = $TimeoutMs
        $client = @{
            Tcp = $tcp; Stream = $tcp.GetStream(); Buffer = [System.Collections.Generic.List[byte]]::new()
            LastSent = [DateTime]::UtcNow; LastReceived = [DateTime]::UtcNow
        }
        Send-Mqtt $client (New-MqttConnect -ClientId $ClientId -Username $Username -Password $Password -WillTopic $WillTopic -WillPayload $WillPayload)
        $limit = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
        while ($true) {
            $ack = @(Receive-Mqtt $client)
            if ($ack) { break }
            if ([DateTime]::UtcNow -gt $limit) { throw 'broker did not answer' }
            Start-Sleep -Milliseconds 20
        }
        if ($ack[0].Type -ne 2 -or $ack[0].Body[1] -ne 0) {
            throw "broker refused the connection (code $($ack[0].Body[1]))"
        }
        if ($Subscribe) { Send-Mqtt $client (New-MqttSubscribe -Topic $Subscribe) }
        return $client
    }
    catch { $tcp.Dispose(); throw }
}

function Send-Mqtt {
    param([Parameter(Mandatory)][hashtable]$Client, [Parameter(Mandatory)][byte[]]$Packet)
    $Client.Stream.Write($Packet, 0, $Packet.Length)
    $Client.LastSent = [DateTime]::UtcNow
}

function Receive-Mqtt {
    <# Return all complete packets that have arrived; never blocks. Throws when the connection is gone. #>
    param([Parameter(Mandatory)][hashtable]$Client)
    $socket = $Client.Tcp.Client
    if ($null -eq $socket) { throw 'MQTT connection closed' }
    if ($socket.Available -eq 0 -and $socket.Poll(0, [System.Net.Sockets.SelectMode]::SelectRead) -and $socket.Available -eq 0) {
        throw 'MQTT connection closed by the broker'
    }
    $chunk = [byte[]]::new(8192)
    while ($socket.Available -gt 0) {
        $n = $Client.Stream.Read($chunk, 0, $chunk.Length)
        if ($n -le 0) { break }
        $Client.Buffer.AddRange([ArraySegment[byte]]::new($chunk, 0, $n))
        $Client.LastReceived = [DateTime]::UtcNow
    }
    while ($packet = Read-MqttPacket -Buffer $Client.Buffer) { $packet }
}

function Update-MqttKeepAlive {
    param([Parameter(Mandatory)][hashtable]$Client)
    $now = [DateTime]::UtcNow
    if (($now - $Client.LastReceived).TotalSeconds -gt 90) { throw 'MQTT broker does not answer any more' }
    if (($now - $Client.LastSent).TotalSeconds -gt 25 -or ($now - $Client.LastReceived).TotalSeconds -gt 45) {
        if (($now - $Client.LastSent).TotalSeconds -gt 5) { Send-Mqtt $Client ([byte[]](0xC0, 0)) }
    }
}

function Disconnect-Mqtt {
    param([Parameter(Mandatory)][hashtable]$Client)
    try { Send-Mqtt $Client ([byte[]](0xE0, 0)) } catch { $null = $_ }
    $Client.Tcp.Dispose()
}

Export-ModuleMember -Function *-Mqtt*
