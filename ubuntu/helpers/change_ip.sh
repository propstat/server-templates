#!/bin/sh
set -eu

CONFIG_DIR="/etc/netplan"
CONFIG_PREFIX="99-propstat"
CONFIG_MARKER="# Managed by Propstat change_ip.sh"
ROLLBACK_TIMEOUT=120
# Changes made over SSH: time to reconnect to the new address and confirm.
REMOTE_ROLLBACK_TIMEOUT=300
STATE_DIR="/var/lib/propstat/change-ip"
ROLLBACK_UNIT="propstat-change-ip-rollback"

usage() {
    printf '%s\n' \
        "Usage: $0 [--list|--status|--confirm|--rollback|--help]" \
        "" \
        "List interface IP addresses and interactively configure a physical Ethernet adapter." \
        "Address changes roll back automatically unless confirmed." \
        "" \
        "  --list      Show interface addresses." \
        "  --status    Show whether a change is waiting for confirmation" \
        "              (exit code 0 if one is, 3 if none is)." \
        "  --confirm   Keep a change made over SSH (run it after reconnecting)." \
        "  --rollback  Undo a change made over SSH that is waiting for confirmation."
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

ACTION=configure
case ${1:-} in
    --status|--confirm|--rollback)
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

for command_name in ip ss netplan awk sed grep mktemp install tee readlink systemd-run systemctl logger; do
    command -v "$command_name" >/dev/null 2>&1 ||
        fail "Required command not found: $command_name"
done

if [ "$(id -u)" -ne 0 ]; then
    if ! command -v sudo >/dev/null 2>&1; then
        fail "Root privileges are required to change network settings; sudo was not found."
    fi

    printf '%s\n' "Root privileges are required to change network settings." >&2
    sudo -v || fail "Could not authenticate with sudo."
    exec sudo -n -- "$0" "$@"
fi

[ -d "$CONFIG_DIR" ] || fail "Netplan configuration directory not found: $CONFIG_DIR"

SELF=$(readlink -f "$0")

change_pending() {
    [ -f "${STATE_DIR}/target" ]
}

# Keep a change made over SSH: cancel the scheduled rollback.
confirm_change() {
    change_pending || fail "No network change is waiting for confirmation."
    systemctl stop "${ROLLBACK_UNIT}.timer" 2>/dev/null || true
    rm -rf "$STATE_DIR"
    logger -t propstat-change-ip "Network change confirmed"
    printf '%s\n' "Network change confirmed and kept."
}

# Report a change waiting for confirmation: exit 0 if there is one, 3 if not.
status_change() {
    if ! change_pending; then
        printf '%s\n' "No network change is waiting for confirmation."
        exit 3
    fi
    interface=$(cat "${STATE_DIR}/interface" 2>/dev/null || printf '%s' "unknown")
    printf 'A network change on %s is waiting for confirmation.\n' "$interface"
    if systemctl is-active --quiet "${ROLLBACK_UNIT}.timer"; then
        deadline=$(cat "${STATE_DIR}/deadline" 2>/dev/null || printf '0')
        left=$((deadline - $(date +%s)))
        [ "$left" -ge 0 ] || left=0
        printf 'Without confirmation, it is rolled back automatically in about %s seconds.\n' "$left"
    else
        printf '%s\n' \
            "The automatic rollback is no longer scheduled (for example after a reboot)." \
            "The new configuration stays until it is confirmed or rolled back."
    fi
    exit 0
}

