#!/usr/bin/env bash
# Requests and manages PROPSTAT licenses on this system. Meant to be called by other
# scripts: messages go to stderr, the result to stdout, and the exit code says whether
# it worked.
#
# Usage:
#   license.sh --createlicense --product_sku <sku> --hostname <host> --security_contact <email>
#              [--licenseserver <host>]
#   license.sh --heartbeat [--licenseserver <host>]
#   license.sh --recoverlicense --licensekey <key> --pin <pin> [--licenseserver <host>]
#   license.sh --productaction --product_sku <sku> --product_action_name <action>
#              [--licenseserver <host>]
#   license.sh --deactivatelicense --product_sku <sku> [--licenseserver <host>]
#
# --licenseserver <host>
#   Host name of the license server, default license.propstat.org. For tests:
#   --licenseserver license.propstatstaging.org
#
# --createlicense
#   Requests a new license from the license server (/api/license/getlicense) and adds
#   it to /etc/propstat/global/licenses.yaml (created if missing; existing licenses are
#   kept). Prints the new license key on stdout.
#   If licenses.yaml already holds a license for this product_sku, no license is
#   requested: the file stays unchanged and the existing license key is printed
#   (exit code 0). A license for another product_sku is added to the file.
#
# --heartbeat
#   Sends a heartbeat (/api/license/heartbeat) for every license in
#   /etc/propstat/global/licenses.yaml, with the license's key, product_sku and hostname.
#   Each goes to the server in the license's license_server field (the server that
#   issued it); --licenseserver does not change that. Only licenses without the field
#   go to --licenseserver or the default server. All licenses are tried even if one
#   fails.
#   Prints one line per license on stdout, tab-separated:
#   <product_sku> <hostname> <HTTP code> <answer of the server>
#   Exit code 1 if any heartbeat failed, 2 if there is no license.
#
# --recoverlicense
#   Gets a lost license back from the license server (/api/license/recoverlicense)
#   with its license key and support PIN, and adds it to /etc/propstat/global/licenses.yaml
#   (created if missing). A recovered license for a product_sku that already has a
#   license in the file is not added (one license per product). Prints the license
#   key on stdout.
#
# --productaction
#   Reports a product action (/api/productaction/new) with the license for
#   --product_sku from /etc/propstat/global/licenses.yaml (its key and hostname).
#   --product_action_name: 1-45 characters, letters, digits, "_", "-", ".", ":".
#   Sent to the license's own license_server, as for --heartbeat. Prints one tab-separated line on stdout:
#   <product_sku> <hostname> <HTTP code> <answer of the server>
#   Exit code 1 if the server refused, 2 if there is no license for the product.
#
# --deactivatelicense
#   Deactivates the license for --product_sku from /etc/propstat/global/licenses.yaml at its
#   own license_server (/api/license/deactivate_license, with its key and PIN). The
#   server deactivates every license with this key and PIN; afterwards it rejects all
#   calls with the key. licenses.yaml is not changed. Prints one tab-separated line:
#   <product_sku> <hostname> <HTTP code> <answer of the server>
#   ("License deactivated." or "License already inactive.").
#   Exit code 1 if the server refused, 2 if there is no license for the product.
#
# Files:
#   /etc/propstat/global/licenses.yaml  the licenses of this system, as issued by the
#                                       server (readable by the owner only)
#   /etc/machine-id                     the requester_system_uuid of this system (or
#                                       /var/lib/dbus/machine-id), sent in UUID form
#
# Environment (optional):
#   PROPSTAT_LICENSE_SERVER  host name of the license server, default license.propstat.org
#                            (--licenseserver takes precedence)
#   PROPSTAT_DIR             directory of the files, default /etc/propstat/global
#
# Exit codes: 0 = done, 1 = the server refused or could not be reached,
#             2 = wrong arguments or a local problem (missing tool, file not writable).

set -euo pipefail

LICENSE_SERVER=${PROPSTAT_LICENSE_SERVER:-license.propstat.org}
PROPSTAT_DIR=${PROPSTAT_DIR:-/etc/propstat/global}
LICENSE_FILE=$PROPSTAT_DIR/licenses.yaml
MACHINE_ID_FILES="/etc/machine-id /var/lib/dbus/machine-id"
UA=propstat-license-sh

# Files written by this script hold license keys and support PINs: owner only
umask 077

err() {
    printf 'license.sh: %s\n' "$1" >&2
}

