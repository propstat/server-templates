#!/bin/sh
set -eu

# Configure automatic updates with Ubuntu's unattended-upgrades and its own
# systemd timers (apt-daily.timer, apt-daily-upgrade.timer). No timer of our own.
#
# All settings live in one file that sorts after 20auto-upgrades,
# 50unattended-upgrades and cloud-init's 52unattended-upgrades-local, so its
# values take precedence. APT merges lists across files, so the mode is changed
# by rewriting this file, never by adding another one.

CONFIG_FILE="/etc/apt/apt.conf.d/60propstat-autoupdate"
CONFIG_MARKER="// Managed by Propstat autoupdate.sh"
APT_TIMERS="apt-daily.timer apt-daily-upgrade.timer"
DEFAULT_REBOOT_TIME="04:00"
# apt-daily-upgrade installs from the package lists apt-daily fetched, which
# may be many hours old; this drop-in refreshes them right before each upgrade.
REFRESH_DROPIN="/etc/systemd/system/apt-daily-upgrade.service.d/propstat-refresh.conf"

usage() {
    printf '%s\n' \
        "Usage: $0 [securityonly|allpackages] [--reboot-time HH:MM]" \
        "       $0 --status" \
        "       $0 --help" \
        "" \
        "Configure daily automatic updates with unattended-upgrades." \
        "" \
        "  securityonly   Install security updates from Ubuntu (Ubuntu's default)." \
        "  allpackages    Install all updates from every configured APT source," \
        "                 including third-party repositories." \
        "" \
        "  --reboot-time  Local time (24-hour HH:MM) for reboots after updates that" \
        "                 require one. Default: ${DEFAULT_REBOOT_TIME}." \
        "" \
        "Without a mode, it is asked interactively."
}

fail() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

valid_time() {
    case $1 in
        [0-1][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) return 0 ;;
        *) return 1 ;;
    esac
}

# Print the effective value of an APT setting, or nothing if it is unset.
apt_value() {
    apt-config shell VALUE "$1" 2>/dev/null | sed -n "s/^VALUE='\(.*\)'$/\1/p"
}

# Without a Propstat config, Ubuntu's default applies: security updates only.
current_mode() {
    mode=
    [ ! -f "$CONFIG_FILE" ] || mode=$(sed -n 's|^// Mode: ||p' "$CONFIG_FILE")
    case $mode in
        allpackages) printf '%s\n' "All packages" ;;
        securityonly|"") printf '%s\n' "Security Updates only" ;;
        *) printf '%s\n' "Unknown ($mode)" ;;
    esac
}

show_status() {
    printf '%s\n' "Automatic update settings:"
    printf '  %-34s %s\n' \
        "Mode:" "$(current_mode)" \
        "Package list update (days):" "$(apt_value APT::Periodic::Update-Package-Lists)" \
        "Unattended upgrade (days):" "$(apt_value APT::Periodic::Unattended-Upgrade)" \
        "Automatic reboot:" "$(apt_value Unattended-Upgrade::Automatic-Reboot)" \
        "Reboot time:" "$(apt_value Unattended-Upgrade::Automatic-Reboot-Time)"
    if [ -f "$REFRESH_DROPIN" ]; then
        printf '  %-34s %s\n' "Package lists refreshed:" "right before each upgrade"
    else
        printf '  %-34s %s\n' "Package lists refreshed:" "by apt-daily.timer only"
    fi
    for timer in $APT_TIMERS; do
        printf '  %-34s %s, %s\n' "${timer}:" \
            "$(systemctl is-enabled "$timer" 2>/dev/null || true)" \
            "$(systemctl is-active "$timer" 2>/dev/null || true)"
    done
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

MODE=
REBOOT_TIME=

while [ "$#" -gt 0 ]; do
    case $1 in
        securityonly|allpackages)
            [ -z "$MODE" ] || fail "Only one mode may be given."
            MODE=$1
            shift
            ;;
        --reboot-time)
            [ "$#" -ge 2 ] || fail "--reboot-time requires a time in HH:MM format."
            [ -z "$REBOOT_TIME" ] || fail "--reboot-time may only be given once."
            valid_time "$2" || fail "Reboot time must use 24-hour HH:MM format, for example 04:00."
            REBOOT_TIME=$2
            shift 2
            ;;
        --status)
            [ "$#" -eq 1 ] || fail "--status cannot be combined with other options."
            show_status
            exit 0
            ;;
        --help|-h)
            [ "$#" -eq 1 ] || fail "--help cannot be combined with other options."
            usage
            exit 0
            ;;
        *)
            fail "Unknown argument: $1 (see --help)"
            ;;
    esac
done

if [ "$(id -u)" -ne 0 ]; then
    command -v sudo >/dev/null 2>&1 || fail "Root privileges are required; sudo was not found."
    printf '%s\n' "Root privileges are required; requesting sudo." >&2
    sudo -v || fail "Could not authenticate with sudo."
    set --
    [ -z "$MODE" ] || set -- "$MODE"
    [ -z "$REBOOT_TIME" ] || set -- "$@" --reboot-time "$REBOOT_TIME"
    exec sudo -n -- "$0" "$@"
