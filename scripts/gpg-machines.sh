#!/usr/bin/env bash

set +x  # Never trace the KeePassXC password or GitHub authorization header.
set -euo pipefail

# Handle BASH_SOURCE not being set in certain contexts (e.g., command substitution)
_this_script="${BASH_SOURCE[0]:-${0}}"
if [[ -z "${_this_script}" ]]; then
    echo "Error: Unable to determine script location" >&2
    exit 1
fi

REPO="$(cd "$(dirname "${_this_script}")/.." && pwd)"
REGISTRY="$REPO/home/.chezmoidata/gpg-signing.json"
BUNDLES="$REPO/home/.chezmoitemplates/gpg-keys"

die() {
    echo "Error: $*" >&2
    exit 1
}

require_tools() {
    local tool
    for tool in gpg gpgconf chezmoi jq curl; do
        command -v "$tool" >/dev/null 2>&1 || die "Required command is not installed: $tool"
    done
}

check_machine() {
    [[ "$1" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || die "Machine IDs must contain 1-63 lowercase letters, digits, or hyphens"
    case "$1" in
        primary|public|revocation) die "Machine ID is reserved: $1" ;;
    esac
}

encrypt_stdin() {
    chezmoi --source "$REPO" encrypt
}

render_template_file() {
    local template_path="$1"
    chezmoi --source "$REPO" execute-template <"$template_path"
}

atomic_file() {
    local destination="$1"
    mkdir -p "$(dirname "$destination")"
    local temporary
    temporary="$(mktemp "$(dirname "$destination")/.${destination##*/}.XXXXXX")"
    cat >"$temporary"
    chmod 600 "$temporary"
    mv -f "$temporary" "$destination"
}

secret_records() {
    gpg --homedir "$1" --batch --with-colons --with-fingerprint --list-secret-keys 2>/dev/null |
        awk -F: '
            $1=="sec" || $1=="ssb" {
                type=$1
                capabilities=$12
                available=(length($15)>0 && $15=="+")
                ready=0
            }
            $1=="fpr" && ready==0 {
                print type ":" (available?"yes":"no") ":" capabilities ":" $10
                ready=1
            }
        '
}

gpg_run() {
    gpg --homedir "$1" --batch "${@:2}"
}

is_keybox_sql_error() {
    local error_file="$1"
    grep -Eq 'SQL library used incorrectly|keydb_get_keyblock failed|error writing keyring '\''\[keyboxd\]'\''' "$error_file"
}

repair_keybox_state() {
    local home="$1"
    gpgconf --homedir "$home" --kill all >/dev/null 2>&1 || true
    local keybox_dir="$home/public-keys.d"
    [[ -d "$keybox_dir" ]] || return 0
    rm -f "$keybox_dir/pubring.db.lock"
    find "$keybox_dir" -maxdepth 1 -type f -name '.#lk*' -delete 2>/dev/null || true
}

import_key_with_repair() {
    local home="$1"
    local import_file="$2"
    local label="$3"
    local error_file
    error_file="$(mktemp "${TMPDIR:-/tmp}/gpg-import-error.XXXXXX")"

    if gpg_run "$home" --import "$import_file" >/dev/null 2>"$error_file"; then
        rm -f "$error_file"
        return 0
    fi

    if is_keybox_sql_error "$error_file"; then
        echo "Warning: Detected GPG keybox lock/SQL error while importing $label; attempting repair and retry." >&2
        repair_keybox_state "$home"
        if gpg_run "$home" --import "$import_file" >/dev/null 2>"$error_file"; then
            rm -f "$error_file"
            return 0
        fi
    fi

    local details
    details="$(cat "$error_file" 2>/dev/null || true)"
    rm -f "$error_file"
    die "Failed to import $label${details:+: $details}"
}

make_keyring() {
    local directory
    directory="$(mktemp -d "${TMPDIR:-/tmp}/chezmoi-gpg-authority.XXXXXX")"
    chmod 700 "$directory"
    printf '%s' "$directory"
}

remove_keyring() {
    local directory="$1"
    gpgconf --homedir "$directory" --kill all >/dev/null 2>&1 || true
    rm -rf "$directory"
}

validate_bundle() {
    local data_file="$1"
    local primary="$2"
    local subkey="$3"
    local directory
    directory="$(make_keyring)"
    import_key_with_repair "$directory" "$data_file" "bundle validation data"

    local primary_count primary_value available_count available_value signing
    primary_count="$(secret_records "$directory" | awk -F: '$1=="sec"{n++} END{print n+0}')"
    primary_value="$(secret_records "$directory" | awk -F: '$1=="sec"{print $4; exit}')"
    available_count="$(secret_records "$directory" | awk -F: '$1=="ssb" && $2=="yes"{n++} END{print n+0}')"
    available_value="$(secret_records "$directory" | awk -F: '$1=="ssb" && $2=="yes"{print $4; exit}')"
    signing="$(secret_records "$directory" | awk -F: -v subkey="$subkey" '$1=="ssb" && $2=="yes" && $4==subkey && index($3,"s"){print $4}')"

    [[ "$primary_count" -eq 1 && "$primary_value" == "$primary" ]] ||
        die "Export must contain exactly the assigned primary secret key"
    [[ "$available_count" -eq 1 && "$available_value" == "$subkey" ]] ||
        die "Export must contain exactly the assigned secret subkey and no other secret subkeys"
    [[ "$signing" == "$subkey" ]] || die "Assigned subkey cannot sign"

    remove_keyring "$directory"
}

GITHUB_TOKEN_ENTRY="Secrets/github-token"

# Prints the GitHub token stored as the password of $GITHUB_TOKEN_ENTRY in KeePassXC.
read_github_token() {
    if [[ -z "${KEEPASSXC_PASSPHRASE:-}" ]]; then
        echo "ERROR: KEEPASSXC_PASSPHRASE is not set, so the GitHub token ($GITHUB_TOKEN_ENTRY) cannot be read from KeePassXC" >&2
        return 1
    fi
    local token
    token="$(chezmoi --source "$REPO" execute-template "{{ (keepassxc \"$GITHUB_TOKEN_ENTRY\").Password | trim }}")" || token=""
    if [[ -z "$token" ]]; then
        echo "ERROR: GitHub token is missing: store a token with the admin:gpg_key scope as the password of KeePassXC entry $GITHUB_TOKEN_ENTRY" >&2
        return 1
    fi
    if [[ "$token" == *[[:space:]]* || "$token" == *[[:cntrl:]]* ]]; then
        echo "ERROR: Store only the token in the Password field of $GITHUB_TOKEN_ENTRY" >&2
        return 1
    fi
    printf '%s' "$token"
}

# github_api METHOD PATH [curl args...]: prints the response body; reports non-2xx responses.
# Uses $token from the caller. The header is passed through a file descriptor so the token
# never appears in the process list.
github_api() {
    local method="$1" path="$2" response status
    shift 2
    response="$(curl -q -sS -w '\n%{http_code}' -X "$method" \
        -H "Accept: application/vnd.github+json" \
        -H "X-GitHub-Api-Version: 2022-11-28" \
        -H @<(printf 'Authorization: Bearer %s\n' "$token") \
        "https://api.github.com/$path" "$@")" || return 1
    status="${response##*$'\n'}"
    response="${response%$'\n'*}"
    if [[ "$status" == 401 ]]; then
        echo "ERROR: GitHub rejected the token from $GITHUB_TOKEN_ENTRY (HTTP 401). Check the saved password and token expiry." >&2
        return 1
    elif [[ "$status" != 2* ]]; then
        echo "GitHub API $method $path failed (HTTP $status): $response" >&2
        return 1
    fi
    printf '%s' "$response"
}

# Inspect the actual armor without importing anything into the user's keyring.
public_key_subkeys() {
    local armor="$1" primary="$2"
    [[ "$armor" == "-----BEGIN PGP PUBLIC KEY BLOCK-----"* ]] || return 1
    gpg --batch --with-colons --with-fingerprint --with-subkey-fingerprint \
        --list-options show-unusable-subkeys --show-keys <<<"$armor" |
        awk -F: -v primary="$primary" '
            $1=="sec" || $1=="ssb" {bad=1}
            $1=="pub" || $1=="sub" {type=$1; next}
            $1=="fpr" && type=="pub" {count++; if ($10!=primary) bad=1; type=""}
            $1=="fpr" && type=="sub" {print $10; type=""}
            END {if (bad || count!=1 || type!="") exit 1}
        '
}

# Match only this primary. Never treat a failed lookup as an empty account.
github_public_key() {
    local primary="$1" keys page=1 match
    while true; do
        keys="$(github_api GET "user/gpg_keys?per_page=100&page=$page")" || return 1
        match="$(jq -r --arg id "${primary: -16}" '
            if type != "array" then error("Invalid GitHub key list") else . end |
            map(select(.key_id == $id)) |
            if length > 1 then error("Ambiguous GitHub key ID") else .[0] // empty end
        ' <<<"$keys")" || return 1
        if [[ -n "$match" ]]; then
            printf '%s' "$match"
            return 0
        fi
        jq -e 'length == 100' <<<"$keys" >/dev/null || return 0
        page=$((page + 1))
    done
}

# GitHub's subkey IDs and the fingerprints in its backup must agree.
github_subkeys() {
    local key="$1" primary="$2" raw fingerprints
    raw="$(jq -er '.raw_key | select(type=="string" and length>0)' <<<"$key")" || return 1
    fingerprints="$(public_key_subkeys "$raw" "$primary")" || return 1
    jq -e --arg fingerprints "$fingerprints" '
        (.subkeys | map(.key_id | ascii_upcase) | sort) ==
        ($fingerprints | split("\n") | map(.[-16:]) | sort)
    ' <<<"$key" >/dev/null || return 1
    printf '%s' "$fingerprints"
}

require_subkeys() {
    local expected="$1" actual="$2" fingerprint
    while IFS= read -r fingerprint; do
        [[ -n "$fingerprint" ]] || continue
        if ! grep -Fqx -- "$fingerprint" <<<"$actual"; then
            echo "ERROR: $3 is missing subkey $fingerprint" >&2
            return 1
        fi
    done <<<"$expected"
}

# Upload errors are nonfatal during enrollment, but explicit retries return failure.
upload_public_key() {
    local primary token public_key proposed registered old old_raw previous id backup_dir backup current actual
    primary="$(jq -er '.gpgSigning.primaryFingerprint' "$REGISTRY")" || return 1
    token="$(read_github_token)" || return 1
    public_key="$(render_template_file "$BUNDLES/public.asc")" || return 1
    proposed="$(public_key_subkeys "$public_key" "$primary")" || {
        echo "ERROR: Invalid public.asc or wrong primary fingerprint" >&2
        return 1
    }
    registered="$(jq -er '.gpgSigning.machines[].fingerprint' "$REGISTRY")" || return 1
    require_subkeys "$registered" "$proposed" "public.asc" || return 1

    old="$(github_public_key "$primary")" || return 1
    if [[ -n "$old" ]]; then
        previous="$(github_subkeys "$old" "$primary")" || {
            echo "ERROR: Cannot validate GitHub's existing public key; refusing deletion" >&2
            return 1
        }
        require_subkeys "$previous" "$proposed" "public.asc" || return 1
        old_raw="$(jq -er '.raw_key' <<<"$old")" || return 1
        if [[ "${old_raw//$'\r'/}" == "${public_key//$'\r'/}" ]]; then
            echo "GitHub public key already verified"
            return 0
        fi

        id="$(jq -er '.id | select(type=="number" and .>0)' <<<"$old")" || return 1
        backup_dir="$HOME/.config/chezmoi/gpg-backups"
        mkdir -p "$backup_dir" || return 1
        backup="$(mktemp "$backup_dir/$primary-$id.XXXXXX")" || return 1
        printf '%s\n' "$old_raw" >"$backup" && cmp -s "$backup" - <<<"$old_raw" || {
            echo "ERROR: Could not save GitHub public key; refusing deletion" >&2
            return 1
        }
        echo "Previous GitHub public key saved to $backup"
        github_api DELETE "user/gpg_keys/$id" >/dev/null || return 1
    fi

    if ! jq -n --arg key "$public_key" '{armored_public_key: $key}' |
        github_api POST user/gpg_keys --data-binary @- >/dev/null; then
        if [[ -n "$old" ]]; then
            if jq -Rs '{armored_public_key: .}' "$backup" |
                github_api POST user/gpg_keys --data-binary @- >/dev/null; then
                echo "Restored the previous public key on GitHub" >&2
            else
                echo "ERROR: Restore failed. Recover the previous key from $backup" >&2
            fi
        fi
        return 1
    fi

    # Read back GitHub's copy. An uncertain result is not permission to delete again.
    current="$(github_public_key "$primary")" || return 1
    actual="$(github_subkeys "$current" "$primary")" || {
        echo "ERROR: Could not verify the uploaded GitHub public key" >&2
        return 1
    }
    require_subkeys "$proposed" "$actual" "GitHub's uploaded key" || return 1
    echo "Uploaded and verified the updated public key on GitHub"
}

public_subkeys() {
    gpg_run "$1" --with-colons --with-fingerprint --list-keys 2>/dev/null |
        awk -F: '
            $1=="sub" {in_sub=1; next}
            $1=="fpr" && in_sub {print $10; in_sub=0}
        '
}

enroll_machine() {
    local machine="$1"
    local os_name="$2"
    check_machine "$machine"

    local primary
    primary="$(jq -r '.gpgSigning.primaryFingerprint' "$REGISTRY")"
    [[ "$primary" =~ ^[A-F0-9]{40}$ ]] || die "Primary identity must be created outside this script before machine enrollment"
    [[ -f "$BUNDLES/primary.asc.age" || -f "$BUNDLES/primary.asc" ]] ||
        die "Missing primary key bundle ($BUNDLES/primary.asc.age or $BUNDLES/primary.asc)"
    [[ -f "$BUNDLES/public.asc" ]] || die "Missing $BUNDLES/public.asc"
    [[ "$(jq -r --arg machine "$machine" '.gpgSigning.machines[$machine] // empty' "$REGISTRY")" == "" ]] ||
        die "Machine already enrolled; refusing to replace its subkey"

    local directory
    directory="$(make_keyring)"
    if [[ -f "$BUNDLES/primary.asc.age" ]]; then
        local decrypted_primary
        decrypted_primary="$(mktemp "${TMPDIR:-/tmp}/gpg-primary-import.XXXXXX")"
        if ! chezmoi --source "$REPO" decrypt "$BUNDLES/primary.asc.age" >"$decrypted_primary"; then
            rm -f "$decrypted_primary"
            die "Failed to decrypt primary key bundle from $BUNDLES/primary.asc.age"
        fi
        import_key_with_repair "$directory" "$decrypted_primary" "primary key bundle from $BUNDLES/primary.asc.age"
        rm -f "$decrypted_primary"
    else
        local rendered_primary
        rendered_primary="$(mktemp "${TMPDIR:-/tmp}/gpg-primary-import.XXXXXX")"
        render_template_file "$BUNDLES/primary.asc" >"$rendered_primary"
        if [[ ! -s "$rendered_primary" ]]; then
            rm -f "$rendered_primary"
            die "Rendered $BUNDLES/primary.asc is empty; ensure KEEPASSXC_PASSPHRASE is set"
        fi
        import_key_with_repair "$directory" "$rendered_primary" "rendered primary key from $BUNDLES/primary.asc"
        rm -f "$rendered_primary"
    fi

    local rendered_public
    rendered_public="$(mktemp "${TMPDIR:-/tmp}/gpg-public-import.XXXXXX")"
    render_template_file "$BUNDLES/public.asc" >"$rendered_public"
    [[ -s "$rendered_public" ]] || die "Rendered $BUNDLES/public.asc is empty"
    import_key_with_repair "$directory" "$rendered_public" "public key from $BUNDLES/public.asc"
    rm -f "$rendered_public"

    local secret_records primary_secret_count
    secret_records="$(gpg_run "$directory" --with-colons --with-fingerprint --list-secret-keys 2>/dev/null)"
    primary_secret_count="$(printf '%s' "$secret_records" | awk -F: '$1=="sec"{n++} END{print n+0}')"
    [[ "$primary_secret_count" -eq 1 ]] ||
        die "Primary backup does not contain only the expected primary private key"

    local before after subkey exported
    before="$(gpg_run "$directory" --with-colons --with-fingerprint --list-keys 2>/dev/null |
        awk -F: '$1=="fpr"{print $10}')"
    gpg_run "$directory" --pinentry-mode loopback --passphrase '' \
        --quick-add-key "$primary" ed25519 sign 1y >/dev/null
    after="$(gpg_run "$directory" --with-colons --with-fingerprint --list-keys 2>/dev/null |
        awk -F: '$1=="sub" {in_sub=1;next} $1=="fpr" && in_sub {print $10; in_sub=0}')"
    subkey=""
    while IFS= read -r candidate; do
        [[ -n "$candidate" ]] || continue
        if ! printf '%s\n' "$before" | grep -Fqx -- "$candidate"; then
            subkey="$candidate"
            break
        fi
    done <<< "$after"
    [[ "$subkey" =~ ^[A-F0-9]{40}$ ]] || die "Failed to create signing subkey"

    local expected actual
    expected="$(jq -r '.gpgSigning.machines // {} | to_entries[] | .value.fingerprint' "$REGISTRY")"
    actual="$(public_subkeys "$directory")"
    while IFS= read -r known_subkey; do
        [[ -n "$known_subkey" ]] || continue
        if ! printf '%s\n' "$actual" | grep -Fqx -- "$known_subkey"; then
            die "Refusing to rewrite public key: existing machine subkey $known_subkey would be missing"
        fi
    done <<< "$expected"
    printf '%s\n' "$actual" | grep -Fqx -- "$subkey" ||
        die "Refusing to rewrite public key: newly created subkey $subkey is missing"

    exported="$(mktemp "${TMPDIR:-/tmp}/gpg-subkey-export.XXXXXX")"
    gpg_run "$directory" --armor --export-secret-subkeys "$subkey!" >"$exported"
    validate_bundle "$exported" "$primary" "$subkey"

    encrypt_stdin <"$exported" | atomic_file "$BUNDLES/$machine.asc.age"
    gpg_run "$directory" --armor --export "$primary" |
        atomic_file "$BUNDLES/public.asc"
    jq --arg machine "$machine" --arg os "$os_name" --arg fingerprint "$subkey" \
        '.gpgSigning.machines[$machine]={os:$os,fingerprint:$fingerprint}' "$REGISTRY" |
        atomic_file "$REGISTRY"

    rm -f "$exported"
    remove_keyring "$directory"
    echo "Enrolled $machine $subkey"
    upload_public_key || echo "ERROR: GitHub upload failed or unverified; retry with: scripts/gpg-machines.sh upload-public-key" >&2
    echo "Commit and push the updated registry, public key, and encrypted bundle before enrolling another machine."
}

current_os() {
    case "$(uname -s)" in
        Linux*) echo linux ;;
        Darwin*) echo darwin ;;
        *) die "Unsupported operating system" ;;
    esac
}

