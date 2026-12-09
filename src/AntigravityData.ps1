# AntigravityData.ps1 - Google Antigravity quota adapter
#
# Antigravity has no public quota API, and signing in with its own OAuth client
# from a third-party app risks the account, so this reads what the running app
# already knows: its local language server answers Connect-protocol JSON on a
# loopback port, guarded by a per-launch CSRF token. Older builds put the token
# on the language server's command line; 2.3x builds run a standalone hub
# (language_server.exe --subclient_type hub) and publish {pid, csrfToken,
# httpsPort, httpPort} only in ~/.gemini/antigravity/daemon/hub_<httpPort>.json.
#
# Same auth contract as the other adapters. 'idle' means Antigravity is not
# running: nothing is wrong, there is simply nobody to ask. The poll handler
# keeps the last reading on screen in that case.
# The CSRF token is never logged, persisted, or put in a snapshot.

$script:AntigravityAuthState = 'init'
$script:AntigravityErrMsg    = ''
$script:AntigravityUsage     = $null

$script:AntigravityProcessNames = @(
    'language_server.exe',
    'language_server_windows_x64.exe',
    'language_server_windows_arm.exe',
    'agy.exe'
)
$script:AntigravityRpcPrefix = '/exa.language_server_pb.LanguageServerService/'

function Set-AntigravityAuthState {
    param([string]$State, [string]$Message = '')

    $script:AntigravityAuthState = $State
    $script:AntigravityErrMsg    = $Message
}

function Write-AntigravityLog {
    param([string]$Message)
    if (Get-Command Write-Log -ErrorAction SilentlyContinue) {
        Write-Log $Message
    }
}

function Get-AntigravityNoteValue {
    param($Obj, [string[]]$Names)

    if ($null -eq $Obj) { return $null }
    foreach ($name in $Names) {
        if (-not $name) { continue }
        if ($Obj -is [System.Collections.IDictionary]) {
            if ($Obj.Contains($name) -and $null -ne $Obj[$name]) { return $Obj[$name] }
            continue
        }
        if ($Obj.PSObject -and $Obj.PSObject.Properties[$name] -and $null -ne $Obj.PSObject.Properties[$name].Value) {
            return $Obj.PSObject.Properties[$name].Value
        }
    }
    return $null
}

# ---------------------------------------------------------------------------
# Process discovery (pure parsers first, so tests need no live process)
# ---------------------------------------------------------------------------
function Test-AntigravityCommandLine {
    param([string]$CommandLine)

    if ([string]::IsNullOrWhiteSpace($CommandLine)) { return $false }
    if ($CommandLine -match '--app_data_dir[=\s]+"?[^\s"]*antigravity') { return $true }
    if ($CommandLine -match '(?i)antigravity') { return $true }
    if ($CommandLine -match '(?i)\bagy(\.exe)?\b' -and $CommandLine -match '(?i)--hub\b') { return $true }
    return $false
}

function Get-AntigravityCommandLineFlag {
    param([string]$CommandLine, [string]$Flag)

    if ([string]::IsNullOrWhiteSpace($CommandLine)) { return $null }
    $m = [regex]::Match($CommandLine, ('--{0}[=\s]+"?([A-Za-z0-9._-]+)"?' -f [regex]::Escape($Flag)))
    if ($m.Success) { return $m.Groups[1].Value }
    return $null
}

# Hub file for this pid. The file name carries the http port, which newer builds
# no longer pass on the command line, so match on the pid inside instead. The
# pid check also skips stale files left by earlier hubs.
function Find-AntigravityHubInfo {
    param([int]$ProcessId, [string]$HomeDir = $env:USERPROFILE)

    if (-not $HomeDir) { return $null }
    $dir = Join-Path $HomeDir '.gemini\antigravity\daemon'
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return $null }
    $files = @(Get-ChildItem -LiteralPath $dir -Filter 'hub_*.json' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending)
    foreach ($f in $files) {
        try {
            $data = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json
        } catch { continue }
        if ($null -eq $data.pid -or [int]$data.pid -ne $ProcessId) { continue }
        $t = [string]$data.csrfToken
        if ($t -notmatch '^[A-Za-z0-9-]+$') { continue }
        $https = 0; $http = 0
        try { if ($data.httpsPort) { $https = [int]$data.httpsPort } } catch { }
        try { if ($data.httpPort) { $http = [int]$data.httpPort } } catch { }
        return [pscustomobject]@{ CsrfToken = $t; HttpsPort = $https; HttpPort = $http }
    }
    return $null
}

