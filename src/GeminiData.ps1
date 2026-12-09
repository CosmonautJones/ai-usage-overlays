# GeminiData.ps1 - Gemini CLI quota adapter (Google login / Code Assist)
#
# Same auth contract as Codex/Grok: init | ok | stale | auth | notoken | unavailable + message.
# Reads ~/.gemini/oauth_creds.json written by `gemini` and asks Google's Code Assist
# backend (the one the CLI's own /stats uses) for the per-model quota buckets.
# Never writes the creds file, never logs or snapshots a token. A refreshed access
# token lives only in process memory (AppDomain data, shared by thread jobs).

$script:GeminiAuthState = 'init'
$script:GeminiErrMsg    = ''
$script:GeminiUsage     = $null

$script:GeminiCodeAssistBase = 'https://cloudcode-pa.googleapis.com/v1internal'

function Set-GeminiAuthState {
    param([string]$State, [string]$Message = '')

    $script:GeminiAuthState = $State
    $script:GeminiErrMsg    = $Message
}

function Write-GeminiLog {
    param([string]$Message)
    if (Get-Command Write-Log -ErrorAction SilentlyContinue) {
        Write-Log $Message
    }
}

function Get-GeminiNoteValue {
    param($Obj, [string]$Name)

    if ($null -eq $Obj -or -not $Name) { return $null }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Name)) { return $Obj[$Name] }
        return $null
    }
    if ($Obj.PSObject -and $Obj.PSObject.Properties[$Name]) {
        return $Obj.PSObject.Properties[$Name].Value
    }
    return $null
}

function Resolve-GeminiHome {
    param([string]$GeminiHome)

    if ($GeminiHome) { return $GeminiHome }
    foreach ($root in @($env:GEMINI_CLI_HOME, $env:USERPROFILE, $env:HOME)) {
        if ($root) {
            try { return (Join-Path $root '.gemini') } catch { }
        }
    }
    return (Join-Path $HOME '.gemini')
}

# 'oauth-personal' (Google login) is the only mode with a per-user quota to read.
# Older CLIs wrote selectedAuthType at the top level; newer ones nest it.
function Get-GeminiSelectedAuthType {
    param($Settings)

    if (-not $Settings) { return $null }
    $security = Get-GeminiNoteValue $Settings 'security'
    $auth = Get-GeminiNoteValue $security 'auth'
    $nested = Get-GeminiNoteValue $auth 'selectedType'
    if ($nested) { return [string]$nested }
    $legacy = Get-GeminiNoteValue $Settings 'selectedAuthType'
    if ($legacy) { return [string]$legacy }
    return $null
}

function Test-GeminiAuthTypeSupported {
    param([string]$AuthType)

    if ([string]::IsNullOrWhiteSpace($AuthType)) { return $true }
    return ($AuthType -match '^(?i)(oauth-personal|login-with-google|cloud-shell|compute-default-credentials)$')
}

