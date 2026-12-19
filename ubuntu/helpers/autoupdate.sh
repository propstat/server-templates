#!/bin/sh
set -eu

# Configure automatic updates with Ubuntu's unattended-upgrades and its own
# systemd timers (apt-daily.timer, apt-daily-upgrade.timer). No timer of our own.

CONFIG_FILE="/etc/apt/apt.conf.d/60propstat-autoupdate"
CONFIG_MARKER="// Managed by Propstat autoupdate.sh"
APT_TIMERS="apt-daily.timer apt-daily-upgrade.timer"

# The timer this helper used to install; removed when found.
LEGACY_NAME="propstat-autoupdate"
LEGACY_SERVICE="/etc/systemd/system/${LEGACY_NAME}.service"
LEGACY_TIMER="/etc/systemd/system/${LEGACY_NAME}.timer"

usage() {
    printf '%s\n' \
        "Usage: $0 [--frequency daily|weekly] [--time HH:MM]" \
        "       $0 --status" \
        "       $0 --help" \
        "" \
        "Configure automatic updates with unattended-upgrades." \
        "Updates are installed by Ubuntu's apt-daily-upgrade.timer; the machine reboots" \
        "at the given local time (24-hour HH:MM) only when an update requires it." \
        "Omitted options are requested interactively."
}

fail() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

# Print the effective value of an APT setting, or nothing if it is unset.
apt_value() {
    apt-config shell VALUE "$1" 2>/dev/null | sed -n "s/^VALUE='\(.*\)'$/\1/p"
}

show_status() {
    printf '%s\n' "Automatic update settings:"
    printf '  %-40s %s\n' \
        "Package list update interval (days):" "$(apt_value APT::Periodic::Update-Package-Lists)" \
        "Unattended upgrade interval (days):" "$(apt_value APT::Periodic::Unattended-Upgrade)" \
        "Automatic reboot:" "$(apt_value Unattended-Upgrade::Automatic-Reboot)" \
        "Reboot time:" "$(apt_value Unattended-Upgrade::Automatic-Reboot-Time)"
    for timer in $APT_TIMERS; do
        printf '  %-40s %s, %s\n' "${timer}:" \
            "$(systemctl is-enabled "$timer" 2>/dev/null || true)" \
            "$(systemctl is-active "$timer" 2>/dev/null || true)"
    done
    if [ -e "$CONFIG_FILE" ]; then
        printf '  %-40s %s\n' "Propstat settings file:" "$CONFIG_FILE"
    fi
}

# True when unattended-upgrades is installed, enabled and its timers run.
already_enabled() {
    dpkg-query -W -f='${Status}' unattended-upgrades 2>/dev/null | grep -q "ok installed" || return 1
    interval=$(apt_value APT::Periodic::Unattended-Upgrade)
    [ -n "$interval" ] && [ "$interval" != 0 ] || return 1
    for timer in $APT_TIMERS; do
        systemctl is-enabled --quiet "$timer" 2>/dev/null || return 1
        systemctl is-active --quiet "$timer" 2>/dev/null || return 1
    done
}

remove_legacy_timer() {
    if [ -e "$LEGACY_TIMER" ] || [ -e "$LEGACY_SERVICE" ]; then
        systemctl disable --now "${LEGACY_NAME}.timer" 2>/dev/null || true
        rm -f "$LEGACY_TIMER" "$LEGACY_SERVICE" \
            "/var/lib/systemd/timers/stamp-${LEGACY_NAME}.timer"
        systemctl daemon-reload
        printf '%s\n' "Removed the old ${LEGACY_NAME} timer; unattended-upgrades replaces it."
    fi
}

become_root() {
    if [ "$(id -u)" -ne 0 ]; then
        command -v sudo >/dev/null 2>&1 || fail "Root privileges are required; sudo was not found."
        printf '%s\n' "Root privileges are required; requesting sudo." >&2
        sudo -v || fail "Could not authenticate with sudo."
        exec sudo -n -- "$0" "$@"
    fi
}

FREQUENCY=
TIME=

while [ "$#" -gt 0 ]; do
    case $1 in
        --frequency)
            [ "$#" -ge 2 ] || fail "--frequency requires daily or weekly."
            [ -z "$FREQUENCY" ] || fail "--frequency may only be specified once."
            FREQUENCY=$2
            shift 2
            ;;
        --time)
            [ "$#" -ge 2 ] || fail "--time requires a time in HH:MM format."
            [ -z "$TIME" ] || fail "--time may only be specified once."
            TIME=$2
            shift 2
            ;;
        --status)
            [ "$#" -eq 1 ] || fail "--status cannot be combined with other options."
            show_status
            exit 0
            ;;
        --run)
            # Called by the old timer: remove it instead of upgrading and rebooting.
            [ "$#" -eq 1 ] || fail "Unexpected arguments for --run."
            become_root "$@"
            remove_legacy_timer
            exit 0
            ;;
        --help|-h)
            [ "$#" -eq 1 ] || fail "--help cannot be combined with other options."
            usage
            exit 0
            ;;
        *)
            fail "Unknown option: $1"
            ;;
    esac
