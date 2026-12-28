<#
    Small DNS server for the redirect of the units: answers one name itself and
    passes everything else unchanged to another DNS server (UDP and TCP).
#>
Set-StrictMode -Version 3.0

$script:MaxPending = 256
$script:MaxClients = 64
$script:TimeoutSeconds = 5

function Read-DnsQuestion {
    <# Name and type of a query with exactly one question; nothing for anything else. #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Message)
    if ($Message.Length -lt 17 -or ($Message[2] -band 0x80) -or (($Message[4] -shl 8) -bor $Message[5]) -ne 1) { return }
    $labels = [System.Collections.Generic.List[string]]::new()
    $pos = 12
    while ($true) {
        if ($pos -ge $Message.Length) { return }
        $length = $Message[$pos]
        if ($length -eq 0) { $pos++; break }
        if ($length -gt 63 -or $pos + 1 + $length -gt $Message.Length) { return }
        $labels.Add([Text.Encoding]::ASCII.GetString($Message, $pos + 1, $length))
        $pos += 1 + $length
        if ($pos -gt 267) { return }
    }
    if ($pos + 4 -gt $Message.Length) { return }
    return @{
        Name = ($labels -join '.').ToLowerInvariant()
        Type = ($Message[$pos] -shl 8) -bor $Message[$pos + 1]
        Class = ($Message[$pos + 2] -shl 8) -bor $Message[$pos + 3]
        Opcode = ($Message[2] -shr 3) -band 0x0F
        End = $pos + 4
    }
}

function New-DnsResponse {
    <# Answer to a query: an IPv4 address, or an empty answer when Address is missing. #>
    param(
        [Parameter(Mandatory)][byte[]]$Query, [Parameter(Mandatory)][int]$QuestionEnd,
        [string]$Address, [int]$Ttl = 60, [int]$ResponseCode = 0
    )
    $out = [System.Collections.Generic.List[byte]]::new()
    $answers = if ($Address) { 1 } else { 0 }
    # Keep id, opcode and "recursion desired"; set "response" and "recursion available".
    $out.AddRange([byte[]]($Query[0], $Query[1], (0x80 -bor ($Query[2] -band 0x79)), (0x80 -bor $ResponseCode), 0, 1, 0, $answers, 0, 0, 0, 0))
    $out.AddRange([ArraySegment[byte]]::new($Query, 12, $QuestionEnd - 12))
    if ($Address) {
        $out.AddRange([byte[]](0xC0, 0x0C, 0, 1, 0, 1, (($Ttl -shr 24) -band 0xFF), (($Ttl -shr 16) -band 0xFF), (($Ttl -shr 8) -band 0xFF), ($Ttl -band 0xFF), 0, 4))
        $out.AddRange([ipaddress]::Parse($Address).GetAddressBytes())
    }
    return , $out.ToArray()
}

function Get-DnsLocalAnswer {
    <# Answer for the redirected name, or nothing when the query has to be forwarded. #>
    param([Parameter(Mandatory)][byte[]]$Query, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Address)
    $question = Read-DnsQuestion $Query
    if (-not $question -or $question.Opcode -ne 0 -or $question.Name -ne $Name.TrimEnd('.').ToLowerInvariant()) { return }
    # Only IPv4 exists here. An empty answer to AAAA keeps clients away from the real server.
    $ip = if ($question.Type -in 1, 255 -and $question.Class -in 1, 255) { $Address } else { '' }
    return , (New-DnsResponse -Query $Query -QuestionEnd $question.End -Address $ip)
}

function New-DnsFailure {
    param([Parameter(Mandatory)][byte[]]$Query)
    $question = Read-DnsQuestion $Query
    if ($question) { return , (New-DnsResponse -Query $Query -QuestionEnd $question.End -ResponseCode 2) }
}

function ConvertTo-DnsEndpoint {
    <# "192.168.1.1" or "192.168.1.1:5353" #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $endpoint = $null
    $address, $port = $Text.Trim() -split ':', 2
    if ($address -notmatch '^\d{1,3}(\.\d{1,3}){3}$' -or -not [System.Net.IPEndPoint]::TryParse("${address}:$(if ($port) { $port } else { 53 })", [ref]$endpoint)) {
        throw "'$Text' is not an IPv4 address"
    }
    return $endpoint
}

