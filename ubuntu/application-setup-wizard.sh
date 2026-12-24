#!/bin/sh
set -eu

# Variables

REPO_URL="https://github.com/propstat/server-templates.git"
REPO_DIR="/opt/propstat/server-templates"
SOURCE_DIR="$REPO_DIR/ubuntu/strategies"
PROPSTAT_DIR="/etc/propstat"
STRATEGIES_DIR="/etc/propstat/strategies"
# Exists while the setup waits to resume after a network change over SSH.
RESUME_FILE="/var/lib/propstat/setup-wizard.resume"
ps_licenseserver=""

# ==============================================================================
# PROPSTAT COLOR PALETTE
# ==============================================================================

# CI COLORS
PS_DARK_BLUE=$(printf '\033[38;2;0;40;85m')       # #002855
PS_LIGHT_BLUE=$(printf '\033[38;2;94;147;219m')   # #5E93DB
PS_GREY=$(printf '\033[38;2;63;68;68m')           # #3F4444
PS_SKY_BLUE=$(printf '\033[38;2;221;229;237m')    # #DDE5ED

# INTERFACE COLORS
PS_RED=$(printf '\033[38;2;218;41;28m')            # #DA291C
PS_ORANGE=$(printf '\033[38;2;253;170;99m')        # #FDAA63
PS_YELLOW=$(printf '\033[38;2;250;224;83m')        # #FAE053
PS_GREEN=$(printf '\033[38;2;92;170;127m')         # #5CAA7F

# TERMINAL FORMATTING
PS_BOLD=$(printf '\033[1m')
PS_DIM=$(printf '\033[2m')
NC=$(printf '\033[0m')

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

# ==============================================================================
# Checks for a Supported System
# ==============================================================================

if [ "$(uname -s)" != Linux ] || ! command -v apt-get >/dev/null 2>&1; then
    printf '%s\n' "${PS_RED}${PS_BOLD}Error: Propstat can only be installed on Ubuntu or another Debian-based Linux with apt-get.${NC}" >&2
    printf '%s\n' "${PS_RED}${PS_BOLD}Detected system: $(uname -s). Run this installer on the target server.${NC}" >&2
    log_error "Installation aborted: unsupported system $(uname -s) or apt-get missing."
    exit 1
fi

# ==============================================================================
# Checks for Root Privileges
# ==============================================================================

log_info "Checking for root privileges."

abort_missing_privileges() {
    printf '%s\n' "${PS_RED}${PS_BOLD}Error: Installation aborted due to missing privileges.${NC}" >&2
    log_error "Installation aborted due to missing privileges."
    exit 1
}

if [ "$(id -u)" -ne 0 ]; then
    if ! command -v sudo >/dev/null 2>&1; then
        printf '%s\n' "${PS_ORANGE}${PS_BOLD}Warning: sudo is required to install or remove Propstat.${NC}" >&2
        log_warning "Sudo is required to install or remove Propstat."
        abort_missing_privileges
    fi

    printf '%s\n' "${PS_GREEN}${PS_BOLD}Root privileges are required; requesting sudo.${NC}" >&2
    if ! sudo -v; then
        printf '%s\n' "${PS_ORANGE}${PS_BOLD}Warning: Could not authenticate with sudo.${NC}" >&2
        log_warning "Could not authenticate with sudo."
        abort_missing_privileges
    fi

    exec sudo -n -- "$0" "$@"
fi

# Allow a custom license server for Propstat applications that require one.
while [ "$#" -gt 0 ]; do
    case "$1" in
        --licenseserver)
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                printf '%s\n' "Error: --licenseserver requires a host name." >&2
                exit 2
            fi
            ps_licenseserver=$2
            shift 2
            ;;
        --licenseserver=*)
            ps_licenseserver=${1#*=}
            if [ -z "$ps_licenseserver" ]; then
                printf '%s\n' "Error: --licenseserver requires a host name." >&2
                exit 2
            fi
            shift
            ;;
        *)
            printf 'Error: Unknown argument: %s\n' "$1" >&2
            exit 2
            ;;
    esac
done

log_info "PROPSTAT Installation Wizard launched."

# ==========================================
# LOGO
# ==========================================
cat << EOF