fi

for command_name in apt-config apt-get dpkg-query systemctl install sed grep mktemp readlink dirname; do
    command -v "$command_name" >/dev/null 2>&1 ||
        fail "Required command not found: $command_name"
done

if [ -e "$CONFIG_FILE" ] && ! grep -Fxq "$CONFIG_MARKER" "$CONFIG_FILE"; then
    fail "Refusing to overwrite an unmanaged file: $CONFIG_FILE"
fi

if [ -z "$MODE" ]; then
    # Keep an existing setup (for example from cloud-init) unless asked to change it.
    if already_enabled; then
        printf '%s\n' "Automatic updates with unattended-upgrades are already enabled."
        show_status
        printf '%s' "Change these settings? [y/N]: "
        IFS= read -r answer || answer=
        case $answer in
            [yY]|[yY][eE][sS]) ;;
            *) printf '%s\n' "Keeping the current settings."; exit 0 ;;
        esac
    fi

    # confirm_continue.sh sits next to this script (also when run through the
    # /usr/bin/autoupdate link).
    # shellcheck source=SCRIPTDIR/confirm_continue.sh
    . "$(dirname "$(readlink -f "$0")")/confirm_continue.sh"
    confirm_continue -n \
        -startmsg="Install all package updates automatically, from every APT source including third-party ones? Answer no to install only security updates from Ubuntu." \
        msg_prompt="Update all packages? [y/N]: " \
        -endmsg= \
        msg_yes="Selected: All packages." \
        msg_no="Selected: Security Updates only." \
        on_yes="MODE=allpackages" \
        on_no="MODE=securityonly"

    if [ -z "$REBOOT_TIME" ]; then
        while :; do
            printf '%s' "Reboot time after updates that require one [${DEFAULT_REBOOT_TIME}]: "
            IFS= read -r REBOOT_TIME || REBOOT_TIME=
            [ -n "$REBOOT_TIME" ] || REBOOT_TIME=$DEFAULT_REBOOT_TIME
            valid_time "$REBOOT_TIME" && break
            printf '%s\n' "Invalid time. Use 24-hour HH:MM format, for example 04:00." >&2
        done
    fi
fi

[ -n "$REBOOT_TIME" ] || REBOOT_TIME=$DEFAULT_REBOOT_TIME

if ! dpkg-query -W -f='${Status}' unattended-upgrades 2>/dev/null | grep -q "ok installed"; then
    printf '%s\n' "Installing unattended-upgrades."
    DEBIAN_FRONTEND=noninteractive apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y unattended-upgrades
fi

TMP_FILE=$(mktemp) || fail "Could not create a temporary file."
trap 'rm -f "$TMP_FILE"' EXIT

{
    cat <<EOF
${CONFIG_MARKER}
// Mode: ${MODE}

// Refresh package lists, download and install updates daily; clean the cache weekly.
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Download-Upgradeable-Packages "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF

    # securityonly adds no origins: Ubuntu's 50unattended-upgrades already
    # allows the security pockets (and ESM, when enabled).
    if [ "$MODE" = allpackages ]; then
        cat <<'EOF'

// Allow updates from every configured APT source: Ubuntu's -updates pocket and
// third-party repositories. Versions are still chosen by APT's pinning, so
// sources such as -backports and -proposed are only used if pinned to be.
Unattended-Upgrade::Origins-Pattern {
    "origin=*";
};

// Packages to hold back, as regular expressions, for example:
//   "^postgresql";
//   "^podman";
Unattended-Upgrade::Package-Blacklist {
};
EOF
    fi

    cat <<EOF

// Remove kernels and dependencies that are no longer needed.
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";

// Reboot only when an update requires it, at the given local time.
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-WithUsers "true";
Unattended-Upgrade::Automatic-Reboot-Time "${REBOOT_TIME}";
EOF
} > "$TMP_FILE"

install -o root -g root -m 644 "$TMP_FILE" "$CONFIG_FILE" ||
    fail "Could not write $CONFIG_FILE."

# The leading "-" lets the upgrade run with the cached lists if the refresh
# fails, for example when the network is down.
install -d -o root -g root -m 755 "$(dirname "$REFRESH_DROPIN")" ||
    fail "Could not create $(dirname "$REFRESH_DROPIN")."
printf '%s\n' \
    "# Managed by Propstat autoupdate.sh: refresh the package lists right before each upgrade." \
    "[Service]" \
    "ExecStartPre=-/usr/bin/apt-get update -qq" > "$TMP_FILE"
install -o root -g root -m 644 "$TMP_FILE" "$REFRESH_DROPIN" ||
    fail "Could not write $REFRESH_DROPIN."
systemctl daemon-reload ||
    fail "Could not reload the systemd configuration."

# shellcheck disable=SC2086 # APT_TIMERS is a list of unit names
systemctl enable --now $APT_TIMERS ||
    fail "Could not enable the APT update timers."

printf '\n%s\n' "Automatic updates are configured with unattended-upgrades."
show_status
printf '%s\n' "To see what the next run would install: sudo unattended-upgrade --dry-run --debug"