done

if [ -n "$FREQUENCY" ]; then
    case $FREQUENCY in
        daily|weekly) ;;
        *) fail "Frequency must be daily or weekly." ;;
    esac
fi

if [ -n "$TIME" ]; then
    case $TIME in
        [0-1][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) ;;
        *) fail "Time must use 24-hour HH:MM format, for example 03:30." ;;
    esac
fi

# Re-run through sudo with the options given so far.
set --
[ -z "$FREQUENCY" ] || set -- "$@" --frequency "$FREQUENCY"
[ -z "$TIME" ] || set -- "$@" --time "$TIME"
become_root "$@"

for command_name in apt-config apt-get dpkg-query systemctl install sed grep; do
    command -v "$command_name" >/dev/null 2>&1 ||
        fail "Required command not found: $command_name"
done

remove_legacy_timer

# Keep an existing setup (for example from cloud-init) unless asked to change it.
if already_enabled && { [ -z "$FREQUENCY" ] || [ -z "$TIME" ]; }; then
    printf '%s\n' "Automatic updates with unattended-upgrades are already enabled."
    show_status
    printf '%s' "Change these settings? [y/N]: "
    if ! IFS= read -r answer; then
        answer=
    fi
    case $answer in
        [yY]|[yY][eE][sS]) ;;
        *) printf '%s\n' "Keeping the current settings."; exit 0 ;;
    esac
fi

if [ -z "$FREQUENCY" ]; then
    while :; do
        printf '%s\n' \
            "Choose how often updates are installed:" \
            "  1) daily" \
            "  2) weekly"
        printf '%s' "Frequency [1/2]: "
        IFS= read -r FREQUENCY || fail "Could not read the update frequency from input."
        case $FREQUENCY in
            1|daily) FREQUENCY=daily; break ;;
            2|weekly) FREQUENCY=weekly; break ;;
            *) printf '%s\n' "Please enter 1 (daily) or 2 (weekly)." >&2 ;;
        esac
    done
fi

if [ -z "$TIME" ]; then
    while :; do
        printf '%s\n' \
            "Enter the local time for reboots after updates that require one," \
            "in 24-hour HH:MM format, for example 03:30."
        printf '%s' "Reboot time [HH:MM]: "
        IFS= read -r TIME || fail "Could not read the reboot time from input."
        case $TIME in
            [0-1][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) break ;;
            *) printf '%s\n' "Invalid time. Use 24-hour HH:MM format, for example 03:30." >&2 ;;
        esac
    done
fi

case $FREQUENCY in
    daily) INTERVAL=1 ;;
    weekly) INTERVAL=7 ;;
esac

if ! dpkg-query -W -f='${Status}' unattended-upgrades 2>/dev/null | grep -q "ok installed"; then
    printf '%s\n' "Installing unattended-upgrades."
    DEBIAN_FRONTEND=noninteractive apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y unattended-upgrades
fi

if [ -e "$CONFIG_FILE" ] && ! grep -Fxq "$CONFIG_MARKER" "$CONFIG_FILE"; then
    fail "Refusing to overwrite an unmanaged file: $CONFIG_FILE"
fi

# Sorts after 20auto-upgrades, 50unattended-upgrades and cloud-init's
# 52unattended-upgrades-local, so these values take precedence.
TMP_FILE=$(mktemp) || fail "Could not create a temporary file."
trap 'rm -f "$TMP_FILE"' EXIT
cat > "$TMP_FILE" <<EOF
${CONFIG_MARKER}
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "${INTERVAL}";
APT::Periodic::AutocleanInterval "7";
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-WithUsers "true";
Unattended-Upgrade::Automatic-Reboot-Time "${TIME}";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
EOF
install -o root -g root -m 644 "$TMP_FILE" "$CONFIG_FILE" ||
    fail "Could not write $CONFIG_FILE."

# shellcheck disable=SC2086 # APT_TIMERS is a list of unit names
systemctl enable --now $APT_TIMERS ||
    fail "Could not enable the APT update timers."

printf '\n%s\n' "Automatic updates are configured with unattended-upgrades."
show_status
printf '%s\n' "The machine reboots at ${TIME} local time only after an update that requires a reboot."