=========================================================

            ${PS_DARK_BLUE}${PS_BOLD}ii${PS_LIGHT_BLUE}%%%%%%%             ${PS_DARK_BLUE}i${PS_LIGHT_BLUE}%%%%%%%${NC}           
           ${PS_DARK_BLUE}${PS_BOLD}iiii${PS_LIGHT_BLUE}%%%%%%%           ${PS_DARK_BLUE}iii${PS_LIGHT_BLUE}%%%%%%%${NC}          
          ${PS_DARK_BLUE}${PS_BOLD}iiiiii${PS_LIGHT_BLUE}%%%%%%%         ${PS_DARK_BLUE}iiiii${PS_LIGHT_BLUE}%%%%%%%${NC}         
         ${PS_DARK_BLUE}${PS_BOLD}iiiiiii ${PS_LIGHT_BLUE}%%%%%%%       ${PS_DARK_BLUE}iiiiii ${PS_LIGHT_BLUE}%%%%%%%${NC}        
        ${PS_DARK_BLUE}${PS_BOLD}iiiiiii   ${PS_LIGHT_BLUE}%%%%%%%    ${PS_DARK_BLUE}iiiiiii   ${PS_LIGHT_BLUE}%%%%%%%${NC}       
       ${PS_DARK_BLUE}${PS_BOLD}iiiiiii     ${PS_LIGHT_BLUE}%%%%%%%  ${PS_DARK_BLUE}iiiiiii     ${PS_LIGHT_BLUE}%%%%%%%${NC}      
      ${PS_DARK_BLUE}${PS_BOLD}iiiiiii       ${PS_LIGHT_BLUE}%%%%%%%${PS_DARK_BLUE}iiiiii        ${PS_LIGHT_BLUE}%%%%%%%${NC}     
     ${PS_DARK_BLUE}${PS_BOLD}iiiiiii         ${PS_LIGHT_BLUE}%%%%%%%${PS_DARK_BLUE}iiii          ${PS_LIGHT_BLUE}%%%%%%%${NC}    
    ${PS_DARK_BLUE}${PS_BOLD}iiiiiii           ${PS_LIGHT_BLUE}%%%%%%%${PS_DARK_BLUE}ii            ${PS_LIGHT_BLUE}%%%%%%%${NC}   
   ${PS_DARK_BLUE}${PS_BOLD}iiiiiiiiiiiiiiiiiiii${PS_LIGHT_BLUE}%%%%%%*%%%%%%%%%%%%%%%%%%%%%${NC}  
  ${PS_DARK_BLUE}${PS_BOLD}iiiiiiiiiiiiiiiiiiiiii${PS_LIGHT_BLUE}%%%%%%%%%%%%%%%%%%%%%%%%%%%%${NC}
 ${PS_DARK_BLUE}${PS_BOLD}iiiiiiiiiiiiiiiiiiiiiiii${PS_LIGHT_BLUE}%%%%%%%%%%%%%%%%%%%%%%%%%%%%${NC}
                                                   
${PS_DARK_BLUE}${PS_BOLD}iiiii  iiiiii iiiiii  iiiii  iiiiii iiiiii  iii  iiiiii${NC}
${PS_DARK_BLUE}${PS_BOLD}ii  ii ii  ii ii  ii  ii  ii  ii     ii    ii ii   ii${NC}  
${PS_DARK_BLUE}${PS_BOLD}iiiii  iiiiii ii  ii  iiiii     ii   ii   iiiiiii  ii${NC}  
${PS_DARK_BLUE}${PS_BOLD}ii     ii  ii iiiiii  ii     iiiiii  ii   ii   ii  ii${NC}  

=========================================================
${PS_GREEN}${PS_BOLD}Propstat Environment Installation Wizard${NC}
=========================================================

Non-Commercial use is free of charge, please consult our
license for commercial use.
Please use the following link to view the license:
https://github.com/propstat/server-templates?tab=License-1-ov-file

=========================================================

${PS_RED}${PS_BOLD}YOU ARE DOWNLOADING MATERIAL COVERED BY COPYRIGHT AND${NC}
${PS_RED}${PS_BOLD}LICENSED UNDER THE PROPSTAT LICENSE. IF YOU CONTINUE${NC}
${PS_RED}${PS_BOLD}YOU AGREE TO THE LICENSE TERMS.${NC}

=========================================================

EOF

# ==========================================
# License Agreement Acceptance
# ==========================================

log_info "Requesting acceptance of the Propstat License."

