$ErrorActionPreference = "Stop"

$Repo = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$Registry = Join-Path $Repo "home/.chezmoidata/gpg-signing.json"
$Bundles = Join-Path $Repo "home/.chezmoitemplates/gpg-keys"
$script:GpgExecutable = "gpg"
$script:GpgconfExecutable = "gpgconf"
$script:ChezmoiExecutable = "chezmoi"

function Stop-WithError([string] $Message) {
    throw $Message
}

function Ensure-KeepassHelperOnPath {
    $pathsToAdd = @(
        (Join-Path $Repo "home\dot_myscripts\bin"),
        (Join-Path $HOME ".myscripts\bin")
    )
    $currentPath = @($env:PATH -split ";")
    foreach ($candidate in $pathsToAdd) {
        if (-not (Test-Path $candidate)) { continue }
        if ($currentPath -contains $candidate) { continue }
        $env:PATH = "$candidate;$env:PATH"
        $currentPath = @($env:PATH -split ";")
    }
}

function Resolve-Executable([string] $Tool, [string[]] $WindowsCandidates = @()) {
    $resolved = Get-Command $Tool -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $resolved -and $resolved.Path) {
        return $resolved.Path
    }

    if ($IsWindows) {
        foreach ($candidate in $WindowsCandidates) {
            if ($candidate -and (Test-Path $candidate)) {
                return $candidate
            }
        }
    }

    return $null
}

function Assert-Tools {
    $gpgCandidates = @(
        "$env:ProgramFiles\GnuPG\bin\gpg.exe",
        "$env:ProgramFiles(x86)\GnuPG\bin\gpg.exe",
        "$env:ProgramW6432\GnuPG\bin\gpg.exe"
    )
    $gpgconfCandidates = @(
        "$env:ProgramFiles\GnuPG\bin\gpgconf.exe",
        "$env:ProgramFiles(x86)\GnuPG\bin\gpgconf.exe",
        "$env:ProgramW6432\GnuPG\bin\gpgconf.exe"
    )
    $script:GpgExecutable = Resolve-Executable "gpg" $gpgCandidates
    $script:GpgconfExecutable = Resolve-Executable "gpgconf" $gpgconfCandidates
    $script:ChezmoiExecutable = Resolve-Executable "chezmoi"

    if (-not $script:GpgExecutable) {
        Stop-WithError "Required command is not installed: gpg (install Gpg4win or add GnuPG\bin to PATH)"
    }
    if (-not $script:GpgconfExecutable) {
        Stop-WithError "Required command is not installed: gpgconf (install Gpg4win or add GnuPG\bin to PATH)"
    }
    if (-not $script:ChezmoiExecutable) {
        Stop-WithError "Required command is not installed: chezmoi"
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
        [Parameter(Mandatory=$true)] [string] $GpgHome,
        [Parameter(Mandatory)] [string[]] $Arguments,
        [byte[]] $InputData
    )
    $all = @("--homedir", $GpgHome, "--batch") + $Arguments
    return Invoke-Native $script:GpgExecutable $all $InputData
}

function Test-KeyboxSqlError([string] $Message) {
    return $Message -match 'SQL library used incorrectly|keydb_get_keyblock failed|error writing keyring ''\[keyboxd\]'''
}

function Repair-KeyboxState([string] $GpgHome) {
    & $script:GpgconfExecutable --homedir $GpgHome --kill all *> $null
    $keyboxDir = Join-Path $GpgHome "public-keys.d"
    if (-not (Test-Path $keyboxDir)) { return }
    Remove-Item -Force -ErrorAction SilentlyContinue (Join-Path $keyboxDir "pubring.db.lock")
    Get-ChildItem -Path $keyboxDir -File -Filter ".#lk*" -ErrorAction SilentlyContinue |
        Remove-Item -Force -ErrorAction SilentlyContinue
}

