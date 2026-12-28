# Personal bins may be created later by chezmoi.
$personalBins = @(
    (Join-Path $HOME ".local/bin")
    (Join-Path $HOME ".myscripts/bin")
    (Join-Path $HOME "bin")
)

$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
$currentPath = @($userPath -split ";")
$missing = @($personalBins | Where-Object { $currentPath -notcontains $_ })
if ($missing.Count -gt 0) {
    $newPath = $missing -join ";"
    if ($userPath) { $newPath += ";$userPath" }
    [Environment]::SetEnvironmentVariable("Path", $newPath, "User")
}
