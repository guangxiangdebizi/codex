[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet(
        "install",
        "auto",
        "official",
        "proxy",
        "status",
        "tick",
        "watch",
        "run",
        "uninstall"
    )]
    [string]$Command = "status",

    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$CodexArgs,

    [string]$CodexHome = $(if ($env:CODEX_HOME) {
        $env:CODEX_HOME
    } else {
        Join-Path $env:USERPROFILE ".codex"
    }),

    [string]$StateRoot,
    [string]$OfficialProfile,
    [string]$ProxyProfile,
    [int]$PollSeconds = 10,
    [int]$ProbeSeconds = 60,
    [double]$LimitThreshold = 100,
    [long]$NowUnix = 0,
    [switch]$Json,
    [switch]$SkipScheduledTask,
    [switch]$SkipCommandWrappers,
    [switch]$DisableLiveProbe,
    [switch]$ForceProfileRefresh
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version 2.0

if (-not $StateRoot) {
    $StateRoot = Join-Path $CodexHome "switcher"
}

$script:StateFile = Join-Path $StateRoot "state.json"
$script:ProfilesRoot = Join-Path $StateRoot "profiles"
$script:BinRoot = Join-Path $StateRoot "bin"
$script:LogFile = Join-Path $StateRoot "switcher.log"
$script:OfficialProfileRoot = Join-Path $script:ProfilesRoot "official"
$script:ProxyProfileRoot = Join-Path $script:ProfilesRoot "proxy"
$script:ConfigPath = Join-Path $CodexHome "config.toml"
$script:AuthPath = Join-Path $CodexHome "auth.json"
$script:TaskName = "CodexProviderAutoSwitcher"

function Get-NowUnix {
    if ($NowUnix -gt 0) {
        return $NowUnix
    }

    return [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
}

function Ensure-Directory {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
}

function Write-Log {
    param([Parameter(Mandatory = $true)][string]$Message)

    Ensure-Directory $StateRoot
    $line = "{0:o} {1}" -f [DateTimeOffset]::Now, $Message
    Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8
}

function Write-TextAtomic {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Text
    )

    Ensure-Directory (Split-Path -Parent $Path)
    $tempPath = "{0}.{1}.tmp" -f $Path, [Guid]::NewGuid().ToString("N")
    [IO.File]::WriteAllText(
        $tempPath,
        $Text,
        [Text.UTF8Encoding]::new($false)
    )

    if (Test-Path -LiteralPath $Path) {
        $backupPath = "{0}.{1}.bak" -f $Path, [Guid]::NewGuid().ToString("N")
        try {
            [IO.File]::Replace($tempPath, $Path, $backupPath, $true)
        } finally {
            if (Test-Path -LiteralPath $backupPath) {
                Remove-Item -LiteralPath $backupPath -Force
            }
        }
    } else {
        [IO.File]::Move($tempPath, $Path)
    }
}

function Copy-FileAtomic {
    param(
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Destination
    )

    if (-not (Test-Path -LiteralPath $Source)) {
        throw "Missing source file: $Source"
    }

    $bytes = [IO.File]::ReadAllBytes($Source)
    Ensure-Directory (Split-Path -Parent $Destination)
    $tempPath = "{0}.{1}.tmp" -f $Destination, [Guid]::NewGuid().ToString("N")
    [IO.File]::WriteAllBytes($tempPath, $bytes)

    if (Test-Path -LiteralPath $Destination) {
        $backupPath = "{0}.{1}.bak" -f $Destination, [Guid]::NewGuid().ToString("N")
        try {
            [IO.File]::Replace($tempPath, $Destination, $backupPath, $true)
        } finally {
            if (Test-Path -LiteralPath $backupPath) {
                Remove-Item -LiteralPath $backupPath -Force
            }
        }
    } else {
        [IO.File]::Move($tempPath, $Destination)
    }
}

function New-DefaultState {
    return [ordered]@{
        version = 1
        mode = "auto"
        active_profile = $null
        last_switch_at = $null
        last_switch_reason = $null
        last_official_snapshot = $null
        exhausted_windows = @()
        pending_restart = $false
        last_probe_at = 0
        last_probe_error = $null
    }
}

function Read-State {
    $state = New-DefaultState
    if (-not (Test-Path -LiteralPath $script:StateFile)) {
        return $state
    }

    try {
        $loaded = Get-Content -Raw -LiteralPath $script:StateFile | ConvertFrom-Json
        foreach ($key in @(
            "version",
            "mode",
            "active_profile",
            "last_switch_at",
            "last_switch_reason",
            "last_official_snapshot",
            "exhausted_windows",
            "pending_restart",
            "last_probe_at",
            "last_probe_error"
        )) {
            $property = $loaded.PSObject.Properties[$key]
            if ($null -ne $property) {
                $state[$key] = $property.Value
            }
        }
    } catch {
        Write-Log "state_read_failed error=$($_.Exception.Message)"
    }

    return $state
}