function Resolve-AntigravityCsrfToken {
    param([int]$ProcessId, [string]$CommandLine, [string]$HomeDir = $env:USERPROFILE)

    $token = Get-AntigravityCommandLineFlag $CommandLine 'csrf_token'
    if ($token -and $token -match '^[A-Za-z0-9-]+$') { return $token }

    $hubPort = Get-AntigravityCommandLineFlag $CommandLine 'hub-port'
    if (-not $hubPort -or -not $HomeDir) {
        $info = Find-AntigravityHubInfo -ProcessId $ProcessId -HomeDir $HomeDir
        if ($info) { return $info.CsrfToken }
        return $null
    }
    $file = Join-Path $HomeDir (".gemini\antigravity\daemon\hub_{0}.json" -f $hubPort)
    if (-not (Test-Path -LiteralPath $file)) { return $null }
    try {
        $data = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
        # PID must match, or this is a stale file left by an earlier hub on the same port.
        if ([int]$data.pid -ne $ProcessId) { return $null }
        $t = [string]$data.csrfToken
        if ($t -match '^[A-Za-z0-9-]+$') { return $t }
    } catch { }
    return $null
}

function ConvertTo-AntigravityCandidate {
    param([int]$ProcessId, [string]$CommandLine, [string]$HomeDir = $env:USERPROFILE)

    if (-not (Test-AntigravityCommandLine $CommandLine)) { return $null }
    $csrf = Resolve-AntigravityCsrfToken -ProcessId $ProcessId -CommandLine $CommandLine -HomeDir $HomeDir
    if (-not $csrf) { return $null }
    $extPort = 0
    $p = Get-AntigravityCommandLineFlag $CommandLine 'extension_server_port'
    if (-not $p) { $p = Get-AntigravityCommandLineFlag $CommandLine 'hub-port' }
    if ($p) { try { $extPort = [int]$p } catch { } }
    $extCsrf = Get-AntigravityCommandLineFlag $CommandLine 'extension_server_csrf_token'
    $hub = Find-AntigravityHubInfo -ProcessId $ProcessId -HomeDir $HomeDir
    [pscustomobject]@{
        ProcessId     = $ProcessId
        CsrfToken     = $csrf
        ExtensionPort = $extPort
        ExtensionCsrf = $(if ($extCsrf) { $extCsrf } else { $csrf })
        IsHub         = ($CommandLine -match '(?i)(^|\s)--hub(\s|=|$)' -or $CommandLine -match '(?i)--subclient_type[=\s]+hub')
        HubHttpsPort  = $(if ($hub) { $hub.HttpsPort } else { 0 })
        HubHttpPort   = $(if ($hub) { $hub.HttpPort } else { 0 })
    }
}

function Get-AntigravityCandidates {
    $filter = ($script:AntigravityProcessNames | ForEach-Object { "Name='$_'" }) -join ' or '
    $procs = @()
    try {
        $procs = @(Get-CimInstance -ClassName Win32_Process -Filter $filter -ErrorAction Stop)
    } catch {
        return @()
    }
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($p in $procs) {
        $c = ConvertTo-AntigravityCandidate -ProcessId ([int]$p.ProcessId) -CommandLine ([string]$p.CommandLine)
        if ($c) { [void]$out.Add($c) }
    }
    return @($out)
}

function Get-AntigravityListeningPorts {
    param([int]$ProcessId)

    $ports = @()
    try {
        # agy.exe loopback sockets can report State 0 instead of Listen.
        $ports = @(Get-NetTCPConnection -OwningProcess $ProcessId -ErrorAction Stop |
            Where-Object { [string]$_.State -eq 'Listen' -or (($_.LocalAddress -eq '127.0.0.1' -or $_.LocalAddress -eq '::1') -and $_.RemotePort -eq 0) } |
            Select-Object -ExpandProperty LocalPort -Unique)
    } catch {
        $ports = @()
    }
    return @($ports | ForEach-Object { [int]$_ } | Sort-Object -Unique)
}

