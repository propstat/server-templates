#!/bin/sh
# The validators are called through ask(), and cleanup through trap.
# shellcheck disable=SC2329
set -eu

# Show and change the machine's network settings: its name (hostname and
# domain) and the IP configuration of a physical Ethernet adapter.
#
# The hostname is set with hostnamectl; the domain lives in /etc/hosts, on the
# 127.0.1.1 line ("127.0.1.1 host.example.com host"), as Ubuntu expects.
# An IP change is written as a Netplan file, applied by a reboot, and rolled
# back unless it is confirmed within CONFIRM_TIMEOUT seconds after the restart.

# --- Propstat colors --------------------------------------------------------------
PS_GREEN=$(printf '\033[38;2;92;170;127m')         # #5CAA7F
PS_BOLD=$(printf '\033[1m')
NC=$(printf '\033[0m')

# --- Name -----------------------------------------------------------------------
HOSTS_FILE="/etc/hosts"
CLOUD_CFG_DIR="/etc/cloud/cloud.cfg.d"
CLOUD_CFG_FILE="${CLOUD_CFG_DIR}/99-propstat-hostname.cfg"

# --- IP -------------------------------------------------------------------------
CONFIG_DIR="/etc/netplan"
CONFIG_PREFIX="99-propstat"
CONFIG_MARKER="# Managed by Propstat network-settings.sh"
CONFIRM_TIMEOUT=600
REBOOT_DELAY=10
STATE_DIR="/var/lib/propstat/network-settings"
ROLLBACK_UNIT="propstat-network-settings-rollback"
ROLLBACK_SERVICE_FILE="/etc/systemd/system/${ROLLBACK_UNIT}.service"
ROLLBACK_TIMER_FILE="/etc/systemd/system/${ROLLBACK_UNIT}.timer"
LOG_TAG="propstat-network-settings"

usage() {
    printf '%s\n' \
        "Usage: $0 [--hostname|--ip|--list|--status|--confirm|--rollback|--help]" \
        "" \
        "Show and change the hostname, the domain and the IP configuration." \
        "Without an option, the name is shown and can be changed, then the IP settings." \
        "" \
        "  --hostname  Show the hostname and domain and optionally change them." \
        "  --ip        Configure a physical Ethernet adapter, untagged or on a VLAN." \
        "              The system reboots to apply the change, which must then be confirmed within" \
        "              $((CONFIRM_TIMEOUT / 60)) minutes, otherwise the previous configuration is restored." \
        "  --list      Show interface addresses." \
        "  --status    Show an IP change waiting for confirmation, with its settings" \
        "              (exit code 0 if there is one, 3 if not)." \
        "  --confirm   Keep the IP change (run it after reconnecting)." \
        "  --rollback  Undo the IP change and restore the previous configuration."
}

fail() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

list_addresses() {
    command -v ip >/dev/null 2>&1 || fail "The ip command was not found."
    printf '%s\n' "Interface addresses:"
    ip -brief address show
}

require_commands() {
    for command_name in "$@"; do
        command -v "$command_name" >/dev/null 2>&1 ||
            fail "Required command not found: $command_name"
    done
}

# ==============================================================================
# OPTIONS AND PRIVILEGES
# ==============================================================================

ACTION=all
case ${1:-} in
    --hostname|--ip|--status|--confirm|--rollback)
        [ "$#" -eq 1 ] || fail "$1 cannot be combined with other options."
        ACTION=${1#--}
        ;;
    --help|-h)
        [ "$#" -eq 1 ] || fail "--help cannot be combined with other options."
        usage
        exit 0
        ;;
    --list)
        [ "$#" -eq 1 ] || fail "--list cannot be combined with other options."
        list_addresses
        exit 0
        ;;
    "")
        ;;
    *)
        fail "Unknown option: $1"
        ;;
esac

require_commands readlink dirname awk tr mktemp
case $ACTION in
    hostname) require_commands hostname hostnamectl ;;
    all) require_commands hostname hostnamectl ip netplan sed grep cut install systemd-run systemctl logger ;;
    *) require_commands ip netplan sed grep cut install systemd-run systemctl logger ;;
