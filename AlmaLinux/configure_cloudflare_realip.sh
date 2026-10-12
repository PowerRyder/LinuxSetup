#!/bin/bash
set -e

# Make nginx see the REAL visitor IP when the site sits behind Cloudflare.
#
#     sudo ./configure_cloudflare_realip.sh
#
# Writes /etc/nginx/conf.d/cloudflare-realip.conf, which defines $real_client_ip
# at http level for every site on this server. Safe to re-run.
#
# ─────────────────────────────────────────────────────────────────────────────
# WHY NOT THE ONE-LINER EVERY GUIDE GIVES YOU
#
#     map $http_cf_connecting_ip $real_client_ip {
#         ""      $remote_addr;
#         default $http_cf_connecting_ip;
#     }
#
# That reads as "if the CF-Connecting-IP header is set, believe it" — and nothing
# checks WHO SENT it. A server's origin IP is not a secret, so anything that can
# reach it directly can send that header with any value and be believed. Apps
# then key rate limits, audit logs and abuse detection on an attacker-chosen
# string.
#
# set_real_ip_from asks who sent the header instead: nginx rewrites $remote_addr
# from CF-Connecting-IP ONLY when the peer is one of Cloudflare's edge addresses,
# and ignores it from everyone else.
#
# ⚠️  BELT AND BRACES: this makes the header untrustworthy from a non-Cloudflare
# peer, but does not stop that peer reaching the origin at all. The stronger
# control is a firewall allowing 80/443 only from these same ranges.
#
# ⚠️  THIS AFFECTS EVERY SITE ON THE BOX, not just new ones. Sites behind
# Cloudflare start seeing real visitor addresses in $remote_addr and their access
# logs instead of Cloudflare edge IPs — normally what you want, but if any site
# uses allow/deny/geo by IP, those rules will start matching different addresses.
# Check before running on a server with existing sites:
#     grep -rnE "^\s*(allow|deny|geo)\s" /etc/nginx/sites-enabled/ /etc/nginx/conf.d/
# ─────────────────────────────────────────────────────────────────────────────

if [[ $EUID -ne 0 ]]; then
  echo "Please run this script as root."
  exit 1
fi

CONF="/etc/nginx/conf.d/cloudflare-realip.conf"

command -v nginx >/dev/null 2>&1 || { echo "❌ nginx is not installed."; exit 1; }

# nginx -t validates the WHOLE configuration, including every other site on this
# box. If it is already failing, stop — otherwise there is no way to tell our
# change from the existing fault.
echo "🔍 Checking the current nginx config is healthy..."
NGINX_TEST_OUT="$(nginx -t 2>&1 || true)"
if ! echo "$NGINX_TEST_OUT" | grep -q "test is successful"; then
  # ONE failure is expected and is the reason to run this script: a site config
  # already references $real_client_ip and nothing defines it yet. Refusing there
  # would be a deadlock — the script that fixes the fault declining because the
  # fault exists.
  if echo "$NGINX_TEST_OUT" | grep -q 'unknown "real_client_ip" variable'; then
    echo "ℹ️  nginx currently fails with: unknown \"real_client_ip\" variable."
    echo "   That is exactly what this script defines — continuing."
  else
    echo "❌ nginx is ALREADY failing its config test for an unrelated reason,"
    echo "   before this script changed anything. Fix that first — otherwise there"
    echo "   is no way to tell this change from the existing fault."
    echo "$NGINX_TEST_OUT"
    exit 1
  fi
fi

# A second `map` for the same variable is an nginx STARTUP error — the server
# refuses to start and every site goes down. Match the `map … $real_client_ip {`
# FORM, not the bare name: site configs also USE the variable, and a substring
# search would read that as a definition.
# Backups and disabled files must be excluded. nginx reads nginx.conf and what it
# includes — a nginx.conf.bak-20260824 left by this very script is inert, but a
# naive search finds the map inside it and refuses to install because of a file
# nothing loads. sites-available IS searched even though only symlinked entries
# are live: flagging something inert costs a re-run, missing a real definition
# costs a server that will not start.
EXCLUDES=(--exclude='*.bak' --exclude='*.bak-*' --exclude='*.save' --exclude='*.orig'
          --exclude='*.rpmsave' --exclude='*.rpmnew' --exclude='*~' --exclude='*.disabled'
          --exclude='*.old' --exclude='*.dpkg-*')
EXISTING="$(grep -rlsE 'map[[:space:]]+[^;{]*\$real_client_ip[[:space:]]*\{' /etc/nginx/ "${EXCLUDES[@]}" 2>/dev/null | grep -v "^$CONF$" | head -1 || true)"
if [[ -n "$EXISTING" ]]; then
  echo "⚠️  \$real_client_ip is already defined in: $EXISTING"
  echo "    Two maps for one variable is an nginx startup error, so this script"
  echo "    will not add a second. Remove that definition and re-run."
  echo "    If it is the plain 'map \$http_cf_connecting_ip …' form, it trusts the"
  echo "    header from any peer and is worth replacing with this one."
  exit 1
fi

if [[ -f "$CONF" ]]; then
  echo "💾 Backing up existing $CONF..."
  cp -a "$CONF" "$CONF.bak-$(date +%Y%m%d-%H%M%S)"
fi