function Write-State {
    param([Parameter(Mandatory = $true)]$State)

    $text = $State | ConvertTo-Json -Depth 12
    Write-TextAtomic -Path $script:StateFile -Text $text
}

function Invoke-WithSwitcherLock {
    param([Parameter(Mandatory = $true)][scriptblock]$Action)

    $identity = [Convert]::ToBase64String(
        [Text.Encoding]::UTF8.GetBytes($StateRoot.ToLowerInvariant())
    ).Replace("=", "").Replace("/", "_").Replace("+", "-")
    if ($identity.Length -gt 80) {
        $identity = $identity.Substring(0, 80)
    }

    $mutex = [Threading.Mutex]::new(
        $false,
        "Local\CodexProviderSwitcher-$identity"
    )
    $acquired = $false
    try {
        $acquired = $mutex.WaitOne([TimeSpan]::FromSeconds(30))
        if (-not $acquired) {
            throw "Timed out waiting for the Codex switcher lock."
        }
        & $Action
    } finally {
        if ($acquired) {
            $mutex.ReleaseMutex()
        }
        $mutex.Dispose()
    }
}

function Get-TopLevelTomlLine {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [string[]]$Lines,
        [Parameter(Mandatory = $true)][string]$Key
    )

    foreach ($line in $Lines) {
        if ($line -match "^\s*\[") {
            break
        }
        if ($line -match ("^\s*" + [Regex]::Escape($Key) + "\s*=")) {
            return $line
        }
    }
    return $null
}

function Get-TopLevelTomlValue {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Key
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        return $null
    }

    $line = Get-TopLevelTomlLine -Lines (Get-Content -LiteralPath $Path) -Key $Key
    if ($line -and $line -match '^\s*[^=]+\s*=\s*"([^"]+)"') {
        return $Matches[1]
    }
    return $null
}

function Get-DetectedProfile {
    if (-not (Test-Path -LiteralPath $script:ConfigPath)) {
        return $null
    }

    $provider = Get-TopLevelTomlValue -Path $script:ConfigPath -Key "model_provider"
    if ($provider -ceq "openai") {
        return "official"
    }
    if ($provider) {
        return "proxy"
    }

    if (Test-Path -LiteralPath $script:AuthPath) {
        try {
            $auth = Get-Content -Raw -LiteralPath $script:AuthPath | ConvertFrom-Json
            if ($auth.auth_mode -eq "chatgpt" -or $null -ne $auth.tokens) {
                return "official"
            }
            if ($null -ne $auth.OPENAI_API_KEY) {
                return "proxy"
            }
        } catch {
            return $null
        }
    }

    return $null
}

function Find-LatestOfficialConfig {
    $candidates = @()
    $candidates += Get-ChildItem -LiteralPath $CodexHome -File -Filter "config*.toml*" `
        -ErrorAction SilentlyContinue
    $backupPath = Join-Path $CodexHome "backups\official\config.toml"
    if (Test-Path -LiteralPath $backupPath) {
        $candidates += Get-Item -LiteralPath $backupPath
    }

    foreach ($candidate in @($candidates | Sort-Object LastWriteTimeUtc -Descending)) {
        if ((Get-TopLevelTomlValue -Path $candidate.FullName -Key "model_provider") -ceq "openai") {
            return $candidate.FullName
        }
    }

    return $null
}

function Find-LatestOfficialAuth {
    $candidates = @()
    $candidates += Get-ChildItem -LiteralPath $CodexHome -File -Filter "auth*.json*" `
        -ErrorAction SilentlyContinue
    $backupPath = Join-Path $CodexHome "backups\official\auth.json"
    if (Test-Path -LiteralPath $backupPath) {
        $candidates += Get-Item -LiteralPath $backupPath
    }

    foreach ($candidate in @($candidates | Sort-Object LastWriteTimeUtc -Descending)) {
        try {
            $auth = Get-Content -Raw -LiteralPath $candidate.FullName | ConvertFrom-Json
            if ($auth.auth_mode -eq "chatgpt" -or $null -ne $auth.tokens) {
                return $candidate.FullName
            }
        } catch {
            continue
        }
    }

    return $null
}