# ---------------------------------------------------------------------------
# Loopback RPC
# ---------------------------------------------------------------------------
function Enable-AntigravityLoopbackTls {
    # The language server uses a self-signed cert. PowerShell 7 skips the check per
    # request (-SkipCertificateCheck). Windows PowerShell 5.1 has only the global
    # callback, so install one that relaxes the check for loopback hosts and
    # defers to normal validation for everything else.
    if ($PSVersionTable.PSVersion.Major -ge 6) { return }
    if (-not ('AIUsageOverlay.LoopbackCertPolicy' -as [type])) {
        Add-Type -TypeDefinition @'
namespace AIUsageOverlay {
    public static class LoopbackCertPolicy {
        public static bool Validate(object sender, System.Security.Cryptography.X509Certificates.X509Certificate cert,
            System.Security.Cryptography.X509Certificates.X509Chain chain, System.Net.Security.SslPolicyErrors errors) {
            if (errors == System.Net.Security.SslPolicyErrors.None) { return true; }
            var req = sender as System.Net.HttpWebRequest;
            return req != null && req.RequestUri != null && req.RequestUri.IsLoopback;
        }
        public static void Install() {
            System.Net.ServicePointManager.ServerCertificateValidationCallback = Validate;
        }
    }
}
'@
    }
    [AIUsageOverlay.LoopbackCertPolicy]::Install()
}

function Invoke-AntigravityRpc {
    param(
        [int]$Port,
        [string]$Method,
        [string]$CsrfToken,
        [bool]$UseTls = $true,
        [int]$TimeoutSec = 4
    )

    $scheme = if ($UseTls) { 'https' } else { 'http' }
    $uri = '{0}://127.0.0.1:{1}{2}{3}' -f $scheme, $Port, $script:AntigravityRpcPrefix, $Method
    $body = @{ metadata = @{ ideName = 'antigravity'; extensionName = 'antigravity'; ideVersion = 'unknown'; locale = 'en' } } |
        ConvertTo-Json -Depth 4 -Compress
    $params = @{
        Uri         = $uri
        Method      = 'POST'
        Headers     = @{ 'X-Codeium-Csrf-Token' = $CsrfToken; 'Connect-Protocol-Version' = '1' }
        ContentType = 'application/json'
        Body        = $body
        TimeoutSec  = $TimeoutSec
        ErrorAction = 'Stop'
    }
    if ($UseTls -and $PSVersionTable.PSVersion.Major -ge 6) { $params['SkipCertificateCheck'] = $true }
    if ($PSVersionTable.PSVersion.Major -lt 6) { $params['UseBasicParsing'] = $true }
    return Invoke-RestMethod @params
}

# ---------------------------------------------------------------------------
# Parsing (pure)
# ---------------------------------------------------------------------------
# proto3 drops zero values from JSON: quotaInfo present with no remainingFraction
# and a real (non-epoch) reset time means the pool is empty, not full.
function Resolve-AntigravityRemainingFraction {
    param($QuotaInfo)

    if ($null -eq $QuotaInfo) { return $null }
    $remainingNode = Get-AntigravityNoteValue $QuotaInfo @('remaining')
    $raw = Get-AntigravityNoteValue $QuotaInfo @('remainingFraction', 'remaining_fraction')
    if ($null -eq $raw -and $remainingNode) {
        $raw = Get-AntigravityNoteValue $remainingNode @('remainingFraction', 'remaining_fraction')
    }
    if ($null -ne $raw -and [string]$raw -ne '') {
        try {
            $d = [double]$raw
            if ([double]::IsNaN($d) -or [double]::IsInfinity($d)) { return $null }
            return [math]::Max(0.0, [math]::Min(1.0, $d))
        } catch { return $null }
    }
    $rt = [string](Get-AntigravityNoteValue $QuotaInfo @('resetTime', 'reset_time'))
    if ([string]::IsNullOrWhiteSpace($rt)) { return 1.0 }
    $iso = ConvertTo-AntigravityIsoTime $rt
    if (-not $iso) { return $null }
    if (([DateTimeOffset]::Parse($iso)).ToUnixTimeSeconds() -le 0) { return 1.0 }
    return 0.0
}

function ConvertTo-AntigravityIsoTime {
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
    $s = [string]$Value
    if ($s -match '^\d+(\.\d+)?$') {
        try { return ([DateTimeOffset]::FromUnixTimeSeconds([long][double]$s)).ToString('o') } catch { return $null }
    }
    try {
        return ([DateTimeOffset]::Parse($s, [Globalization.CultureInfo]::InvariantCulture)).ToString('o')
    } catch {
        return $null
    }
}

function Test-AntigravityHiddenBucket {
    param([string]$Name)
    return ($Name -match '(?i)lite|autocomplete|image|tab\b|embed')
}

