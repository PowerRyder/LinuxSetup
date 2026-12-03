#!/bin/bash

set -e

# Ensure root privileges
if [[ $EUID -ne 0 ]]; then
  echo "Please run this script as root."
  exit 1
fi

read -p "Enter NEW SSH port (e.g., 2222): " NEW_PORT
read -p "Enter the server's IP to bind SSH to: " BIND_IP

if ! [[ "$NEW_PORT" =~ ^[0-9]+$ ]] || (( NEW_PORT < 1 || NEW_PORT > 65535 )); then
  echo "Invalid port: $NEW_PORT"
  exit 1
fi

# Backup SSH config (timestamped so re-running never overwrites the original backup)
BACKUP="/etc/ssh/sshd_config.bak.$(date +%Y%m%d%H%M%S)"
cp /etc/ssh/sshd_config "$BACKUP"
echo "Backup saved to $BACKUP"

# Update Port
sed -i "/^\s*#\?\s*Port\s\+/c\Port $NEW_PORT" /etc/ssh/sshd_config

# Disable root login
sed -i "/^\s*#\?\s*PermitRootLogin\s\+/c\PermitRootLogin no" /etc/ssh/sshd_config

# Force IPv4 only
sed -i "/^\s*#\?\s*AddressFamily\s\+/c\AddressFamily inet" /etc/ssh/sshd_config

# Remove all existing ListenAddress lines (commented or not)
sed -i '/^\s*#\?\s*ListenAddress\s\+/d' /etc/ssh/sshd_config

# Add our desired ListenAddress
echo "ListenAddress $BIND_IP" >> /etc/ssh/sshd_config

# SELinux only lets sshd bind ports labeled ssh_port_t (just 22 by default),
# so a custom port must be labeled or sshd fails with "Bind ... Permission denied".
if command -v getenforce >/dev/null 2>&1 && [[ "$(getenforce)" != "Disabled" ]]; then
  if ! command -v semanage >/dev/null 2>&1; then
    echo "Installing semanage (policycoreutils-python-utils)..."
    dnf install -y policycoreutils-python-utils
  fi
  echo "Allowing SSH on TCP port $NEW_PORT in SELinux..."
  # -a fails if the port is already defined (e.g. on a re-run); -m modifies it instead
  semanage port -a -t ssh_port_t -p tcp "$NEW_PORT" 2>/dev/null \
    || semanage port -m -t ssh_port_t -p tcp "$NEW_PORT"
fi

# Validate config, then restart; roll back if sshd won't come up so we don't lock ourselves out
restore_sshd() {
  echo "Restoring previous config from $BACKUP..."
  cp "$BACKUP" /etc/ssh/sshd_config
  systemctl restart sshd || true
}

if ! sshd -t; then
  echo "sshd config test failed."
  restore_sshd
  exit 1
fi

if ! systemctl restart sshd; then
  echo "sshd failed to start with the new config:"
  journalctl -u sshd -n 10 --no-pager || true
  restore_sshd
  exit 1
fi



# Check and handle firewalld
if systemctl is-active --quiet firewalld; then
  echo -e "\n Firewalld is running. Temporarily stopping it to avoid port blocking..."
  systemctl stop firewalld
  echo "Firewalld stopped. You can now test the new SSH connection safely."
else
  echo -e "\n Firewalld is not running. No action needed."
fi


# Install and configure fail2ban
echo -e "\n Installing fail2ban..."
dnf install -y fail2ban

echo -e "\n Configuring fail2ban to monitor port $NEW_PORT..."

# Safely remove any existing [sshd] block from jail.local
if [[ -f /etc/fail2ban/jail.local ]]; then
  awk '
    BEGIN { in_block=0 }
    /^\[sshd\]/ { in_block=1; next }
    /^\[/ && in_block { in_block=0 }
    !in_block { print }
  ' /etc/fail2ban/jail.local > /etc/fail2ban/jail.tmp && mv /etc/fail2ban/jail.tmp /etc/fail2ban/jail.local
fi

# Add updated [sshd] block
cat >> /etc/fail2ban/jail.local <<EOF
[sshd]
enabled = true
port    = $NEW_PORT
logpath = /var/log/secure
maxretry = 5
bantime = 1h
findtime = 10m

EOF

# Start and enable fail2ban
systemctl enable --now fail2ban
systemctl restart fail2ban

echo -e "\n fail2ban is now protecting SSH on port $NEW_PORT."


# Show success message
echo -e "\n SSH configuration updated and daemon restarted."
echo -e "\n Now test your new SSH connection from a new terminal:"
echo -e "ssh -p $NEW_PORT your_user@$BIND_IP\n"
echo -e "Do NOT close this session until confirmed!"



sudo dnf install -y firewalld

sudo systemctl start firewalld

sudo systemctl enable firewalld

sudo systemctl status firewalld

sudo firewall-cmd --permanent --add-port=$NEW_PORT/tcp

sudo firewall-cmd --permanent --remove-service=ssh

sudo firewall-cmd --permanent --remove-port=22/tcp

sudo firewall-cmd --reload

sudo firewall-cmd --list-all