function New-OfficialConfig {
    param(
        [Parameter(Mandatory = $true)][string]$BaseConfig,
        [Parameter(Mandatory = $true)][string]$OfficialConfig
    )

    $baseLines = Get-Content -LiteralPath $BaseConfig
    $officialLines = Get-Content -LiteralPath $OfficialConfig
    $profileKeys = @(
        "model_provider",
        "model",
        "review_model",
        "model_catalog_json"
    )
    $replacementLines = @('model_provider = "openai"')

    foreach ($key in @("model", "review_model", "model_catalog_json")) {
        $line = Get-TopLevelTomlLine -Lines $officialLines -Key $key
        if ($line) {
            $replacementLines += $line
        }
    }

    $result = @()
    $inserted = $false
    foreach ($line in $baseLines) {
        if (-not $inserted -and $line -match "^\s*\[") {
            foreach ($replacement in $replacementLines) {
                $result += $replacement
            }
            $result += ""
            $inserted = $true
        }

        $isProfileKey = $false
        if (-not $inserted) {
            foreach ($key in $profileKeys) {
                if ($line -match ("^\s*" + [Regex]::Escape($key) + "\s*=")) {
                    $isProfileKey = $true
                    break
                }
            }
        }

        if (-not $isProfileKey) {
            $result += $line
        }
    }

    if (-not $inserted) {
        foreach ($replacement in $replacementLines) {
            $result += $replacement
        }
    }

    return ($result -join [Environment]::NewLine) + [Environment]::NewLine
}

function Assert-Profile {
    param(
        [Parameter(Mandatory = $true)][string]$ProfileName,
        [Parameter(Mandatory = $true)][string]$ProfileRoot
    )

    foreach ($name in @("config.toml", "auth.json")) {
        $path = Join-Path $ProfileRoot $name
        if (-not (Test-Path -LiteralPath $path)) {
            throw "$ProfileName profile is missing $path. Run install first."
        }
    }
}

function Save-CurrentProfile {
    param([Parameter(Mandatory = $true)][string]$ProfileName)

    $detected = Get-DetectedProfile
    if ($detected -ne $ProfileName) {
        return
    }

    $root = if ($ProfileName -eq "official") {
        $script:OfficialProfileRoot
    } else {
        $script:ProxyProfileRoot
    }

    if (Test-Path -LiteralPath $script:ConfigPath) {
        Copy-FileAtomic $script:ConfigPath (Join-Path $root "config.toml")
    }
    if (Test-Path -LiteralPath $script:AuthPath) {
        Copy-FileAtomic $script:AuthPath (Join-Path $root "auth.json")
    }
}

function Switch-Profile {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet("official", "proxy")]
        [string]$Target,
        [Parameter(Mandatory = $true)][string]$Reason,
        [Parameter(Mandatory = $true)]$State
    )

    $current = Get-DetectedProfile
    if ($current -eq $Target) {
        $State.active_profile = $Target
        return $false
    }

    if ($current -in @("official", "proxy")) {
        Save-CurrentProfile $current
    }

    $root = if ($Target -eq "official") {
        $script:OfficialProfileRoot
    } else {
        $script:ProxyProfileRoot
    }
    Assert-Profile -ProfileName $Target -ProfileRoot $root

    Copy-FileAtomic (Join-Path $root "config.toml") $script:ConfigPath
    Copy-FileAtomic (Join-Path $root "auth.json") $script:AuthPath
    $State.active_profile = $Target
    $State.last_switch_at = Get-NowUnix
    $State.last_switch_reason = $Reason
    $State.pending_restart = $true
    Write-Log "profile_switched target=$Target reason=$Reason"
    return $true
}

function Convert-EventTimeToUnix {
    param([string]$Timestamp)

    if (-not $Timestamp) {
        return 0
    }
    try {
        return [DateTimeOffset]::Parse($Timestamp).ToUnixTimeSeconds()
    } catch {
        return 0
    }
}

function Get-WindowSnapshot {
    param($Window)

    if ($null -eq $Window) {
        return $null
    }

    return [ordered]@{
        used_percent = [double]$Window.used_percent
        window_minutes = if ($null -ne $Window.window_minutes) {
            [long]$Window.window_minutes
        } else {
            $null
        }
        resets_at = if ($null -ne $Window.resets_at) {
            [long]$Window.resets_at
        } else {
            $null
        }
    }
}

function Get-WindowField {
    param(
        [Parameter(Mandatory = $true)]$Window,
        [Parameter(Mandatory = $true)][string]$Name
    )

    if ($Window -is [Collections.IDictionary]) {
        if ($Window.Contains($Name)) {
            return $Window[$Name]
        }
        return $null
    }

    $property = $Window.PSObject.Properties[$Name]
    if ($null -ne $property) {
        return $property.Value
    }

    return $null
}

