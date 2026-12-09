# ProviderLogin.ps1 - tray-spawned CLI login (claude / codex / grok / gemini)
#
# Resolve via Get-Command (grok also checks ~/.grok/bin/grok.exe). Never mutate PATH. Never write auth.json or tokens.
# Spawn a visible console; OAuth finishes in the CLI's browser/device prompt.
#
# Fallback: the overlay's own PATH can be stale (relaunched by the updater with
# a thin environment, or a CLI installed after startup), so a miss is retried
# against the user + machine PATH as stored in the registry. Read-only: the
# process PATH is left alone.

function Expand-RegistryPathEntry {
    param([string]$Entry)

    if ([string]::IsNullOrWhiteSpace($Entry)) { return $null }
    # %VAR% may exist only in the registry (e.g. %NVM_SYMLINK%) when the process
    # environment is thin, so resolve each name process -> user -> machine.
    $expanded = [regex]::Replace($Entry, '%([^%]+)%', {
        param($m)
        $name = $m.Groups[1].Value
        foreach ($scope in @('Process', 'User', 'Machine')) {
            try {
                $v = [Environment]::GetEnvironmentVariable($name, $scope)
                if ($v) { return $v }
            } catch { }
        }
        return $m.Value
    })
    return $expanded.Trim().Trim('"')
}

function Get-RegistryPathEntries {
    $out = [System.Collections.Generic.List[string]]::new()
    foreach ($scope in @('User', 'Machine')) {
        $raw = $null
        try { $raw = [Environment]::GetEnvironmentVariable('Path', $scope) } catch { $raw = $null }
        if (-not $raw) { continue }
        foreach ($entry in ($raw -split ';')) {
            $e = Expand-RegistryPathEntry $entry
            if ($e -and -not $out.Contains($e)) { [void]$out.Add($e) }
        }
    }
    return @($out)
}

function Find-CliOnRegistryPath {
    param([Parameter(Mandatory = $true)][string]$Name)

    foreach ($dir in @(Get-RegistryPathEntries)) {
        foreach ($ext in @('.exe', '.cmd', '.bat')) {
            try {
                $candidate = Join-Path $dir ($Name + $ext)
                if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
            } catch { }
        }
    }
    return $null
}

function Resolve-ProviderLoginCli {
    param([Parameter(Mandatory = $true)][string]$CliName)

    $cmd = Get-Command -Name $CliName -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd -and $CliName -match '^(?i)grok$') {
        $wellKnown = Join-Path $HOME '.grok\bin\grok.exe'
        if (Test-Path -LiteralPath $wellKnown) {
            return [pscustomobject]@{ Name = 'grok'; Path = $wellKnown; CommandType = 'Application' }
        }
    }
    if (-not $cmd) {
        $found = Find-CliOnRegistryPath -Name $CliName
        if ($found) {
            return [pscustomobject]@{ Name = $CliName; Path = $found; CommandType = 'Application' }
        }
        return $null
    }

    if ([string]$cmd.CommandType -eq 'Alias' -and $cmd.ResolvedCommand) {
        $cmd = $cmd.ResolvedCommand
    }

    $path = $null
    if ($cmd.PSObject.Properties['Source'] -and $cmd.Source) {
        $path = [string]$cmd.Source
    } elseif ($cmd.PSObject.Properties['Path'] -and $cmd.Path) {
        $path = [string]$cmd.Path
    }

    if (-not $path) { return $null }

    [pscustomobject]@{
        Name        = $CliName
        Path        = $path
        CommandType = [string]$cmd.CommandType
    }
}

function Get-ProviderLoginMenuCaption {
    param(
        [Parameter(Mandatory = $true)][string]$CliName,
        $Resolved
    )

    if ($Resolved) { return "Log in $CliName" }
    return "$CliName not installed"
}

function Get-ProviderLoginRefreshKinds {
    param([Parameter(Mandatory = $true)][string]$Provider)

    switch -Regex ($Provider) {
        '^(?i)claude$' { @('ClaudeUsage', 'ClaudeStats') }
        '^(?i)codex$'  { @('CodexStats') }
        '^(?i)grok$'   { @('GrokUsage') }
        '^(?i)gemini$' { @('GeminiUsage') }
        default        { @() }
    }
}

function Start-ProviderLoginProcess {
    param($Resolved)

    if (-not $Resolved -or -not $Resolved.Path) { return $null }

    # Visible console (do not hide the window). Click thread must not wait.
    # Gemini has no `login` verb: a bare `gemini` walks through Google sign-in.
    if ([string]$Resolved.Name -match '^(?i)gemini$') {
        return Start-Process -FilePath $Resolved.Path -PassThru
    }
    Start-Process -FilePath $Resolved.Path -ArgumentList 'login' -PassThru
}