function Import-GpgWithRepair([string] $GpgHome, [string] $Path, [string] $Label) {
    try {
        Invoke-Gpg $GpgHome @("--import", $Path) *> $null
        return
    } catch {
        $message = $_.Exception.Message
        if (Test-KeyboxSqlError $message) {
            Write-Warning "Detected GPG keybox lock/SQL error while importing $Label; attempting repair and retry."
            Repair-KeyboxState $GpgHome
            try {
                Invoke-Gpg $GpgHome @("--import", $Path) *> $null
                return
            } catch {
                Stop-WithError "Failed to import $Label after keybox repair: $($_.Exception.Message)"
            }
        }
        Stop-WithError "Failed to import ${Label}: $message"
    }
}

function Invoke-ChezmoiEncrypt([byte[]] $InputData) {
    $output = Invoke-Native $script:ChezmoiExecutable @("--source", $Repo, "encrypt") $InputData
    $text = [System.Text.Encoding]::UTF8.GetString($output)
    if (-not ($text.StartsWith("age-encryption.org/v1") -or $text.StartsWith("-----BEGIN AGE ENCRYPTED FILE-----"))) {
        Stop-WithError "Expected age encryption; check your chezmoi configuration"
    }
    return ,$output
}

function Invoke-ChezmoiDecrypt([string] $Path) {
    return Invoke-Native $script:ChezmoiExecutable @("--source", $Repo, "decrypt", $Path)
}

function Render-ChezmoiTemplate([string] $Path) {
    return Invoke-Native $script:ChezmoiExecutable @("--source", $Repo, "execute-template", "--file", "--source-path", $Path)
}

function Ensure-KeepassPassphraseEnv {
    if ($env:KEEPASSXC_PASSPHRASE) { return }
    $fromVariable = Get-Variable -Name "KEEPASSXC_PASSPHRASE" -ValueOnly -ErrorAction SilentlyContinue
    if ($fromVariable) {
        $env:KEEPASSXC_PASSPHRASE = [string]$fromVariable
    }
}

function New-Keyring {
    $directory = Join-Path ([System.IO.Path]::GetTempPath()) ("chezmoi-gpg-" + [guid]::NewGuid().ToString("N"))
    [void][System.IO.Directory]::CreateDirectory($directory)
    return $directory
}