resolve_machine_for_setup() {
    local machine="$1"
    local os_name="$2"
    local machine_os scoped_machine scoped_os
    machine_os="$(jq -r --arg machine "$machine" '.gpgSigning.machines[$machine].os // empty' "$REGISTRY")"
    scoped_machine="${machine}-${os_name}"
    scoped_os="$(jq -r --arg machine "$scoped_machine" '.gpgSigning.machines[$machine].os // empty' "$REGISTRY")"

    if [[ -z "$machine_os" ]]; then
        if [[ "$scoped_os" == "$os_name" ]]; then
            printf '%s' "$scoped_machine"
        else
            printf '%s' "$machine"
        fi
        return
    fi

    if [[ "$machine_os" == "$os_name" ]]; then
        printf '%s' "$machine"
        return
    fi

    check_machine "$scoped_machine"
    if [[ -n "$scoped_os" && "$scoped_os" != "$os_name" ]]; then
        die "Machine IDs $machine and $scoped_machine are both registered for different operating systems"
    fi
    printf '%s' "$scoped_machine"
}

resolve_machine_for_import() {
    local machine="$1"
    local os_name="$2"
    local machine_os scoped_machine scoped_os
    machine_os="$(jq -r --arg machine "$machine" '.gpgSigning.machines[$machine].os // empty' "$REGISTRY")"
    scoped_machine="${machine}-${os_name}"
    scoped_os="$(jq -r --arg machine "$scoped_machine" '.gpgSigning.machines[$machine].os // empty' "$REGISTRY")"

    if [[ -z "$machine_os" ]]; then
        if [[ "$scoped_os" == "$os_name" ]]; then
            printf '%s' "$scoped_machine"
        else
            printf '%s' "$machine"
        fi
        return
    fi

    if [[ "$machine_os" == "$os_name" ]]; then
        printf '%s' "$machine"
        return
    fi

    if [[ "$scoped_os" == "$os_name" ]]; then
        printf '%s' "$scoped_machine"
        return
    fi

    die "Machine ID $machine is enrolled for $machine_os, not $os_name; run setup-machine with $scoped_machine to enroll this OS"
}