die() {
    err "$1"
    exit "${2:-2}"
}

usage() {
    sed -n '2,/^$/s/^# \{0,1\}//p' "$0" >&2
    exit 2
}

need() {
    command -v "$1" > /dev/null || die "$1 is needed but not installed"
}

# ---------------------------------------------------------------------------
# System UUID and license key
# ---------------------------------------------------------------------------

# Prints this system's requester_system_uuid: the machine ID (32 hexadecimal
# characters, fixed for the life of the installation) in the UUID form 8-4-4-4-12 the
# server requires.
system_uuid() {
    local file id=
    for file in $MACHINE_ID_FILES; do
        if [ -s "$file" ]; then
            id=$(tr -d ' \n' < "$file" | tr '[:upper:]' '[:lower:]')
            break
        fi
    done
    [ -n "$id" ] || die "no machine ID: none of $MACHINE_ID_FILES exists"
    [[ $id =~ ^[0-9a-f]{32}$ ]] || die "$file does not hold a machine ID (32 hexadecimal characters)"
    printf '%s-%s-%s-%s-%s' "${id:0:8}" "${id:8:4}" "${id:12:4}" "${id:16:4}" "${id:20:12}"
}

# new_license_key <system uuid>: SHA-256 (64 hex characters) of "<uuid>-<unix time>"
new_license_key() {
    local input key
    input="$1-$(date +%s)"
    if command -v shasum > /dev/null; then
        key=$(printf '%s' "$input" | shasum -a 256)
    elif command -v sha256sum > /dev/null; then
        key=$(printf '%s' "$input" | sha256sum)
    else
        die "shasum (or sha256sum) is needed but not installed"
    fi
    printf '%s' "${key%% *}"
}

# existing_license_key <product_sku>: prints the key of the first license in
# licenses.yaml for this product_sku; prints nothing if there is none. Reads the format
# the server writes: each entry starts with '  - key: "..."' and has
# '    product_sku: "..."' on a later line.
existing_license_key() {
    [ -s "$LICENSE_FILE" ] || return 0
    awk -v sku="$1" '
        /^  - key: "/ { key = $0; sub(/^  - key: "/, "", key); sub(/"[[:space:]]*$/, "", key); next }
        /^    product_sku: "/ {
            s = $0; sub(/^    product_sku: "/, "", s); sub(/"[[:space:]]*$/, "", s)
            if (s == sku && key != "") { print key; exit }
        }' "$LICENSE_FILE"
}

# licenses_tsv: prints one tab-separated line per license in licenses.yaml:
# <key> <product_sku> <hostname> <license_server> <pin> (empty if missing).
# Reads the format the server writes; these values never contain quotes or tabs.
licenses_tsv() {
    awk '
        function val(line) { sub(/^[^:]*: "/, "", line); sub(/"[[:space:]]*$/, "", line); return line }
        function flush() { if (key != "") printf "%s\t%s\t%s\t%s\t%s\n", key, sku, host, server, pin }
        /^  - key: "/ { flush(); key = val($0); sku = host = server = pin = ""; next }
        /^    pin: "/ { pin = val($0); next }
        /^    product_sku: "/ { sku = val($0); next }
        /^    hostname: "/ { host = val($0); next }
        /^    license_server: "/ { server = val($0); next }
        END { flush() }' "$LICENSE_FILE"
}