function Get-AntigravityGroupLabel {
    param([string]$Name)

    if ([string]::IsNullOrWhiteSpace($Name)) { return 'MODELS' }
    if ($Name -match '(?i)gemini') { return 'GEMINI' }
    if ($Name -match '(?i)claude|gpt|anthropic|openai') { return 'CLAUDE/GPT' }
    $t = $Name.Trim().ToUpperInvariant()
    if ($t.Length -gt 12) { $t = $t.Substring(0, 12) }
    return $t
}

function Get-AntigravityWindowLabel {
    param([string]$Window, [string]$Text)

    $probe = ('{0} {1}' -f $Window, $Text)
    if ($probe -match '(?i)week|7d|seven') { return 'weekly' }
    if ($probe -match '(?i)5h|five.?hour|5.?hour') { return '5-hour' }
    if ($probe -match '(?i)day|daily') { return 'daily' }
    return $null
}

# Collapse one family's candidates into the bar we show: the tightest pool,
# with its reset time. Unknown fractions never pose as exhausted.
function Select-AntigravityRepresentative {
    param([object[]]$Candidates)

    $best = $null
    foreach ($c in @($Candidates)) {
        if ($null -eq $c -or $null -eq $c.Remaining) { continue }
        if ($null -eq $best -or $c.Remaining -lt $best.Remaining) { $best = $c }
    }
    return $best
}

function ConvertFrom-AntigravityQuotaSummary {
    param($Summary)

    $resp = Get-AntigravityNoteValue $Summary @('response')
    if (-not $resp) { $resp = $Summary }
    $groups = @(Get-AntigravityNoteValue $resp @('groups'))
    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($g in $groups) {
        if ($null -eq $g) { continue }
        $gName = [string](Get-AntigravityNoteValue $g @('displayName', 'display_name'))
        $cands = [System.Collections.Generic.List[object]]::new()
        foreach ($b in @(Get-AntigravityNoteValue $g @('buckets'))) {
            if ($null -eq $b) { continue }
            $bName = [string](Get-AntigravityNoteValue $b @('displayName', 'display_name', 'bucketId', 'bucket_id'))
            if (Test-AntigravityHiddenBucket $bName) { continue }
            $remaining = Resolve-AntigravityRemainingFraction $b
            $resetRaw = Get-AntigravityNoteValue $b @('resetTime', 'reset_time')
            if ($null -eq $resetRaw) {
                $rn = Get-AntigravityNoteValue $b @('remaining')
                $resetRaw = Get-AntigravityNoteValue $rn @('resetTime', 'reset_time')
            }
            [void]$cands.Add([pscustomobject]@{
                Remaining = $remaining
                ResetsAt  = ConvertTo-AntigravityIsoTime $resetRaw
                Window    = Get-AntigravityWindowLabel ([string](Get-AntigravityNoteValue $b @('window'))) ($bName + ' ' + [string](Get-AntigravityNoteValue $b @('bucketId', 'bucket_id')))
                Name      = $bName
            })
        }
        $rep = Select-AntigravityRepresentative @($cands)
        if ($rep) {
            [void]$rows.Add([ordered]@{
                Label    = Get-AntigravityGroupLabel $gName
                Group    = $gName
                UsedPct  = [math]::Round((1.0 - $rep.Remaining) * 100.0, 1)
                ResetsAt = $rep.ResetsAt
                Window   = $rep.Window
                Source   = 'summary'
            })
        }
    }
    return @($rows)
}