# Machines registered for this OS can be reused; the others are listed for reference only.
list_machines() {
    local os_name
    os_name="$(current_os)"
    jq -r --arg os "$os_name" '
        .gpgSigning.machines // {} | to_entries | sort_by(.value.os != $os, .key)[]
        | [(if .value.os == $os then "*" else " " end), .key, .value.os, .value.fingerprint] | @tsv
    ' "$REGISTRY" | while IFS=$'\t' read -r mark name os fingerprint; do
        printf '%s %-32s %-8s %s\n' "$mark" "$name" "$os" "$fingerprint"
    done
    echo "(* = usable on this $os_name install)"
}

get_gpg_home() {
    gpgconf --list-dirs homedir | tr -d '\r'
}

import_machine() {
    local machine="$1"
    check_machine "$machine"
    local os_name
    os_name="$(current_os)"
    machine="$(resolve_machine_for_import "$machine" "$os_name")"

    local machine_os subkey primary
    machine_os="$(jq -r --arg machine "$machine" '.gpgSigning.machines[$machine].os // empty' "$REGISTRY")"
    subkey="$(jq -r --arg machine "$machine" '.gpgSigning.machines[$machine].fingerprint // empty' "$REGISTRY")"
    primary="$(jq -r '.gpgSigning.primaryFingerprint' "$REGISTRY")"
    [[ -n "$machine_os" ]] || die "Unknown machine ID: $machine (see: gpg-machines.sh list)"

    [[ "$machine_os" == "$os_name" ]] ||
        die "Machine ID $machine is enrolled for $machine_os, not $os_name; run 'chezmoi init' to pick another ID"
    [[ "$subkey" =~ ^[A-F0-9]{40}$ ]] || die "Invalid subkey fingerprint in registry"
    [[ -f "$BUNDLES/public.asc" ]] || die "Missing $BUNDLES/public.asc"

    local home
    home="$(get_gpg_home)"
    mkdir -p "$home"
    chmod 700 "$home"
    if secret_records "$home" | awk -F: -v subkey="$subkey" '$1=="ssb" && $2=="yes" && $4==subkey{found=1} END{exit !found}'; then
        echo "Signing subkey ready: $machine $subkey"
        return 0
    fi

    local rendered_public
    rendered_public="$(mktemp "${TMPDIR:-/tmp}/gpg-public-import.XXXXXX")"
    render_template_file "$BUNDLES/public.asc" >"$rendered_public"
    [[ -s "$rendered_public" ]] || die "Rendered $BUNDLES/public.asc is empty"
    import_key_with_repair "$home" "$rendered_public" "public key from $BUNDLES/public.asc"
    rm -f "$rendered_public"

    if ! secret_records "$home" | awk -F: -v subkey="$subkey" '$1=="ssb" && $2=="yes" && $4==subkey{found=1} END{exit !found}'; then
        local exported
        exported="$(mktemp "${TMPDIR:-/tmp}/gpg-subkey-import.XXXXXX")"
        chezmoi --source "$REPO" decrypt "$BUNDLES/$machine.asc.age" >"$exported"
        validate_bundle "$exported" "$primary" "$subkey"
        import_key_with_repair "$home" "$exported" "subkey bundle from $BUNDLES/$machine.asc.age"
        rm -f "$exported"
    fi

    secret_records "$home" | awk -F: -v subkey="$subkey" '$1=="ssb" && $2=="yes" && $4==subkey{found=1} END{exit !found}' ||
        die "Assigned private signing subkey is unavailable after import"
    echo "Signing subkey ready: $machine $subkey"
}