esac

if [ "$(id -u)" -ne 0 ]; then
    command -v sudo >/dev/null 2>&1 ||
        fail "Root privileges are required to change network settings; sudo was not found."
    printf '%s\n' "Root privileges are required to change network settings; requesting sudo." >&2
    sudo -v || fail "Could not authenticate with sudo."
    exec sudo -n -- "$0" "$@"
fi

SELF=$(readlink -f "$0")
SCRIPT_DIR=$(dirname "$SELF")

load_confirm_continue() {
    [ -r "${SCRIPT_DIR}/confirm_continue.sh" ] ||
        fail "The confirmation helper was not found: ${SCRIPT_DIR}/confirm_continue.sh"
    # shellcheck source=SCRIPTDIR/confirm_continue.sh
    . "${SCRIPT_DIR}/confirm_continue.sh"
}

# ==============================================================================
# INPUT VALIDATION
# ==============================================================================
# Invalid input is asked for again; only end of input (Ctrl-D) aborts.

# Usage: is_number_up_to VALUE MAX
is_number_up_to() {
    case $1 in
        ""|*[!0-9]*) return 1 ;;
    esac
    [ "${#1}" -le 3 ] && [ "$1" -le "$2" ]
}

is_ipv4() {
    case $1 in
        ""|*[!0-9.]*|.*|*.|*..*) return 1 ;;
    esac
    old_ifs=$IFS
    IFS=.
    # shellcheck disable=SC2086 # split on dots on purpose
    set -- $1
    IFS=$old_ifs
    [ "$#" -eq 4 ] || return 1
    for octet in "$@"; do
        is_number_up_to "$octet" 255 || return 1
    done
}

# Accepts full and compressed (::) notation, without an embedded IPv4 part.
is_ipv6() {
    case $1 in
        ""|*[!0-9a-fA-F:]*|*:::*|*::*::*) return 1 ;;
        *:*:*) ;;
        *) return 1 ;;
    esac
    old_ifs=$IFS
    IFS=:
    # shellcheck disable=SC2086 # split on colons on purpose
    set -- $1
    IFS=$old_ifs
    [ "$#" -le 8 ] || return 1
    for group in "$@"; do
        [ "${#group}" -le 4 ] || return 1
    done
}

is_ipv4_cidr() {
    case $1 in */*) ;; *) return 1 ;; esac
    is_ipv4 "${1%/*}" && is_number_up_to "${1#*/}" 32
}

is_ipv6_cidr() {
    case $1 in */*) ;; *) return 1 ;; esac
    is_ipv6 "${1%/*}" && is_number_up_to "${1#*/}" 128
}

# Comma-separated IPv4 or IPv6 addresses; spaces are ignored.
is_dns_list() {
    list=$(printf '%s' "$1" | tr -d ' ')
    case $list in
        ""|,*|*,|*,,*) return 1 ;;
    esac
    old_ifs=$IFS
    IFS=,
    # shellcheck disable=SC2086 # split on commas on purpose
    set -- $list
    IFS=$old_ifs
    for server in "$@"; do
        is_ipv4 "$server" || is_ipv6 "$server" || return 1
    done
}

# The upstream DNS servers in use now, comma-separated: systemd-resolved's list,
# or resolv.conf without the local stub. Link-scoped addresses are skipped.
current_dns() {
    for file in /run/systemd/resolve/resolv.conf /etc/resolv.conf; do
        [ -r "$file" ] || continue
        servers=
        for server in $(awk '$1 == "nameserver" { print $2 }' "$file"); do
            case $server in 127.*|::1) continue ;; esac
            if is_ipv4 "$server" || is_ipv6 "$server"; then
                servers="${servers:+${servers},}${server}"
            fi
        done
        if [ -n "$servers" ]; then
            printf '%s' "$servers"
            return 0
        fi
    done
}

