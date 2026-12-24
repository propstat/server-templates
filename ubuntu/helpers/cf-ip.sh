#!/bin/sh
# cf_ip.sh — Provide Cloudflare IP ranges for Nginx configuration
# Source this file: . ./cf-ip.sh

set -eu

if [ "$(id -u)" -ne 0 ]; then
    if ! command -v sudo >/dev/null 2>&1; then
        printf '%s\n' "Error: sudo is required to update Cloudflare IP ranges." >&2
        exit 1
    fi

    printf '%s\n' "Root privileges are required; requesting sudo." >&2
    exec sudo -- "$0" "$@"
fi

# Configuration
CONFIG_DIR="/etc/propstat/global"
CFIPS_FILE="${CONFIG_DIR}/cfips.yaml"

IP_URL="https://api.cloudflare.com/client/v4/ips"

# ==============================================================================
# PROPSTAT LOGGING
# ==============================================================================

log_info() {
    logger -t Propstat -p user.info "$1"
}

log_notice() {
    logger -t Propstat -p user.notice "$1"
}

log_warning() {
    logger -t Propstat -p user.warning "$1"
}

log_error() {
    logger -t Propstat -p user.err "$1"
}

TMP_JSON=""
TMP_YAML=""

# Remove temporary files and log unexpected script termination.
# shellcheck disable=SC2329 # invoked via trap
on_exit() {
    status=$?
    rm -f "$TMP_JSON" "$TMP_YAML"
    if [ "$status" -ne 0 ]; then
        log_error "Script terminated with exit status ${status}"
    fi
}

trap on_exit EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

log_info "Starting Cloudflare IP range update"

# Ensure the commands for the update are available; Nginx is optional.
for cmd in curl jq logger cmp install mktemp; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        log_error "Required command not found: $cmd"
        exit 1
    fi
done

# Create the configuration directory with public read permissions.
if ! install -d -o root -g root -m 755 "$CONFIG_DIR"; then
    log_error "Failed to create configuration directory: $CONFIG_DIR"
    exit 1
fi

if ! chmod 755 "$CONFIG_DIR"; then
    log_error "Failed to set configuration directory permissions"
    exit 1
fi

# Create temporary files; on_exit removes them.
TMP_JSON=$(mktemp) || {
    log_error "Failed to create a temporary Cloudflare response file"
    exit 1
}

TMP_YAML=$(mktemp) || {
    log_error "Failed to create a temporary IP configuration file"
    exit 1
}

# Download Cloudflare's IPv4 and IPv6 ranges in one request.
if ! curl --fail --silent --show-error --location \
    --proto '=https' --tlsv1.2 \
    "$IP_URL" -o "$TMP_JSON" 2>&1; then
    log_error "Failed to download Cloudflare IP ranges"
    exit 1
fi

# Reject API errors, missing lists, and malformed list entries before updating files.
if ! jq -e '
    .success == true
    and (.result.ipv4_cidrs | type == "array" and length > 0 and
        all(.[]; type == "string" and test("^[^[:space:]]+$")))
    and (.result.ipv6_cidrs | type == "array" and length > 0 and
        all(.[]; type == "string" and test("^[^[:space:]]+$")))
' "$TMP_JSON" >/dev/null; then
    log_error "Cloudflare returned an invalid IP range response"
    exit 1
fi

if ! jq -r '
    "ipv4_cidrs:\n"
    + ([.result.ipv4_cidrs[] | "  - " + tojson] | join("\n"))
    + "\nipv6_cidrs:\n"
    + ([.result.ipv6_cidrs[] | "  - " + tojson] | join("\n"))
    + "\n"
' "$TMP_JSON" > "$TMP_YAML"; then
    log_error "Failed to create the Cloudflare IP configuration"
    exit 1
fi

if [ ! -s "$TMP_YAML" ]; then
    log_error "Cloudflare returned an empty IP configuration"
    exit 1
fi

CHANGED=0

# Compare and atomically update the combined IPv4 and IPv6 configuration.
if ! cmp -s "$CFIPS_FILE" "$TMP_YAML"; then
    if install -o root -g root -m 644 "$TMP_YAML" "$CFIPS_FILE"; then
        log_notice "Updated Cloudflare IP ranges"
        CHANGED=1
    else
        log_error "Failed to update $CFIPS_FILE"
        exit 1
    fi
elif ! chmod 644 "$CFIPS_FILE"; then
    log_error "Failed to set configuration file permissions"
    exit 1
fi

# Validate and restart Nginx only if it is installed and the ranges changed.
if ! command -v nginx >/dev/null 2>&1; then
    log_info "Nginx is not installed; no restart required"
elif [ "$CHANGED" -eq 0 ]; then
    log_info "Cloudflare IP ranges unchanged; Nginx restart not required"
else
    log_info "Validating Nginx configuration"

    if nginx -t 2>&1; then
        if systemctl restart nginx 2>&1; then
            log_info "Nginx restarted successfully"
        else
            log_error "Failed to restart Nginx"
            exit 1
        fi
    else
        log_error "Nginx configuration validation failed; service not restarted"
        exit 1
    fi
fi

log_info "Cloudflare IP range update completed"
exit 0