function Remove-Keyring([string] $Directory) {
    & $script:GpgconfExecutable --homedir $Directory --kill all *> $null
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

function Get-Fingerprints([string] $GpgHome, [bool] $Secret) {
    $arguments = @("--with-colons", "--with-fingerprint")
    if ($Secret) { $arguments += "--list-secret-keys" } else { $arguments += "--list-keys" }
    $text = [System.Text.Encoding]::UTF8.GetString((Invoke-Gpg $GpgHome $arguments))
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
    return $items
}

function Validate-Bundle([byte[]] $Data, [string] $Primary, [string] $Subkey) {
    $directory = New-Keyring
    try {
        $dataPath = Join-Path ([System.IO.Path]::GetTempPath()) ("gpg-validate-" + [guid]::NewGuid().ToString("N") + ".asc")
        try {
            [System.IO.File]::WriteAllBytes($dataPath, $Data)
            Import-GpgWithRepair $directory $dataPath "bundle validation data"
        } finally {
            if (Test-Path $dataPath) { Remove-Item -Force $dataPath -ErrorAction SilentlyContinue }
        }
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

$GitHubTokenEntry = "Secrets/github-token"

# Returns the GitHub token stored as the password of $GitHubTokenEntry in KeePassXC, or $null.
function Get-GitHubToken {
    if (-not $env:KEEPASSXC_PASSPHRASE) {
        Write-Error "KEEPASSXC_PASSPHRASE is not set, so the GitHub token ($GitHubTokenEntry) cannot be read from KeePassXC" -ErrorAction Continue
        return $null
    }
    $token = (& chezmoi --source $Repo execute-template "{{ (keepassxc `"$GitHubTokenEntry`").Password | trim }}" | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or -not $token) {
        Write-Error "GitHub token is missing: store a token with the admin:gpg_key scope as the password of KeePassXC entry $GitHubTokenEntry" -ErrorAction Continue
        return $null
    }
    if ($token -match '[\s\p{Cc}]') {
        Stop-WithError "Store only the token in the Password field of $GitHubTokenEntry"
    }
    return $token
}

# Inspect the actual armor without importing anything into the user's keyring.
function Get-PublicKeySubkeys([string] $Armor, [string] $Primary) {
    if (-not $Armor.StartsWith("-----BEGIN PGP PUBLIC KEY BLOCK-----")) {
        Stop-WithError "Expected an armored public key"
    }
    $lines = $Armor | & $script:GpgExecutable --batch --with-colons --with-fingerprint --with-subkey-fingerprint --list-options show-unusable-subkeys --show-keys
    if ($LASTEXITCODE -ne 0) { Stop-WithError "Invalid public key" }
    $type = ""
    $count = 0
    foreach ($line in $lines) {
        $cols = $line -split ":"
        if ($cols[0] -in @("sec", "ssb")) { Stop-WithError "Unexpected secret key" }
        if ($cols[0] -in @("pub", "sub")) {
            $type = $cols[0]
        } elseif ($cols[0] -eq "fpr" -and $type) {
            if ($type -eq "pub") {
                $count++
                if ($cols[9] -ne $Primary) { Stop-WithError "Wrong primary fingerprint" }
            } else {
                $cols[9]
            }
            $type = ""
        }
    }
    if ($count -ne 1 -or $type) { Stop-WithError "Expected one complete public key" }
}

function Get-GitHubPublicKey([string] $Api, [hashtable] $Headers, [string] $Primary) {
    $keyId = $Primary.Substring($Primary.Length - 16)
    $page = 1
    do {
        $keys = Invoke-RestMethod -Headers $Headers -Uri "${Api}?per_page=100&page=$page"
        if ($keys -isnot [array]) { Stop-WithError "Invalid GitHub key list" }
        $found = @($keys | Where-Object { $_.key_id -eq $keyId })
        if ($found.Count -gt 1) { Stop-WithError "Ambiguous GitHub key ID" }
        if ($found.Count) { return $found[0] }
        $page++
    } while ($keys.Count -eq 100)
}

# GitHub's subkey IDs and the fingerprints in its backup must agree.
function Get-GitHubSubkeys($Key, [string] $Primary) {
    if (-not $Key.raw_key -or $Key.subkeys -isnot [array]) {
        Stop-WithError "Cannot validate GitHub's public key"
    }
    $fingerprints = @(Get-PublicKeySubkeys $Key.raw_key $Primary)
    $ids = @($fingerprints | ForEach-Object { $_.Substring($_.Length - 16) } | Sort-Object)
    $listed = @($Key.subkeys | ForEach-Object { $_.key_id } | Sort-Object)
    if (($ids -join ",") -ne ($listed -join ",")) {
        Stop-WithError "GitHub's subkey list differs from its public key"
    }
    return $fingerprints
}

# Upload errors are nonfatal during enrollment, but explicit retries return failure.
function Publish-PublicKey {
    $state = Get-Registry
    $primary = $state.gpgSigning.primaryFingerprint
    $token = Get-GitHubToken
    if (-not $token) { Stop-WithError "GitHub token unavailable" }

    $publicKey = (Get-Content -Raw (Join-Path $Bundles "public.asc") | & chezmoi --source $Repo execute-template | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { Stop-WithError "Could not render public.asc" }
    $proposed = @(Get-PublicKeySubkeys $publicKey $primary)
    foreach ($machine in $state.gpgSigning.machines.PSObject.Properties) {
        if ($machine.Value.fingerprint -notin $proposed) {
            Stop-WithError "public.asc is missing the subkey for $($machine.Name)"
        }
    }

    $api = "https://api.github.com/user/gpg_keys"
    $headers = @{
        Authorization          = "Bearer $token"
        Accept                 = "application/vnd.github+json"
        "X-GitHub-Api-Version" = "2022-11-28"
    }
    $old = Get-GitHubPublicKey $api $headers $primary
    if ($old) {
        foreach ($fingerprint in (Get-GitHubSubkeys $old $primary)) {
            if ($fingerprint -notin $proposed) {
                Stop-WithError "public.asc is missing GitHub subkey $fingerprint; refusing deletion"
            }
        }
        if ($old.raw_key.Trim().Replace("`r", "") -ceq $publicKey.Replace("`r", "")) {
            Write-Output "GitHub public key already verified"
            return
        }

        if ($old.id -notmatch '^[1-9][0-9]*$') { Stop-WithError "Invalid GitHub key ID" }
        $backupDir = Join-Path $HOME ".config/chezmoi/gpg-backups"
        [void][System.IO.Directory]::CreateDirectory($backupDir)
        $backup = Join-Path $backupDir "$primary-$($old.id)-$([guid]::NewGuid()).asc"
        [System.IO.File]::WriteAllText($backup, $old.raw_key, [System.Text.UTF8Encoding]::new($false))
        if ([System.IO.File]::ReadAllText($backup) -cne $old.raw_key) {
            Stop-WithError "Could not save GitHub public key; refusing deletion"
        }
        Write-Output "Previous GitHub public key saved to $backup"
        Invoke-RestMethod -Method Delete -Headers $headers -Uri "$api/$($old.id)" | Out-Null
    }

    try {
        $body = @{ armored_public_key = $publicKey } | ConvertTo-Json
        Invoke-RestMethod -Method Post -Headers $headers -Uri $api -Body $body -ContentType "application/json" | Out-Null
    } catch {
        if ($old) {
            try {
                $body = @{ armored_public_key = [System.IO.File]::ReadAllText($backup) } | ConvertTo-Json
                Invoke-RestMethod -Method Post -Headers $headers -Uri $api -Body $body -ContentType "application/json" | Out-Null
                Write-Warning "Restored the previous public key on GitHub"
            } catch {
                Write-Warning "Restore failed. Recover the previous key from $backup"
            }
        }
        throw
    }

    # Read back GitHub's copy. An uncertain result is not permission to delete again.
    $current = Get-GitHubPublicKey $api $headers $primary
    $actual = @(Get-GitHubSubkeys $current $primary)
    foreach ($fingerprint in $proposed) {
        if ($fingerprint -notin $actual) {
            Stop-WithError "GitHub's uploaded key is missing subkey $fingerprint"
        }
    }
    Write-Output "Uploaded and verified the updated public key on GitHub"
}

function Assert-PublicSubkeysPreserved([string] $Directory, [string] $NewSubkey, [object] $State) {
    $currentSubkeys = @((Get-Fingerprints $Directory $false) |
        Where-Object { $_.Type -eq "sub" -and $_.Fingerprint } |
        Select-Object -ExpandProperty Fingerprint)
    foreach ($machine in $State.gpgSigning.machines.PSObject.Properties) {
        $knownSubkey = [string]$machine.Value.fingerprint
        if ($knownSubkey -and $knownSubkey -notin $currentSubkeys) {
            Stop-WithError "Refusing to rewrite public key: existing machine subkey $knownSubkey would be missing"
        }
    }
    if ($NewSubkey -notin $currentSubkeys) {
        Stop-WithError "Refusing to rewrite public key: newly created subkey $NewSubkey is missing"
    }
}

function Enroll-Machine([string] $Machine, [string] $OsName) {
    Check-Machine $Machine
    $state = Get-Registry
    $primary = $state.gpgSigning.primaryFingerprint
    if ($primary -notmatch '^[A-F0-9]{40}$') {
        Stop-WithError "Primary identity must be created outside this script before machine enrollment"
    }
    $encryptedPrimary = Join-Path $Bundles "primary.asc.age"
    $templatePrimary = Join-Path $Bundles "primary.asc"
    if (-not (Test-Path $encryptedPrimary) -and -not (Test-Path $templatePrimary)) {
        Stop-WithError "Missing primary key bundle ($encryptedPrimary or $templatePrimary)"
    }
    if (-not (Test-Path (Join-Path $Bundles "public.asc"))) {
        Stop-WithError "Missing $(Join-Path $Bundles 'public.asc')"
    }
    if ($state.gpgSigning.machines.PSObject.Properties.Name -contains $Machine) {
        Stop-WithError "Machine already enrolled; refusing to replace its subkey"
    }

    $directory = New-Keyring
    try {
        Ensure-KeepassPassphraseEnv
        $decryptedPrimaryPath = Join-Path ([System.IO.Path]::GetTempPath()) ("gpg-primary-" + [guid]::NewGuid().ToString("N") + ".asc")
        $renderedPublicPath = Join-Path ([System.IO.Path]::GetTempPath()) ("gpg-public-" + [guid]::NewGuid().ToString("N") + ".asc")
        try {
            if (Test-Path $encryptedPrimary) {
                [System.IO.File]::WriteAllBytes($decryptedPrimaryPath, (Invoke-ChezmoiDecrypt $encryptedPrimary))
                Import-GpgWithRepair $directory $decryptedPrimaryPath "primary key bundle from $encryptedPrimary"
            } else {
                $renderedPrimary = Render-ChezmoiTemplate $templatePrimary
                if ($renderedPrimary.Length -eq 0) {
                    Stop-WithError "Rendered $templatePrimary is empty; ensure KEEPASSXC_PASSPHRASE is set in the process environment (PowerShell: `$env:KEEPASSXC_PASSPHRASE='...')"
                }
                [System.IO.File]::WriteAllBytes($decryptedPrimaryPath, $renderedPrimary)
                Import-GpgWithRepair $directory $decryptedPrimaryPath "rendered primary key from $templatePrimary"
            }

            [System.IO.File]::WriteAllBytes($renderedPublicPath, (Render-ChezmoiTemplate (Join-Path $Bundles "public.asc")))
            if ((Get-Item $renderedPublicPath).Length -eq 0) {
                Stop-WithError "Rendered $(Join-Path $Bundles 'public.asc') is empty"
            }
            Import-GpgWithRepair $directory $renderedPublicPath "public key from $(Join-Path $Bundles 'public.asc')"
        } finally {
            if (Test-Path $decryptedPrimaryPath) { Remove-Item -Force $decryptedPrimaryPath -ErrorAction SilentlyContinue }
            if (Test-Path $renderedPublicPath) { Remove-Item -Force $renderedPublicPath -ErrorAction SilentlyContinue }
        }

        $secretItems = @(Get-Fingerprints $directory $true)
        $primarySecrets = @($secretItems | Where-Object { $_.Type -eq "sec" })
        if ($primarySecrets.Count -ne 1) {
            Stop-WithError "Primary backup does not contain exactly one primary private key"
        }

        $before = @((Get-Fingerprints $directory $false) | Where-Object { $_.Fingerprint } | Select-Object -ExpandProperty Fingerprint)
        Invoke-Gpg $directory @("--pinentry-mode", "loopback", "--passphrase=", "--quick-add-key", $primary, "ed25519", "sign", "1y") *> $null
        $subkeyRecord = (Get-Fingerprints $directory $false) | Where-Object { $_.Type -eq "sub" -and $_.Fingerprint -notin $before } | Select-Object -First 1
        $subkey = if ($null -ne $subkeyRecord) { $subkeyRecord.Fingerprint } else { $null }
        if ($subkey -notmatch '^[A-F0-9]{40}$') {
            Stop-WithError "Failed to create signing subkey"
        }

        Assert-PublicSubkeysPreserved $directory $subkey $state

        $exported = Invoke-Gpg $directory @("--armor", "--export-secret-subkeys", "$subkey!")
        Validate-Bundle $exported $primary $subkey
        [System.IO.File]::WriteAllBytes((Join-Path $Bundles "$Machine.asc.age"), (Invoke-ChezmoiEncrypt $exported))
        [System.IO.File]::WriteAllBytes((Join-Path $Bundles "public.asc"), (Invoke-Gpg $directory @("--armor", "--export", $primary)))

        $entry = [pscustomobject]@{ os = $OsName; fingerprint = $subkey }
        $state.gpgSigning.machines | Add-Member -NotePropertyName $Machine -NotePropertyValue $entry -Force
        Save-Registry $state

        Write-Output "Enrolled $Machine $subkey"
        try {
            Publish-PublicKey
        } catch {
            Write-Warning "GitHub upload failed or unverified: $_. Retry with: scripts/gpg-machines.ps1 upload-public-key"
        }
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
    $value = (& $script:GpgconfExecutable --list-dirs homedir | Select-Object -First 1)
    return $value.Trim()
}