is_listed_interface() {
    case $1 in
        ""|*[!a-zA-Z0-9_.-]*) return 1 ;;
    esac
    printf '%s\n' "$INTERFACES" | grep -Fxq "$1"
}

# An 802.1Q VLAN ID: 1-4094, without leading zeros.
is_vlan_id() {
    case $1 in
        ""|0*|*[!0-9]*) return 1 ;;
    esac
    [ "${#1}" -le 4 ] && [ "$1" -le 4094 ]
}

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

# Usage: ask PROMPT VALIDATOR ERROR [optional]
# Sets REPLY to valid input. With "optional", empty input is accepted.
ask() {
    while :; do
        printf '%s' "$1"
        IFS= read -r REPLY || fail "Input ended; nothing was changed."
        if [ -z "$REPLY" ] && [ "${4:-}" = optional ]; then
            return 0
        fi
        if "$2" "$REPLY"; then
            return 0
        fi
        printf '%s\n' "$3" >&2
    done
}

# ==============================================================================
# HOSTNAME AND DOMAIN
# ==============================================================================

fqdn_of() {
    if [ -n "$2" ]; then
        printf '%s.%s' "$1" "$2"
    else
        printf '%s' "$1"
    fi
}

# Show the current name and offer to change it. Declining is not an error.
change_hostname() {
    # The hostname may be stored as a full FQDN (cloud-init sometimes does this).
    CURRENT_NAME=$(hostname)

    cat << EOF

=========================================================
${PS_GREEN}${PS_BOLD}Server Name & Domain (FQDN)${NC}
=========================================================

EOF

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

    printf '%s\n' "Current name:"
    printf '  %-10s %s\n' \
        "FQDN:" "$(fqdn_of "$CURRENT_HOST" "$CURRENT_DOMAIN")" \
        "Hostname:" "$CURRENT_HOST" \
        "Domain:" "${CURRENT_DOMAIN:-(none)}"

    REQUEST_CHANGE=0
    confirm_continue -n \
        -startmsg="Do you want to change the hostname or domain?" \
        -endmsg= \
        msg_yes="Changing the name." \
        msg_no="Continuing without changes." \
        on_yes="REQUEST_CHANGE=1" \
        on_no="REQUEST_CHANGE=0"
    [ "$REQUEST_CHANGE" -eq 1 ] || return 0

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
        return 0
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
    [ "$APPLY" -eq 1 ] || return 0

    # /etc/hosts first, so the new name resolves before it is set (sudo looks it up).
    if [ -n "$NEW_DOMAIN" ]; then
        HOSTS_LINE=$(printf '127.0.1.1\t%s %s' "$NEW_FQDN" "$NEW_HOST")
    else
        HOSTS_LINE=$(printf '127.0.1.1\t%s' "$NEW_HOST")
    fi
    HOSTS_TMP=$(mktemp) || fail "Could not create a temporary file."
    if ! awk -v line="$HOSTS_LINE" '
        /^[[:space:]]*127\.0\.1\.1[[:space:]]/ { if (!done) print line; done = 1; next }
        { print }
        END { if (!done) print line }
    ' "$HOSTS_FILE" > "$HOSTS_TMP"; then
        rm -f "$HOSTS_TMP"
        fail "Could not prepare $HOSTS_FILE."
    fi
    # Overwrite in place to keep the file's owner and permissions.
    if ! cat "$HOSTS_TMP" > "$HOSTS_FILE"; then
        rm -f "$HOSTS_TMP"
        fail "Could not update $HOSTS_FILE."
    fi
    rm -f "$HOSTS_TMP"

    hostnamectl set-hostname "$NEW_HOST" || fail "Could not set the hostname to $NEW_HOST."

    # cloud-init would set the hostname from the VM's metadata again at the next
    # boot; tell it to keep this one and to leave /etc/hosts alone.
    if [ -d "$CLOUD_CFG_DIR" ]; then
        printf '%s\n' \
            "# Managed by Propstat network-settings.sh: keep the hostname set on this machine." \
            "preserve_hostname: true" \
            "manage_etc_hosts: false" > "$CLOUD_CFG_FILE" ||
            fail "Could not write $CLOUD_CFG_FILE."
        chmod 644 "$CLOUD_CFG_FILE"
    fi

    if command -v logger >/dev/null 2>&1; then
        logger -t "$LOG_TAG" "Name changed to ${NEW_FQDN}"
    fi
    printf 'Name changed to %s (hostname %s, domain %s).\n' \
        "$NEW_FQDN" "$NEW_HOST" "${NEW_DOMAIN:-none}"
    printf '%s\n' "Open sessions show the old name in the prompt until you log in again."
}