function Get-WindowArray {
    param($Windows)

    if ($null -eq $Windows) {
        return @()
    }

    if ($Windows -is [Collections.IDictionary] -and $Windows.Contains("name")) {
        return @($Windows)
    }

    if ($Windows -is [Collections.IEnumerable] -and -not ($Windows -is [string])) {
        $items = @()
        foreach ($item in $Windows) {
            if ($null -eq $item) {
                continue
            }
            if ($item -is [Collections.DictionaryEntry]) {
                $items += ,$item.Value
            } else {
                $items += ,$item
            }
        }
        return $items
    }

    return @($Windows)
}

function Get-LatestOfficialSnapshot {
    $sessionsRoot = Join-Path $CodexHome "sessions"
    if (-not (Test-Path -LiteralPath $sessionsRoot)) {
        return $null
    }

    $files = Get-ChildItem -LiteralPath $sessionsRoot -Recurse -File -Filter "*.jsonl" `
        -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTimeUtc -Descending |
        Select-Object -First 30

    $best = $null
    foreach ($file in $files) {
        $lines = Get-Content -LiteralPath $file.FullName -Tail 400 -ErrorAction SilentlyContinue
        foreach ($line in $lines) {
            if ($line -notmatch '"rate_limits"') {
                continue
            }

            try {
                $event = $line | ConvertFrom-Json
            } catch {
                continue
            }

            $payload = $event.payload
            if ($null -eq $payload) {
                continue
            }
            $limits = $payload.rate_limits
            if ($null -eq $limits -or $limits.limit_id -ne "codex") {
                continue
            }
            if ($null -eq $limits.primary -and $null -eq $limits.secondary) {
                continue
            }

            $capturedAt = Convert-EventTimeToUnix $event.timestamp
            if ($null -ne $best -and $capturedAt -le $best.captured_at) {
                continue
            }

            $best = [ordered]@{
                captured_at = $capturedAt
                source_file = $file.FullName
                plan_type = $limits.plan_type
                primary = Get-WindowSnapshot $limits.primary
                secondary = Get-WindowSnapshot $limits.secondary
                rate_limit_reached_type = $limits.rate_limit_reached_type
            }
        }
    }

    return $best
}

function Get-CodexExecutablePath {
    if ($env:CODEX_SWITCHER_CODEX_EXE) {
        return $env:CODEX_SWITCHER_CODEX_EXE
    }

    $npmRoot = Join-Path $env:APPDATA "npm\node_modules\@openai\codex"
    if (Test-Path -LiteralPath $npmRoot) {
        $candidate = Get-ChildItem -LiteralPath $npmRoot -Recurse -File -Filter "codex.exe" `
            -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -match "\\vendor\\" } |
            Select-Object -First 1
        if ($candidate) {
            return $candidate.FullName
        }
    }

    return $null
}

function Get-LiveOfficialSnapshot {
    if ($DisableLiveProbe) {
        return $null
    }

    $helper = Join-Path $script:BinRoot "rate-limit-probe.mjs"
    if (-not (Test-Path -LiteralPath $helper)) {
        $helper = Join-Path (Split-Path -Parent $PSCommandPath) "rate-limit-probe.mjs"
    }
    if (-not (Test-Path -LiteralPath $helper)) {
        return $null
    }

    $node = Get-Command node.exe -ErrorAction SilentlyContinue
    $codexExe = Get-CodexExecutablePath
    if (-not $node -or -not $codexExe) {
        return $null
    }

    Assert-Profile -ProfileName "official" -ProfileRoot $script:OfficialProfileRoot
    try {
        $raw = & $node.Source `
            $helper `
            $codexExe `
            $script:OfficialProfileRoot `
            "15000" 2>$null
        if (-not $raw) {
            return $null
        }

        $probe = ($raw -join [Environment]::NewLine) | ConvertFrom-Json
        if (-not $probe.ok) {
            throw [string]$probe.error
        }

        $limits = $probe.result.rateLimits
        if ($null -eq $limits) {
            return $null
        }

        return [ordered]@{
            captured_at = Get-NowUnix
            source_file = "app-server:account/rateLimits/read"
            plan_type = $limits.planType
            primary = if ($null -ne $limits.primary) {
                [ordered]@{
                    used_percent = [double]$limits.primary.usedPercent
                    window_minutes = $limits.primary.windowDurationMins
                    resets_at = $limits.primary.resetsAt
                }
            } else {
                $null
            }
            secondary = if ($null -ne $limits.secondary) {
                [ordered]@{
                    used_percent = [double]$limits.secondary.usedPercent
                    window_minutes = $limits.secondary.windowDurationMins
                    resets_at = $limits.secondary.resetsAt
                }
            } else {
                $null
            }
            rate_limit_reached_type = $limits.rateLimitReachedType
        }
    } catch {
        throw "Official rate-limit probe failed: $($_.Exception.Message)"
    }
}