# Input ended (Ctrl-D or no terminal) before the question was answered.
abort_no_answer() {
    printf '\n%s\n' "${PS_RED}${PS_BOLD}No answer received; installation aborted.${NC}"
    log_error "PROPSTAT $1 not answered and installation aborted."
    exit 1
}

while true; do
    printf '%s' "${PS_GREEN}${PS_BOLD}Do you accept the license terms? [y/n]: ${NC}"
    read -r reply || abort_no_answer "License"

    case "$reply" in
        y|Y|yes|YES|Yes)
            printf '%s\n' "${PS_BOLD}You have accepted the license terms.${NC}"
            log_info "PROPSTAT License accepted."
            break
            ;;
        n|N|no|NO|No)
            printf '%s\n' "${PS_RED}${PS_BOLD}Installation aborted.${NC}"
            log_error "PROPSTAT License rejected and installation aborted."
            exit 0
            ;;
        *)
            printf '%s\n' "${PS_RED}${PS_BOLD}Invalid option. Please try again.${NC}"
            log_error "PROPSTAT License wrong option selected."
            ;;
    esac
done

log_info "Propstat License accepted, proceeding with installation."

# ==========================================
# Accept the Privacy Policy
# ==========================================

cat << EOF

=========================================================
${PS_GREEN}${PS_BOLD}Privacy Policy${NC}
=========================================================

${PS_RED}${PS_BOLD}THE TOOLS MIGHT YOU ARE INSTALLING${NC}
${PS_RED}${PS_BOLD}MIGHT PERFORM ACTIONS SUBJECT TO${NC}
${PS_RED}${PS_BOLD}PRIVACY REGULATIONS AND GOVERNED${NC}
${PS_RED}${PS_BOLD}BY OUR PRIVACY POLICY.${NC}

=========================================================

Please use the following link to view the privacy policy:
https://propstat.org/legal/privacy-policy/

=========================================================

EOF

log_info "Requesting acceptance of the Propstat Privacy Policy."

while true; do
    printf '%s' "${PS_GREEN}${PS_BOLD}Do you accept the privacy policy? [y/n]: ${NC}"
    read -r reply || abort_no_answer "Privacy Policy"

    case "$reply" in
        y|Y|yes|YES|Yes)
            printf '%s\n' "${PS_BOLD}You have accepted the privacy policy.${NC}"
            log_info "PROPSTAT Privacy Policy accepted."
            break
            ;;
        n|N|no|NO|No)
            printf '%s\n' "${PS_RED}${PS_BOLD}Installation aborted.${NC}"
            log_error "PROPSTAT Privacy Policy rejected and installation aborted."
            exit 0
            ;;
        *)
            printf '%s\n' "${PS_RED}${PS_BOLD}Invalid option. Please try again.${NC}"
            log_error "PROPSTAT Privacy Policy wrong option selected."
            ;;
    esac
done

# ==========================================
# Network Step and Resume
# ==========================================

# A network change reboots the system, which ends this session in the middle
# of the setup. run_network_step records that the setup reached this step;
# when the setup is started again after the restart, it resumes from there.

# Configure the network; stop the setup when the change reboots the system.
run_network_step() {
    install -d -m 755 "$(dirname "$RESUME_FILE")"
    : > "$RESUME_FILE"
    printf '\n%s\n' "Starting network configuration."
    if /usr/bin/network-settings --ip; then
        network_rc=0
    else
        network_rc=$?
    fi

    # A saved change waits for confirmation, and the helper has scheduled the
    # reboot that applies it: stop here and resume after the restart.
    if /usr/bin/network-settings --status >/dev/null 2>&1; then
        log_notice "Setup paused for a network change; the system reboots."
        printf '\n%s\n' \
            "${PS_ORANGE}${PS_BOLD}The setup is paused while the system reboots.${NC}" \
            "After reconnecting, continue it with:" \
            "  sudo sh ${REPO_DIR}/ubuntu/application-setup-wizard.sh" \
            "It shows the new network settings for confirmation and finishes the remaining steps."
        exit 0
    fi

    if [ "$network_rc" -ne 0 ]; then
        printf '%s\n' "The network settings were not changed."
        log_warning "Network configuration did not complete; continuing the setup."
    fi
}

