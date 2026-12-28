<# Run the unit tests; used by the workflow inside the Pode image. #>
$ErrorActionPreference = 'Stop'
if (-not (Get-Module -ListAvailable Pester | Where-Object Version -GE '5.5')) {
    Install-Module Pester -MinimumVersion 5.5 -MaximumVersion 5.99 -Force -SkipPublisherCheck -Scope CurrentUser
}
$config = New-PesterConfiguration
$config.Run.Path = "$PSScriptRoot/unit"
$config.Run.Exit = $true
$config.Output.Verbosity = 'Detailed'
Invoke-Pester -Configuration $config
