function myf {
    # .SYNOPSIS
    # Lists personal functions and their descriptions.
    $profiles = @($PSCommandPath, $PROFILE.CurrentUserAllHosts, $PROFILE.CurrentUserCurrentHost)
    Get-ChildItem Function: | Where-Object { $_.ScriptBlock.File -in $profiles } |
        Select-Object Name, @{Name = "Description"; Expression = { (Get-Help $_.Name).Synopsis.Trim() }}
}

function mya {
    # .SYNOPSIS
    # Lists active personal aliases and their descriptions.
    $profiles = @($PSCommandPath, $PROFILE.CurrentUserAllHosts, $PROFILE.CurrentUserCurrentHost)
    $names = foreach ($file in $profiles) {
        if (Test-Path -LiteralPath $file) {
            foreach ($line in Get-Content -LiteralPath $file) {
                if ($line -match '^\s*(?:Set-Alias|New-Alias|sal|nal)\s+(?:-Name\s+)?["'']?([^\s"'';]+)') {
                    $Matches[1]
                }
            }
        }
    }
    Get-Alias | Where-Object { $_.Name -in $names } | Select-Object Name, @{Name = "Description"; Expression = {
            if ($_.Description) { $_.Description } else { $_.Definition }
        }}
}

function myip {
    # .SYNOPSIS
    # Shows local IPv4 addresses and the public IP reported by ipify.
    Write-Output "Local IPs:"
    Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -notlike "127.*" } |
        ForEach-Object { "  $($_.InterfaceAlias) $($_.IPAddress)" }
    try {
        $publicIp = Invoke-RestMethod -Uri "https://api.ipify.org" -TimeoutSec 5 -ErrorAction Stop
    } catch {
        $publicIp = "unavailable"
    }
    Write-Output "Public IP: $publicIp"
}

function mypath {
    # .SYNOPSIS
    # Lists PATH entries in search order.
    $env:Path -split ";"
}

function mygpg {
    # .SYNOPSIS
    # Shows the configured Git signing key and registered machines.
    $signingKey = git config --get user.signingkey
    if (-not $signingKey) { $signingKey = "not configured" }
    Write-Output "Git signing key: $signingKey"
    chezmoi execute-template 'Machine: {{ if .machineID }}{{ .machineID }}{{ else }}not configured{{ end }}
{{ range $name, $entry := .gpgSigning.machines }}{{ $name }} ({{ $entry.os }})  {{ $entry.fingerprint }}
{{ else }}No registered machines.
{{ end }}'
}

function myssh {
    # .SYNOPSIS
    # Lists SSH agent identities and fingerprints of local public keys.
    Write-Output "SSH agent:"
    ssh-add -l 2>$null
    if ($LASTEXITCODE -ne 0) { Write-Output "No identities available." }
    Write-Output "Public keys:"
    $files = Get-ChildItem -LiteralPath "$HOME/.ssh" -Filter "*.pub" -File -ErrorAction SilentlyContinue
    if (-not $files) { Write-Output "No public key files found." }
    foreach ($file in $files) {
        Write-Output "$($file.Name): $(ssh-keygen -lf $file.FullName)"
    }
}

function myenv {
    # .SYNOPSIS
    # Shows the chezmoi profile, operating system and enabled features.
    chezmoi execute-template 'Profile: {{ .setuptype }}
OS: {{ .osid }}
Features:{{ range $name, $enabled := .features }}{{ if $enabled }} {{ $name }}{{ end }}{{ end }}
'
}

function reload {
    # .SYNOPSIS
    # Reloads the current user's PowerShell profiles.
    $profiles = @($PSCommandPath, $PROFILE.CurrentUserAllHosts, $PROFILE.CurrentUserCurrentHost)
    foreach ($file in $PROFILE.CurrentUserAllHosts, $PROFILE.CurrentUserCurrentHost) {
        if (Test-Path -LiteralPath $file) { . $file }
    }

    # Keep profile commands available after this function returns.
    Get-ChildItem Function: | Where-Object { $_.ScriptBlock.File -in $profiles } |
        ForEach-Object { Set-Item "Function:global:$($_.Name)" $_.ScriptBlock }
    $names = (mya).Name
    Get-Alias -Scope Local | Where-Object { $_.Name -in $names } | ForEach-Object {
        Set-Alias -Scope Global -Name $_.Name -Value $_.Definition -Description $_.Description
    }
}