function Get-GeminiJwtClaims {
    param([string]$Jwt)

    if ([string]::IsNullOrWhiteSpace($Jwt)) { return $null }
    $parts = $Jwt.Split('.')
    if ($parts.Count -lt 2) { return $null }
    $payload = $parts[1].Replace('-', '+').Replace('_', '/')
    switch ($payload.Length % 4) { 2 { $payload += '==' } 3 { $payload += '=' } }
    try {
        $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload))
        return ($json | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function ConvertFrom-GeminiEpochMs {
    param($Value)

    if ($null -eq $Value -or [string]$Value -eq '') { return $null }
    try {
        $n = [double]$Value
        # Seconds vs milliseconds: anything below 1e11 is a seconds timestamp.
        if ($n -lt 1e11) { $n = $n * 1000 }
        return [DateTimeOffset]::FromUnixTimeMilliseconds([long]$n)
    } catch {
        return $null
    }
}

function Test-GeminiTokenExpired {
    param($Creds, [datetimeoffset]$Now = [datetimeoffset]::UtcNow)

    $exp = ConvertFrom-GeminiEpochMs (Get-GeminiNoteValue $Creds 'expiry_date')
    if ($null -eq $exp) { return $false }
    # Treat the last minute as expired so a request does not die mid-flight.
    return ($exp -le $Now.AddSeconds(60))
}

# Locate the OAuth installed-app client baked into the user's Gemini CLI install.
# We read it from their copy instead of shipping it, so a CLI update that rotates
# the client keeps working.
function Get-GeminiCliPackageRoots {
    $roots = [System.Collections.Generic.List[string]]::new()
    $cmd = Get-Command -Name gemini -ErrorAction SilentlyContinue | Select-Object -First 1
    $src = $null
    if ($cmd) {
        if ($cmd.PSObject.Properties['Source'] -and $cmd.Source) { $src = [string]$cmd.Source }
        elseif ($cmd.PSObject.Properties['Path'] -and $cmd.Path) { $src = [string]$cmd.Path }
    } elseif (Get-Command Find-CliOnRegistryPath -ErrorAction SilentlyContinue) {
        # Stale process PATH (see ProviderLogin.ps1): ask the registry instead.
        $src = Find-CliOnRegistryPath -Name 'gemini'
    }
    if ($src) {
        try {
            $dir = Split-Path -Parent $src
            [void]$roots.Add((Join-Path $dir 'node_modules\@google\gemini-cli'))
            [void]$roots.Add((Join-Path (Split-Path -Parent $dir) 'lib\node_modules\@google\gemini-cli'))
        } catch { }
    }
    foreach ($base in @($env:APPDATA, $env:LOCALAPPDATA)) {
        if ($base) {
            [void]$roots.Add((Join-Path $base 'npm\node_modules\@google\gemini-cli'))
            [void]$roots.Add((Join-Path $base 'pnpm\global\5\node_modules\@google\gemini-cli'))
        }
    }
    if ($env:USERPROFILE) {
        [void]$roots.Add((Join-Path $env:USERPROFILE '.bun\install\global\node_modules\@google\gemini-cli'))
    }
    return @($roots | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Container) } | Select-Object -Unique)
}

function Find-GeminiOAuthClientInText {
    param([string]$Text)

    if ([string]::IsNullOrEmpty($Text)) { return $null }
    $id = [regex]::Match($Text, 'OAUTH_CLIENT_ID\s*=\s*[''"]([^''"]+\.apps\.googleusercontent\.com)[''"]')
    $secret = [regex]::Match($Text, 'OAUTH_CLIENT_SECRET\s*=\s*[''"]([^''"]+)[''"]')
    if ($id.Success -and $secret.Success) {
        return @{ ClientId = $id.Groups[1].Value; ClientSecret = $secret.Groups[1].Value }
    }
    return $null
}

function Get-GeminiOAuthClient {
    $cacheKey = 'AIUsageOverlay.GeminiOAuthClient'
    $cached = [AppDomain]::CurrentDomain.GetData($cacheKey)
    if ($cached -is [hashtable] -and $cached.ClientId) { return $cached }

    foreach ($root in Get-GeminiCliPackageRoots) {
        $candidates = @(
            (Join-Path $root 'node_modules\@google\gemini-cli-core\dist\src\code_assist\oauth2.js'),
            (Join-Path (Split-Path -Parent $root) 'gemini-cli-core\dist\src\code_assist\oauth2.js')
        )
        # Bundled releases inline everything into one or two large .js files.
        foreach ($bundleDir in @((Join-Path $root 'bundle'), (Join-Path $root 'dist'))) {
            if (Test-Path -LiteralPath $bundleDir -PathType Container) {
                $candidates += @(Get-ChildItem -LiteralPath $bundleDir -Filter '*.js' -File -ErrorAction SilentlyContinue |
                    Sort-Object Length -Descending | Select-Object -First 6 | ForEach-Object { $_.FullName })
            }
        }
        foreach ($file in $candidates) {
            if (-not $file -or -not (Test-Path -LiteralPath $file -PathType Leaf)) { continue }
            try {
                $client = Find-GeminiOAuthClientInText ([IO.File]::ReadAllText($file))
                if ($client) {
                    [AppDomain]::CurrentDomain.SetData($cacheKey, $client)
                    return $client
                }
            } catch { }
        }
    }
    return $null
}

