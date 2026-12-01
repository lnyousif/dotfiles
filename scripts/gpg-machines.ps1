$ErrorActionPreference = "Stop"

$Repo = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$Registry = Join-Path $Repo "home/.chezmoidata/gpg-signing.json"
$Bundles = Join-Path $Repo "home/.chezmoitemplates/gpg-keys"

function Stop-WithError([string] $Message) {
    throw $Message
}

function Assert-Tools {
    foreach ($tool in @("gpg", "gpgconf", "chezmoi")) {
        if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
            Stop-WithError "Required command is not installed: $tool"
        }
    }
}

function Invoke-Native {
    param(
        [Parameter(Mandatory)] [string] $File,
        [Parameter(Mandatory)] [string[]] $Arguments,
        [byte[]] $InputData
    )

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $File
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $null -ne $InputData
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    foreach ($argument in $Arguments) {
        $psi.ArgumentList.Add($argument)
    }

    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $psi
    [void]$process.Start()
    if ($null -ne $InputData) {
        $process.StandardInput.BaseStream.Write($InputData, 0, $InputData.Length)
        $process.StandardInput.BaseStream.Close()
    }
    $outputText = $process.StandardOutput.ReadToEnd()
    $process.WaitForExit()
    if ($process.ExitCode -ne 0) {
        $errorText = $process.StandardError.ReadToEnd()
        if ($errorText) { $errorText = ": $errorText" }
        Stop-WithError "Command failed ($File)$errorText"
    }
    return ,([System.Text.Encoding]::UTF8.GetBytes($outputText))
}

function Invoke-Gpg {
    param(
        [Parameter(Mandatory=$true)] [string] $Home,
        [Parameter(Mandatory)] [string[]] $Arguments,
        [byte[]] $InputData
    )
    $all = @("--homedir", $Home, "--batch") + $Arguments
    return Invoke-Native "gpg" $all $InputData
}

function Invoke-ChezmoiEncrypt([byte[]] $InputData) {
    $output = Invoke-Native "chezmoi" @("--source", $Repo, "encrypt") $InputData
    $text = [System.Text.Encoding]::UTF8.GetString($output)
    if (-not ($text.StartsWith("age-encryption.org/v1") -or $text.StartsWith("-----BEGIN AGE ENCRYPTED FILE-----"))) {
        Stop-WithError "Expected age encryption; check your chezmoi configuration"
    }
    return ,$output
}

function Invoke-ChezmoiDecrypt([string] $Path) {
    return Invoke-Native "chezmoi" @("--source", $Repo, "decrypt", $Path)
}

function New-Keyring {
    $directory = Join-Path ([System.IO.Path]::GetTempPath()) ("chezmoi-gpg-" + [guid]::NewGuid().ToString("N"))
    [void][System.IO.Directory]::CreateDirectory($directory)
    return $directory
}

function Remove-Keyring([string] $Directory) {
    & gpgconf --homedir $Directory --kill all *> $null
    if (Test-Path $Directory) { Remove-Item -Recurse -Force $Directory }
}

function Get-Registry {
    return Get-Content -Raw $Registry | ConvertFrom-Json
}

function Save-Registry($State) {
    $temporary = Join-Path (Split-Path $Registry) ("." + (Split-Path $Registry -Leaf) + "." + [guid]::NewGuid().ToString("N"))
    $State | ConvertTo-Json -Depth 5 | Set-Content -NoNewline -Encoding UTF8 $temporary
    Move-Item -Force $temporary $Registry
}

function Check-Machine([string] $Machine) {
    if ($Machine -notmatch '^[a-z0-9][a-z0-9-]{0,62}$') {
        Stop-WithError "Machine IDs must contain 1-63 lowercase letters, digits, or hyphens"
    }
    if ($Machine -in @("primary", "public", "revocation")) {
        Stop-WithError "Machine ID is reserved: $Machine"
    }
}

function Get-Fingerprints([string] $Home, [bool] $Secret) {
    $arguments = @("--with-colons", "--with-fingerprint")
    if ($Secret) { $arguments += "--list-secret-keys" } else { $arguments += "--list-keys" }
    $text = [System.Text.Encoding]::UTF8.GetString((Invoke-Gpg $Home $arguments))
    $items = @()
    $current = $null
    foreach ($line in $text -split "`n") {
        $cols = $line.TrimEnd("`r") -split ":"
        if ($cols[0] -in @("pub", "sub", "sec", "ssb")) {
            $available = ($cols.Count -gt 14 -and $cols[14] -eq "+")
            $current = [pscustomobject]@{
                Type = $cols[0]
                Available = $available
                Capabilities = $cols[11]
                Fingerprint = ""
            }
            $items += $current
        } elseif ($cols[0] -eq "fpr" -and $null -ne $current -and -not $current.Fingerprint) {
            $current.Fingerprint = $cols[9]
        }
    }
    return ,$items
}

