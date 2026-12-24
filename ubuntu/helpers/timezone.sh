#!/bin/sh
set -eu

# ==============================================================================
# PROPSTAT COLOR PALETTE
# ==============================================================================

PS_GREEN=$(printf '\033[38;2;92;170;127m')         # #5CAA7F
PS_BOLD=$(printf '\033[1m')
NC=$(printf '\033[0m')

usage() {
    printf '%s\n' \
        "Usage: $0 [AREA/CITY]" \
        "       $0 --help" \
        "" \
        "Print the current system timezone and optionally change it." \
        "Use an IANA timezone such as Europe/Berlin or America/New_York."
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
            -*) fail "Unknown option: $1" ;;
        esac
        REQUESTED_TIMEZONE=$1
        ;;
    *) fail "Expected at most one timezone argument." ;;
esac

if ! command -v timedatectl >/dev/null 2>&1; then
    fail "timedatectl is required but was not found."
fi

CURRENT_TIMEZONE=$(timedatectl show --property=Timezone --value) ||
    fail "Could not read the current system timezone."

if [ "$#" -eq 1 ]; then
    printf 'Current timezone: %s\n' "$CURRENT_TIMEZONE"
else
    if [ -r /usr/bin/confirm_continue ]; then
        . /usr/bin/confirm_continue
    else
        SCRIPT_DIR=$(CDPATH= cd -P "$(dirname "$0")" && pwd)
        if [ ! -r "${SCRIPT_DIR}/confirm_continue.sh" ]; then
            fail "The confirmation helper was not found."
        fi
        . "${SCRIPT_DIR}/confirm_continue.sh"
    fi

    if ! command -v confirm_continue >/dev/null 2>&1; then
        fail "The confirmation helper did not define confirm_continue."
    fi

    printf '%s\n' \
        "" \
        "=========================================================" \
        "${PS_GREEN}${PS_BOLD}Time Zone Setting${NC}" \
        "=========================================================" \
        ""

    # The local time follows the system timezone; UTC is shown for comparison.
    LOCAL_TIME=$(date '+%Y-%m-%d %H:%M')
    UTC_TIME=$(date -u '+%H:%M')

    REQUEST_CHANGE=0
    confirm_continue -n \
        -startmsg="The current timezone is ${CURRENT_TIMEZONE}, local time: ${LOCAL_TIME} (UTC ${UTC_TIME}). Do you want to change it?" \
        -endmsg= \
        msg_yes="Changing the timezone." \
        msg_no="Keeping the timezone ${CURRENT_TIMEZONE}." \
        on_yes="REQUEST_CHANGE=1" \
        on_no="REQUEST_CHANGE=0"

    if [ "$REQUEST_CHANGE" -eq 0 ]; then
        exit 0
    fi
fi

TIMEZONES=$(timedatectl list-timezones) ||
    fail "Could not retrieve the available timezones."

is_timezone() {
    printf '%s\n' "$TIMEZONES" | grep -Fxq "$1"
}

# All supported timezones, in columns when the terminal allows it.
list_timezones() {
    if command -v column >/dev/null 2>&1; then
        printf '%s\n' "$TIMEZONES" | column -c "$(tput cols 2>/dev/null || printf 80)"
    else
        printf '%s\n' "$TIMEZONES"
    fi
}

if [ "$#" -eq 0 ]; then
    # Asked interactively: "h" or "help" lists the timezones, and an unknown
    # timezone is asked for again.
    while :; do
        printf '%s' "Enter an IANA timezone (for example Europe/Berlin), or h to list all: "
        IFS= read -r REQUESTED_TIMEZONE || fail "Could not read the timezone."
        case $REQUESTED_TIMEZONE in
            h|help) list_timezones; continue ;;
        esac
        is_timezone "$REQUESTED_TIMEZONE" && break
        printf '%s\n' "Unknown timezone: $REQUESTED_TIMEZONE. Enter h to list all supported timezones." >&2
    done
elif ! is_timezone "$REQUESTED_TIMEZONE"; then
    fail "Unknown timezone: $REQUESTED_TIMEZONE"
fi

if [ "$CURRENT_TIMEZONE" = "$REQUESTED_TIMEZONE" ]; then
    printf '%s\n' "Timezone is already set to $REQUESTED_TIMEZONE."
    exit 0
fi

if [ "$(id -u)" -eq 0 ]; then
    timedatectl set-timezone "$REQUESTED_TIMEZONE" ||
        fail "Could not set the timezone to $REQUESTED_TIMEZONE."
else
    if ! command -v sudo >/dev/null 2>&1; then
        fail "Root privileges are required to change the timezone, and sudo was not found."
    fi
    sudo timedatectl set-timezone "$REQUESTED_TIMEZONE" ||
        fail "Could not set the timezone to $REQUESTED_TIMEZONE."
fi

printf 'Timezone changed to %s.\n' "$REQUESTED_TIMEZONE"