# Load personal functions in Windows PowerShell and PowerShell 7.
$ErrorActionPreference = "Stop"
$documents = [Environment]::GetFolderPath("MyDocuments")
$loader = 'if (Test-Path "$HOME/.myscripts/_functions.ps1") { . "$HOME/.myscripts/_functions.ps1" }'
foreach ($edition in "WindowsPowerShell", "PowerShell") {
    $profileDir = Join-Path $documents $edition
    $profilePath = Join-Path $profileDir "profile.ps1"
    if (-not (Test-Path -LiteralPath $profileDir)) {
        New-Item -ItemType Directory -Path $profileDir -Force | Out-Null
    }
    if (-not (Test-Path -LiteralPath $profilePath) -or (Get-Content -LiteralPath $profilePath) -notcontains $loader) {
        Add-Content -LiteralPath $profilePath -Value "`n$loader"
    }
}