# ==============================================================================
# IP CONFIGURATION: PENDING CHANGE AND ROLLBACK
# ==============================================================================

change_pending() {
    [ -f "${STATE_DIR}/target" ]
}

# Print the adapter and the VLAN interfaces on top of it, one per line.
# "ip -o link show" lists a VLAN as "eth0.100@eth0".
adapter_devices() {
    ip -o link show | awk -F': ' -v parent="$1" '
        $2 == parent { print $2; next }
        {
            suffix = "@" parent
            n = length($2) - length(suffix)
            if (n > 0 && substr($2, n + 1) == suffix) print substr($2, 1, n)
        }'
}

# First IPv4 address on the adapter or one of its VLANs.
adapter_ipv4() {
    for device in $(adapter_devices "$1"); do
        ip -o -4 address show dev "$device"
    done | awk '{ sub(/\/.*/, "", $4); print $4; exit }'
}

# The rollback is a persistent timer that starts at boot and fires
# CONFIRM_TIMEOUT seconds later, so it survives the reboot that applies the
# change. It is only enabled, never started now: OnBootSec counts from boot.
install_rollback_units() {
    cat > "$ROLLBACK_SERVICE_FILE" <<EOF || return 1
[Unit]
Description=Roll back an unconfirmed Propstat network change

[Service]
Type=oneshot
Environment=PROPSTAT_NETWORK_DETACHED=1
ExecStart=${SELF} --rollback
EOF
    cat > "$ROLLBACK_TIMER_FILE" <<EOF || return 1
[Unit]
Description=Roll back an unconfirmed Propstat network change after boot

[Timer]
OnBootSec=${CONFIRM_TIMEOUT}

[Install]
WantedBy=timers.target
EOF
    chmod 644 "$ROLLBACK_SERVICE_FILE" "$ROLLBACK_TIMER_FILE" || return 1
    systemctl daemon-reload || return 1
    systemctl enable "${ROLLBACK_UNIT}.timer" >/dev/null 2>&1
}

remove_rollback_units() {
    systemctl disable --now "${ROLLBACK_UNIT}.timer" >/dev/null 2>&1 || true
    rm -f "$ROLLBACK_SERVICE_FILE" "$ROLLBACK_TIMER_FILE"
    systemctl daemon-reload || true
}

# Keep the change: disarm the rollback.
confirm_change() {
    change_pending || fail "No network change is waiting for confirmation."
    remove_rollback_units
    rm -rf "$STATE_DIR"
    logger -t "$LOG_TAG" "Network change confirmed"
    printf '%s\n' "Network change confirmed and kept."
}

# Report a change waiting for confirmation, with its settings:
# exit 0 if there is one, 3 if not.
status_change() {
    if ! change_pending; then
        printf '%s\n' "No network change is waiting for confirmation."
        exit 3
    fi
    interface=$(cat "${STATE_DIR}/interface" 2>/dev/null || printf '%s' "unknown")
    target=$(cat "${STATE_DIR}/target")
    printf 'A network change on %s is waiting for confirmation.\n' "$interface"
    printf '%s\n' "New settings:"
    sed -e "/^${CONFIG_MARKER}\$/d" -e 's/^/  /' "$target"
    printf '%s\n' "Current addresses:"
    for device in $(adapter_devices "$interface" 2>/dev/null); do
        ip -brief address show dev "$device" 2>/dev/null | sed 's/^/  /' || true
    done
    if systemctl is-active --quiet "${ROLLBACK_UNIT}.timer"; then
        uptime_seconds=$(cut -d. -f1 /proc/uptime)
        left=$((CONFIRM_TIMEOUT - uptime_seconds))
        [ "$left" -ge 0 ] || left=0
        printf 'Without confirmation, it is rolled back automatically in about %s seconds.\n' "$left"
    elif systemctl is-enabled --quiet "${ROLLBACK_UNIT}.timer" 2>/dev/null; then
        printf '%s\n' "The change takes effect at the next reboot; the rollback is armed for after it."
    else
        printf '%s\n' "No automatic rollback is armed; the change stays until it is confirmed or rolled back."
    fi
    exit 0
}