function Get-MachineOs([object] $State, [string] $Machine) {
    $entry = $State.gpgSigning.machines.PSObject.Properties[$Machine]
    if ($null -eq $entry) { return "" }
    return [string]$entry.Value.os
}

function Resolve-MachineForSetup([string] $Machine, [string] $CurrentOs) {
    $state = Get-Registry
    $machineOs = Get-MachineOs $state $Machine
    $scopedMachine = "$Machine-$CurrentOs"
    $scopedOs = Get-MachineOs $state $scopedMachine
    if ([string]::IsNullOrEmpty($machineOs)) {
        if ($scopedOs -eq $CurrentOs) { return $scopedMachine }
        return $Machine
    }
    if ($machineOs -eq $CurrentOs) { return $Machine }

    Check-Machine $scopedMachine
    if (-not [string]::IsNullOrEmpty($scopedOs) -and $scopedOs -ne $CurrentOs) {
        Stop-WithError "Machine IDs $Machine and $scopedMachine are both registered for different operating systems"
    }
    return $scopedMachine
}

function Resolve-MachineForImport([string] $Machine, [string] $CurrentOs) {
    $state = Get-Registry
    $machineOs = Get-MachineOs $state $Machine
    $scopedMachine = "$Machine-$CurrentOs"
    $scopedOs = Get-MachineOs $state $scopedMachine
    if ([string]::IsNullOrEmpty($machineOs)) {
        if ($scopedOs -eq $CurrentOs) { return $scopedMachine }
        return $Machine
    }
    if ($machineOs -eq $CurrentOs) { return $Machine }
    if ($scopedOs -eq $CurrentOs) { return $scopedMachine }

    Stop-WithError "Machine ID $Machine is enrolled for $machineOs, not $CurrentOs; run setup-machine with $scopedMachine to enroll this OS"
}

