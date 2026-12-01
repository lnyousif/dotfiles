#!/usr/bin/env bash

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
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
    gpg_run "$directory" --import "$data_file" >/dev/null 2>&1

    local primaries available signing
    mapfile -t primaries < <(secret_records "$directory" | awk -F: '$1=="sec"{print $4}')
    mapfile -t available < <(secret_records "$directory" | awk -F: '$1=="ssb" && $2=="yes"{print $4}')
    signing="$(secret_records "$directory" | awk -F: -v subkey="$subkey" '$1=="ssb" && $2=="yes" && $4==subkey && index($3,"s"){print $4}')"

    [[ "${#primaries[@]}" -eq 1 && "${primaries[0]}" == "$primary" ]] ||
        die "Export must contain exactly the assigned primary secret key"
    [[ "${#available[@]}" -eq 1 && "${available[0]}" == "$subkey" ]] ||
        die "Export must contain exactly the assigned secret subkey and no other secret subkeys"
    [[ "$signing" == "$subkey" ]] || die "Assigned subkey cannot sign"

    remove_keyring "$directory"
}

GITHUB_TOKEN_ENTRY="Development/github-gpg-token"

# Prints the GitHub token stored as the password of $GITHUB_TOKEN_ENTRY in KeePassXC.
read_github_token() {
    if [[ -z "${KEEPASSXC_PASSPHRASE:-}" ]]; then
        echo "ERROR: KEEPASSXC_PASSPHRASE is not set, so the GitHub token ($GITHUB_TOKEN_ENTRY) cannot be read from KeePassXC" >&2
        return 1
    fi
    local token
    token="$(chezmoi --source "$REPO" execute-template "{{ (keepassxc \"$GITHUB_TOKEN_ENTRY\").Password }}")" || token=""
    if [[ -z "$token" ]]; then
        echo "ERROR: GitHub token is missing: store a token with the admin:gpg_key scope as the password of KeePassXC entry $GITHUB_TOKEN_ENTRY" >&2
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
    response="$(curl -sS -w '\n%{http_code}' -X "$method" \
        -H "Accept: application/vnd.github+json" \
        -H "X-GitHub-Api-Version: 2022-11-28" \
        -H @<(printf 'Authorization: Bearer %s\n' "$token") \
        "https://api.github.com/$path" "$@")" || return 1
    status="${response##*$'\n'}"
    response="${response%$'\n'*}"
    if [[ "$status" != 2* ]]; then
        echo "GitHub API $method $path failed (HTTP $status): $response" >&2
        return 1
    fi
    printf '%s' "$response"
}

# Replace the GitHub copy of the public key so commits signed by new subkeys show "Verified".
# Errors are reported but never fail enrollment; the upload can be retried on its own.
upload_public_key() {
    local retry="public key not uploaded to GitHub; retry with: scripts/gpg-machines.sh upload-public-key"
    local primary token public_key keys old_ids old_raw id
    primary="$(jq -r '.gpgSigning.primaryFingerprint' "$REGISTRY")"
    token="$(read_github_token)" || { echo "ERROR: $retry" >&2; return 0; }
    public_key="$(render_template_file "$BUNDLES/public.asc")"
    [[ -n "$public_key" ]] || { echo "ERROR: rendered public.asc is empty; $retry" >&2; return 0; }

    # GitHub identifies a GPG key by the last 16 hex digits of the primary fingerprint.
    keys="$(github_api GET user/gpg_keys)" || { echo "ERROR: $retry" >&2; return 0; }
    old_ids="$(jq -r --arg key_id "${primary: -16}" '.[] | select(.key_id == $key_id) | .id' <<<"$keys")"
    old_raw="$(jq -r --arg key_id "${primary: -16}" 'first(.[] | select(.key_id == $key_id) | .raw_key) // empty' <<<"$keys")"

    # GitHub refuses a second copy of the same primary key, so remove the old copy first.
    for id in $old_ids; do
        github_api DELETE "user/gpg_keys/$id" >/dev/null || { echo "ERROR: $retry" >&2; return 0; }
    done

    if jq -n --arg key "$public_key" '{armored_public_key: $key}' |
        github_api POST user/gpg_keys --data-binary @- >/dev/null; then
        echo "Uploaded the updated public key to GitHub"
        return 0
    fi
    echo "ERROR: $retry" >&2

    # Put GitHub's previous copy back so existing commits keep showing "Verified".
    if [[ -n "$old_raw" ]] && jq -n --arg key "$old_raw" '{armored_public_key: $key}' |
        github_api POST user/gpg_keys --data-binary @- >/dev/null; then
        echo "Restored the previous public key on GitHub" >&2
    fi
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
        chezmoi --source "$REPO" decrypt "$BUNDLES/primary.asc.age" |
            gpg_run "$directory" --import >/dev/null 2>&1
    else
        render_template_file "$BUNDLES/primary.asc" |
            gpg_run "$directory" --import >/dev/null 2>&1
    fi

    local rendered_public
    rendered_public="$(mktemp "${TMPDIR:-/tmp}/gpg-public-import.XXXXXX")"
    render_template_file "$BUNDLES/public.asc" >"$rendered_public"
    [[ -s "$rendered_public" ]] || die "Rendered $BUNDLES/public.asc is empty"
    gpg_run "$directory" --import "$rendered_public" >/dev/null 2>&1
    rm -f "$rendered_public"

    local secret_records primary_secret_count
    secret_records="$(gpg_run "$directory" --with-colons --with-fingerprint --list-secret-keys 2>/dev/null)"
    primary_secret_count="$(printf '%s' "$secret_records" | awk -F: '$1=="sec"{n++} END{print n+0}')"
    [[ "$primary_secret_count" -eq 1 ]] ||
        die "Primary backup does not contain only the expected primary private key"

    local before subkey exported
    before="$(gpg_run "$directory" --with-colons --with-fingerprint --list-keys 2>/dev/null |
        awk -F: '$1=="fpr"{print $10}')"
    gpg_run "$directory" --pinentry-mode loopback --passphrase '' \
        --quick-add-key "$primary" ed25519 sign 1y >/dev/null
    subkey="$(gpg_run "$directory" --with-colons --with-fingerprint --list-keys 2>/dev/null |
        awk -F: -v before="$before" '$1=="sub" {in_sub=1;next} $1=="fpr" && in_sub {if(index("\n" before "\n","\n"$10"\n")==0){print $10; exit}}')"
    [[ "$subkey" =~ ^[A-F0-9]{40}$ ]] || die "Failed to create signing subkey"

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
    upload_public_key
    echo "Commit and push the updated registry, public key, and encrypted bundle before enrolling another machine."
}