function Get-ExhaustedWindows {
    param([Parameter(Mandatory = $true)]$Snapshot)

    $windows = @()
    foreach ($name in @("primary", "secondary")) {
        $window = $Snapshot[$name]
        if ($null -ne $window -and $window.used_percent -ge $LimitThreshold) {
            $windows += ,([ordered]@{
                name = $name
                used_percent = $window.used_percent
                resets_at = $window.resets_at
                detected_at = $Snapshot.captured_at
            })
        }
    }

    if ($windows.Count -eq 0 -and $Snapshot.rate_limit_reached_type) {
        foreach ($name in @("primary", "secondary")) {
            $window = $Snapshot[$name]
            if ($null -ne $window) {
                $windows += ,([ordered]@{
                    name = $name
                    used_percent = $window.used_percent
                    resets_at = $window.resets_at
                    detected_at = $Snapshot.captured_at
                })
            }
        }
    }

    return $windows
}

function Merge-ExhaustedWindows {
    param(
        [Parameter(Mandatory = $true)]
        [AllowNull()]
        $Existing,
        [Parameter(Mandatory = $true)]$Incoming
    )

    $byName = [ordered]@{}
    foreach ($window in @(Get-WindowArray $Existing) + @(Get-WindowArray $Incoming)) {
        if ($null -eq $window) {
            continue
        }
        $name = [string](Get-WindowField $window "name")
        if (-not $name) {
            continue
        }

        if (-not $byName.Contains($name)) {
            $byName[$name] = $window
            continue
        }

        $current = $byName[$name]
        $windowDetectedAt = [long](Get-WindowField $window "detected_at")
        $currentDetectedAt = [long](Get-WindowField $current "detected_at")
        if ($windowDetectedAt -ge $currentDetectedAt) {
            $byName[$name] = $window
        }
    }

    return @($byName.GetEnumerator() | ForEach-Object { $_.Value })
}

function Remove-ResetWindows {
    param(
        [Parameter(Mandatory = $true)]
        [AllowNull()]
        $Windows,
        [Parameter(Mandatory = $true)][long]$CurrentUnix
    )

    return @(Get-WindowArray $Windows | Where-Object {
        $resetsAt = Get-WindowField $_ "resets_at"
        $null -eq $resetsAt -or [long]$resetsAt -gt $CurrentUnix
    })
}

function Invoke-TickInternal {
    $state = Read-State
    $detected = Get-DetectedProfile
    if ($detected) {
        $state.active_profile = $detected
    }

    if ($state.mode -eq "official") {
        [void](Switch-Profile -Target official -Reason "manual_official" -State $state)
        Write-State $state
        return $state
    }

    if ($state.mode -eq "proxy") {
        [void](Switch-Profile -Target proxy -Reason "manual_proxy" -State $state)
        Write-State $state
        return $state
    }

    $now = Get-NowUnix
    $snapshot = $null
    if (
        $state.active_profile -ne "official" -and
        -not $DisableLiveProbe -and
        ($now - [long]$state.last_probe_at) -ge [Math]::Max(15, $ProbeSeconds)
    ) {
        $state.last_probe_at = $now
        try {
            $snapshot = Get-LiveOfficialSnapshot
            $state.last_probe_error = $null
        } catch {
            $state.last_probe_error = $_.Exception.Message
            Write-Log "official_probe_failed error=$($state.last_probe_error)"
        }
    }
    if ($null -eq $snapshot) {
        $snapshot = Get-LatestOfficialSnapshot
    }
    if ($null -ne $snapshot) {
        $previousCapturedAt = 0
        if ($null -ne $state.last_official_snapshot) {
            $previousCapturedAt = [long]$state.last_official_snapshot.captured_at
        }

        if ([long]$snapshot.captured_at -ge $previousCapturedAt) {
            $state.last_official_snapshot = $snapshot
            $incoming = @(Get-ExhaustedWindows $snapshot)
            if ($incoming.Count -gt 0) {
                $state.exhausted_windows = Merge-ExhaustedWindows `
                    -Existing $state.exhausted_windows `
                    -Incoming $incoming
            } elseif (
                $state.active_profile -eq "official" -and
                [long]$snapshot.captured_at -gt [long]($state.last_switch_at -as [long])
            ) {
                $state.exhausted_windows = @()
            }
        }
    }

    $state.exhausted_windows = Remove-ResetWindows `
        -Windows $state.exhausted_windows `
        -CurrentUnix $now

    $exhaustedWindows = @(Get-WindowArray $state.exhausted_windows)
    if ($exhaustedWindows.Count -gt 0) {
        $names = @($exhaustedWindows | ForEach-Object {
            Get-WindowField $_ "name"
        }) -join ","
        [void](Switch-Profile `
            -Target proxy `
            -Reason "official_limit_exhausted:$names" `
            -State $state)
    } else {
        [void](Switch-Profile `
            -Target official `
            -Reason "official_quota_available_or_reset" `
            -State $state)
    }

    Write-State $state
    return $state
}