# The steps after the network configuration; also where a resumed setup starts.
finish_setup() {
    # Automatic Updates
    confirm_continue -y \
        -startmsg="Do you want to update your Ubuntu Server automatically?" \
        on_no="printf '%s\n' 'The machine will not automatically update and reboot.'" \
        on_yes="autoupdate"

    rm -f "$RESUME_FILE"
    log_info "PROPSTAT setup finished."
    printf '%s\n' "You can now use the command propstatinstaller to launch the application installer."
    printf '%s\n' "Use the command propstatinstaller to start an installation of a specific application."
    exit 0
}

RESUMING=0
if [ -f "$RESUME_FILE" ]; then
    RESUMING=1
    log_info "Resuming the setup after the network configuration."
    printf '%s\n' "${PS_GREEN}${PS_BOLD}Resuming the setup after the network configuration.${NC}"
fi

# A network change waits for confirmation and rolls back on its own. Settle
# it first, in one question: a rollback during the setup would end this session.
if [ -x /usr/bin/network-settings ] && /usr/bin/network-settings --status >/dev/null 2>&1; then
    # Shows the new settings and the time left before the automatic rollback.
    /usr/bin/network-settings --status || true
    printf '%s\n' \
        "1) Keep these settings and continue" \
        "2) Edit the network settings (the system reboots again)" \
        "3) Undo the change and restore the previous settings"
    while true; do
        printf '%s' "${PS_GREEN}${PS_BOLD}Choose an option (1-3): ${NC}"
        read -r reply
        case "$reply" in
            1)
                /usr/bin/network-settings --confirm
                log_notice "Network change confirmed from the setup wizard."
                break
                ;;
            2)
                # This connection proves the current settings work: keep them
                # as the fallback for the next change.
                /usr/bin/network-settings --confirm
                log_notice "Network change confirmed from the setup wizard; editing again."
                run_network_step
                break
                ;;
            3)
                log_notice "Network change rolled back from the setup wizard."
                /usr/bin/network-settings --rollback
                printf '%s\n' "After reconnecting, run the setup again to continue."
                exit 0
                ;;
            *)
                printf '%s\n' "${PS_RED}${PS_BOLD}Invalid option. Please choose 1-3.${NC}"
                ;;
        esac
    done
elif [ "$RESUMING" -eq 1 ]; then
    # The change was confirmed already, or rolled back after the time ran out.
    printf '%s\n' \
        "No network change is waiting for confirmation: it was confirmed already," \
        "or it was rolled back because it was not confirmed in time."
    /usr/bin/network-settings --list || true
    . /usr/bin/confirm_continue
    RETRY_NETWORK=0
    confirm_continue -n \
        -startmsg="Do you want to change the network settings?" \
        -endmsg= \
        msg_no="Keeping the current network configuration." \
        on_no=":" \
        on_yes="RETRY_NETWORK=1"
    if [ "$RETRY_NETWORK" -eq 1 ]; then
        run_network_step
    fi
fi

if [ "$RESUMING" -eq 1 ]; then
    . /usr/bin/confirm_continue
    finish_setup
fi

# ==========================================
# Wizard Start
# ==========================================

cat << EOF

=========================================================
${PS_GREEN}${PS_BOLD}Starting Setup${NC}
=========================================================

EOF
printf '%s\n' "${PS_GREEN}${PS_BOLD}Installer Options:${NC}"
if [ -d "$PROPSTAT_DIR" ]; then
    HAS_INSTALLATION=1
    printf '%s\n' \
        "An existing Propstat installation was found." \
        "1) Update the installation, overwriting installed files" \
        "2) Remove the installation, including its binaries and cronjob" \
        "3) Abort"
else
    HAS_INSTALLATION=0
    printf '%s\n' \
        "No Propstat installation was found." \
        "1) Install" \
        "2) Abort"
fi

while true; do
    if [ "$HAS_INSTALLATION" -eq 1 ]; then
        MAX_OPTION=3
    else
        MAX_OPTION=2
    fi
    printf "${PS_GREEN}${PS_BOLD}Choose an option (1-%s): ${NC}" "$MAX_OPTION"
    read -r choice

    case "$choice" in
        1) ACTION=install; break ;;
        2)
            if [ "$HAS_INSTALLATION" -eq 1 ]; then
                ACTION=remove
                break
            fi
            printf '%s\n' "${PS_RED}${PS_BOLD}Installation aborted.${NC}"
            log_notice "Propstat installation aborted by user."
            exit 0
            ;;
        3)
            if [ "$HAS_INSTALLATION" -eq 1 ]; then
                printf '%s\n' "${PS_RED}${PS_BOLD}Installation aborted.${NC}"
                log_notice "Propstat installation aborted by user."
                exit 0
            fi
            printf '%s\n' "${PS_RED}${PS_BOLD}Invalid option. Please choose 1 or 2.${NC}"
            log_error "Propstat invalid option selected."
            ;;
        *)
            printf '%s\n' "${PS_RED}${PS_BOLD}Invalid option. Please choose 1-%s.${NC}" "$MAX_OPTION"
            log_error "Propstat invalid option selected."
            ;;
    esac