function Import-Machine([string] $Machine) {
    Check-Machine $Machine
    $currentOs = Get-CurrentOs
    $Machine = Resolve-MachineForImport $Machine $currentOs
    $state = Get-Registry
    $machineState = $state.gpgSigning.machines.PSObject.Properties[$Machine]
    if ($null -eq $machineState) {
        Stop-WithError "Unknown machine ID: $Machine (see: gpg-machines.ps1 list)"
    }
    $machineState = $machineState.Value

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

    $gpgHome = Get-GpgHome
    [void][System.IO.Directory]::CreateDirectory($gpgHome)
    $renderedPublicPath = Join-Path ([System.IO.Path]::GetTempPath()) ("gpg-public-" + [guid]::NewGuid().ToString("N") + ".asc")
    try {
        [System.IO.File]::WriteAllBytes($renderedPublicPath, (Render-ChezmoiTemplate (Join-Path $Bundles "public.asc")))
        if ((Get-Item $renderedPublicPath).Length -eq 0) {
            Stop-WithError "Rendered $(Join-Path $Bundles 'public.asc') is empty"
        }
        Import-GpgWithRepair $gpgHome $renderedPublicPath "public key from $(Join-Path $Bundles 'public.asc')"
    } finally {
        if (Test-Path $renderedPublicPath) { Remove-Item -Force $renderedPublicPath -ErrorAction SilentlyContinue }
    }

    $installed = @(Get-Fingerprints $gpgHome $true | Where-Object { $_.Available -and $_.Fingerprint -eq $subkey })
    if ($installed.Count -eq 0) {
        $exported = Invoke-ChezmoiDecrypt (Join-Path $Bundles "$Machine.asc.age")
        Validate-Bundle $exported $state.gpgSigning.primaryFingerprint $subkey
        $exportedPath = Join-Path ([System.IO.Path]::GetTempPath()) ("gpg-subkey-" + [guid]::NewGuid().ToString("N") + ".asc")
        try {
            [System.IO.File]::WriteAllBytes($exportedPath, $exported)
            Import-GpgWithRepair $gpgHome $exportedPath "subkey bundle from $(Join-Path $Bundles "${Machine}.asc.age")"
        } finally {
            if (Test-Path $exportedPath) { Remove-Item -Force $exportedPath -ErrorAction SilentlyContinue }
        }
    }

    $installed = @(Get-Fingerprints $gpgHome $true | Where-Object { $_.Available -and $_.Fingerprint -eq $subkey })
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
    $Machine = Resolve-MachineForSetup $Machine $currentOs
    $state = Get-Registry
    $registered = $state.gpgSigning.machines.PSObject.Properties[$Machine]
    if ($null -eq $registered) {
        Enroll-Machine $Machine $currentOs
        $state = Get-Registry
    } elseif ($registered.Value.os -ne $currentOs) {
        Stop-WithError "Machine ID $Machine is enrolled for $($registered.Value.os), not $currentOs; run 'chezmoi init' to pick another ID"
    }

    Import-Machine $Machine
    $gpgHome = Get-GpgHome
    $subkey = $state.gpgSigning.machines.PSObject.Properties[$Machine].Value.fingerprint
    Invoke-Gpg $gpgHome @("--local-user", "$subkey!", "--detach-sign") ([Text.Encoding]::UTF8.GetBytes("chezmoi signing preflight")) *> $null
    Write-Output "Signing subkey ready: $Machine $subkey"
}