function Invoke-Tick {
    $result = $null
    Invoke-WithSwitcherLock {
        $result = Invoke-TickInternal
    }
    return $result
}

function Get-StatusObject {
    $state = Read-State
    $detected = Get-DetectedProfile
    $snapshot = Get-LatestOfficialSnapshot
    if (
        $null -ne $state.last_official_snapshot -and
        (
            $null -eq $snapshot -or
            [long]$state.last_official_snapshot.captured_at -gt [long]$snapshot.captured_at
        )
    ) {
        $snapshot = $state.last_official_snapshot
    }
    $now = Get-NowUnix
    $blockedUntil = $null
    $exhaustedWindows = @(Get-WindowArray $state.exhausted_windows)
    $resetValues = @($exhaustedWindows | ForEach-Object {
        $resetsAt = Get-WindowField $_ "resets_at"
        if ($null -ne $resetsAt) {
            [long]$resetsAt
        }
    })
    if ($resetValues.Count -gt 0) {
        $blockedUntil = ($resetValues | Measure-Object -Maximum).Maximum
    }

    return [ordered]@{
        mode = $state.mode
        active_profile = $state.active_profile
        detected_profile = $detected
        last_switch_at = $state.last_switch_at
        last_switch_reason = $state.last_switch_reason
        pending_restart = [bool]$state.pending_restart
        exhausted_windows = @($exhaustedWindows)
        official_blocked_until = $blockedUntil
        official_blocked = (
            $exhaustedWindows.Count -gt 0 -and
            ($null -eq $blockedUntil -or [long]$blockedUntil -gt $now)
        )
        latest_official_snapshot = $snapshot
        last_probe_at = $state.last_probe_at
        last_probe_error = $state.last_probe_error
        codex_home = $CodexHome
        state_root = $StateRoot
    }
}

function Write-HumanStatus {
    param([Parameter(Mandatory = $true)]$Status)

    Write-Host "Codex provider switcher"
    Write-Host "  mode:             $($Status.mode)"
    Write-Host "  active profile:   $($Status.active_profile)"
    Write-Host "  detected profile: $($Status.detected_profile)"
    Write-Host "  last reason:      $($Status.last_switch_reason)"
    Write-Host "  restart pending:  $($Status.pending_restart)"
    if ($Status.last_probe_error) {
        Write-Host "  probe error:      $($Status.last_probe_error)"
    }

    if ($null -ne $Status.latest_official_snapshot) {
        $snapshot = $Status.latest_official_snapshot
        foreach ($entry in @(
            @{ Label = "5-hour"; Window = $snapshot.primary },
            @{ Label = "weekly"; Window = $snapshot.secondary }
        )) {
            if ($null -eq $entry.Window) {
                continue
            }
            $remaining = [Math]::Max(0, 100 - [double]$entry.Window.used_percent)
            $resetText = "unknown"
            if ($null -ne $entry.Window.resets_at) {
                $resetText = [DateTimeOffset]::FromUnixTimeSeconds(
                    [long]$entry.Window.resets_at
                ).ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss zzz")
            }
            Write-Host (
                "  {0,-17}{1,6:N1}% left; reset {2}" -f
                ($entry.Label + ":"),
                $remaining,
                $resetText
            )
        }
    } else {
        Write-Host "  official quota:   no structured snapshot found"
    }
}

function Install-CommandWrappers {
    if ($SkipCommandWrappers) {
        return
    }

    $pathRoot = Join-Path $env:APPDATA "npm"
    if (-not (Test-Path -LiteralPath $pathRoot)) {
        return
    }

    $installedScript = Join-Path $script:BinRoot "codex-switcher.ps1"
    $escapedScript = $installedScript.Replace('"', '""')
    $switchCmd = @"
@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$escapedScript" %*
"@
    $autoCmd = @"
@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$escapedScript" run %*
"@

    Write-TextAtomic (Join-Path $pathRoot "codex-switch.cmd") $switchCmd
    Write-TextAtomic (Join-Path $pathRoot "codex-auto.cmd") $autoCmd
}

