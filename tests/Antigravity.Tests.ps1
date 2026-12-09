#Requires -Module Pester
BeforeAll {
    $script:root = Split-Path $PSScriptRoot -Parent
    $script:AppDir = $script:root
    $script:ErrLog = Join-Path ([System.IO.Path]::GetTempPath()) 'overlay-antigravity-test.log'
    . (Join-Path $script:root 'src\Config.ps1')
    . (Join-Path $script:root 'src\AntigravityData.ps1')

    $script:SummaryJson = @'
{"response":{"groups":[
  {"displayName":"Claude and GPT models","buckets":[
    {"bucketId":"cg-5h","displayName":"5 hour","window":"FIVE_HOUR","remainingFraction":0.8,"resetTime":"2026-12-09T05:00:00Z"},
    {"bucketId":"cg-weekly","displayName":"Weekly","window":"WEEKLY","remainingFraction":0.35,"resetTime":"2026-12-14T00:00:00Z"}]},
  {"displayName":"Gemini Models","buckets":[
    {"bucketId":"gemini-5h","displayName":"5 hour","remainingFraction":0.6,"resetTime":"2026-12-09T04:00:00Z"},
    {"bucketId":"gemini-weekly","displayName":"Weekly","remainingFraction":0.7,"resetTime":"2026-12-15T00:00:00Z"},
    {"bucketId":"gemini-flash-lite","displayName":"Flash Lite","remainingFraction":0.01}]}
]}}
'@
    $script:StatusJson = @'
{"userStatus":{"name":"T","email":"t@example.com",
  "planStatus":{"planInfo":{"planName":"Pro","monthlyPromptCredits":50000},"availablePromptCredits":42000},
  "cascadeModelConfigData":{"clientModelConfigs":[
    {"label":"Gemini 3 Pro","modelOrAlias":{"model":"MODEL_A"},"quotaInfo":{"remainingFraction":0.4,"resetTime":"2026-12-09T09:00:00Z"}},
    {"label":"Claude Sonnet 4.5","modelOrAlias":{"model":"MODEL_B"},"quotaInfo":{"remainingFraction":1,"resetTime":"2026-12-09T09:00:00Z"}},
    {"label":"GPT-OSS 120B","modelOrAlias":{"model":"MODEL_C"},"quotaInfo":{"resetTime":"2026-12-09T08:00:00Z"}}]}}}
'@
}

Describe 'Antigravity auth-state contract' {
    It 'initialises like the other adapters' {
        $script:AntigravityAuthState | Should -Be 'init'
        Get-Variable -Name AntigravityErrMsg -Scope Script -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
    }
}

Describe 'Antigravity process discovery' {
    It 'accepts an Antigravity language server and reads its flags' {
        $cl = 'C:\Users\t\AppData\Local\Programs\Antigravity\resources\app\extensions\antigravity\bin\language_server_windows_x64.exe --csrf_token 1a2b-3c --extension_server_port 52100 --app_data_dir antigravity'
        $c = ConvertTo-AntigravityCandidate -ProcessId 42 -CommandLine $cl
        $c.ProcessId | Should -Be 42
        $c.CsrfToken | Should -Be '1a2b-3c'
        $c.ExtensionPort | Should -Be 52100
        $c.IsHub | Should -BeFalse
    }

    It 'ignores other Codeium-based editors' {
        ConvertTo-AntigravityCandidate -ProcessId 1 -CommandLine 'C:\w\language_server_windows_x64.exe --csrf_token abc --app_data_dir windsurf' |
            Should -BeNullOrEmpty
    }

    It 'skips a process with no CSRF token' {
        ConvertTo-AntigravityCandidate -ProcessId 1 -CommandLine 'C:\x\language_server_windows_x64.exe --app_data_dir antigravity' |
            Should -BeNullOrEmpty
    }

    It 'reads the hub token file only when its pid matches' {
        $agHome = Join-Path ([IO.Path]::GetTempPath()) ('ag-home-' + [guid]::NewGuid())
        $daemon = Join-Path $agHome '.gemini\antigravity\daemon'
        New-Item -ItemType Directory -Path $daemon -Force | Out-Null
        try {
            '{"pid":77,"csrfToken":"hub-token-1"}' | Set-Content -LiteralPath (Join-Path $daemon 'hub_6000.json')
            $cl = 'C:\Users\t\.local\bin\agy.exe --hub --hub-port 6000'
            Resolve-AntigravityCsrfToken -ProcessId 77 -CommandLine $cl -HomeDir $agHome | Should -Be 'hub-token-1'
            Resolve-AntigravityCsrfToken -ProcessId 78 -CommandLine $cl -HomeDir $agHome | Should -BeNullOrEmpty
            (ConvertTo-AntigravityCandidate -ProcessId 77 -CommandLine $cl -HomeDir $agHome).IsHub | Should -BeTrue
        } finally { Remove-Item -LiteralPath $agHome -Recurse -Force }
    }
}

