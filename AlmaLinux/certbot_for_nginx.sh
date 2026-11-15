#!/bin/bash

# ==============================================================================
#
# Installs Certbot with the Nginx plugin and makes sure automatic renewal
# is configured.
#
# Install order:
#   1. EPEL packages (certbot + python3-certbot-nginx) via dnf.
#   2. If dnf cannot resolve them (e.g. EPEL's python3-pyOpenSSL was built
#      against a newer python3-cryptography than the AlmaLinux repos ship),
#      fall back to Certbot's official pip install in a virtualenv at
#      /opt/certbot, symlinked to /usr/bin/certbot.
#
# Renewal: enables the systemd timer shipped by the EPEL package if present,
# otherwise adds a cron job for root.
#
# ==============================================================================

# --- Colors for Output ---
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m' # No Color

# --- Helper Functions ---
log_info() {
    echo -e "${GREEN}[INFO] $1${NC}"
}

log_warn() {
    echo -e "${YELLOW}[WARN] $1${NC}"
}

log_error() {
    echo -e "${RED}[ERROR] $1${NC}"
}

VENV_DIR="/opt/certbot"
INSTALL_METHOD=""

install_with_dnf() {
    log_info "Installing Certbot and the Nginx plugin from EPEL..."
    dnf install -y certbot python3-certbot-nginx
}

install_with_pip() {
    log_info "Installing Certbot and the Nginx plugin into ${VENV_DIR}..."
    dnf install -y python3 augeas-libs || return 1

    if [[ ! -x "${VENV_DIR}/bin/python" ]]; then
        python3 -m venv "$VENV_DIR" || return 1
    fi

    "${VENV_DIR}/bin/pip" install --upgrade pip || return 1
    "${VENV_DIR}/bin/pip" install --upgrade certbot certbot-nginx || return 1

    ln -sf "${VENV_DIR}/bin/certbot" /usr/bin/certbot
}

# Enables a systemd renewal timer if one exists, otherwise adds a root cron job.
setup_renewal() {
    log_info "Checking for existing renewal configurations..."

    # EPEL ships certbot-renew.timer, but it is not enabled by default.
    local unit
    for unit in certbot-renew.timer certbot.timer; do
        if systemctl cat "$unit" &>/dev/null; then
            if systemctl enable --now "$unit"; then
                log_info "Systemd timer '${unit}' is enabled and active."
                return 0
            fi
            log_error "Failed to enable '${unit}'."
            return 1
        fi
    done

    if [[ -f /etc/cron.d/certbot ]]; then
        log_warn "A '/etc/cron.d/certbot' file already exists. No action needed."
        return 0
    fi

    log_info "No systemd timer or cron.d file found. Checking root crontab..."

    local cron_job_command="$CERTBOT_PATH renew --quiet"
    local cron_schedule="17 2,14 * * *" # Runs at 2:17 AM and 2:17 PM daily
    local full_cron_job="$cron_schedule $cron_job_command"

    if crontab -l -u root 2>/dev/null | grep -Fq -- "$cron_job_command"; then
        log_warn "A cron job for Certbot renewal already exists in the root crontab. No action needed."
        return 0
    fi

    log_info "No renewal job found. Adding a new cron job for root..."
    if (crontab -l -u root 2>/dev/null; echo "$full_cron_job") | crontab -u root -; then
        log_info "Successfully added the following cron job:"
        echo "  $full_cron_job"
        return 0
    fi

    log_error "Failed to add the cron job."
    return 1
}

# --- Pre-flight Checks ---
if [[ $EUID -ne 0 ]]; then
   log_error "This script must be run as root. Please use 'sudo'."
   exit 1
fi

echo "======================================================"
echo "  Certbot (Nginx) Installation & Auto-Renewal Setup"
echo "======================================================"
echo

# --- Install Certbot ---
if CERTBOT_PATH=$(command -v certbot); then
    log_info "Certbot is already installed at ${CERTBOT_PATH}. Skipping installation."
elif install_with_dnf; then
    INSTALL_METHOD="dnf"
else
    echo
    log_warn "dnf could not install Certbot from EPEL (see the error above)."
    log_warn "Falling back to Certbot's official pip install in ${VENV_DIR}."
    if ! install_with_pip; then
        log_error "pip installation of Certbot failed."
        exit 1
    fi
    INSTALL_METHOD="pip"
fi

CERTBOT_PATH=$(command -v certbot)
if [[ -z "$CERTBOT_PATH" ]]; then
    log_error "Certbot executable not found. Please ensure Certbot is installed correctly."
    exit 1
fi
log_info "Using Certbot at ${CERTBOT_PATH} ($("$CERTBOT_PATH" --version 2>&1))."

if ! "$CERTBOT_PATH" plugins 2>/dev/null | grep -q '^\* nginx'; then
    log_warn "The Certbot Nginx plugin is not available. 'certbot --nginx' will not work."
fi

echo

# --- Configure Automatic Renewal ---
setup_renewal || exit 1

# --- Final Notes ---
echo
log_info "✅ Done! Certbot is installed and automatic renewal is configured."
log_info "As a final check, it's highly recommended to run a dry run:"
log_warn "  sudo certbot renew --dry-run"

if [[ "$INSTALL_METHOD" == "pip" ]]; then
    echo
    log_info "Certbot was installed with pip, so dnf will not update it."
    log_info "Upgrade it periodically with:"
    log_warn "  sudo ${VENV_DIR}/bin/pip install --upgrade certbot certbot-nginx"
fi