# Undo the change. Run by the rollback timer, or by hand.
rollback_change() {
    if ! change_pending; then
        printf '%s\n' "No network change is waiting for confirmation; nothing to roll back."
        return 0
    fi

    # Run by hand: restoring the old address may cut this SSH session, so do
    # the work outside it.
    if [ "${PROPSTAT_NETWORK_DETACHED:-0}" != 1 ]; then
        previous_address=$(cat "${STATE_DIR}/previous_address" 2>/dev/null || true)
        printf '%s\n' "Restoring the previous network configuration in 3 seconds. This SSH session may disconnect."
        if [ -n "$previous_address" ]; then
            printf 'Reconnect with:  ssh %s@%s\n' "${SUDO_USER:-<user>}" "$previous_address"
        fi
        # shellcheck disable=SC2016 # $0 is expanded by the inner shell
        systemd-run --quiet --collect --setenv=PROPSTAT_NETWORK_DETACHED=1 \
            /bin/sh -c 'sleep 3; exec "$0" --rollback' "$SELF" ||
            fail "Could not start the rollback."
        return 0
    fi

    remove_rollback_units
    target=$(cat "${STATE_DIR}/target")
    if [ -f "${STATE_DIR}/previous.yaml" ]; then
        install -o root -g root -m 600 "${STATE_DIR}/previous.yaml" "$target"
    else
        rm -f "$target"
    fi
    netplan generate
    netplan apply
    rm -rf "$STATE_DIR"
    logger -t "$LOG_TAG" "Network change not confirmed; previous configuration restored"
    printf '%s\n' "Previous network configuration restored."
}

# ==============================================================================
# IP CONFIGURATION: DIALOGUE
# ==============================================================================

read_mode() {
    family=$1
    while :; do
        printf '%s\n' \
            "Configure IPv${family}:" \
            "  1) DHCP" \
            "  2) Static address" \
            "  3) Disable IPv${family}"
        printf '%s' "Choice [1-3]: "
        IFS= read -r MODE || fail "Input ended; nothing was changed."

        case $MODE in
            1) MODE=dhcp; return ;;
            2) MODE=static; return ;;
            3) MODE=disabled; return ;;
            *) printf '%s\n' "Please enter 1, 2, or 3." >&2 ;;
        esac
    done
}

restore_previous_config() {
    if [ "$RESTORE_PENDING" -eq 1 ]; then
        if [ "$HAD_PREVIOUS" -eq 1 ]; then
            install -o root -g root -m 600 "$BACKUP_FILE" "$PERSISTENT_FILE"
        else
            rm -f "$PERSISTENT_FILE"
        fi
        netplan generate && netplan apply
        RESTORE_PENDING=0
    fi
}

cleanup() {
    restore_previous_config
    rm -rf "$TMP_DIR"
}

