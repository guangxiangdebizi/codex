$ErrorActionPreference = "Stop"
Set-StrictMode -Version 2.0

$switcher = Join-Path (Split-Path -Parent $PSScriptRoot) "codex-switcher.ps1"
$root = Join-Path $env:TEMP ("codex-switcher-test-" + [Guid]::NewGuid().ToString("N"))
$codexHome = Join-Path $root ".codex"
$stateRoot = Join-Path $codexHome "switcher"
$officialSource = Join-Path $root "official"
$proxySource = Join-Path $root "proxy"

function Assert-Equal {
    param(
        [Parameter(Mandatory = $true)]$Expected,
        [Parameter(Mandatory = $true)]$Actual,
        [Parameter(Mandatory = $true)][string]$Message
    )

    if ($Expected -ne $Actual) {
        throw "$Message. Expected '$Expected', got '$Actual'."
    }
}

function Write-Utf8NoBom {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Text
    )

    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null
    [IO.File]::WriteAllText($Path, $Text, [Text.UTF8Encoding]::new($false))
}

function Write-RateLimitSnapshot {
    param(
        [Parameter(Mandatory = $true)][long]$Timestamp,
        [Parameter(Mandatory = $true)][double]$PrimaryUsed,
        [Parameter(Mandatory = $true)][long]$PrimaryReset,
        [Parameter(Mandatory = $true)][double]$SecondaryUsed,
        [Parameter(Mandatory = $true)][long]$SecondaryReset
    )

    $path = Join-Path $codexHome "sessions\2026\01\01\rollout-test.jsonl"
    $payload = [ordered]@{
        timestamp = [DateTimeOffset]::FromUnixTimeSeconds($Timestamp).ToString("o")
        type = "event_msg"
        payload = [ordered]@{
            type = "token_count"
            info = $null
            rate_limits = [ordered]@{
                limit_id = "codex"
                primary = [ordered]@{
                    used_percent = $PrimaryUsed
                    window_minutes = 300
                    resets_at = $PrimaryReset
                }
                secondary = [ordered]@{
                    used_percent = $SecondaryUsed
                    window_minutes = 10080
                    resets_at = $SecondaryReset
                }
                plan_type = "plus"
                rate_limit_reached_type = $null
            }
        }
    }
    Write-Utf8NoBom $path (($payload | ConvertTo-Json -Compress -Depth 10) + "`n")
}

