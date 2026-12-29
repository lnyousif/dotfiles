# Improved Windows Installation Script for Dotfiles

# Stop on first error
$ErrorActionPreference = "Stop"

Write-Host "======================================================"
Write-Host "      Dotfiles Installation Script for Windows"
Write-Host "======================================================"

# Function for error handling
function Exit-WithError {
    param(
        [string]$ErrorMessage
    )
    Write-Host "ERROR: $ErrorMessage" -ForegroundColor Red
    Exit 1
}

# Function to check if running as Administrator
function Test-Administrator {
    $currentUser = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $currentUser.IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)
}

# Check if running as Administrator
if (-not (Test-Administrator)) {
    Write-Host "WARNING: This script should be run as Administrator for full functionality." -ForegroundColor Yellow
    $response = Read-Host "Continue anyway? (y/N)"
    if ($response.ToLower() -ne "y") {
        Exit
    }
}

# Function to install dependencies
function Install-Dependencies {
    Write-Host "Installing required dependencies..."

    # Check if winget is installed
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        Write-Host "winget is not installed. Attempting to install winget..."
        try {
            # Install winget via App Installer package
            Invoke-WebRequest -Uri "https://aka.ms/getwinget" -OutFile "$env:TEMP\AppInstaller.msixbundle" -UseBasicParsing
            Add-AppxPackage -Path "$env:TEMP\AppInstaller.msixbundle"
        }
        catch {
            Exit-WithError "Failed to install winget. $($_.Exception.Message)"
        }
    }

    # Install chezmoi or update if already installed
    if (-not (Get-Command chezmoi -ErrorAction SilentlyContinue)) {
        Write-Host "Installing chezmoi using winget..."
        try {
            winget install -e --id twpayne.chezmoi --silent --disable-interactivity --accept-source-agreements --accept-package-agreements
            if ($LASTEXITCODE -notin 0, 0x8A15002B, 0x8A150061) {
                throw "WinGet exited with code $LASTEXITCODE"
            }
            $env:Path += ";$env:LOCALAPPDATA\Microsoft\WinGet\Links"
        }
        catch {
            Exit-WithError "Failed to install chezmoi using winget. $($_.Exception.Message)"
        }
    }
    else {
        Write-Host "chezmoi is already installed"
        try {
            Write-Host "Upgrading chezmoi using winget..."
            winget upgrade -e --id twpayne.chezmoi --silent --disable-interactivity --accept-source-agreements --accept-package-agreements
            if ($LASTEXITCODE -notin 0, 0x8A15002B) {
                throw "WinGet exited with code $LASTEXITCODE"
            }
        }
        catch {
            Write-Host "Warning: Could not upgrade chezmoi using winget. $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
}

# Switch only the dotfiles HTTPS origin after a successful apply.
function Switch-GitRemote {
    $sourceDir = chezmoi source-path
    if ($LASTEXITCODE -ne 0 -or -not $sourceDir) {
        Exit-WithError "Could not find chezmoi source"
    }

    $currentUrl = git -C "$sourceDir" config --local --get remote.origin.url
    if ($currentUrl -match '^https://(lnyousif@)?github\.com/lnyousif/dotfiles(\.git)?$') {
        $sshUrl = "git@github.com:lnyousif/dotfiles.git"
        git -C "$sourceDir" remote set-url origin "$sshUrl"
        if ($LASTEXITCODE -ne 0) {
            Exit-WithError "Failed to switch origin to SSH"
        }
        Write-Host "Origin remote switched to SSH: $sshUrl"
    }
}

# Main installation process
function Install-Dotfiles {
    Write-Host "🤚  This script will setup .dotfiles for you."
    Write-Host "    Press any key to continue or Ctrl+C to abort..."
    $null = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
    Write-Host ""

    Install-Dependencies

    Write-Host "Installing dotfiles with chezmoi..."

    # Create backup of existing configuration
    $backupDir = Join-Path $env:USERPROFILE "dotfiles_backup_$(Get-Date -Format 'yyyyMMdd_HHmmss')"
    Write-Host "Creating backup of existing configuration to $backupDir"
    New-Item -Path $backupDir -ItemType Directory -Force | Out-Null

    # Backup important existing dotfiles (PowerShell profiles and configuration files)
    $filesToBackup = @(
        "$env:USERPROFILE\.gitconfig",
        "$env:USERPROFILE\Documents\WindowsPowerShell\Microsoft.PowerShell_profile.ps1",
        "$env:USERPROFILE\Documents\PowerShell\Microsoft.PowerShell_profile.ps1"
    )

    foreach ($file in $filesToBackup) {
        if (Test-Path $file) {
            try {
                Copy-Item -Path $file -Destination $backupDir -Force
            }
            catch {
                Write-Host "Warning: Failed to backup $file" -ForegroundColor Yellow
            }
        }
    }

    # Initialize and apply chezmoi
    Write-Host "Initializing chezmoi..."
    try {
        chezmoi init https://github.com/lnyousif/dotfiles.git --apply
        if ($LASTEXITCODE -ne 0) {
            throw "chezmoi exited with code $LASTEXITCODE"
        }
    }
    catch {
        Exit-WithError "Failed to initialize and apply chezmoi. $($_.Exception.Message)"
    }
    Switch-GitRemote

    # Perform Windows specific post-installation tasks
    if (Test-Path "$env:USERPROFILE\.windows-settings.ps1") {
        Write-Host "Applying Windows specific settings..."
        try {
            & "$env:USERPROFILE\.windows-settings.ps1"
        }
        catch {
            Write-Host "Warning: Failed to apply some Windows settings" -ForegroundColor Yellow
        }
    }

    Write-Host "======================================================"
    Write-Host "✅ Dotfiles setup complete!" -ForegroundColor Green
    Write-Host "   Backup of previous configuration saved to: $backupDir"
    Write-Host "======================================================"
}

# Run the main function
Install-Dotfiles