Describe 'ConvertFrom-AntigravityResponses' {
    It 'prefers summary groups, Gemini first, tightest pool per group' {
        $p = ConvertFrom-AntigravityResponses -UserStatus ($script:StatusJson | ConvertFrom-Json) -Summary ($script:SummaryJson | ConvertFrom-Json)
        $p.PrimaryLabel | Should -Be 'GEMINI'
        $p.PrimaryPct | Should -Be 40
        $p.PrimaryWindow | Should -Be '5-hour'
        $p.SecondaryLabel | Should -Be 'CLAUDE/GPT'
        $p.SecondaryPct | Should -Be 65
        $p.SecondaryWindow | Should -Be 'weekly'
        $p.SecondaryResetsAt | Should -Match '^2026-12-14T00:00:00'
    }

    It 'reads account, plan and prompt credits from GetUserStatus' {
        $p = ConvertFrom-AntigravityResponses -UserStatus ($script:StatusJson | ConvertFrom-Json) -Summary ($script:SummaryJson | ConvertFrom-Json)
        $p.Email | Should -Be 't@example.com'
        $p.PlanType | Should -Be 'Pro'
        $p.PromptCredits | Should -Match '42.000 / 50.000'
    }

    It 'falls back to per-model quotas when the summary RPC is missing' {
        $p = ConvertFrom-AntigravityResponses -UserStatus ($script:StatusJson | ConvertFrom-Json) -Summary $null
        $p.PrimaryLabel | Should -Be 'GEMINI'
        $p.PrimaryPct | Should -Be 60
        # GPT-OSS omitted remainingFraction with a real reset time: proto3 zero, so exhausted.
        $p.SecondaryLabel | Should -Be 'CLAUDE/GPT'
        $p.SecondaryPct | Should -Be 100
    }

    It 'treats an omitted fraction with no reset as a full pool' {
        Resolve-AntigravityRemainingFraction ([pscustomobject]@{}) | Should -Be 1
        Resolve-AntigravityRemainingFraction ([pscustomobject]@{ resetTime = '2026-12-09T08:00:00Z' }) | Should -Be 0
        Resolve-AntigravityRemainingFraction ([pscustomobject]@{ remainingFraction = 0.25 }) | Should -Be 0.25
        Resolve-AntigravityRemainingFraction $null | Should -BeNullOrEmpty
    }

    It 'returns no rows rather than inventing bars for an empty reply' {
        $p = ConvertFrom-AntigravityResponses -UserStatus ([pscustomobject]@{ userStatus = [pscustomobject]@{} }) -Summary $null
        @($p.Rows).Count | Should -Be 0
        $p.PrimaryPct | Should -BeNullOrEmpty
    }
}

Describe 'Resolve-AntigravityUsageState' {
    It 'keeps the last reading while the app is closed or briefly unreachable' {
        $prev = @{ PrimaryPct = 30 }
        Resolve-AntigravityUsageState -Previous $prev -Incoming $null -State 'idle' | Should -Be $prev
        Resolve-AntigravityUsageState -Previous $prev -Incoming $null -State 'stale' | Should -Be $prev
    }

    It 'takes a fresh reading and drops data on a hard failure' {
        $prev = @{ PrimaryPct = 30 }
        $new = @{ PrimaryPct = 31 }
        Resolve-AntigravityUsageState -Previous $prev -Incoming $new -State 'ok' | Should -Be $new
        Resolve-AntigravityUsageState -Previous $prev -Incoming $null -State 'auth' | Should -BeNullOrEmpty
    }
}

Describe 'Antigravity wiring' {
    BeforeAll {
        $script:Entry = Get-Content (Join-Path $script:root 'unified-overlay.ps1') -Raw -Encoding UTF8
        $script:Shell = Get-Content (Join-Path $script:root 'src\Shell.ps1') -Raw -Encoding UTF8
    }

    It 'polls Gemini and Antigravity as their own background jobs' {
        $script:Entry | Should -Match "Kind\s+= 'GeminiUsage'"
        $script:Entry | Should -Match "Kind\s+= 'AntigravityUsage'"
        $script:Entry | Should -Match 'Resolve-AntigravityUsageState'
    }

    It 'renders both tiles in the panel and the quake strip' {
        foreach ($n in 'geminiSection', 'geminiProBar', 'geminiFlashBar', 'antigravitySection', 'antigravityPrimaryBar', 'antigravitySecondaryBar', 'qGemini', 'qAntigravity') {
            $script:Shell | Should -Match ('x:Name="{0}"' -f $n)
        }
        $script:Shell | Should -Match 'Update-GeminiSection'
        $script:Shell | Should -Match 'Update-AntigravitySection'
    }
}
