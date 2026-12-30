$ErrorActionPreference = "Stop"

Write-Host ""
Write-Host "Chezmoi setup status"
Write-Host "  profile: {{ .setuptype }}"
Write-Host "  operating system: {{ .osid }}"
Write-Host "  setups:"
{{ range $name, $enabled := .setups -}}
Write-Host "    [{{ if $enabled }}x{{ else }} {{ end }}] {{ $name }}"
{{ end -}}
Write-Host "  features:"
{{ range $name, $enabled := .features -}}
Write-Host "    [{{ if $enabled }}x{{ else }} {{ end }}] {{ $name }}"
{{ end -}}

$errors = 0

{{ if not (has .setuptype (list "basic" "light-dev" "development" "kids" "work")) -}}
Write-Host "ERROR: setuptype must be basic, light-dev, development, kids, or work (got {{ .setuptype }})." -ForegroundColor Red
$errors++
{{ end -}}
{{ if or (not .name) (not .email) -}}
Write-Host "ERROR: data.name and data.email must both be set." -ForegroundColor Red
$errors++
{{ end -}}
{{ if and (not .features.encryption) (or .features.passman .features.hub .features.node .features.cloudflare .features.k0shub .features.k0snode) -}}
Write-Host "ERROR: encryption must be enabled when secret-backed features are enabled." -ForegroundColor Red
$errors++
{{ end -}}
{{ if and (not .features.passman) (or .features.hub .features.node .features.cloudflare .features.k0shub .features.k0snode) -}}
Write-Host "ERROR: passman must be enabled when hub, node, cloudflare, k0shub, or k0snode is enabled." -ForegroundColor Red
$errors++
{{ end -}}
{{ if and .features.cloudflare (not (has .cf_loc (list "sd" "ag" "rm" "bk"))) -}}
Write-Host "ERROR: cf_loc must be sd, ag, rm, or bk when cloudflare is enabled (got {{ .cf_loc }})." -ForegroundColor Red
$errors++
{{ end -}}
{{ if ne .setups.development (or (eq .setuptype "development") (eq .setuptype "work")) -}}
Write-Host "ERROR: setups.development does not match setuptype {{ .setuptype }}." -ForegroundColor Red
$errors++
{{ end -}}
{{ if ne .features.work (eq .setuptype "work") -}}
Write-Host "ERROR: features.work does not match setuptype {{ .setuptype }}." -ForegroundColor Red
$errors++
{{ end -}}
{{ if ne .setups.kids (eq .setuptype "kids") -}}
Write-Host "ERROR: setups.kids does not match setuptype {{ .setuptype }}." -ForegroundColor Red
$errors++
{{ end -}}

if ($errors -gt 0) {
    throw "Configuration is invalid. Fix ~/.config/chezmoi/chezmoi.toml or rerun chezmoi init."
}

{{ if .features.encryption -}}
if ([Console]::IsInputRedirected -and
    -not (Test-Path "$HOME/.config/chezmoi/key.txt") -and
    -not $env:AGE_PASSPHRASE) {
    throw "Encryption is enabled, but the age key is missing and AGE_PASSPHRASE is not set."
}
{{ end -}}
{{ if .features.passman -}}
if (-not $env:KEEPASSXC_PASSPHRASE) {
    Write-Warning "Passman is enabled but KEEPASSXC_PASSPHRASE is not set; existing secret files will be preserved and missing secret files will be skipped."
}
{{ end -}}