try {
    foreach ($dir in @($codexHome, $officialSource, $proxySource)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }

    Write-Utf8NoBom (Join-Path $officialSource "config.toml") @'
model_provider = "openai"
approval_policy = "on-request"
'@
    Write-Utf8NoBom (Join-Path $officialSource "auth.json") @'
{"auth_mode":"chatgpt","OPENAI_API_KEY":null,"tokens":{"access_token":"test"}}
'@
    Write-Utf8NoBom (Join-Path $proxySource "config.toml") @'
model_provider = "proxy"
model = "proxy-model"
[model_providers.proxy]
base_url = "https://proxy.invalid"
wire_api = "responses"
requires_openai_auth = true
'@
    Write-Utf8NoBom (Join-Path $proxySource "auth.json") @'
{"OPENAI_API_KEY":"test-proxy-key"}
'@
    Copy-Item (Join-Path $proxySource "config.toml") (Join-Path $codexHome "config.toml")
    Copy-Item (Join-Path $proxySource "auth.json") (Join-Path $codexHome "auth.json")

    & $switcher install `
        -CodexHome $codexHome `
        -StateRoot $stateRoot `
        -OfficialProfile $officialSource `
        -ProxyProfile $proxySource `
        -SkipScheduledTask `
        -SkipCommandWrappers `
        -DisableLiveProbe

    $provider = (
        Select-String -Path (Join-Path $codexHome "config.toml") `
            -Pattern '^model_provider\s*=\s*"([^"]+)"'
    ).Matches[0].Groups[1].Value
    Assert-Equal "openai" $provider "Install should prefer official when no limit is known"

    Write-RateLimitSnapshot `
        -Timestamp 1000 `
        -PrimaryUsed 100 `
        -PrimaryReset 2000 `
        -SecondaryUsed 50 `
        -SecondaryReset 5000
    & $switcher tick `
        -CodexHome $codexHome `
        -StateRoot $stateRoot `
        -NowUnix 1500 `
        -DisableLiveProbe

    $provider = (
        Select-String -Path (Join-Path $codexHome "config.toml") `
            -Pattern '^model_provider\s*=\s*"([^"]+)"'
    ).Matches[0].Groups[1].Value
    Assert-Equal "proxy" $provider "Exhausted 5-hour limit should select proxy"

    & $switcher tick `
        -CodexHome $codexHome `
        -StateRoot $stateRoot `
        -NowUnix 2001 `
        -DisableLiveProbe
    $provider = (
        Select-String -Path (Join-Path $codexHome "config.toml") `
            -Pattern '^model_provider\s*=\s*"([^"]+)"'
    ).Matches[0].Groups[1].Value
    Assert-Equal "openai" $provider "Expired exhausted window should restore official"

    Write-RateLimitSnapshot `
        -Timestamp 2200 `
        -PrimaryUsed 100 `
        -PrimaryReset 3000 `
        -SecondaryUsed 100 `
        -SecondaryReset 5000
    & $switcher tick `
        -CodexHome $codexHome `
        -StateRoot $stateRoot `
        -NowUnix 2500 `
        -DisableLiveProbe
    $provider = (
        Select-String -Path (Join-Path $codexHome "config.toml") `
            -Pattern '^model_provider\s*=\s*"([^"]+)"'
    ).Matches[0].Groups[1].Value
    Assert-Equal "proxy" $provider "Either exhausted window should select proxy"

    & $switcher tick `
        -CodexHome $codexHome `
        -StateRoot $stateRoot `
        -NowUnix 3001 `
        -DisableLiveProbe
    $provider = (
        Select-String -Path (Join-Path $codexHome "config.toml") `
            -Pattern '^model_provider\s*=\s*"([^"]+)"'
    ).Matches[0].Groups[1].Value
    Assert-Equal "proxy" $provider "Weekly exhaustion should survive the earlier 5-hour reset"

    & $switcher tick `
        -CodexHome $codexHome `
        -StateRoot $stateRoot `
        -NowUnix 5001 `
        -DisableLiveProbe
    $provider = (
        Select-String -Path (Join-Path $codexHome "config.toml") `
            -Pattern '^model_provider\s*=\s*"([^"]+)"'
    ).Matches[0].Groups[1].Value
    Assert-Equal "openai" $provider "Official should recover after every exhausted window resets"

    & $switcher proxy `
        -CodexHome $codexHome `
        -StateRoot $stateRoot `
        -NowUnix 6000 `
        -DisableLiveProbe | Out-Null
    $provider = (
        Select-String -Path (Join-Path $codexHome "config.toml") `
            -Pattern '^model_provider\s*=\s*"([^"]+)"'
    ).Matches[0].Groups[1].Value
    Assert-Equal "proxy" $provider "Manual proxy mode should override automatic recovery"

    & $switcher official `
        -CodexHome $codexHome `
        -StateRoot $stateRoot `
        -NowUnix 6000 `
        -DisableLiveProbe | Out-Null
    $provider = (
        Select-String -Path (Join-Path $codexHome "config.toml") `
            -Pattern '^model_provider\s*=\s*"([^"]+)"'
    ).Matches[0].Groups[1].Value
    Assert-Equal "openai" $provider "Manual official mode should force official"

    & $switcher auto `
        -CodexHome $codexHome `
        -StateRoot $stateRoot `
        -NowUnix 6000 `
        -DisableLiveProbe | Out-Null
    $state = Get-Content -Raw (Join-Path $stateRoot "state.json") | ConvertFrom-Json
    Assert-Equal "auto" $state.mode "Auto command should restore automatic mode"

    Write-Host "All Codex switcher tests passed."
} finally {
    if (Test-Path -LiteralPath $root) {
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