setup_machine() {
    local machine="$1"
    check_machine "$machine"

    local primary
    primary="$(jq -r '.gpgSigning.primaryFingerprint' "$REGISTRY")"
    [[ "$primary" =~ ^[A-F0-9]{40}$ ]] || die "Primary identity must be provisioned externally before machine setup"

    local os_name registered_os
    os_name="$(current_os)"
    machine="$(resolve_machine_for_setup "$machine" "$os_name")"
    registered_os="$(jq -r --arg machine "$machine" '.gpgSigning.machines[$machine].os // empty' "$REGISTRY")"
    if [[ -z "$registered_os" ]]; then
        enroll_machine "$machine" "$os_name"
    elif [[ "$registered_os" != "$os_name" ]]; then
        die "Machine ID $machine is enrolled for $registered_os, not $os_name; run 'chezmoi init' to pick another ID"
    fi

    import_machine "$machine"
    local home subkey
    home="$(get_gpg_home)"
    subkey="$(jq -r --arg machine "$machine" '.gpgSigning.machines[$machine].fingerprint' "$REGISTRY")"
    printf 'chezmoi signing preflight' |
        gpg_run "$home" --local-user "$subkey!" --detach-sign >/dev/null
    echo "Signing subkey ready: $machine $subkey"
}

usage() {
    cat <<'EOF'
Usage:
  gpg-machines.sh list
  gpg-machines.sh setup-machine --machine MACHINE
  gpg-machines.sh import-machine --machine MACHINE
  gpg-machines.sh check-token
  gpg-machines.sh upload-public-key

If MACHINE is already registered for another OS, setup/import automatically
uses MACHINE-<os> (for example, MACHINE-darwin) when available.
EOF
}

