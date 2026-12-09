#Requires -Module Pester
BeforeAll {
    $script:root = Split-Path $PSScriptRoot -Parent
    $script:AppDir = $script:root
    $script:ErrLog = Join-Path ([System.IO.Path]::GetTempPath()) 'overlay-gemini-test.log'
    . (Join-Path $script:root 'src\Config.ps1')
    . (Join-Path $script:root 'src\GeminiData.ps1')

    $script:QuotaJson = @'
{"buckets":[
  {"modelId":"gemini-2.5-pro","remainingFraction":0.62,"resetTime":"2026-12-10T03:00:00Z","tokenType":"REQUESTS"},
  {"modelId":"gemini-2.5-pro","remainingFraction":0.55,"resetTime":"2026-12-10T03:00:00Z","tokenType":"INPUT_TOKENS"},
  {"modelId":"gemini-2.5-flash","remainingFraction":0.9,"resetTime":"2026-12-10T03:00:00Z"},
  {"modelId":"gemini-2.5-flash-lite","remainingFraction":0.05},
  {"modelId":"gemini-3-pro-preview","remainingFraction":0.5,"resetTime":"2026-12-10T05:00:00Z"}
]}
'@
}

Describe 'Gemini auth-state contract' {
    It 'initialises like the other adapters' {
        $script:GeminiAuthState | Should -Be 'init'
        Get-Variable -Name GeminiErrMsg -Scope Script -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        $script:GeminiUsage | Should -BeNullOrEmpty
    }
}

Describe 'ConvertFrom-GeminiQuotaResponse' {
    BeforeAll {
        $q = $script:QuotaJson | ConvertFrom-Json
        $ca = [pscustomobject]@{
            currentTier = [pscustomobject]@{ id = 'free-tier'; name = 'Gemini Code Assist for individuals' }
            paidTier    = [pscustomobject]@{ id = 'g1-pro-tier'; name = 'Gemini Code Assist in Google One AI Pro' }
        }
        $script:Parsed = ConvertFrom-GeminiQuotaResponse -Quota $q -CodeAssist $ca -Claims ([pscustomobject]@{ email = 'me@example.com' })
    }

    It 'reports USED percent for the tightest Pro model' {
        $script:Parsed.ProPct | Should -Be 50
        $script:Parsed.ProModel | Should -Be 'gemini-3-pro-preview'
        $script:Parsed.ProResetsAt | Should -Match '^2026-12-10T05:00:00'
    }

    It 'takes the tightest bucket when one model has several' {
        $row = @($script:Parsed.Models | Where-Object { $_.Model -eq 'gemini-2.5-pro' })[0]
        $row.UsedPct | Should -Be 45
    }

    It 'keeps Lite variants out of the Flash bar' {
        $script:Parsed.FlashPct | Should -Be 10
        $script:Parsed.FlashModel | Should -Be 'gemini-2.5-flash'
    }

    It 'prefers the paid tier name and shortens it for the badge' {
        $script:Parsed.PlanType | Should -Be 'Gemini Code Assist in Google One AI Pro'
        $script:Parsed.PlanShort | Should -Be 'Pro'
        $script:Parsed.Email | Should -Be 'me@example.com'
    }

    It 'keeps reset times in UTC when JSON parsing already produced a DateTime' {
        $utc = [DateTime]::SpecifyKind([DateTime]'2026-12-10T05:00:00', [DateTimeKind]::Utc)
        ConvertTo-GeminiIsoTime $utc | Should -Be '2026-12-10T05:00:00.0000000+00:00'
    }

    It 'returns empty bars, not zeros, when buckets are missing' {
        $p = ConvertFrom-GeminiQuotaResponse -Quota ([pscustomobject]@{})
        $p.ProPct | Should -BeNullOrEmpty
        $p.FlashPct | Should -BeNullOrEmpty
        @($p.Models).Count | Should -Be 0
    }
}

Describe 'Gemini credentials helpers' {
    It 'treats a token inside its last minute as expired' {
        $soon = [DateTimeOffset]::UtcNow.AddSeconds(30).ToUnixTimeMilliseconds()
        $later = [DateTimeOffset]::UtcNow.AddHours(1).ToUnixTimeMilliseconds()
        Test-GeminiTokenExpired ([pscustomobject]@{ expiry_date = $soon }) | Should -BeTrue
        Test-GeminiTokenExpired ([pscustomobject]@{ expiry_date = $later }) | Should -BeFalse
    }

    It 'reads the nested and legacy auth-type settings' {
        Get-GeminiSelectedAuthType ([pscustomobject]@{ security = [pscustomobject]@{ auth = [pscustomobject]@{ selectedType = 'oauth-personal' } } }) | Should -Be 'oauth-personal'
        Get-GeminiSelectedAuthType ([pscustomobject]@{ selectedAuthType = 'gemini-api-key' }) | Should -Be 'gemini-api-key'
        Test-GeminiAuthTypeSupported 'oauth-personal' | Should -BeTrue
        Test-GeminiAuthTypeSupported 'gemini-api-key' | Should -BeFalse
        Test-GeminiAuthTypeSupported 'vertex-ai' | Should -BeFalse
    }

    It 'decodes the email claim from an id_token' {
        $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"email":"q@example.com"}')).TrimEnd('=').Replace('+', '-').Replace('/', '_')
        (Get-GeminiJwtClaims ("h.$payload.s")).email | Should -Be 'q@example.com'
        Get-GeminiJwtClaims 'not-a-jwt' | Should -BeNullOrEmpty
    }

    It 'finds the OAuth client in Gemini CLI source text' {
        $text = "const OAUTH_CLIENT_ID = '123-abc.apps.googleusercontent.com';`nconst OAUTH_CLIENT_SECRET = 'shh-secret';"
        $c = Find-GeminiOAuthClientInText $text
        $c.ClientId | Should -Be '123-abc.apps.googleusercontent.com'
        $c.ClientSecret | Should -Be 'shh-secret'
        Find-GeminiOAuthClientInText 'nothing here' | Should -BeNullOrEmpty
    }
}

Describe 'Get-GeminiLiveUsage without a login' {
    It 'reports notoken when oauth_creds.json is missing' {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ('gemini-empty-' + [guid]::NewGuid())
        New-Item -ItemType Directory -Path $dir | Out-Null
        try {
            Get-GeminiLiveUsage -GeminiHome $dir | Should -BeNullOrEmpty
            $script:GeminiAuthState | Should -Be 'notoken'
        } finally { Remove-Item -LiteralPath $dir -Recurse -Force }
    }

    It 'says API-key mode has no plan quota instead of asking for a login' {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ('gemini-key-' + [guid]::NewGuid())
        New-Item -ItemType Directory -Path $dir | Out-Null
        try {
            '{"security":{"auth":{"selectedType":"gemini-api-key"}}}' | Set-Content -LiteralPath (Join-Path $dir 'settings.json')
            Get-GeminiLiveUsage -GeminiHome $dir | Should -BeNullOrEmpty
            $script:GeminiAuthState | Should -Be 'unavailable'
            $script:GeminiErrMsg | Should -Match 'API key'
        } finally { Remove-Item -LiteralPath $dir -Recurse -Force }
    }
}