function Validate-Bundle([byte[]] $Data, [string] $Primary, [string] $Subkey) {
    $directory = New-Keyring
    try {
        Invoke-Gpg $directory @("--import") $Data *> $null
        $items = @(Get-Fingerprints $directory $true)
        $primaries = @($items | Where-Object { $_.Type -eq "sec" } | Select-Object -ExpandProperty Fingerprint)
        $available = @($items | Where-Object { $_.Available } | Select-Object -ExpandProperty Fingerprint)
        $subkeyRecord = $items | Where-Object { $_.Type -eq "ssb" -and $_.Fingerprint -eq $Subkey -and $_.Available }
        if ($primaries.Count -ne 1 -or $primaries[0] -ne $Primary -or $available.Count -ne 1 -or $available[0] -ne $Subkey) {
            Stop-WithError "Export must contain exactly the assigned secret subkey and no primary secret key"
        }
        if ($null -eq $subkeyRecord -or -not $subkeyRecord.Capabilities.Contains("s")) {
            Stop-WithError "Assigned subkey cannot sign"
        }
    } finally {
        Remove-Keyring $directory
    }
}

$GitHubTokenEntry = "Development/github-gpg-token"

# Returns the GitHub token stored as the password of $GitHubTokenEntry in KeePassXC, or $null.
function Get-GitHubToken {
    if (-not $env:KEEPASSXC_PASSPHRASE) {
        Write-Error "KEEPASSXC_PASSPHRASE is not set, so the GitHub token ($GitHubTokenEntry) cannot be read from KeePassXC" -ErrorAction Continue
        return $null
    }
    $token = (& chezmoi --source $Repo execute-template "{{ (keepassxc `"$GitHubTokenEntry`").Password }}" | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or -not $token) {
        Write-Error "GitHub token is missing: store a token with the admin:gpg_key scope as the password of KeePassXC entry $GitHubTokenEntry" -ErrorAction Continue
        return $null
    }
    return $token
}

# Replace the GitHub copy of the public key so commits signed by new subkeys show "Verified".
# Errors are reported but never fail enrollment; the upload can be retried on its own.
function Publish-PublicKey {
    $retry = "public key not uploaded to GitHub; retry with: scripts/gpg-machines.ps1 upload-public-key"
    $primary = (Get-Registry).gpgSigning.primaryFingerprint
    $token = Get-GitHubToken
    if (-not $token) { Write-Error $retry -ErrorAction Continue; return }

    $publicKey = (Get-Content -Raw (Join-Path $Bundles "public.asc") | & chezmoi --source $Repo execute-template | Out-String)
    if (-not $publicKey.Trim()) { Write-Error "Rendered public.asc is empty; $retry" -ErrorAction Continue; return }

    $api = "https://api.github.com/user/gpg_keys"
    $headers = @{
        Authorization          = "Bearer $token"
        Accept                 = "application/vnd.github+json"
        "X-GitHub-Api-Version" = "2022-11-28"
    }
    $uploaded = $false
    $oldKeys = @()
    try {
        # GitHub identifies a GPG key by the last 16 hex digits of the primary fingerprint.
        $keyId = $primary.Substring($primary.Length - 16)
        $oldKeys = @(Invoke-RestMethod -Headers $headers -Uri $api | Where-Object { $_.key_id -eq $keyId })

        # GitHub refuses a second copy of the same primary key, so remove the old copy first.
        foreach ($key in $oldKeys) {
            Invoke-RestMethod -Method Delete -Headers $headers -Uri "$api/$($key.id)" | Out-Null
        }
        $body = @{ armored_public_key = $publicKey } | ConvertTo-Json
        Invoke-RestMethod -Method Post -Headers $headers -Uri $api -Body $body -ContentType "application/json" | Out-Null
        $uploaded = $true
        Write-Output "Uploaded the updated public key to GitHub"
    } catch {
        Write-Error "GitHub API request failed: $($_.Exception.Message); $retry" -ErrorAction Continue
    }

    # Put GitHub's previous copy back so existing commits keep showing "Verified".
    if (-not $uploaded -and $oldKeys.Count -gt 0) {
        try {
            $body = @{ armored_public_key = $oldKeys[0].raw_key } | ConvertTo-Json
            Invoke-RestMethod -Method Post -Headers $headers -Uri $api -Body $body -ContentType "application/json" | Out-Null
            Write-Warning "Restored the previous public key on GitHub"
        } catch { }
    }
}

function Enroll-Machine([string] $Machine, [string] $OsName) {
    Check-Machine $Machine
    $state = Get-Registry
    $primary = $state.gpgSigning.primaryFingerprint
    if ($primary -notmatch '^[A-F0-9]{40}$') {
        Stop-WithError "Primary identity must be created outside this script before machine enrollment"
    }
    if (-not (Test-Path (Join-Path $Bundles "primary.asc.age"))) {
        Stop-WithError "Missing $(Join-Path $Bundles 'primary.asc.age')"
    }
    if (-not (Test-Path (Join-Path $Bundles "public.asc"))) {
        Stop-WithError "Missing $(Join-Path $Bundles 'public.asc')"
    }
    if ($state.gpgSigning.machines.PSObject.Properties.Name -contains $Machine) {
        Stop-WithError "Machine already enrolled; refusing to replace its subkey"
    }

    $directory = New-Keyring
    try {
        Invoke-Gpg $directory @("--import") (Invoke-ChezmoiDecrypt (Join-Path $Bundles "primary.asc.age")) *> $null
        Invoke-Gpg $directory @("--import", (Join-Path $Bundles "public.asc")) *> $null

        $secretItems = @(Get-Fingerprints $directory $true)
        $primarySecrets = @($secretItems | Where-Object { $_.Type -eq "sec" })
        if ($primarySecrets.Count -ne 1 -or $primarySecrets[0].Fingerprint -ne $Primary) {
            Stop-WithError "Primary backup does not contain only the expected primary private key"
        }

        $before = @((Get-Fingerprints $directory $false) | Where-Object { $_.Fingerprint } | Select-Object -ExpandProperty Fingerprint)
        Invoke-Gpg $directory @("--pinentry-mode", "loopback", "--passphrase", "", "--quick-add-key", $primary, "ed25519", "sign", "1y") *> $null
        $subkey = @((Get-Fingerprints $directory $false) | Where-Object { $_.Type -eq "sub" -and $_.Fingerprint -notin $before } | Select-Object -First 1 -ExpandProperty Fingerprint)
        $subkey = $subkey[0]
        if ($subkey -notmatch '^[A-F0-9]{40}$') {
            Stop-WithError "Failed to create signing subkey"
        }

        $exported = Invoke-Gpg $directory @("--armor", "--export-secret-subkeys", "$subkey!")
        Validate-Bundle $exported $primary $subkey
        [System.IO.File]::WriteAllBytes((Join-Path $Bundles "$Machine.asc.age"), (Invoke-ChezmoiEncrypt $exported))
        [System.IO.File]::WriteAllBytes((Join-Path $Bundles "public.asc"), (Invoke-Gpg $directory @("--armor", "--export", $primary)))

        $entry = [pscustomobject]@{ os = $OsName; fingerprint = $subkey }
        $state.gpgSigning.machines | Add-Member -NotePropertyName $Machine -NotePropertyValue $entry -Force
        Save-Registry $state

        Write-Output "Enrolled $Machine $subkey"
        Publish-PublicKey
        Write-Output "Commit and push the updated registry, public key, and encrypted bundle before enrolling another machine."
    } finally {
        Remove-Keyring $directory
    }
}

# Same OS names as chezmoi's .chezmoi.os
function Get-CurrentOs {
    if ($IsMacOS) { return "darwin" }
    if ($IsLinux) { return "linux" }
    return "windows"
}

# Machines registered for this OS can be reused; the others are listed for reference only.
function Show-Machines {
    $currentOs = Get-CurrentOs
    $state = Get-Registry
    $state.gpgSigning.machines.PSObject.Properties |
        Sort-Object { $_.Value.os -ne $currentOs }, Name |
        ForEach-Object {
            $mark = if ($_.Value.os -eq $currentOs) { "*" } else { " " }
            Write-Output ("{0} {1,-32} {2,-8} {3}" -f $mark, $_.Name, $_.Value.os, $_.Value.fingerprint)
        }
    Write-Output "(* = usable on this $currentOs install)"
}

function Get-GpgHome {
    $value = (& gpgconf --list-dirs homedir | Select-Object -First 1)
    return $value.Trim()
}

function Import-Machine([string] $Machine) {
    Check-Machine $Machine
    $state = Get-Registry
    $machineState = $state.gpgSigning.machines.PSObject.Properties[$Machine]
    if ($null -eq $machineState) {
        Stop-WithError "Unknown machine ID: $Machine (see: gpg-machines.ps1 list)"
    }
    $machineState = $machineState.Value

    $currentOs = Get-CurrentOs
    if ($machineState.os -ne $currentOs) {
        Stop-WithError "Machine ID $Machine is enrolled for $($machineState.os), not $currentOs; run 'chezmoi init' to pick another ID"
    }

    $subkey = $machineState.fingerprint
    if ($subkey -notmatch '^[A-F0-9]{40}$') {
        Stop-WithError "Invalid subkey fingerprint in registry"
    }
    if (-not (Test-Path (Join-Path $Bundles "public.asc"))) {
        Stop-WithError "Missing $(Join-Path $Bundles 'public.asc')"
    }

    $home = Get-GpgHome
    [void][System.IO.Directory]::CreateDirectory($home)
    Invoke-Gpg $home @("--import", (Join-Path $Bundles "public.asc")) *> $null

    $installed = @(Get-Fingerprints $home $true | Where-Object { $_.Available -and $_.Fingerprint -eq $subkey })
    if ($installed.Count -eq 0) {
        $exported = Invoke-ChezmoiDecrypt (Join-Path $Bundles "$Machine.asc.age")
        Validate-Bundle $exported $state.gpgSigning.primaryFingerprint $subkey
        Invoke-Gpg $home @("--import") $exported *> $null
    }

    $installed = @(Get-Fingerprints $home $true | Where-Object { $_.Available -and $_.Fingerprint -eq $subkey })
    if ($installed.Count -eq 0) {
        Stop-WithError "Assigned private signing subkey is unavailable after import"
    }
    Write-Output "Signing subkey ready: $Machine $subkey"
}

function Setup-Machine([string] $Machine) {
    Check-Machine $Machine
    $state = Get-Registry
    if ($state.gpgSigning.primaryFingerprint -notmatch '^[A-F0-9]{40}$') {
        Stop-WithError "Primary identity must be provisioned externally before machine setup"
    }
    $currentOs = Get-CurrentOs
    $registered = $state.gpgSigning.machines.PSObject.Properties[$Machine]
    if ($null -eq $registered) {
        Enroll-Machine $Machine $currentOs
        $state = Get-Registry
    } elseif ($registered.Value.os -ne $currentOs) {
        Stop-WithError "Machine ID $Machine is enrolled for $($registered.Value.os), not $currentOs; run 'chezmoi init' to pick another ID"
    }

    Import-Machine $Machine
    $home = Get-GpgHome
    $subkey = $state.gpgSigning.machines.PSObject.Properties[$Machine].Value.fingerprint
    Invoke-Gpg $home @("--local-user", "$subkey!", "--detach-sign") ([Text.Encoding]::UTF8.GetBytes("chezmoi signing preflight")) *> $null
    Write-Output "Signing subkey ready: $Machine $subkey"
}

function Show-Usage {
    Write-Output "Usage:"
    Write-Output "  gpg-machines.ps1 list"
    Write-Output "  gpg-machines.ps1 setup-machine --machine MACHINE"
    Write-Output "  gpg-machines.ps1 import-machine --machine MACHINE"
    Write-Output "  gpg-machines.ps1 upload-public-key"
}

Assert-Tools

if ($args.Count -eq 0) {
    Show-Usage
    exit 1
}

$command = $args[0]
if ($command -eq "list") {
    Show-Machines
    exit 0
}
$machine = $null
for ($i = 1; $i -lt $args.Count; $i++) {
    switch ($args[$i]) {
        "--machine" { $machine = $args[++$i] }
        default { Stop-WithError "Unknown argument: $($args[$i])" }
    }
}

$lock = Join-Path $Repo ".gpg-enrollment.lock"
$lockCreated = $false
try {
    if (Test-Path $lock) {
        Stop-WithError "Another GPG setup is running (or a stale .gpg-enrollment.lock needs removal)."
    }
    [void][System.IO.Directory]::CreateDirectory($lock)
    $lockCreated = $true
    switch ($command) {
        "setup-machine" {
            if (-not $machine) { Stop-WithError "setup-machine requires --machine" }
            Setup-Machine $machine
        }
        "import-machine" {
            if (-not $machine) { Stop-WithError "import-machine requires --machine" }
            Import-Machine $machine
        }
        "upload-public-key" {
            Publish-PublicKey
        }
        default {
            Show-Usage
            Stop-WithError "Unknown command: $command"
        }
    }
} catch {
    Write-Error $_.Exception.Message
    exit 1
} finally {
    if ($lockCreated -and (Test-Path $lock)) { Remove-Item -Force $lock -ErrorAction SilentlyContinue }
}
