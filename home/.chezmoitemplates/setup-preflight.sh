#!/bin/sh
set -u

printf '\nChezmoi setup status\n'
printf '  profile: %s\n' {{ .setuptype | quote }}
printf '  operating system: %s\n' {{ .osid | quote }}
printf '  setups:\n'
{{ range $name, $enabled := .setups -}}
printf '    [%s] %s\n' {{ if $enabled }}"x"{{ else }}" "{{ end }} {{ $name | quote }}
{{ end -}}
printf '  features:\n'
{{ range $name, $enabled := .features -}}
printf '    [%s] %s\n' {{ if $enabled }}"x"{{ else }}" "{{ end }} {{ $name | quote }}
{{ end -}}

errors=0

{{ if not (has .setuptype (list "basic" "light-dev" "development" "kids" "work")) -}}
printf '  ERROR: setuptype must be basic, light-dev, development, kids, or work (got %s).\n' {{ .setuptype | quote }} >&2
errors=$((errors + 1))
{{ end -}}
{{ if or (not .name) (not .email) -}}
printf '  ERROR: data.name and data.email must both be set.\n' >&2
errors=$((errors + 1))
{{ end -}}
{{ if and (not .features.encryption) (or .features.passman .features.hub .features.node .features.cloudflare .features.k0shub .features.k0snode) -}}
printf '  ERROR: encryption must be enabled when secret-backed features are enabled.\n' >&2
errors=$((errors + 1))
{{ end -}}
{{ if and (not .features.passman) (or .features.hub .features.node .features.cloudflare .features.k0shub .features.k0snode) -}}
printf '  ERROR: passman must be enabled when hub, node, cloudflare, k0shub, or k0snode is enabled.\n' >&2
errors=$((errors + 1))
{{ end -}}
{{ if and .features.cloudflare (not (has .cf_loc (list "sd" "ag" "rm" "bk"))) -}}
printf '  ERROR: cf_loc must be sd, ag, rm, or bk when cloudflare is enabled (got %s).\n' {{ .cf_loc | quote }} >&2
errors=$((errors + 1))
{{ end -}}
{{ if ne .setups.development (or (eq .setuptype "development") (eq .setuptype "work")) -}}
printf '  ERROR: setups.development does not match setuptype %s.\n' {{ .setuptype | quote }} >&2
errors=$((errors + 1))
{{ end -}}
{{ if ne .features.work (eq .setuptype "work") -}}
printf '  ERROR: features.work does not match setuptype %s.\n' {{ .setuptype | quote }} >&2
errors=$((errors + 1))
{{ end -}}
{{ if ne .setups.kids (eq .setuptype "kids") -}}
printf '  ERROR: setups.kids does not match setuptype %s.\n' {{ .setuptype | quote }} >&2
errors=$((errors + 1))
{{ end -}}

if [ "$errors" -gt 0 ]; then
  printf '  Configuration is invalid. Fix ~/.config/chezmoi/chezmoi.toml or rerun chezmoi init.\n' >&2
  exit 1
fi

if [ ! -t 0 ]; then
  :
  {{ if .features.encryption -}}
  if [ ! -s "${HOME}/.config/chezmoi/key.txt" ] && [ -z "${AGE_PASSPHRASE:-}" ]; then
    printf '  ERROR: encryption is enabled, but the age key is missing and AGE_PASSPHRASE is not set for non-interactive apply.\n' >&2
    errors=$((errors + 1))
  fi
  {{ end -}}
  {{ if .features.passman -}}
  if [ -z "${KEEPASSXC_PASSPHRASE:-}" ]; then
    printf '  WARNING: passman is enabled but KEEPASSXC_PASSPHRASE is not set; existing secret files will be preserved and missing secret files will be skipped.\n' >&2
  fi
  {{ end -}}
fi

if [ "$errors" -gt 0 ]; then
  exit 1
fi