is_host_name() {
    [[ $1 =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]
}

# server_for <license_server of a license>: the server to send that license's calls to:
# the license's own server. Only a license without license_server (issued before the
# field existed) uses --licenseserver or the default.
server_for() {
    if [ -n "$1" ]; then
        printf '%s' "$1"
    else
        printf '%s' "$LICENSE_SERVER"
    fi
}

# require_license_file: licenses.yaml exists, is readable and has the expected format
require_license_file() {
    [ -s "$LICENSE_FILE" ] || die "no licenses: $LICENSE_FILE is missing or empty"
    [ -r "$LICENSE_FILE" ] || die "$LICENSE_FILE is not readable (run as root?)"
    [ "$(head -n 1 "$LICENSE_FILE")" = 'licenses:' ] \
        || die "$LICENSE_FILE is not a licenses.yaml (no \"licenses:\" line)"
}

# prepare_license_dir: /etc/propstat/global is writable, and an existing licenses.yaml is one
# this script can add to. Checked before anything is requested from the server.
prepare_license_dir() {
    mkdir -p "$PROPSTAT_DIR" 2>/dev/null || die "cannot create $PROPSTAT_DIR (run as root?)"
    [ -w "$PROPSTAT_DIR" ] || die "$PROPSTAT_DIR is not writable (run as root?)"
    if [ -s "$LICENSE_FILE" ]; then
        [ "$(head -n 1 "$LICENSE_FILE")" = 'licenses:' ] \
            || die "$LICENSE_FILE is not a licenses.yaml (no \"licenses:\" line); left unchanged"
    fi
}

# store_licenses <licenses.yaml from the server> <temporary file>: adds the entries to
# licenses.yaml (they follow its "licenses:" line), or creates it
store_licenses() {
    if [ -s "$LICENSE_FILE" ]; then
        { cat "$LICENSE_FILE"; tail -n +2 "$1"; } > "$2"
    else
        cat "$1" > "$2"
    fi
    mv -f "$2" "$LICENSE_FILE" || die "cannot write $LICENSE_FILE"
}

# post_api <server> <path> <output file> <name=value>...: form POST, prints the HTTP
# code (000 if the server could not be reached)
post_api() {
    local server=$1 path=$2 out=$3 field code args=()
    shift 3
    for field in "$@"; do
        args+=(--data-urlencode "$field")
    done
    code=$(curl -sS -o "$out" -w '%{http_code}' -A "$UA" --connect-timeout 15 --max-time 60 \
        -X POST "${args[@]}" "https://$server$path" 2>/dev/null) || code=000
    printf '%s' "$code"
}

# answer_of <code> <output file> <server>: the server's answer on one line
answer_of() {
    if [ "$1" = 000 ]; then
        printf 'cannot reach https://%s' "$3"
    else
        head -c 300 "$2" | tr '\t\r\n' '   '
    fi
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------

create_license() {
    local product_sku=$1 hostname=$2 security_contact=$3
    local uuid key response code tmp

    need curl
    prepare_license_dir

    # One license per product: if this product_sku already has one, keep it
    key=$(existing_license_key "$product_sku")
    if [ -n "$key" ]; then
        err "a license for $product_sku is already in $LICENSE_FILE; no new license requested"
        printf '%s\n' "$key"
        return 0
    fi

    uuid=$(system_uuid)
    key=$(new_license_key "$uuid")

    response=$(mktemp "$PROPSTAT_DIR/.licenses.yaml.response.XXXXXX")
    tmp=$(mktemp "$PROPSTAT_DIR/.licenses.yaml.new.XXXXXX")
    # shellcheck disable=SC2064  # expand the paths now
    trap "rm -f '$response' '$tmp'" EXIT

    code=$(post_api "$LICENSE_SERVER" /api/license/getlicense "$response" \
        "key=$key" "product_sku=$product_sku" "hostname=$hostname" \
        "security_contact=$security_contact" "requester_system_uuid=$uuid")

    [ "$code" != 000 ] || die "cannot reach https://$LICENSE_SERVER" 1
    if [ "$code" != 200 ]; then
        die "the license server refused the request (HTTP $code): $(head -c 300 "$response")" 1
    fi
    [ "$(head -n 1 "$response")" = 'licenses:' ] \
        || die "the license server did not return a licenses.yaml" 1

    store_licenses "$response" "$tmp"

    err "license for $product_sku on $hostname stored in $LICENSE_FILE"
    printf '%s\n' "$key"
}

heartbeat() {
    local uuid key sku host server code answer count=0 failed=0 out

    need curl
    require_license_file

    uuid=$(system_uuid)
    out=$(mktemp)
    # shellcheck disable=SC2064  # expand the path now
    trap "rm -f '$out'" EXIT

    while IFS=$'\t' read -r key sku host server _ <&3; do
        count=$((count + 1))
        server=$(server_for "$server")
        if [ -z "$sku" ] || [ -z "$host" ] || ! is_host_name "$server"; then
            err "license $count in $LICENSE_FILE lacks product_sku or hostname, or has an invalid license_server; skipped"
            printf '%s\t%s\t%s\t%s\n' "$sku" "$host" 000 "invalid license entry"
            failed=$((failed + 1))
            continue
        fi
        code=$(post_api "$server" /api/license/heartbeat "$out" \
            "license_key=$key" "product_sku=$sku" "hostname=$host" "requester_system_uuid=$uuid")
        answer=$(answer_of "$code" "$out" "$server")
        printf '%s\t%s\t%s\t%s\n' "$sku" "$host" "$code" "$answer"
        case $code in
            2??) ;;
            *)
                err "heartbeat for $sku on $host failed (HTTP $code): $answer"
                failed=$((failed + 1))
                ;;
        esac
    done 3< <(licenses_tsv)

    [ "$count" -gt 0 ] || die "no licenses in $LICENSE_FILE"
    [ "$failed" -eq 0 ] || exit 1
}