function Get-GeminiAccessToken {
    param($Creds, [int]$TimeoutSec = 15)

    $access = [string](Get-GeminiNoteValue $Creds 'access_token')
    if ($access -and -not (Test-GeminiTokenExpired $Creds)) { return $access }

    $refresh = [string](Get-GeminiNoteValue $Creds 'refresh_token')
    if (-not $refresh) { return $null }

    # Reuse a token this process already refreshed for the same refresh_token.
    $cacheKey = 'AIUsageOverlay.GeminiAccess'
    $cached = [AppDomain]::CurrentDomain.GetData($cacheKey)
    $fingerprint = $refresh.GetHashCode()
    if ($cached -is [hashtable] -and $cached.Fingerprint -eq $fingerprint -and
        $cached.ExpiresAt -is [datetimeoffset] -and $cached.ExpiresAt -gt [datetimeoffset]::UtcNow.AddSeconds(60)) {
        return [string]$cached.AccessToken
    }

    $client = Get-GeminiOAuthClient
    if (-not $client) { throw 'GeminiClientMissing' }

    $resp = Invoke-RestMethod -Uri 'https://oauth2.googleapis.com/token' -Method POST -TimeoutSec $TimeoutSec `
        -ContentType 'application/x-www-form-urlencoded' -Body @{
            client_id     = $client.ClientId
            client_secret = $client.ClientSecret
            refresh_token = $refresh
            grant_type    = 'refresh_token'
        }
    if (-not $resp -or -not $resp.access_token) { return $null }
    $ttl = 3000
    if ($resp.expires_in) { try { $ttl = [int]$resp.expires_in } catch { } }
    [AppDomain]::CurrentDomain.SetData($cacheKey, @{
        Fingerprint = $fingerprint
        AccessToken = [string]$resp.access_token
        ExpiresAt   = [datetimeoffset]::UtcNow.AddSeconds($ttl)
    })
    return [string]$resp.access_token
}

function ConvertTo-GeminiIsoTime {
    param($Value)

    if ($null -eq $Value -or [string]$Value -eq '') { return $null }
    if ($Value -is [datetime]) {
        # pwsh 7's ConvertFrom-Json turns ISO strings into DateTime; a [string]
        # cast would drop the UTC marker and shift the reset by the local offset.
        $dt = $Value
        if ($dt.Kind -eq [DateTimeKind]::Unspecified) { $dt = [DateTime]::SpecifyKind($dt, [DateTimeKind]::Utc) }
        return ([DateTimeOffset]$dt.ToUniversalTime()).ToString('o')
    }
    if ($Value -is [DateTimeOffset]) { return $Value.ToUniversalTime().ToString('o') }
    try {
        return ([DateTimeOffset]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture)).ToString('o')
    } catch {
        $epoch = ConvertFrom-GeminiEpochMs $Value
        if ($epoch) { return $epoch.ToString('o') }
        return $null
    }
}

function Get-GeminiModelFamily {
    param([string]$ModelId)

    if ([string]::IsNullOrWhiteSpace($ModelId)) { return $null }
    $m = $ModelId.ToLowerInvariant()
    # Lite / image / embedding variants carry separate, larger pools; they
    # never decide whether you can keep working, so they do not drive a bar.
    if ($m -match 'lite|image|embed|tts|audio|live') { return $null }
    if ($m -match 'pro') { return 'pro' }
    if ($m -match 'flash') { return 'flash' }
    return $null
}

function Format-GeminiTierLabel {
    param([string]$TierId, [string]$TierName)

    if ($TierName) { return $TierName }
    switch -Regex ($TierId) {
        '^standard-tier$' { return 'Paid' }
        '^free-tier$'     { return 'Free' }
        '^legacy-tier$'   { return 'Legacy' }
    }
    if ($TierId) { return $TierId }
    return $null
}

# Header badge needs a word, not "Gemini Code Assist in Google One AI Pro".
function Get-GeminiPlanShort {
    param([string]$TierId, [string]$TierName)

    $probe = ('{0} {1}' -f $TierId, $TierName)
    if ($probe -match '(?i)ultra') { return 'Ultra' }
    if ($probe -match '(?i)ai pro|\bpro\b|pro-tier') { return 'Pro' }
    if ($probe -match '(?i)enterprise') { return 'Enterprise' }
    if ($probe -match '(?i)standard') { return 'Standard' }
    if ($probe -match '(?i)free|individual') { return 'Free' }
    if ($probe -match '(?i)legacy') { return 'Legacy' }
    return $null
}

# Pure parser so tests need no network: retrieveUserQuota body (+ optional
# loadCodeAssist body and id_token claims) to the HUD's flat shape.
# Percentages are USED (0-100), matching every other bar in the overlay.
function ConvertFrom-GeminiQuotaResponse {
    param($Quota, $CodeAssist = $null, $Claims = $null, [datetimeoffset]$Now = [datetimeoffset]::UtcNow)

    $models = [System.Collections.Generic.List[object]]::new()
    $byModel = @{}
    foreach ($b in @(Get-GeminiNoteValue $Quota 'buckets')) {
        if ($null -eq $b) { continue }
        $modelId = [string](Get-GeminiNoteValue $b 'modelId')
        if (-not $modelId) { continue }
        $rawFrac = Get-GeminiNoteValue $b 'remainingFraction'
        if ($null -eq $rawFrac -or [string]$rawFrac -eq '') { continue }
        try { $frac = [double]$rawFrac } catch { continue }
        $frac = [math]::Max(0.0, [math]::Min(1.0, $frac))
        $reset = ConvertTo-GeminiIsoTime (Get-GeminiNoteValue $b 'resetTime')
        # Several buckets can describe one model (token types); the tightest wins.
        if (-not $byModel.ContainsKey($modelId) -or $frac -lt $byModel[$modelId].Remaining) {
            $byModel[$modelId] = @{ Remaining = $frac; ResetsAt = $reset }
        }
    }

    $family = @{ pro = $null; flash = $null }
    foreach ($modelId in ($byModel.Keys | Sort-Object)) {
        $entry = $byModel[$modelId]
        $used = [math]::Round((1.0 - $entry.Remaining) * 100.0, 1)
        [void]$models.Add([ordered]@{ Model = $modelId; UsedPct = $used; ResetsAt = $entry.ResetsAt })
        $f = Get-GeminiModelFamily $modelId
        if ($f -and ($null -eq $family[$f] -or $used -gt $family[$f].UsedPct)) {
            $family[$f] = @{ UsedPct = $used; ResetsAt = $entry.ResetsAt; Model = $modelId }
        }
    }

    $tier = Get-GeminiNoteValue $CodeAssist 'paidTier'
    if (-not $tier) { $tier = Get-GeminiNoteValue $CodeAssist 'currentTier' }
    $tierId = [string](Get-GeminiNoteValue $tier 'id')
    $tierName = [string](Get-GeminiNoteValue $tier 'name')
    $plan = Format-GeminiTierLabel $tierId $tierName
    $planShort = Get-GeminiPlanShort $tierId $tierName

    $email = [string](Get-GeminiNoteValue $Claims 'email')

    return @{
        ProPct        = $(if ($family.pro)   { $family.pro.UsedPct }   else { $null })
        ProResetsAt   = $(if ($family.pro)   { $family.pro.ResetsAt }  else { $null })
        ProModel      = $(if ($family.pro)   { $family.pro.Model }     else { $null })
        FlashPct      = $(if ($family.flash) { $family.flash.UsedPct } else { $null })
        FlashResetsAt = $(if ($family.flash) { $family.flash.ResetsAt } else { $null })
        FlashModel    = $(if ($family.flash) { $family.flash.Model }   else { $null })
        Models        = @($models)
        PlanType      = $plan
        PlanShort     = $(if ($planShort) { $planShort } else { $plan })
        Email         = $(if ($email) { $email } else { $null })
        ObservedAt    = $Now.ToString('o')
    }
}

function Invoke-GeminiCodeAssist {
    param([string]$Method, [string]$Token, $Body, [int]$TimeoutSec = 15)

    $json = if ($null -eq $Body) { '{}' } else { $Body | ConvertTo-Json -Depth 6 -Compress }
    Invoke-RestMethod -Uri ('{0}:{1}' -f $script:GeminiCodeAssistBase, $Method) -Method POST `
        -Headers @{ Authorization = "Bearer $Token"; 'User-Agent' = 'ai-usage-overlay (GeminiCLI-compatible)' } `
        -ContentType 'application/json' -Body $json -TimeoutSec $TimeoutSec
}

function Get-GeminiLiveUsage {
    param(
        [int]$TimeoutSec = 15,
        [string]$GeminiHome
    )

    if ($TimeoutSec -le 0) { $TimeoutSec = 15 }
    $TimeoutSec = [math]::Min(120, [math]::Max(1, $TimeoutSec))

    $root = Resolve-GeminiHome -GeminiHome $GeminiHome
    $settingsPath = Join-Path $root 'settings.json'
    if (Test-Path -LiteralPath $settingsPath) {
        try {
            $settings = Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json
            $authType = Get-GeminiSelectedAuthType $settings
            if (-not (Test-GeminiAuthTypeSupported $authType)) {
                Set-GeminiAuthState 'unavailable' 'Gemini uses an API key here - no plan quota to read'
                return $null
            }
        } catch { }
    }

    $credsPath = Join-Path $root 'oauth_creds.json'
    if (-not (Test-Path -LiteralPath $credsPath)) {
        Set-GeminiAuthState 'notoken' 'run gemini and sign in with Google'
        return $null
    }

    try {
        $creds = Get-Content -LiteralPath $credsPath -Raw | ConvertFrom-Json
    } catch {
        Write-GeminiLog 'Get-GeminiLiveUsage: cannot read oauth_creds.json'
        Set-GeminiAuthState 'notoken' 'run gemini and sign in with Google'
        return $null
    }

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $token = Get-GeminiAccessToken -Creds $creds -TimeoutSec $TimeoutSec
    } catch {
        if ($_.Exception.Message -eq 'GeminiClientMissing') {
            Set-GeminiAuthState 'stale' 'Gemini token expired - run gemini once to refresh it'
        } else {
            Write-GeminiLog 'Get-GeminiLiveUsage: token refresh failed'
            Set-GeminiAuthState 'auth' 'Gemini login expired - run gemini to sign in'
        }
        return $null
    }
    if (-not $token) {
        Set-GeminiAuthState 'auth' 'Gemini login expired - run gemini to sign in'
        return $null
    }

    try {
        $project = $env:GOOGLE_CLOUD_PROJECT
        $codeAssist = $null
        try {
            $codeAssist = Invoke-GeminiCodeAssist -Method 'loadCodeAssist' -Token $token -TimeoutSec $TimeoutSec -Body @{
                cloudaicompanionProject = $(if ($project) { $project } else { $null })
                metadata = @{ ideType = 'IDE_UNSPECIFIED'; platform = 'PLATFORM_UNSPECIFIED'; pluginType = 'GEMINI' }
            }
        } catch {
            $code = $null
            if ($_.Exception.Response) { try { $code = [int]$_.Exception.Response.StatusCode } catch { } }
            if ($code -eq 401) { throw }
        }
        if (-not $project) {
            $p = Get-GeminiNoteValue $codeAssist 'cloudaicompanionProject'
            if ($p -is [string]) { $project = $p }
            elseif ($p) { $project = [string](Get-GeminiNoteValue $p 'id') }
        }

        $body = if ($project) { @{ project = $project } } else { @{} }
        $quota = Invoke-GeminiCodeAssist -Method 'retrieveUserQuota' -Token $token -Body $body -TimeoutSec $TimeoutSec
        $claims = Get-GeminiJwtClaims ([string](Get-GeminiNoteValue $creds 'id_token'))
        $parsed = ConvertFrom-GeminiQuotaResponse -Quota $quota -CodeAssist $codeAssist -Claims $claims
        if ($null -eq $parsed.ProPct -and $null -eq $parsed.FlashPct -and @($parsed.Models).Count -eq 0) {
            throw 'Unrecognized Gemini quota response'
        }
        Set-GeminiAuthState 'ok' ''
        $script:GeminiUsage = $parsed
        return $parsed
    } catch {
        $message = $_.Exception.Message
        $code = $null
        if ($_.Exception.Response) { try { $code = [int]$_.Exception.Response.StatusCode } catch { } }
        Write-GeminiLog "Get-GeminiLiveUsage: request failed (HTTP $code)"
        if ($code -eq 401 -or $message -match '\b401\b') {
            Set-GeminiAuthState 'auth' 'Gemini login expired - run gemini to sign in'
        } else {
            Set-GeminiAuthState 'stale' 'Gemini quota unavailable; retry later'
        }
        return $null
    }
}