done

if [ "$ACTION" = remove ]; then
    if [ -f /etc/systemd/system/propstat-cf-ip.timer ]; then
        if systemctl is-active --quiet propstat-cf-ip.timer ||
           systemctl is-enabled --quiet propstat-cf-ip.timer; then
            systemctl disable --now propstat-cf-ip.timer
        fi

        rm -f /var/lib/systemd/timers/stamp-propstat-cf-ip.timer \
            /etc/systemd/system/propstat-cf-ip.timer \
            /etc/systemd/system/propstat-cf-ip.service
        log_notice "Propstat propstat-cf-ip timer removed."
        systemctl daemon-reload
    fi

    rm -rf "$PROPSTAT_DIR"
    rm -f /usr/bin/propstatinstaller \
        /usr/bin/confirm_continue \
        /usr/bin/cf-ip \
        /usr/bin/autoupdate \
        /usr/bin/network-settings \
        /usr/bin/timezone
    rm -rf "$REPO_DIR"
    rm -f "$RESUME_FILE" /etc/apt/apt.conf.d/60propstat-autoupdate \
        /etc/systemd/system/apt-daily-upgrade.service.d/propstat-refresh.conf
    rmdir /etc/systemd/system/apt-daily-upgrade.service.d 2>/dev/null || true
    systemctl daemon-reload
    printf '%s\n' "The Propstat Applications and their scheduled tasks have been removed."
    log_notice "Propstat Scripts removed."
    exit 0
fi

cat << EOF

=========================================================
${PS_GREEN}${PS_BOLD}Dependency Installation${NC}
=========================================================

Following additional software will be installed to
automate backups, updates and enable the use
of some applications this application requires.

- git
- rsync
- rclone
- jq
- dnsutils

=========================================================

EOF

log_info "Installing dependencies for Propstat..."

# Install missing dependencies.
packages=""

if ! command -v git >/dev/null 2>&1; then
    packages="$packages git"
fi

if ! command -v rsync >/dev/null 2>&1; then
    packages="$packages rsync"
fi

if ! command -v dig >/dev/null 2>&1; then
    packages="$packages dnsutils"
fi

if ! command -v rclone >/dev/null 2>&1; then
    packages="$packages rclone"
fi

if ! command -v jq >/dev/null 2>&1; then
    packages="$packages jq"
fi

if [ -n "$packages" ]; then
    printf '%s\n' "Running apt-get update..."
    apt-get update
    # Intentional word splitting: packages contains package names only.
    # shellcheck disable=SC2086
    printf '%s\n' "Installing missing packages..."
    printf '%s\n' "Packages to install:"
    printf '%s\n' "$packages"
    apt-get install -y $packages
    printf '%s\n' "Packages installed successfully."
    log_info "Following Propstat dependencies have been installed ($packages)."
fi

# Ensure the destination exists.
install -d "$STRATEGIES_DIR"
install -d "$(dirname "$REPO_DIR")"

if [ -d "$REPO_DIR/.git" ]; then
    REPO_ORIGIN=$(git -C "$REPO_DIR" remote get-url origin)
    if [ "$REPO_ORIGIN" != "$REPO_URL" ]; then
        printf 'Error: %s is already a checkout of a different repository.\n' "$REPO_DIR" >&2
        exit 1
    fi
    git -C "$REPO_DIR" pull --ff-only origin main
elif [ -e "$REPO_DIR" ]; then
    printf 'Error: %s exists and is not a Git checkout.\n' "$REPO_DIR" >&2
    exit 1
else
    # Clone the repository, including its history, into a persistent location.
    # --filter=blob:none downloads file contents only for the checked-out
    # paths, so virtio-drivers-mirror and win2k5 are never transferred.
    git clone --sparse --filter=blob:none --branch main "$REPO_URL" "$REPO_DIR"
fi