recover_license() {
    local key=$1 pin=$2 response kept tmp code existing_skus

    need curl
    [[ $key =~ ^[0-9a-fA-F]{64}$ ]] || die "--licensekey must be 64 hexadecimal characters"
    [[ $pin =~ ^[0-9]{6}$ ]] || die "--pin must be 6 digits"
    prepare_license_dir

    response=$(mktemp "$PROPSTAT_DIR/.licenses.yaml.response.XXXXXX")
    kept=$(mktemp "$PROPSTAT_DIR/.licenses.yaml.kept.XXXXXX")
    tmp=$(mktemp "$PROPSTAT_DIR/.licenses.yaml.new.XXXXXX")
    # shellcheck disable=SC2064  # expand the paths now
    trap "rm -f '$response' '$kept' '$tmp'" EXIT

    code=$(post_api "$LICENSE_SERVER" /api/license/recoverlicense "$response" \
        "license_key=$key" "pin=$pin")
    [ "$code" != 000 ] || die "cannot reach https://$LICENSE_SERVER" 1
    if [ "$code" != 200 ]; then
        die "the license server refused the request (HTTP $code): $(head -c 300 "$response")" 1
    fi
    [ "$(head -n 1 "$response")" = 'licenses:' ] \
        || die "the license server did not return a licenses.yaml" 1

    # One license per product: recovered licenses for a product_sku that already has a
    # license in the file are left out
    existing_skus=
    if [ -s "$LICENSE_FILE" ]; then
        existing_skus=$(licenses_tsv | cut -f2 | tr '\n' ' ')
    fi
    awk -v skip=" $existing_skus " -v kept="$kept" '
        function flush() {
            if (entry == "") return
            if (index(skip, " " sku " ")) {
                printf "license.sh: a license for %s is already in the license file; the recovered one is not added\n", sku > "/dev/stderr"
            } else {
                printf "%s", entry > kept
            }
            entry = ""; sku = ""
        }
        NR == 1 { print > kept; next }
        /^  - key: "/ { flush() }
        /^    product_sku: "/ { sku = $0; sub(/^    product_sku: "/, "", sku); sub(/"[[:space:]]*$/, "", sku) }
        { entry = entry $0 "\n" }
        END { flush() }' "$response"

    if [ "$(wc -l < "$kept" | tr -d ' ')" -le 1 ]; then
        err "nothing added to $LICENSE_FILE"
    else
        store_licenses "$kept" "$tmp"
        err "recovered license stored in $LICENSE_FILE"
    fi
    printf '%s\n' "$key"
}

product_action() {
    local product_sku=$1 action=$2 uuid entry key host server out code answer

    need curl
    require_license_file
    [[ $action =~ ^[A-Za-z0-9_.:-]{1,45}$ ]] \
        || die "--product_action_name must be 1-45 characters: letters, digits, \"_\", \"-\", \".\", \":\""

    entry=$(licenses_tsv | awk -F '\t' -v sku="$product_sku" '$2 == sku { print; exit }')
    [ -n "$entry" ] || die "no license for $product_sku in $LICENSE_FILE"
    IFS=$'\t' read -r key _ host server _ <<< "$entry"
    server=$(server_for "$server")
    is_host_name "$server" || die "the license for $product_sku has an invalid license_server"

    uuid=$(system_uuid)
    out=$(mktemp)
    # shellcheck disable=SC2064  # expand the path now
    trap "rm -f '$out'" EXIT

    code=$(post_api "$server" /api/productaction/new "$out" \
        "license_key=$key" "product_sku=$product_sku" "hostname=$host" \
        "product_action=$action" "requester_system_uuid=$uuid")
    answer=$(answer_of "$code" "$out" "$server")
    printf '%s\t%s\t%s\t%s\n' "$product_sku" "$host" "$code" "$answer"
    case $code in
        2??) ;;
        *) die "product action $action for $product_sku on $host failed (HTTP $code): $answer" 1 ;;
    esac
}