function Register-WatcherTask {
    if ($SkipScheduledTask) {
        return
    }

    $installedScript = Join-Path $script:BinRoot "codex-switcher.ps1"
    $taskCommand = 'powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" watch' -f $installedScript
    $previousErrorAction = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        & schtasks.exe /Create /TN $script:TaskName /SC ONLOGON /TR $taskCommand /F 2>$null | Out-Null
        $taskExitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousErrorAction
    }
    if ($taskExitCode -ne 0) {
        $startupRoot = Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs\Startup"
        Ensure-Directory $startupRoot
        $startupCommand = @"
@echo off
start "" /min powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "$installedScript" watch
"@
        Write-TextAtomic `
            (Join-Path $startupRoot "CodexProviderAutoSwitcher.cmd") `
            $startupCommand
        Write-Log "scheduled_task_unavailable using=startup_folder"
    }

    $watchCommand = 'powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" watch' -f $installedScript
    try {
        $created = Invoke-CimMethod `
            -ClassName Win32_Process `
            -MethodName Create `
            -Arguments @{ CommandLine = $watchCommand }
        if ([int]$created.ReturnValue -ne 0) {
            throw "Win32_Process.Create returned $($created.ReturnValue)"
        }
        Write-Log "watcher_spawned method=wmi pid=$($created.ProcessId)"
    } catch {
        Start-Process `
            -FilePath "powershell.exe" `
            -ArgumentList @(
                "-NoProfile",
                "-WindowStyle", "Hidden",
                "-ExecutionPolicy", "Bypass",
                "-File", $installedScript,
                "watch"
            ) `
            -WindowStyle Hidden
        Write-Log "watcher_spawned method=start_process"
    }
}

function Install-Switcher {
    Ensure-Directory $CodexHome
    Ensure-Directory $StateRoot
    Ensure-Directory $script:OfficialProfileRoot
    Ensure-Directory $script:ProxyProfileRoot
    Ensure-Directory $script:BinRoot

    $officialSourceRoot = $OfficialProfile
    $proxySourceRoot = if ($ProxyProfile) {
        $ProxyProfile
    } else {
        Join-Path $CodexHome "backups\proxy"
    }

    Assert-Profile -ProfileName "proxy source" -ProfileRoot $proxySourceRoot
    $officialConfigSource = if ($officialSourceRoot) {
        Join-Path $officialSourceRoot "config.toml"
    } else {
        Find-LatestOfficialConfig
    }
    $officialAuthSource = if ($officialSourceRoot) {
        Join-Path $officialSourceRoot "auth.json"
    } else {
        Find-LatestOfficialAuth
    }
    if (-not $officialConfigSource -or -not (Test-Path -LiteralPath $officialConfigSource)) {
        throw "Could not find an official ChatGPT config snapshot."
    }
    if (-not $officialAuthSource -or -not (Test-Path -LiteralPath $officialAuthSource)) {
        throw "Could not find an official ChatGPT auth snapshot."
    }

    $officialConfigTarget = Join-Path $script:OfficialProfileRoot "config.toml"
    $officialAuthTarget = Join-Path $script:OfficialProfileRoot "auth.json"
    $proxyConfigTarget = Join-Path $script:ProxyProfileRoot "config.toml"
    $proxyAuthTarget = Join-Path $script:ProxyProfileRoot "auth.json"

    if ($ForceProfileRefresh -or -not (Test-Path -LiteralPath $officialConfigTarget)) {
        $baseConfig = if (Test-Path -LiteralPath $script:ConfigPath) {
            $script:ConfigPath
        } else {
            Join-Path $proxySourceRoot "config.toml"
        }
        $officialText = New-OfficialConfig `
            -BaseConfig $baseConfig `
            -OfficialConfig $officialConfigSource
        Write-TextAtomic $officialConfigTarget $officialText
        Copy-FileAtomic $officialAuthSource $officialAuthTarget
    }

    if ($ForceProfileRefresh -or -not (Test-Path -LiteralPath $proxyConfigTarget)) {
        if ((Get-DetectedProfile) -eq "proxy") {
            Copy-FileAtomic $script:ConfigPath $proxyConfigTarget
            Copy-FileAtomic $script:AuthPath $proxyAuthTarget
        } else {
            Copy-FileAtomic (Join-Path $proxySourceRoot "config.toml") $proxyConfigTarget
            Copy-FileAtomic (Join-Path $proxySourceRoot "auth.json") $proxyAuthTarget
        }
    }

    Copy-FileAtomic $PSCommandPath (Join-Path $script:BinRoot "codex-switcher.ps1")
    $probeHelper = Join-Path (Split-Path -Parent $PSCommandPath) "rate-limit-probe.mjs"
    if (Test-Path -LiteralPath $probeHelper) {
        Copy-FileAtomic $probeHelper (Join-Path $script:BinRoot "rate-limit-probe.mjs")
    }
    Install-CommandWrappers

    $state = Read-State
    $state.mode = "auto"
    $state.active_profile = Get-DetectedProfile
    Write-State $state

    Register-WatcherTask
    [void](Invoke-Tick)

    Write-Host "Installed Codex provider switcher."
    Write-Host "Commands: codex-switch auto|official|proxy|status"
    Write-Host "Managed launcher: codex-auto [codex arguments]"
}