current_os() {
    case "$(uname -s)" in
        Linux*) echo linux ;;
        Darwin*) echo darwin ;;
        *) die "Unsupported operating system" ;;
    esac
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

    local machine_os subkey primary
    machine_os="$(jq -r --arg machine "$machine" '.gpgSigning.machines[$machine].os // empty' "$REGISTRY")"
    subkey="$(jq -r --arg machine "$machine" '.gpgSigning.machines[$machine].fingerprint // empty' "$REGISTRY")"
    primary="$(jq -r '.gpgSigning.primaryFingerprint' "$REGISTRY")"
    [[ -n "$machine_os" ]] || die "Unknown machine ID: $machine (see: gpg-machines.sh list)"

    [[ "$machine_os" == "$(current_os)" ]] ||
        die "Machine ID $machine is enrolled for $machine_os, not $(current_os); run 'chezmoi init' to pick another ID"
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
    gpg_run "$home" --import "$rendered_public" >/dev/null 2>&1
    rm -f "$rendered_public"

    if ! secret_records "$home" | awk -F: -v subkey="$subkey" '$1=="ssb" && $2=="yes" && $4==subkey{found=1} END{exit !found}'; then
        local exported
        exported="$(mktemp "${TMPDIR:-/tmp}/gpg-subkey-import.XXXXXX")"
        chezmoi --source "$REPO" decrypt "$BUNDLES/$machine.asc.age" >"$exported"
        validate_bundle "$exported" "$primary" "$subkey"
        gpg_run "$home" --import "$exported" >/dev/null 2>&1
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
  gpg-machines.sh upload-public-key
EOF
}

main() {
    [[ $# -gt 0 ]] || {
        usage
        exit 1
    }
    require_tools

    local command="$1"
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