deactivate_license() {
    local product_sku=$1 entry key host server pin out code answer

    need curl
    require_license_file
    entry=$(licenses_tsv | awk -F '\t' -v sku="$product_sku" '$2 == sku { print; exit }')
    [ -n "$entry" ] || die "no license for $product_sku in $LICENSE_FILE"
    IFS=$'\t' read -r key _ host server pin <<< "$entry"
    [[ $pin =~ ^[0-9]{6}$ ]] || die "the license for $product_sku in $LICENSE_FILE has no valid pin"
    server=$(server_for "$server")
    is_host_name "$server" || die "the license for $product_sku has an invalid license_server"

    out=$(mktemp)
    # shellcheck disable=SC2064  # expand the path now
    trap "rm -f '$out'" EXIT

    code=$(post_api "$server" /api/license/deactivate_license "$out" "license_key=$key" "pin=$pin")
    answer=$(answer_of "$code" "$out" "$server")
    printf '%s\t%s\t%s\t%s\n' "$product_sku" "$host" "$code" "$answer"
    case $code in
        2??) ;;
        *) die "deactivating the license for $product_sku on $host failed (HTTP $code): $answer" 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------

command=
product_sku=
hostname=
security_contact=
license_key=
pin=
product_action_name=

# set_command <command>: only one command per call
set_command() {
    [ -z "$command" ] || die "give only one of --createlicense, --heartbeat, --recoverlicense, --productaction and --deactivatelicense"
    command=$1
}

# value <option> <next argument>: the option's value, which must be present
value() {
    [ -n "${2:-}" ] && [ "${2#--}" = "$2" ] || die "$1 needs a value"
    printf '%s' "$2"
}

[ $# -gt 0 ] || usage
while [ $# -gt 0 ]; do
    case $1 in
        --createlicense) set_command create ;;
        --heartbeat) set_command heartbeat ;;
        --recoverlicense) set_command recover ;;
        --productaction) set_command productaction ;;
        --deactivatelicense) set_command deactivate ;;
        --licensekey) license_key=$(value "$1" "${2:-}"); shift ;;
        --licensekey=*) license_key=${1#*=} ;;
        --pin) pin=$(value "$1" "${2:-}"); shift ;;
        --pin=*) pin=${1#*=} ;;
        --product_action_name) product_action_name=$(value "$1" "${2:-}"); shift ;;
        --product_action_name=*) product_action_name=${1#*=} ;;
        --product_sku) product_sku=$(value "$1" "${2:-}"); shift ;;
        --product_sku=*) product_sku=${1#*=} ;;
        --hostname) hostname=$(value "$1" "${2:-}"); shift ;;
        --hostname=*) hostname=${1#*=} ;;
        --security_contact) security_contact=$(value "$1" "${2:-}"); shift ;;
        --security_contact=*) security_contact=${1#*=} ;;
        --licenseserver) LICENSE_SERVER=$(value "$1" "${2:-}"); shift ;;
        --licenseserver=*) LICENSE_SERVER=${1#*=} ;;
        -h | --help) usage ;;
        *) die "unknown argument: $1 (see --help)" ;;
    esac
    shift
done

# A bare host name only: no scheme, port or path (the script adds https:// and the path)
is_host_name "$LICENSE_SERVER" \
    || die "--licenseserver must be a host name such as license.propstatstaging.org, not \"$LICENSE_SERVER\""

case $command in
    create)
        [ -n "$product_sku" ] || die "--createlicense needs --product_sku"
        [ -n "$hostname" ] || die "--createlicense needs --hostname"
        [ -n "$security_contact" ] || die "--createlicense needs --security_contact"
        create_license "$product_sku" "$hostname" "$security_contact"
        ;;
    heartbeat) heartbeat ;;
    recover)
        [ -n "$license_key" ] || die "--recoverlicense needs --licensekey"
        [ -n "$pin" ] || die "--recoverlicense needs --pin"
        recover_license "$license_key" "$pin"
        ;;
    productaction)
        [ -n "$product_sku" ] || die "--productaction needs --product_sku"
        [ -n "$product_action_name" ] || die "--productaction needs --product_action_name"
        product_action "$product_sku" "$product_action_name"
        ;;
    deactivate)
        [ -n "$product_sku" ] || die "--deactivatelicense needs --product_sku"
        deactivate_license "$product_sku"
        ;;
    *) die "no command given (see --help)" ;;
esac