# Undo a change made over SSH. Run by the rollback timer, or by hand.
rollback_change() {
    if ! change_pending; then
        printf '%s\n' "No network change is waiting for confirmation; nothing to roll back."
        return 0
    fi
    systemctl stop "${ROLLBACK_UNIT}.timer" 2>/dev/null || true

    # Run by hand: restoring the old address may cut this SSH session, so do
    # the work outside it, like the change itself.
    if [ "${PROPSTAT_CHANGE_IP_DETACHED:-0}" != 1 ]; then
        previous_address=$(cat "${STATE_DIR}/previous_address" 2>/dev/null || true)
        printf '%s\n' "Restoring the previous network configuration in 3 seconds. This SSH session may disconnect."
        if [ -n "$previous_address" ]; then
            printf 'Reconnect with:  ssh %s@%s\n' "${SUDO_USER:-<user>}" "$previous_address"
        fi
        # shellcheck disable=SC2016 # $0 is expanded by the inner shell
        systemd-run --quiet --collect --setenv=PROPSTAT_CHANGE_IP_DETACHED=1 \
            /bin/sh -c 'sleep 3; exec "$0" --rollback' "$SELF" ||
            fail "Could not start the rollback."
        return 0
    fi

    target=$(cat "${STATE_DIR}/target")
    if [ -f "${STATE_DIR}/previous.yaml" ]; then
        install -o root -g root -m 600 "${STATE_DIR}/previous.yaml" "$target"
    else
        rm -f "$target"
    fi
    netplan generate
    netplan apply
    rm -rf "$STATE_DIR"
    logger -t propstat-change-ip "Network change not confirmed; previous configuration restored"
    printf '%s\n' "Previous network configuration restored."
}

case $ACTION in
    status) status_change ;;
    confirm) confirm_change; exit 0 ;;
    rollback) rollback_change; exit 0 ;;
esac

if change_pending; then
    fail "A network change is waiting for confirmation. Run 'change-ip --confirm' to keep it or 'change-ip --rollback' to undo it."
fi

list_addresses
printf '\n%s\n' \
    "This helper configures physical Ethernet adapters only." \
    "Changes are applied temporarily and roll back automatically unless confirmed."

INTERFACES=$(ip -o link show | awk -F': ' '$2 != "lo" { sub(/@.*/, "", $2); print $2 }')
[ -n "$INTERFACES" ] || fail "No network interfaces were found."

printf '%s\n' "Available interface names:"
printf '%s\n' "$INTERFACES" | sed 's/^/  /'
# --- Input validation ----------------------------------------------------------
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

is_listed_interface() {
    case $1 in
        ""|*[!a-zA-Z0-9_.-]*) return 1 ;;
    esac
    printf '%s\n' "$INTERFACES" | grep -Fxq "$1"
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

ask "DNS server IPs, comma-separated (leave blank to use DNS from the existing config or DHCP): " \
    is_dns_list \
    "Invalid DNS servers. Enter IPv4 or IPv6 addresses separated by commas, for example 1.1.1.1,9.9.9.9, or leave it blank." \
    optional
DNS_SERVERS=$(printf '%s' "$REPLY" | tr -d ' ')

TMP_DIR=$(mktemp -d) || fail "Could not create temporary files."
CONFIG_FILE="${TMP_DIR}/netplan.yaml"
PERSISTENT_FILE="${CONFIG_DIR}/${CONFIG_PREFIX}-${INTERFACE}.yaml"
BACKUP_FILE="${TMP_DIR}/previous.yaml"
HAD_PREVIOUS=0
RESTORE_PENDING=0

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

# True when an SSH connection reaches this machine through an address on the
# chosen interface: applying the change may cut that connection.
ssh_uses_interface() {
    iface_addrs=$(ip -o address show dev "$INTERFACE" | awk '{ sub(/\/.*/, "", $4); print $4 }')
    [ -n "$iface_addrs" ] || return 1
    ssh_addrs=$(ss -Htnp state established 2>/dev/null |
        awk '/"sshd/ { print $3 }' |
        sed -e 's/:[0-9]*$//' -e 's/^\[//' -e 's/\]$//' -e 's/^::ffff://' -e 's/%.*$//')
    for ssh_addr in $ssh_addrs; do
        if printf '%s\n' "$iface_addrs" | grep -Fxq "$ssh_addr"; then
            SSH_ADDRESS=$ssh_addr
            return 0
        fi
    done
    return 1
}