function Show-Usage {
    Write-Output "Usage:"
    Write-Output "  gpg-machines.ps1 list"
    Write-Output "  gpg-machines.ps1 setup-machine --machine MACHINE"
    Write-Output "  gpg-machines.ps1 import-machine --machine MACHINE"
    Write-Output "  gpg-machines.ps1 check-token"
    Write-Output "  gpg-machines.ps1 upload-public-key"
    Write-Output ""
    Write-Output "If MACHINE is already registered for another OS, setup/import automatically"
    Write-Output "uses MACHINE-<os> (for example, MACHINE-darwin) when available."
}

Ensure-KeepassHelperOnPath
Assert-Tools

if ($args.Count -eq 0) {
    Show-Usage
    exit 1
}

$command = $args[0]
if ($command -eq "check-token") {
    $token = Get-GitHubToken
    if (-not $token) { exit 1 }
    try {
        $account = Invoke-RestMethod -Uri "https://api.github.com/user" -Headers @{ Authorization = "Bearer $token" }
        if (-not $account.login) { Stop-WithError "Missing GitHub login" }
        Write-Output "GitHub authenticated as $($account.login) using $GitHubTokenEntry"
    } catch {
        if ($_.Exception.Response.StatusCode -eq 401) {
            Stop-WithError "GitHub rejected the token from $GitHubTokenEntry (HTTP 401). Check the saved password and token expiry."
        }
        Stop-WithError "Could not verify GitHub authentication using $GitHubTokenEntry"
    }
    exit 0
}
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