main() {
    [[ $# -gt 0 ]] || {
        usage
        exit 1
    }
    require_tools

    local command="$1"
    if [[ "$command" == "check-token" ]]; then
        local token login
        token="$(read_github_token)" || return 1
        login="$(github_api GET user | jq -er '.login | select(type=="string" and length>0)')" || return 1
        echo "GitHub authenticated as $login using $GITHUB_TOKEN_ENTRY"
        return 0
    fi
    if [[ "$command" == "list" ]]; then
        list_machines
        return 0
    fi
    shift
    local machine=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --machine) machine="$2"; shift 2 ;;
            *) die "Unknown argument: $1" ;;
        esac
    done

    lock="$REPO/.gpg-enrollment.lock"
    if ! mkdir -m 700 "$lock" 2>/dev/null; then
        if [[ -f "$lock/pid" ]]; then
            local lock_pid
            lock_pid="$(cat "$lock/pid" 2>/dev/null || true)"
            if [[ -n "$lock_pid" ]] && kill -0 "$lock_pid" 2>/dev/null; then
                die "Another GPG setup is running (pid $lock_pid)."
            fi
        fi
        rm -rf "$lock"
        mkdir -m 700 "$lock" || die "Failed to recover stale .gpg-enrollment.lock"
    fi
    printf '%s\n' "$$" >"$lock/pid"
    trap "rm -f '$lock/pid' 2>/dev/null || true; rmdir '$lock' 2>/dev/null || true" EXIT

    case "$command" in
        setup-machine)
            [[ -n "$machine" ]] ||
                die "setup-machine requires --machine"
            setup_machine "$machine"
            ;;
        import-machine)
            [[ -n "$machine" ]] || die "import-machine requires --machine"
            import_machine "$machine"
            ;;
        upload-public-key)
            upload_public_key
            ;;
        *)
            usage
            die "Unknown command: $command"
            ;;
    esac
}

main "$@"