# Check out strategies and helpers. Cone mode also includes scripts directly
# inside ubuntu/, including the installer scripts.
git -C "$REPO_DIR" sparse-checkout set ubuntu/strategies ubuntu/helpers

# Synchronize files, overwriting existing files and deleting obsolete ones.
rsync -a --delete "$SOURCE_DIR/" "$STRATEGIES_DIR/"

printf '%s\n' "Strategies installed successfully."
printf '%s\n' "Linking installer commands to the project checkout."

install -d /usr/bin
ln -sfn "$REPO_DIR/ubuntu/helpers/propstatinstaller.sh" /usr/bin/propstatinstaller
ln -sfn "$REPO_DIR/ubuntu/helpers/confirm_continue.sh" /usr/bin/confirm_continue
ln -sfn "$REPO_DIR/ubuntu/helpers/cf-ip.sh" /usr/bin/cf-ip
ln -sfn "$REPO_DIR/ubuntu/helpers/autoupdate.sh" /usr/bin/autoupdate
ln -sfn "$REPO_DIR/ubuntu/helpers/network-settings.sh" /usr/bin/network-settings
ln -sfn "$REPO_DIR/ubuntu/helpers/timezone.sh" /usr/bin/timezone

printf '%s\n' "Scheduling daily Cloudflare IP range updates."
cat > /etc/systemd/system/propstat-cf-ip.service <<'EOF'
[Unit]
Description=Update Cloudflare IP ranges

[Service]
Type=oneshot
ExecStart=/usr/bin/cf-ip
EOF
cat > /etc/systemd/system/propstat-cf-ip.timer <<'EOF'
[Unit]
Description=Daily Cloudflare IP range update

[Timer]
OnCalendar=*-*-* 03:00:00
Persistent=true

[Install]
WantedBy=timers.target
EOF
chmod 644 /etc/systemd/system/propstat-cf-ip.service \
    /etc/systemd/system/propstat-cf-ip.timer
systemctl daemon-reload
systemctl enable --now propstat-cf-ip.timer

# Load the confirmation helper for the public IP check and update prompt.
. /usr/bin/confirm_continue

# Show the hostname and domain and offer to change them.
if ! /usr/bin/network-settings --hostname; then
    printf '%s\n' "${PS_ORANGE}${PS_BOLD}Warning: The hostname could not be changed; continuing with the current one.${NC}"
    log_warning "Hostname step failed; continuing with the current hostname."
fi

# Show the timezone and offer to change it, before the update reboot time is
# chosen in local time.

if ! /usr/bin/timezone; then
    printf '%s\n' "${PS_ORANGE}${PS_BOLD}Warning: The timezone could not be changed; continuing with the current one.${NC}"
    log_warning "Timezone step failed; continuing with the current timezone."
fi

# Determine the public IP using Cloudflare DNS, then Google DNS as a fallback.
PUBLIC_IP=$(dig +short +time=2 +tries=1 txt ch whoami.cloudflare @1.0.0.1 2>/dev/null |
    sed -n '1{s/^"//;s/"$//;p;}')
if [ -z "$PUBLIC_IP" ]; then
    PUBLIC_IP=$(dig +short +time=2 +tries=1 TXT o-o.myaddr.l.google.com @8.8.8.8 2>/dev/null |
        sed -n '1{s/^"//;s/"$//;p;}')
fi

CONFIGURE_NETWORK=0
if [ -n "$PUBLIC_IP" ]; then
    printf 'Public IP: %s\n' "$PUBLIC_IP"
    confirm_continue -y \
        -startmsg="Is this the correct public IP address?" \
        -endmsg= \
        msg_yes="Public IP confirmed." \
        msg_no="Starting network configuration." \
        on_no="CONFIGURE_NETWORK=1"
else
    printf '%s\n' "Public IP could not be determined."
    printf '%s\n' "If this service is accessible from the internet, please configure your network settings now."
fi

if [ "$CONFIGURE_NETWORK" -eq 0 ]; then
    confirm_continue -n \
        -startmsg="Do you want to configure your network settings?" \
        -endmsg= \
        on_no="printf '%s\n' 'No network settings will be changed.'" \
        on_yes="CONFIGURE_NETWORK=1"
fi

# Over SSH, this pauses the setup until you reconnect and start it again.
if [ "$CONFIGURE_NETWORK" -eq 1 ]; then
    run_network_step
fi

finish_setup