function ConvertFrom-AntigravityModelConfigs {
    param($UserStatus)

    $us = Get-AntigravityNoteValue $UserStatus @('userStatus', 'user_status')
    if (-not $us) { $us = $UserStatus }
    $cfgData = Get-AntigravityNoteValue $us @('cascadeModelConfigData', 'cascade_model_config_data')
    $configs = @(Get-AntigravityNoteValue $cfgData @('clientModelConfigs', 'client_model_configs'))
    $families = [ordered]@{}
    foreach ($m in $configs) {
        if ($null -eq $m) { continue }
        $qi = Get-AntigravityNoteValue $m @('quotaInfo', 'quota_info')
        if ($null -eq $qi) { continue }
        $label = [string](Get-AntigravityNoteValue $m @('label'))
        $alias = Get-AntigravityNoteValue $m @('modelOrAlias', 'model_or_alias')
        $modelId = [string](Get-AntigravityNoteValue $alias @('model'))
        $name = ('{0} {1}' -f $label, $modelId)
        if (Test-AntigravityHiddenBucket $name) { continue }
        $family = Get-AntigravityGroupLabel $name
        if ($family -notin @('GEMINI', 'CLAUDE/GPT')) { $family = 'MODELS' }
        if (-not $families.Contains($family)) { $families[$family] = [System.Collections.Generic.List[object]]::new() }
        [void]$families[$family].Add([pscustomobject]@{
            Remaining = Resolve-AntigravityRemainingFraction $qi
            ResetsAt  = ConvertTo-AntigravityIsoTime (Get-AntigravityNoteValue $qi @('resetTime', 'reset_time'))
            Window    = $null
            Name      = $label
        })
    }
    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($family in @($families.Keys)) {
        $rep = Select-AntigravityRepresentative @($families[$family])
        if ($rep) {
            [void]$rows.Add([ordered]@{
                Label    = $family
                Group    = $family
                UsedPct  = [math]::Round((1.0 - $rep.Remaining) * 100.0, 1)
                ResetsAt = $rep.ResetsAt
                Window   = $null
                Source   = 'models'
            })
        }
    }
    return @($rows)
}

# Summary groups win over per-model configs. Gemini first, then Claude/GPT,
# then anything else, so the bar order is stable between polls.
function ConvertFrom-AntigravityResponses {
    param($UserStatus, $Summary, [datetimeoffset]$Now = [datetimeoffset]::UtcNow)

    $rows = @()
    if ($Summary) { $rows = @(ConvertFrom-AntigravityQuotaSummary $Summary) }
    if ($rows.Count -eq 0 -and $UserStatus) { $rows = @(ConvertFrom-AntigravityModelConfigs $UserStatus) }
    $order = @{ 'GEMINI' = 0; 'CLAUDE/GPT' = 1 }
    $rows = @($rows | Sort-Object @{ Expression = { if ($order.ContainsKey($_.Label)) { $order[$_.Label] } else { 9 } } }, @{ Expression = { $_.Label } })

    $us = Get-AntigravityNoteValue $UserStatus @('userStatus', 'user_status')
    $planStatus = Get-AntigravityNoteValue $us @('planStatus', 'plan_status')
    $planInfo = Get-AntigravityNoteValue $planStatus @('planInfo', 'plan_info')
    $plan = [string](Get-AntigravityNoteValue $planInfo @('planName', 'plan_name'))
    if (-not $plan) {
        $tier = Get-AntigravityNoteValue $us @('userTier', 'user_tier')
        $plan = [string](Get-AntigravityNoteValue $tier @('name'))
    }
    $email = [string](Get-AntigravityNoteValue $us @('email'))

    $credits = $null
    $available = Get-AntigravityNoteValue $planStatus @('availablePromptCredits', 'available_prompt_credits')
    $monthly = Get-AntigravityNoteValue $planInfo @('monthlyPromptCredits', 'monthly_prompt_credits')
    if ($null -ne $available -and $null -ne $monthly) {
        try {
            if ([double]$monthly -gt 0) { $credits = ('{0:N0} / {1:N0}' -f [double]$available, [double]$monthly) }
        } catch { }
    }

    $first  = if ($rows.Count -ge 1) { $rows[0] } else { $null }
    $second = if ($rows.Count -ge 2) { $rows[1] } else { $null }
    return @{
        Rows             = @($rows)
        PrimaryLabel     = $(if ($first)  { $first.Label }    else { $null })
        PrimaryPct       = $(if ($first)  { $first.UsedPct }  else { $null })
        PrimaryResetsAt  = $(if ($first)  { $first.ResetsAt } else { $null })
        PrimaryWindow    = $(if ($first)  { $first.Window }   else { $null })
        SecondaryLabel   = $(if ($second) { $second.Label }    else { $null })
        SecondaryPct     = $(if ($second) { $second.UsedPct }  else { $null })
        SecondaryResetsAt= $(if ($second) { $second.ResetsAt } else { $null })
        SecondaryWindow  = $(if ($second) { $second.Window }   else { $null })
        PlanType         = $(if ($plan)  { $plan }  else { $null })
        Email            = $(if ($email) { $email } else { $null })
        PromptCredits    = $credits
        ObservedAt       = $Now.ToString('o')
    }
}