function Set-Mode {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet("auto", "official", "proxy")]
        [string]$Mode
    )

    Invoke-WithSwitcherLock {
        $state = Read-State
        $state.mode = $Mode
        $state.pending_restart = $false
        Write-State $state
    }
    $result = Invoke-Tick
    $status = Get-StatusObject
    Write-HumanStatus $status
    return $result
}

function Start-Watcher {
    Ensure-Directory $StateRoot
    $lockPath = Join-Path $StateRoot "watch.lock"
    $lockStream = $null
    try {
        $lockStream = [IO.File]::Open(
            $lockPath,
            [IO.FileMode]::OpenOrCreate,
            [IO.FileAccess]::ReadWrite,
            [IO.FileShare]::None
        )
    } catch {
        return
    }

    try {
        Write-Log "watcher_started poll_seconds=$PollSeconds"
        while ($true) {
            try {
                [void](Invoke-Tick)
            } catch {
                Write-Log "watcher_tick_failed error=$($_.Exception.Message)"
            }
            Start-Sleep -Seconds ([Math]::Max(2, $PollSeconds))
        }
    } finally {
        $lockStream.Dispose()
    }
}

function Get-CodexCommandPath {
    if ($env:CODEX_SWITCHER_CODEX_PATH) {
        return $env:CODEX_SWITCHER_CODEX_PATH
    }

    $commands = Get-Command codex.cmd -All -ErrorAction SilentlyContinue
    if ($commands) {
        return $commands[0].Source
    }

    $command = Get-Command codex -ErrorAction Stop
    return $command.Source
}

function Start-ManagedCodex {
    [void](Invoke-Tick)
    $codexPath = Get-CodexCommandPath
    $launchArgs = @($CodexArgs)
    $resumeAfterSwitch = $false
    $restartCount = 0

    while ($true) {
        $before = Get-StatusObject
        $effectiveArgs = if ($resumeAfterSwitch) {
            @("resume", "--last")
        } else {
            $launchArgs
        }

        $process = Start-Process `
            -FilePath $codexPath `
            -ArgumentList $effectiveArgs `
            -NoNewWindow `
            -PassThru

        $forcedRestart = $false
        while (-not $process.HasExited) {
            Start-Sleep -Seconds ([Math]::Max(2, $PollSeconds))
            [void](Invoke-Tick)
            $after = Get-StatusObject

            if (
                $before.active_profile -eq "official" -and
                $after.active_profile -eq "proxy" -and
                $after.last_switch_reason -like "official_limit_exhausted:*"
            ) {
                Write-Host "Official quota exhausted; resuming this session on proxy."
                Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
                $process.WaitForExit()
                $forcedRestart = $true
                $resumeAfterSwitch = $true
                $restartCount++
                break
            }

            if (
                $before.active_profile -eq "proxy" -and
                $after.active_profile -eq "official"
            ) {
                Write-Host "Official quota reset; resuming this session on the official provider."
                Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
                $process.WaitForExit()
                $forcedRestart = $true
                $resumeAfterSwitch = $true
                $restartCount++
                break
            }
        }

        if (-not $forcedRestart) {
            return $process.ExitCode
        }
        if ($restartCount -ge 3) {
            throw "Codex was restarted three times due to provider transitions."
        }
    }
}

function Uninstall-Switcher {
    if (-not $SkipScheduledTask) {
        & schtasks.exe /Delete /TN $script:TaskName /F 2>$null | Out-Null
    }

    foreach ($path in @(
        (Join-Path $env:APPDATA "npm\codex-switch.cmd"),
        (Join-Path $env:APPDATA "npm\codex-auto.cmd"),
        (Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs\Startup\CodexProviderAutoSwitcher.cmd")
    )) {
        if (Test-Path -LiteralPath $path) {
            Remove-Item -LiteralPath $path -Force
        }
    }

    Write-Host "Removed command wrappers and scheduled task."
    Write-Host "Profile backups remain in $StateRoot"
}

switch ($Command) {
    "install" {
        Install-Switcher
    }
    "auto" {
        [void](Set-Mode auto)
    }
    "official" {
        [void](Set-Mode official)
    }
    "proxy" {
        [void](Set-Mode proxy)
    }
    "status" {
        $status = Get-StatusObject
        if ($Json) {
            $status | ConvertTo-Json -Depth 12
        } else {
            Write-HumanStatus $status
        }
    }
    "tick" {
        $state = Invoke-Tick
        if ($Json) {
            $state | ConvertTo-Json -Depth 12
        }
    }
    "watch" {
        Start-Watcher
    }
    "run" {
        exit (Start-ManagedCodex)
    }
    "uninstall" {
        Uninstall-Switcher
    }
}
