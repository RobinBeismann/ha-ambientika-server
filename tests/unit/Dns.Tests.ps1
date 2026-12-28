BeforeAll {
    Import-Module "$PSScriptRoot/../../ambientika_server/app/modules/AmbientikaDns.psm1" -Force
    function Query([string]$Name, [int]$Type = 1, [int]$Flags = 1) {
        $b = [System.Collections.Generic.List[byte]]::new()
        $b.AddRange([byte[]](0xAB, 0xCD, $Flags, 0, 0, 1, 0, 0, 0, 0, 0, 0))
        foreach ($l in $Name -split '\.') { $b.Add($l.Length); $b.AddRange([Text.Encoding]::ASCII.GetBytes($l)) }
        $b.AddRange([byte[]](0, ($Type -shr 8), ($Type -band 255), 0, 1))
        , $b.ToArray()
    }
    $script:p = @{ Name = 'app.ambientika.eu'; Address = '192.168.1.10' }
}
Describe 'DNS answers' {
    It 'redirects <_>' -ForEach 'app.ambientika.eu', 'APP.Ambientika.EU' {
        $q = Query $_
        $a = Get-DnsLocalAnswer -Query $q @p
        [Convert]::ToHexString($a[0..11]) | Should -Be 'ABCD81800001000100000000'
        [Convert]::ToHexString($a[12..($q.Length - 1)]) | Should -Be ([Convert]::ToHexString($q[12..($q.Length - 1)])) -Because 'the spelling of the question must be kept'
        [Convert]::ToHexString($a[$q.Length..($a.Length - 1)]) | Should -Be 'C00C000100010000003C0004C0A8010A'
    }
    It 'answers type <_> without an address' -ForEach 28, 65, 16 {
        $a = Get-DnsLocalAnswer -Query (Query 'app.ambientika.eu' $_) @p
        $a[7] | Should -Be 0; ($a[3] -band 15) | Should -Be 0
    }
    It 'forwards <_>' -ForEach 'ambientika.eu', 'www.app.ambientika.eu', 'app.ambientika.eu.local', 'example.org' {
        Get-DnsLocalAnswer -Query (Query $_) @p | Should -BeNullOrEmpty
    }
    It 'reports a failure as SERVFAIL' { (New-DnsFailure (Query 'example.org'))[3] -band 15 | Should -Be 2 }
    It 'ignores answers and damaged packets' {
        Read-DnsQuestion (Query 'a.b' 1 0x81) | Should -BeNullOrEmpty
        $q = Query 'app.ambientika.eu'
        foreach ($n in 0..($q.Length - 2)) { Read-DnsQuestion ([byte[]]@($q | Select-Object -First $n)) | Should -BeNullOrEmpty }
        $random = [Random]::new(2)
        foreach ($i in 1..300) { $b = [byte[]]::new($random.Next(0, 90)); $random.NextBytes($b); { Read-DnsQuestion $b } | Should -Not -Throw }
    }
}
Describe 'DNS settings' {
    It 'reads <text>' -ForEach @(@{ text = '192.168.1.1'; port = 53 }, @{ text = '10.0.0.1:5353'; port = 5353 }) { (ConvertTo-DnsEndpoint $text).Port | Should -Be $port }
    It 'refuses "<_>"' -ForEach '', 'router', '1.2.3', '300.1.1.1', '1.1.1.1:x' { { ConvertTo-DnsEndpoint $_ } | Should -Throw }
    It 'serves <ip>: <ok>' -ForEach @(
        @{ ip = '192.168.1.5'; ok = $true }, @{ ip = '10.1.1.1'; ok = $true }, @{ ip = '172.30.32.1'; ok = $true }, @{ ip = '127.0.0.1'; ok = $true }, @{ ip = 'fd00::1'; ok = $true }
        @{ ip = '172.32.0.1'; ok = $false }, @{ ip = '8.8.8.8'; ok = $false }, @{ ip = '2001:db8::1'; ok = $false }
    ) { Test-DnsClient $ip | Should -Be $ok }
}
