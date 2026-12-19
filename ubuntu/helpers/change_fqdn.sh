#!/bin/sh
set -eu

# Show the machine's fully qualified domain name (FQDN) as hostname and domain,
# and optionally change them.
#
# The hostname is set with hostnamectl; the domain lives in /etc/hosts, on the
# 127.0.1.1 line ("127.0.1.1 host.example.com host"), as Ubuntu expects.
# Nothing here queries DNS, so a slow resolver cannot stall the helper.

HOSTS_FILE="/etc/hosts"
CLOUD_CFG_DIR="/etc/cloud/cloud.cfg.d"
CLOUD_CFG_FILE="${CLOUD_CFG_DIR}/99-propstat-hostname.cfg"

usage() {
    printf '%s\n' \
        "Usage: $0" \
        "       $0 --help" \
        "" \
        "Show the current FQDN with its hostname and domain, and optionally change them."
}

fail() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

case $# in
    0) ;;
    1)
        case $1 in
            --help|-h) usage; exit 0 ;;
            *) fail "Unknown option: $1" ;;
        esac
        ;;
    *) fail "No arguments expected (see --help)." ;;
esac

for command_name in hostname hostnamectl awk tr mktemp readlink dirname; do
    command -v "$command_name" >/dev/null 2>&1 ||
        fail "Required command not found: $command_name"
done

if [ "$(id -u)" -ne 0 ]; then
    command -v sudo >/dev/null 2>&1 ||
        fail "Root privileges are required to change the hostname; sudo was not found."
    printf '%s\n' "Root privileges are required to change the hostname; requesting sudo." >&2
    sudo -v || fail "Could not authenticate with sudo."
    exec sudo -n -- "$0" "$@"
fi

# --- Current name ---------------------------------------------------------------

# The hostname may be stored as a full FQDN (cloud-init sometimes does this).
CURRENT_NAME=$(hostname)
case $CURRENT_NAME in
    *.*)
        CURRENT_HOST=${CURRENT_NAME%%.*}
        CURRENT_DOMAIN=${CURRENT_NAME#*.}
        ;;
    *)
        CURRENT_HOST=$CURRENT_NAME
        # The first name on the /etc/hosts line that lists the hostname is the FQDN.
        CURRENT_FQDN=$(awk -v host="$CURRENT_HOST" '
            /^[[:space:]]*#/ { next }
            { for (i = 2; i <= NF; i++) if ($i == host) { print $2; exit } }
        ' "$HOSTS_FILE")
        case $CURRENT_FQDN in
            "$CURRENT_HOST".*) CURRENT_DOMAIN=${CURRENT_FQDN#"$CURRENT_HOST".} ;;
            *) CURRENT_DOMAIN= ;;
        esac
        ;;
esac

fqdn_of() {
    if [ -n "$2" ]; then
        printf '%s.%s' "$1" "$2"
    else
        printf '%s' "$1"
    fi
}

printf '%s\n' "Current name:"
printf '  %-10s %s\n' \
    "FQDN:" "$(fqdn_of "$CURRENT_HOST" "$CURRENT_DOMAIN")" \
    "Hostname:" "$CURRENT_HOST" \
    "Domain:" "${CURRENT_DOMAIN:-(none)}"

# --- Continue with or without change --------------------------------------------

# confirm_continue.sh sits next to this script (also when run through a link).
SCRIPT_DIR=$(dirname "$(readlink -f "$0")")
[ -r "${SCRIPT_DIR}/confirm_continue.sh" ] ||
    fail "The confirmation helper was not found: ${SCRIPT_DIR}/confirm_continue.sh"
# shellcheck source=SCRIPTDIR/confirm_continue.sh
. "${SCRIPT_DIR}/confirm_continue.sh"

REQUEST_CHANGE=0
confirm_continue -n \
    -startmsg="Do you want to change the hostname or domain?" \
    -endmsg= \
    msg_yes="Changing the name." \
    msg_no="Continuing without changes." \
    on_yes="REQUEST_CHANGE=1" \
    on_no="REQUEST_CHANGE=0"
[ "$REQUEST_CHANGE" -eq 1 ] || exit 0

# --- Dialogue -------------------------------------------------------------------
# Invalid input is asked for again; only end of input (Ctrl-D) aborts.

# One DNS label: 1-63 lowercase letters, digits or hyphens, no hyphen at either end.
is_label() {
    case $1 in
        ""|-*|*-|*[!a-z0-9-]*) return 1 ;;
    esac
    [ "${#1}" -le 63 ]
}

# Labels separated by dots, for example example.com or lan.
is_domain() {
    case $1 in
        ""|.*|*.|*..*) return 1 ;;
    esac
    old_ifs=$IFS
    IFS=.
    # shellcheck disable=SC2086 # split on dots on purpose
    set -- $1
    IFS=$old_ifs
    for label in "$@"; do
        is_label "$label" || return 1
    done
}