# Configure an adapter, save the change and reboot to apply it. Does not return
# once a change is saved.
change_ip() {
    [ -d "$CONFIG_DIR" ] || fail "Netplan configuration directory not found: $CONFIG_DIR"
    if change_pending; then
        fail "A network change is waiting for confirmation. Run 'network-settings --confirm' to keep it or 'network-settings --rollback' to undo it."
    fi

    list_addresses
    printf '\n%s\n' \
        "This helper configures physical Ethernet adapters only." \
        "Changes are applied temporarily and roll back automatically unless confirmed."

    INTERFACES=$(ip -o link show | awk -F': ' '$2 != "lo" { sub(/@.*/, "", $2); print $2 }')
    [ -n "$INTERFACES" ] || fail "No network interfaces were found."

    printf '%s\n' "Available interface names:"
    printf '%s\n' "$INTERFACES" | sed 's/^/  /'

    while :; do
        ask "Adapter to configure: " is_listed_interface \
            "Unknown adapter. Enter one of the names listed above."
        INTERFACE=$REPLY
        if [ -d "/sys/class/net/${INTERFACE}/wireless" ]; then
            printf '%s\n' "Wireless adapters are not supported by this helper." >&2
        elif [ ! -e "/sys/class/net/${INTERFACE}/device" ]; then
            printf '%s\n' "$INTERFACE is not a physical Ethernet adapter." >&2
        else
            break
        fi
    done

    # With a VLAN, the addresses live on the tagged interface and the adapter
    # itself only carries the VLAN.
    ask "VLAN ID (1-4094, leave blank for an untagged network): " is_vlan_id \
        "Invalid VLAN ID. Enter a number from 1 to 4094, or leave it blank." optional
    VLAN_ID=$REPLY
    if [ -n "$VLAN_ID" ]; then
        # Interface names are limited to 15 characters.
        VLAN_INTERFACE="${INTERFACE}.${VLAN_ID}"
        [ "${#VLAN_INTERFACE}" -le 15 ] || VLAN_INTERFACE="vlan${VLAN_ID}"
        printf 'The IP settings below apply to VLAN %s (interface %s on %s).\n' \
            "$VLAN_ID" "$VLAN_INTERFACE" "$INTERFACE"
    else
        VLAN_INTERFACE=
    fi

    read_mode 4
    IPV4_MODE=$MODE
    IPV4_ADDRESS=
    IPV4_GATEWAY=
    if [ "$IPV4_MODE" = static ]; then
        ask "IPv4 address with prefix (for example 192.0.2.10/24): " is_ipv4_cidr \
            "Invalid IPv4 address. Use four numbers from 0 to 255 and a prefix from 0 to 32, for example 192.0.2.10/24."
        IPV4_ADDRESS=$REPLY
        ask "IPv4 gateway (leave blank for none): " is_ipv4 \
            "Invalid IPv4 gateway. Use four numbers from 0 to 255, for example 192.0.2.1, or leave it blank." optional
        IPV4_GATEWAY=$REPLY
    fi

    read_mode 6
    IPV6_MODE=$MODE
    IPV6_ADDRESS=
    IPV6_GATEWAY=
    if [ "$IPV6_MODE" = static ]; then
        ask "IPv6 address with prefix (for example 2001:db8::10/64): " is_ipv6_cidr \
            "Invalid IPv6 address. Use an address with a prefix from 0 to 128, for example 2001:db8::10/64."
        IPV6_ADDRESS=$REPLY
        ask "IPv6 gateway (leave blank for none): " is_ipv6 \
            "Invalid IPv6 gateway, for example 2001:db8::1, or leave it blank." optional
        IPV6_GATEWAY=$REPLY
    fi

    # DNS can only come from DHCP if one of the families uses it. Without DHCP,
    # servers are required; the ones in use now are offered as the default.
    if [ "$IPV4_MODE" = dhcp ] || [ "$IPV6_MODE" = dhcp ]; then
        ask "DNS server IPs, comma-separated (leave blank to use the DNS servers from DHCP): " \
            is_dns_list \
            "Invalid DNS servers. Enter IPv4 or IPv6 addresses separated by commas, for example 1.1.1.1,9.9.9.9, or leave it blank." \
            optional
    else
        CURRENT_DNS=$(current_dns)
        if [ -n "$CURRENT_DNS" ]; then
            ask "DNS server IPs, comma-separated (leave blank to keep ${CURRENT_DNS}): " \
                is_dns_list \
                "Invalid DNS servers. Enter IPv4 or IPv6 addresses separated by commas, for example 1.1.1.1,9.9.9.9, or leave it blank." \
                optional
            [ -n "$REPLY" ] || REPLY=$CURRENT_DNS
        else
            ask "DNS server IPs, comma-separated (required without DHCP): " \
                is_dns_list \
                "Invalid DNS servers. Enter IPv4 or IPv6 addresses separated by commas, for example 1.1.1.1,9.9.9.9."
        fi
    fi
    DNS_SERVERS=$(printf '%s' "$REPLY" | tr -d ' ')

    TMP_DIR=$(mktemp -d) || fail "Could not create temporary files."
    CONFIG_FILE="${TMP_DIR}/netplan.yaml"
    PERSISTENT_FILE="${CONFIG_DIR}/${CONFIG_PREFIX}-${INTERFACE}.yaml"
    BACKUP_FILE="${TMP_DIR}/previous.yaml"
    HAD_PREVIOUS=0
    RESTORE_PENDING=0

    trap cleanup EXIT
    trap 'exit 1' HUP INT TERM

    if [ -e "$PERSISTENT_FILE" ]; then
        if ! grep -Fxq "$CONFIG_MARKER" "$PERSISTENT_FILE"; then
            fail "Refusing to overwrite an unmanaged Netplan file: $PERSISTENT_FILE"
        fi
        cp -p "$PERSISTENT_FILE" "$BACKUP_FILE" ||
            fail "Could not back up the existing Propstat network configuration."
        HAD_PREVIOUS=1
    fi

    {
        printf '%s\n' "$CONFIG_MARKER" "network:" "  version: 2" "  ethernets:" "    ${INTERFACE}:"
        if [ -n "$VLAN_ID" ]; then
            printf '%s\n' \
                "      dhcp4: false" \
                "      dhcp6: false" \
                "      accept-ra: false" \
                "      link-local: []" \
                "  vlans:" \
                "    ${VLAN_INTERFACE}:" \
                "      id: ${VLAN_ID}" \
                "      link: ${INTERFACE}"
        fi

        # The IP settings, for the adapter or its VLAN.
        case $IPV4_MODE in
            dhcp) printf '%s\n' "      dhcp4: true" ;;
            *) printf '%s\n' "      dhcp4: false" ;;
        esac

        case $IPV6_MODE in
            dhcp)
                printf '%s\n' "      dhcp6: true" "      accept-ra: true"
                ;;
            *)
                printf '%s\n' "      dhcp6: false" "      accept-ra: false"
                ;;
        esac

        if [ "$IPV4_MODE" = static ] || [ "$IPV6_MODE" = static ]; then
            printf '%s\n' "      addresses:"
            [ "$IPV4_MODE" != static ] || printf "        - '%s'\n" "$IPV4_ADDRESS"
            [ "$IPV6_MODE" != static ] || printf "        - '%s'\n" "$IPV6_ADDRESS"
        fi

        if [ -n "$IPV4_GATEWAY" ] || [ -n "$IPV6_GATEWAY" ]; then
            printf '%s\n' "      routes:"
            [ -z "$IPV4_GATEWAY" ] || {
                printf '%s\n' "        - to: 0.0.0.0/0"
                printf "          via: '%s'\n" "$IPV4_GATEWAY"
            }
            [ -z "$IPV6_GATEWAY" ] || {
                printf '%s\n' "        - to: ::/0"
                printf "          via: '%s'\n" "$IPV6_GATEWAY"
            }
        fi

        if [ -n "$DNS_SERVERS" ]; then
            printf '%s\n' "      nameservers:" "        addresses:"
            OLD_IFS=$IFS
            IFS=,
            for DNS_SERVER in $DNS_SERVERS; do
                [ -n "$DNS_SERVER" ] || fail "DNS server list contains an empty entry."
                printf "          - '%s'\n" "$DNS_SERVER"
            done
            IFS=$OLD_IFS
        fi
    } > "$CONFIG_FILE"

    chmod 600 "$CONFIG_FILE"
    mkdir -p "${TMP_DIR}/etc/netplan"
    cp "$CONFIG_FILE" "${TMP_DIR}/etc/netplan/${CONFIG_PREFIX}-${INTERFACE}.yaml"
    if ! netplan generate --root-dir "$TMP_DIR"; then
        fail "Netplan rejected the generated configuration."
    fi

    # Save the new configuration, arm the rollback for the next boot, and reboot.
    # The change only takes effect after the reboot; it must then be confirmed
    # within CONFIRM_TIMEOUT seconds, otherwise the previous configuration returns.
    install -d -o root -g root -m 700 "$STATE_DIR"
    if [ "$HAD_PREVIOUS" -eq 1 ]; then
        install -o root -g root -m 600 "$BACKUP_FILE" "${STATE_DIR}/previous.yaml"
    fi
    PREVIOUS_ADDRESS=$(adapter_ipv4 "$INTERFACE")
    printf '%s\n' "$PERSISTENT_FILE" > "${STATE_DIR}/target"
    printf '%s\n' "$INTERFACE" > "${STATE_DIR}/interface"
    printf '%s\n' "$PREVIOUS_ADDRESS" > "${STATE_DIR}/previous_address"

    # Until the rollback is armed, a failure restores the previous file.
    RESTORE_PENDING=1
    install -o root -g root -m 600 "$CONFIG_FILE" "$PERSISTENT_FILE" || {
        rm -rf "$STATE_DIR"
        fail "Could not save the network configuration."
    }

    if ! install_rollback_units; then
        remove_rollback_units
        rm -rf "$STATE_DIR"
        fail "Could not arm the automatic rollback; nothing was changed."
    fi
    # The rollback timer now owns the previous configuration.
    RESTORE_PENDING=0

    if [ "$IPV4_MODE" = static ]; then
        NEW_ADDRESS=${IPV4_ADDRESS%/*}
    elif [ "$IPV6_MODE" = static ]; then
        NEW_ADDRESS=${IPV6_ADDRESS%/*}
    else
        NEW_ADDRESS=
    fi

    printf '\n%s\n' "The new network configuration is saved. The system reboots in ${REBOOT_DELAY} seconds to apply it; this session will be closed."
    if [ -n "$NEW_ADDRESS" ]; then
        printf '%s\n' "After the restart, reconnect with:  ssh ${SUDO_USER:-<user>}@${NEW_ADDRESS}"
    else
        printf '%s\n' "The new address comes from DHCP: look it up in the DHCP server's leases or the hypervisor's VM summary."
    fi
    printf '%s\n' \
        "Then confirm the change with:       sudo network-settings --confirm" \
        "Without confirmation within $((CONFIRM_TIMEOUT / 60)) minutes after the restart, the previous configuration is restored."

    logger -t "$LOG_TAG" "Network change on ${INTERFACE}${VLAN_ID:+ (VLAN ${VLAN_ID})} saved; rebooting to apply it"
    if ! systemd-run --quiet --collect --on-active="${REBOOT_DELAY}s" /bin/systemctl reboot; then
        printf '%s\n' "Could not schedule the reboot. Reboot now with: sudo reboot" >&2
        exit 1
    fi
    exit 0
}

# ==============================================================================
# MAIN
# ==============================================================================

case $ACTION in
    status) status_change ;;
    confirm) confirm_change; exit 0 ;;
    rollback) rollback_change; exit 0 ;;
esac

case $ACTION in
    hostname|all)
        load_confirm_continue
        change_hostname
        ;;
esac

case $ACTION in
    ip)
        change_ip
        ;;
    all)
        printf '\n'
        CHANGE_IP=0
        confirm_continue -n \
            -startmsg="Do you want to change the IP settings?" \
            -endmsg= \
            msg_yes="Starting the IP configuration." \
            msg_no="The IP settings were not changed." \
            on_yes="CHANGE_IP=1" \
            on_no="CHANGE_IP=0"
        [ "$CHANGE_IP" -eq 0 ] || change_ip
        ;;
esac
exit 0