# Poll merge: quota exists only while the app runs, so closing Antigravity (idle)
# or a transient miss (stale, e.g. the port is still coming up) keeps the last
# reading on screen. The tile labels it with its ObservedAt time.
function Resolve-AntigravityUsageState {
    param($Previous, $Incoming, [string]$State)

    if ($null -ne $Incoming) { return $Incoming }
    if ($State -in @('idle', 'stale')) { return $Previous }
    return $null
}

# ---------------------------------------------------------------------------
# Live fetch
# ---------------------------------------------------------------------------
function Get-AntigravityLiveUsage {
    param([int]$TimeoutSec = 15)

    if ($TimeoutSec -le 0) { $TimeoutSec = 15 }
    $perCall = [math]::Max(1, [math]::Min(5, $TimeoutSec))
    $deadline = (Get-Date).AddSeconds([math]::Min(120, [math]::Max(5, $TimeoutSec)))

    $candidates = @(Get-AntigravityCandidates)
    if ($candidates.Count -eq 0) {
        Set-AntigravityAuthState 'idle' 'Open Antigravity to read its quota'
        return $null
    }

    Enable-AntigravityLoopbackTls
    $reachedAny = $false
    $sawAuthError = $false
    foreach ($c in $candidates) {
        $ports = [System.Collections.Generic.List[int]]::new()
        foreach ($p in @(Get-AntigravityListeningPorts $c.ProcessId)) { [void]$ports.Add($p) }
        $attempts = [System.Collections.Generic.List[object]]::new()
        # Ports the hub published for itself come first: one known-good request
        # instead of probing every socket the process holds.
        if ($c.HubHttpsPort -gt 0) { [void]$attempts.Add(@{ Port = $c.HubHttpsPort; Tls = $true;  Csrf = $c.CsrfToken }) }
        if ($c.HubHttpPort -gt 0)  { [void]$attempts.Add(@{ Port = $c.HubHttpPort;  Tls = $false; Csrf = $c.CsrfToken }) }
        $tlsOrder = if ($c.IsHub) { @($false, $true) } else { @($true, $false) }
        foreach ($p in $ports) {
            if ($p -eq $c.HubHttpsPort -or $p -eq $c.HubHttpPort) { continue }
            foreach ($tls in $tlsOrder) { [void]$attempts.Add(@{ Port = $p; Tls = $tls; Csrf = $c.CsrfToken }) }
        }
        # Extension-server HTTP endpoint is the last resort (app/IDE only).
        if ($c.ExtensionPort -gt 0 -and -not $ports.Contains($c.ExtensionPort)) {
            [void]$attempts.Add(@{ Port = $c.ExtensionPort; Tls = $false; Csrf = $c.ExtensionCsrf })
        }

        foreach ($a in $attempts) {
            if ((Get-Date) -gt $deadline) { break }
            try {
                $status = Invoke-AntigravityRpc -Port $a.Port -Method 'GetUserStatus' -CsrfToken $a.Csrf -UseTls $a.Tls -TimeoutSec $perCall
            } catch {
                $code = $null
                if ($_.Exception.Response) { try { $code = [int]$_.Exception.Response.StatusCode } catch { } }
                if ($code -eq 401 -or $code -eq 403) { $sawAuthError = $true }
                continue
            }
            if (-not $status) { continue }
            $reachedAny = $true
            $summary = $null
            try {
                $summary = Invoke-AntigravityRpc -Port $a.Port -Method 'RetrieveUserQuotaSummary' -CsrfToken $a.Csrf -UseTls $a.Tls -TimeoutSec $perCall
            } catch { $summary = $null }

            $parsed = ConvertFrom-AntigravityResponses -UserStatus $status -Summary $summary
            if (@($parsed.Rows).Count -eq 0) { continue }
            Set-AntigravityAuthState 'ok' ''
            $script:AntigravityUsage = $parsed
            return $parsed
        }
    }

    if ($reachedAny) {
        # Answered but carried no quota rows: usually signed out, possibly a schema
        # change. Amber, not red, since we cannot tell which.
        Set-AntigravityAuthState 'stale' 'Antigravity sent no quota - is the app signed in?'
    } elseif ($sawAuthError) {
        Set-AntigravityAuthState 'stale' 'Antigravity refused the quota request; restart the app'
    } else {
        Write-AntigravityLog 'Get-AntigravityLiveUsage: no language server port answered'
        Set-AntigravityAuthState 'stale' 'Antigravity quota unavailable; retry later'
    }
    return $null
}