lowercase() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

while :; do
    printf '%s' "Hostname [${CURRENT_HOST}]: "
    IFS= read -r NEW_HOST || fail "Input ended; nothing was changed."
    NEW_HOST=$(lowercase "${NEW_HOST:-$CURRENT_HOST}")
    is_label "$NEW_HOST" && break
    printf '%s\n' "Invalid hostname. Use up to 63 letters, digits or hyphens, not starting or ending with a hyphen, for example web01." >&2
done

while :; do
    if [ -n "$CURRENT_DOMAIN" ]; then
        printf '%s' "Domain [${CURRENT_DOMAIN}] (enter - to remove it): "
    else
        printf '%s' "Domain (leave blank for none): "
    fi
    IFS= read -r NEW_DOMAIN || fail "Input ended; nothing was changed."
    case $NEW_DOMAIN in
        -) NEW_DOMAIN=; break ;;
        "") NEW_DOMAIN=$CURRENT_DOMAIN; break ;;
    esac
    NEW_DOMAIN=$(lowercase "$NEW_DOMAIN")
    if is_domain "$NEW_DOMAIN"; then
        if [ $(( ${#NEW_HOST} + 1 + ${#NEW_DOMAIN} )) -le 253 ]; then
            break
        fi
        printf '%s\n' "The full name is too long; it may have at most 253 characters." >&2
        continue
    fi
    printf '%s\n' "Invalid domain. Use labels of letters, digits or hyphens separated by dots, for example example.com." >&2
done

NEW_FQDN=$(fqdn_of "$NEW_HOST" "$NEW_DOMAIN")
if [ "$NEW_HOST" = "$CURRENT_HOST" ] && [ "$NEW_DOMAIN" = "$CURRENT_DOMAIN" ] &&
   [ "$CURRENT_NAME" = "$CURRENT_HOST" ]; then
    printf '%s\n' "The name is unchanged."
    exit 0
fi

printf '%s\n' "New name:"
printf '  %-10s %s\n' \
    "FQDN:" "$NEW_FQDN" \
    "Hostname:" "$NEW_HOST" \
    "Domain:" "${NEW_DOMAIN:-(none)}"

APPLY=0
confirm_continue -y \
    -startmsg="Apply the new name?" \
    -endmsg= \
    msg_yes="Applying the new name." \
    msg_no="Nothing was changed." \
    on_yes="APPLY=1" \
    on_no="APPLY=0"
[ "$APPLY" -eq 1 ] || exit 0

# --- Apply ----------------------------------------------------------------------

# /etc/hosts first, so the new name resolves before it is set (sudo looks it up).
if [ -n "$NEW_DOMAIN" ]; then
    HOSTS_LINE=$(printf '127.0.1.1\t%s %s' "$NEW_FQDN" "$NEW_HOST")
else
    HOSTS_LINE=$(printf '127.0.1.1\t%s' "$NEW_HOST")
fi
TMP_FILE=$(mktemp) || fail "Could not create a temporary file."
trap 'rm -f "$TMP_FILE"' EXIT
awk -v line="$HOSTS_LINE" '
    /^[[:space:]]*127\.0\.1\.1[[:space:]]/ { if (!done) print line; done = 1; next }
    { print }
    END { if (!done) print line }
' "$HOSTS_FILE" > "$TMP_FILE" || fail "Could not prepare $HOSTS_FILE."
# Overwrite in place to keep the file's owner and permissions.
cat "$TMP_FILE" > "$HOSTS_FILE" || fail "Could not update $HOSTS_FILE."

hostnamectl set-hostname "$NEW_HOST" || fail "Could not set the hostname to $NEW_HOST."

# cloud-init would set the hostname from the VM's metadata again at the next
# boot; tell it to keep this one and to leave /etc/hosts alone.
if [ -d "$CLOUD_CFG_DIR" ]; then
    printf '%s\n' \
        "# Managed by Propstat change_fqdn.sh: keep the hostname set on this machine." \
        "preserve_hostname: true" \
        "manage_etc_hosts: false" > "$CLOUD_CFG_FILE" ||
        fail "Could not write $CLOUD_CFG_FILE."
    chmod 644 "$CLOUD_CFG_FILE"
fi

if command -v logger >/dev/null 2>&1; then
    logger -t propstat-change-fqdn "Name changed to ${NEW_FQDN}"
fi
printf 'Name changed to %s (hostname %s, domain %s).\n' \
    "$NEW_FQDN" "$NEW_HOST" "${NEW_DOMAIN:-none}"
printf '%s\n' "Open sessions show the old name in the prompt until you log in again."