function Test-DnsClient {
    <# Only private addresses are served, so that a forwarded port never becomes an open resolver. #>
    param([Parameter(Mandatory)][ipaddress]$Address)
    if ($Address.IsIPv4MappedToIPv6) { $Address = $Address.MapToIPv4() }
    if ([ipaddress]::IsLoopback($Address)) { return $true }
    $b = $Address.GetAddressBytes()
    if ($b.Length -eq 16) { return $Address.IsIPv6LinkLocal -or ($b[0] -band 0xFE) -eq 0xFC }
    return $b[0] -eq 10 -or ($b[0] -eq 172 -and $b[1] -in 16..31) -or ($b[0] -eq 192 -and $b[1] -eq 168) -or
    ($b[0] -eq 169 -and $b[1] -eq 254) -or ($b[0] -eq 100 -and $b[1] -in 64..127)
}

function Start-DnsServer {
    <#
        Serve until StopWhen is true. One thread handles everything through
        Socket.Select, so a slow upstream server never blocks other queries.
        OnRedirect is called with the client address, OnTick about once per second.
    #>
    param(
        [Parameter(Mandatory)][int]$Port, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Address,
        [Parameter(Mandatory)][string]$Upstream, [scriptblock]$StopWhen = { $false },
        [scriptblock]$OnRedirect = {}, [scriptblock]$OnTick = {}, [scriptblock]$OnReady = {}
    )
    $target = ConvertTo-DnsEndpoint $Upstream
    $Address = (ConvertTo-DnsEndpoint $Address).Address.ToString()
    $any = [System.Net.IPEndPoint]::new([ipaddress]::Any, $Port)
    $inter = [System.Net.Sockets.AddressFamily]::InterNetwork
    $newUdp = { [System.Net.Sockets.Socket]::new($inter, [System.Net.Sockets.SocketType]::Dgram, [System.Net.Sockets.ProtocolType]::Udp) }
    $newTcp = { [System.Net.Sockets.Socket]::new($inter, [System.Net.Sockets.SocketType]::Stream, [System.Net.Sockets.ProtocolType]::Tcp) }
    $udp = & $newUdp
    $tcp = & $newTcp
    $pending = @{}      # upstream UDP socket -> query
    $sessions = [System.Collections.Generic.List[hashtable]]::new()
    $buffer = [byte[]]::new(65535)
    $nextTick = [DateTime]::MinValue
    $close = { param($s) $s.Client.Dispose(); if ($s.Server) { $s.Server.Dispose() }; $null = $sessions.Remove($s) }
    try {
        $udp.Bind($any)
        $udp.Blocking = $false
        $tcp.Bind($any)
        $tcp.Listen(16)
        & $OnReady
        while (-not (& $StopWhen)) {
            $now = [DateTime]::UtcNow
            if ($now -ge $nextTick) {
                $nextTick = $now.AddSeconds(1)
                & $OnTick
                foreach ($socket in @($pending.Keys)) {
                    if (($now - $pending[$socket].Time).TotalSeconds -lt $script:TimeoutSeconds) { continue }
                    $failure = New-DnsFailure $pending[$socket].Query
                    if ($failure) { try { $null = $udp.SendTo($failure, $pending[$socket].Client) } catch { $null = $_ } }
                    $pending.Remove($socket); $socket.Dispose()
                }
                foreach ($s in $sessions.ToArray()) { if (($now - $s.Time).TotalSeconds -gt 2 * $script:TimeoutSeconds) { & $close $s } }
            }

            $read = [System.Collections.ArrayList]::new()
            $null = $read.Add($udp)
            if ($sessions.Count -lt $script:MaxClients) { $null = $read.Add($tcp) }
            foreach ($socket in $pending.Keys) { $null = $read.Add($socket) }
            $connecting = $false
            foreach ($s in $sessions) {
                $null = $read.Add($s.Client)
                if ($s.Connect) { $connecting = $true } elseif ($s.Server) { $null = $read.Add($s.Server) }
            }
            [System.Net.Sockets.Socket]::Select($read, $null, $null, $(if ($connecting) { 10000 } else { 500000 }))

            foreach ($socket in $read) {
                if ($socket -eq $udp) {
                    # A few queries at once; the rest is still waiting in the next round.
                    for ($i = 0; $i -lt 32; $i++) {
                        $client = [System.Net.EndPoint][System.Net.IPEndPoint]::new([ipaddress]::Any, 0)
                        # The socket does not block; an error means that nothing is left.
                        try { $n = $udp.ReceiveFrom($buffer, [ref]$client) } catch { break }
                        if ($n -lt 12 -or -not (Test-DnsClient $client.Address)) { continue }
                        $query = [byte[]]::new($n); [Array]::Copy($buffer, $query, $n)
                        if ($query[2] -band 0x80) { continue }
                        try {
                            $answer = Get-DnsLocalAnswer -Query $query -Name $Name -Address $Address
                            if ($answer) {
                                $null = $udp.SendTo($answer, $client)
                                & $OnRedirect $client.Address.ToString()
                                continue
                            }
                            if ($pending.Count -ge $script:MaxPending) { continue }
                            # A new socket per query gives every query its own random source port.
                            $out = & $newUdp
                            $pending[$out] = @{ Query = $query; Client = $client; Time = $now }
                            $out.Connect($target)
                            $null = $out.Send($query)
                        }
                        catch { $null = $_ }
                    }
                }
                elseif ($socket -eq $tcp) {
                    $client = $tcp.Accept()
                    if (Test-DnsClient $client.RemoteEndPoint.Address) {
                        $client.SendTimeout = 2000
                        $sessions.Add(@{ Client = $client; Server = $null; Connect = $null; Buffer = [System.Collections.Generic.List[byte]]::new(); Queue = [System.Collections.Generic.List[byte]]::new(); Time = $now })
                    }
                    else { $client.Dispose() }
                }
                elseif ($pending.ContainsKey($socket)) {
                    $entry = $pending[$socket]
                    $done = $true
                    try {
                        $n = $socket.Receive($buffer)
                        if ($n -ge 12 -and $buffer[0] -eq $entry.Query[0] -and $buffer[1] -eq $entry.Query[1]) {
                            $null = $udp.SendTo($buffer, $n, [System.Net.Sockets.SocketFlags]::None, $entry.Client)
                        }
                        else { $done = $false }
                    }
                    catch {
                        $failure = New-DnsFailure $entry.Query
                        if ($failure) { try { $null = $udp.SendTo($failure, $entry.Client) } catch { $null = $_ } }
                    }
                    if ($done) { $pending.Remove($socket); $socket.Dispose() }
                }
                else {
                    $s = $null
                    foreach ($item in $sessions) { if ($item.Client -eq $socket -or $item.Server -eq $socket) { $s = $item; break } }
                    if (-not $s) { continue }
                    try {
                        $n = $socket.Receive($buffer)
                        if ($n -eq 0) { & $close $s; continue }
                        $s.Time = $now
                        if ($socket -eq $s.Server) { $null = $s.Client.Send($buffer, $n, [System.Net.Sockets.SocketFlags]::None); continue }
                        $s.Buffer.AddRange([ArraySegment[byte]]::new($buffer, 0, $n))
                        while ($s.Buffer.Count -ge 2) {
                            $length = ($s.Buffer[0] -shl 8) -bor $s.Buffer[1]
                            if ($length -lt 12) { throw 'malformed' }
                            if ($s.Buffer.Count -lt 2 + $length) { break }
                            $message = $s.Buffer.GetRange(0, 2 + $length).ToArray()
                            $s.Buffer.RemoveRange(0, 2 + $length)
                            $answer = Get-DnsLocalAnswer -Query ([byte[]]$message[2..($length + 1)]) -Name $Name -Address $Address
                            if ($answer) {
                                $null = $s.Client.Send([byte[]](@(($answer.Length -shr 8), ($answer.Length -band 0xFF)) + $answer))
                                & $OnRedirect $s.Client.RemoteEndPoint.Address.ToString()
                            }
                            elseif ($s.Server -and -not $s.Connect) { $null = $s.Server.Send($message) }
                            else {
                                $s.Queue.AddRange($message)
                                if (-not $s.Server) {
                                    $s.Server = & $newTcp
                                    $s.Server.SendTimeout = 2000
                                    $s.Connect = $s.Server.ConnectAsync($target)
                                }
                            }
                        }
                    }
                    catch { & $close $s }
                }
            }
            foreach ($s in $sessions.ToArray()) {
                if (-not $s.Connect -or -not $s.Connect.IsCompleted) { continue }
                try {
                    if (-not $s.Connect.IsCompletedSuccessfully) { throw 'upstream not reachable' }
                    $s.Connect = $null
                    $null = $s.Server.Send($s.Queue.ToArray())
                    $s.Queue.Clear()
                }
                catch { & $close $s }
            }
        }
    }
    finally {
        $udp.Dispose(); $tcp.Dispose()
        foreach ($socket in @($pending.Keys)) { $socket.Dispose() }
        foreach ($s in $sessions.ToArray()) { & $close $s }
    }
}

Export-ModuleMember -Function *-Dns*
