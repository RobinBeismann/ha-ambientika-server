BeforeAll {
    $root = Resolve-Path "$PSScriptRoot/../.."
    $app = "$root/ambientika_server"
    $config = Get-Content "$app/config.yaml" -Raw
    $version = [regex]::Match($config, '(?m)^version: "(.+)"').Groups[1].Value
}
Describe 'App files' {
    It 'has all required keys' { foreach ($k in 'name', 'version', 'slug', 'description', 'arch') { $config | Should -Match "(?m)^${k}:" } }
    It 'uses one version everywhere' {
        Get-Content "$app/Dockerfile" -Raw | Should -Match ([regex]::Escape("io.hass.version=`"$version`""))
        Get-Content "$app/app/modules/AmbientikaCore.psm1" -Raw | Should -Match ([regex]::Escape("`$script:Version = '$version'"))
        Get-Content "$app/CHANGELOG.md" -Raw | Should -Match ([regex]::Escape("## $version"))
    }
    It 'opens the ports of the units and of the DNS server' {
        foreach ($p in '11000/tcp: 11000', '53/udp: 53', '53/tcp: 53', '45000/udp: 45000', '45015/udp: 45015') { $config | Should -Match "(?m)^  $p`$" }
    }
    It 'is based on the official Pode image' { Get-Content "$app/Dockerfile" -Raw | Should -Match '(?m)^ARG PODE_IMAGE=badgerati/pode:' }
    It 'supports every architecture of Home Assistant, in the configuration and in the image' {
        [regex]::Match($config, '(?m)^arch:\n((  - .+\n)+)').Groups[1].Value | Should -Be "  - aarch64`n  - amd64`n"
        $dockerfile = Get-Content "$app/Dockerfile" -Raw
        foreach ($stage in 'amd64', 'arm64') { $dockerfile | Should -Match "(?m)^FROM .+ AS base-$stage$" }
        $dockerfile | Should -Match 'io\.hass\.arch="aarch64\|amd64"'
    }
    It 'has no Pode timer named like a property of a hashtable' {
        # Pode reads its timers with .Values, a timer of that name would hide all others.
        Get-Content "$app/app/server.ps1" -Raw | Should -Not -Match "-Name '(values|keys|count)'"
    }
    It 'keeps unit connections open longer than their 30 s interval' {
        (Import-PowerShellDataFile "$app/app/server.psd1").Server.Request.Timeout | Should -BeGreaterThan 90
    }
    It 'translates every option' {
        $names = [regex]::Matches(($config -split '(?m)^schema:')[1], '(?m)^  ([a-z_]+):') | ForEach-Object { $_.Groups[1].Value }
        $names.Count | Should -BeGreaterThan 8
        foreach ($lang in 'de', 'en') {
            $text = Get-Content "$app/translations/$lang.yaml" -Raw
            foreach ($n in $names) { $text | Should -Match "(?m)^  ${n}:" }
        }
    }
    It 'has valid PowerShell in <_>' -ForEach (Get-ChildItem "$PSScriptRoot/../../ambientika_server/app" -Recurse -Include *.ps1, *.psm1, *.psd1).FullName {
        $errors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile($_, [ref]$null, [ref]$errors)
        $errors.Count | Should -Be 0
    }
    It 'uses only relative addresses in the web page (ingress)' {
        Get-Content "$app/app/web/index.html" -Raw | Should -Not -Match "(fetch\(['""``]/|(src|href)=['""]/|https?://)"
    }
}