# $1 = yes|no — whether to emit our own real_ip_header line. See the duplicate
# handling below for when it is left out.
write_conf() {
cat > "$CONF" <<'EOF'
# Real client IP behind Cloudflare — http level, applies to every site on this box.
# Managed by LinuxSetup/AlmaLinux/configure_cloudflare_realip.sh — edit there.
#
# set_real_ip_from + real_ip_header means nginx honours CF-Connecting-IP only
# from Cloudflare's own edge addresses and ignores it from anyone else. A plain
# `map $http_cf_connecting_ip $real_client_ip` trusts the header from any peer,
# which lets anything that can reach the origin claim any client address.
#
# Ranges from https://www.cloudflare.com/ips/ — refresh occasionally. A stale
# entry fails quietly: traffic from a new range simply stops resolving to a real
# IP, so everyone behind it shares one bucket for anything keyed on address.
#
# DEFINE $real_client_ip EXACTLY ONCE PER SERVER. A second map is a startup error.

# ── Cloudflare IPv4 ──────────────────────────────────────────────────────────
set_real_ip_from 173.245.48.0/20;
set_real_ip_from 103.21.244.0/22;
set_real_ip_from 103.22.200.0/22;
set_real_ip_from 103.31.4.0/22;
set_real_ip_from 141.101.64.0/18;
set_real_ip_from 108.162.192.0/18;
set_real_ip_from 190.93.240.0/20;
set_real_ip_from 188.114.96.0/20;
set_real_ip_from 197.234.240.0/22;
set_real_ip_from 198.41.128.0/17;
set_real_ip_from 162.158.0.0/15;
set_real_ip_from 104.16.0.0/13;
set_real_ip_from 104.24.0.0/14;
set_real_ip_from 172.64.0.0/13;
set_real_ip_from 131.0.72.0/22;

# ── Cloudflare IPv6 ──────────────────────────────────────────────────────────
set_real_ip_from 2400:cb00::/32;
set_real_ip_from 2606:4700::/32;
set_real_ip_from 2803:f800::/32;
set_real_ip_from 2405:b500::/32;
set_real_ip_from 2405:8100::/32;
set_real_ip_from 2a06:98c0::/29;
set_real_ip_from 2c0f:f248::/32;

EOF
if [[ "$1" == "yes" ]]; then
cat >> "$CONF" <<'EOF'
# Only honoured from the peers listed above.
real_ip_header CF-Connecting-IP;
EOF
else
cat >> "$CONF" <<'EOF'
# real_ip_header is deliberately absent: another http-level file already sets
# `real_ip_header CF-Connecting-IP;`, and nginx rejects a second one in the same
# context. That directive covers these ranges too.
EOF
fi
cat >> "$CONF" <<'EOF'

# $remote_addr has already been rewritten to the true client by the time this is
# evaluated, so the map is a rename rather than a decision. It stays a map so
# site configs have one stable name — if Cloudflare is ever dropped, only this
# file changes.
map $remote_addr $real_client_ip {
    default $remote_addr;
}
EOF
}

echo "📝 Writing $CONF..."
write_conf yes

echo "🔍 Testing nginx config..."
NGINX_TEST_OUT="$(nginx -t 2>&1 || true)"

# real_ip_header may appear only once per context. If something else already set
# it at http level (often a hand-added block in nginx.conf), ours is a duplicate.
# When that existing one already reads CF-Connecting-IP, it does the same job, so
# drop ours and keep the ranges and map. set_real_ip_from is additive and never
# duplicates. If it reads a different header (X-Forwarded-For, …), merging the two
# would silently change how every site resolves client IPs, so stop instead.
if echo "$NGINX_TEST_OUT" | grep -q '"real_ip_header" directive is duplicate'; then
  OTHER_HEADERS="$(grep -rnsE '^[[:space:]]*real_ip_header[[:space:]]' /etc/nginx/ "${EXCLUDES[@]}" 2>/dev/null | grep -v "^$CONF:" || true)"
  echo "ℹ️  real_ip_header is already set elsewhere:"
  echo "$OTHER_HEADERS" | sed 's/^/     /'
  if [[ -n "$OTHER_HEADERS" ]] && ! echo "$OTHER_HEADERS" | grep -viq 'real_ip_header[[:space:]]\+CF-Connecting-IP[[:space:]]*;'; then
    echo "   It already reads CF-Connecting-IP — rewriting without our own real_ip_header."
    write_conf no
    NGINX_TEST_OUT="$(nginx -t 2>&1 || true)"
  else
    echo "❌ The existing real_ip_header does not read CF-Connecting-IP. Combining the"
    echo "   two would change how every site on this box resolves client IPs, so this"
    echo "   script will not guess. Remove or align that directive, then re-run."
  fi
fi

if echo "$NGINX_TEST_OUT" | grep -q "test is successful"; then
  if systemctl is-active --quiet nginx; then
    systemctl reload nginx
    echo "🔁 nginx reloaded."
  fi
  echo "✅ Done. \$real_client_ip is now available to every site on this server."
  echo "   Use it in a site config as:  proxy_set_header X-Client-IP \$real_client_ip;"
else
  echo "$NGINX_TEST_OUT"
  echo "❌ nginx -t failed — rolling back."
  rm -f "$CONF"
  LATEST_BAK="$(ls -1t "$CONF".bak-* 2>/dev/null | head -1 || true)"
  [[ -n "$LATEST_BAK" ]] && mv "$LATEST_BAK" "$CONF"
  nginx -t || true
  exit 1
fi