# Over SSH, netplan try cannot work: the new address drops the session, and
# with it the prompt that confirms the change. Instead, apply the change and
# its rollback timer outside this session, and confirm from a new connection.
apply_over_ssh() {
    install -d -o root -g root -m 700 "$STATE_DIR"
    if [ "$HAD_PREVIOUS" -eq 1 ]; then
        install -o root -g root -m 600 "$BACKUP_FILE" "${STATE_DIR}/previous.yaml"
    fi
    printf '%s\n' "$PERSISTENT_FILE" > "${STATE_DIR}/target"
    printf '%s\n' "$INTERFACE" > "${STATE_DIR}/interface"
    printf '%s\n' "$SSH_ADDRESS" > "${STATE_DIR}/previous_address"
    printf '%s\n' "$(($(date +%s) + REMOTE_ROLLBACK_TIMEOUT))" > "${STATE_DIR}/deadline"

    # Until the rollback timer exists, a failure restores the previous file.
    RESTORE_PENDING=1
    install -o root -g root -m 600 "$CONFIG_FILE" "$PERSISTENT_FILE" || {
        rm -rf "$STATE_DIR"
        fail "Could not save the network configuration."
    }

    systemctl reset-failed "${ROLLBACK_UNIT}.service" 2>/dev/null || true
    if ! systemd-run --quiet --collect --unit="$ROLLBACK_UNIT" \
        --on-active="${REMOTE_ROLLBACK_TIMEOUT}s" \
        --setenv=PROPSTAT_CHANGE_IP_DETACHED=1 "$SELF" --rollback; then
        rm -rf "$STATE_DIR"
        fail "Could not schedule the automatic rollback; nothing was changed."
    fi
    # The rollback timer now owns the previous configuration.
    RESTORE_PENDING=0

    if [ "$IPV4_MODE" = static ]; then
        new_address=${IPV4_ADDRESS%/*}
    elif [ "$IPV6_MODE" = static ]; then
        new_address=${IPV6_ADDRESS%/*}
    else
        new_address=
    fi

    printf '\n%s\n' "Applying the new configuration in 3 seconds. This SSH session may disconnect."
    if [ -n "$new_address" ]; then
        printf '%s\n' "Reconnect with:  ssh ${SUDO_USER:-<user>}@${new_address}"
    else
        printf '%s\n' "The new address comes from DHCP: look it up in the DHCP server's leases or the hypervisor's VM summary."
    fi
    printf '%s\n' \
        "Then run:        sudo change-ip --confirm" \
        "Without confirmation within ${REMOTE_ROLLBACK_TIMEOUT} seconds, the previous configuration is restored." \
        "To undo it sooner, run 'sudo change-ip --rollback'."

    if ! systemd-run --quiet --collect /bin/sh -c 'sleep 3; netplan generate && netplan apply'; then
        printf '%s\n' "Could not start applying the new configuration; undoing it."
        PROPSTAT_CHANGE_IP_DETACHED=1 rollback_change
    fi
    exit 0
}

if ssh_uses_interface; then
    apply_over_ssh
fi

if [ "$HAD_PREVIOUS" -eq 1 ]; then
    rm -f "$PERSISTENT_FILE"
fi
RESTORE_PENDING=1

printf '\n%s\n' "Testing the proposed network configuration."
if ! netplan try --config-file "$CONFIG_FILE" --timeout "$ROLLBACK_TIMEOUT" 2>&1 |
    tee "${TMP_DIR}/netplan-try.log"; then
    restore_previous_config
    fail "Netplan could not apply the proposed configuration; the previous configuration was restored."
fi
if ! grep -Fxq "Configuration accepted." "${TMP_DIR}/netplan-try.log"; then
    restore_previous_config
    fail "The network configuration was not confirmed; the previous configuration was restored."
fi

install -o root -g root -m 600 "$CONFIG_FILE" "$PERSISTENT_FILE" ||
    fail "Could not persist the network configuration; restoring the previous configuration."

if ! netplan generate || ! netplan apply; then
    restore_previous_config
    fail "Could not persistently apply the network configuration; the previous configuration was restored."
fi

RESTORE_PENDING=0
printf 'Network configuration for %s saved in %s.\n' "$INTERFACE" "$PERSISTENT_FILE"