#!/usr/bin/env bash
#
# squid-8080-fix.sh - diagnose and repair the squid proxy behind
# "SQUID PROXY :8080 - INACTIVE" in the panel.
#
# Run on the node, as root:
#   sudo bash squid-8080-fix.sh --check   # diagnose only
#   sudo bash squid-8080-fix.sh           # repair, then start and verify
#
# Why the panel says INACTIVE even when the proxy works
# ----------------------------------------------------
# monitorz stores `systemctl is-active squid`. The images started squid through a
# downloaded /etc/init.d/squid instead of the distro unit, so the unit stayed
# inactive. Other images never started it at all ("service restart squid" is not
# a valid call), or stopped it on purpose ("service squid stop"). This script
# makes the distro unit the single owner and validates the config first.
set -u

CONF="/etc/squid/squid.conf"
UNIT="squid.service"
CHECK_ONLY=0
[ "${1:-}" = "--check" ] && CHECK_ONLY=1
changed=0

ok()   { printf '  [ ok ] %s\n' "$*"; }
warn() { printf '  [warn] %s\n' "$*"; }
bad()  { printf '  [fail] %s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }

[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }

# ---------------------------------------------------------------- 1. package ---
step "package"
if [ -x /usr/sbin/squid ]; then
  ok "squid binary present ($(/usr/sbin/squid -v 2>/dev/null | sed -n 's/^Squid Cache: Version //p' | head -1))"
else
  bad "squid is not installed"
  if [ "$CHECK_ONLY" = "1" ]; then
    echo "       would run: apt-get install -y squid"
  else
    apt-get install -y squid >/dev/null 2>&1 && { ok "installed"; changed=1; }
  fi
fi

# ----------------------------------------------------------- 2. unit vs init ---
step "service"
if [ -f /etc/init.d/squid ] && ! head -5 /etc/init.d/squid 2>/dev/null | grep -q "Debian"; then
  warn "/etc/init.d/squid is a downloaded script, not the packaged one"
fi
state=$(systemctl is-active "$UNIT" 2>/dev/null)
ok "unit state: ${state:-unknown}"

# ---------------------------------------------------------------- 3. config ---
step "config"
if [ ! -f "$CONF" ]; then
  bad "$CONF is missing"
  exit 1
fi

port=$(awk '/^[[:space:]]*http_port[[:space:]]+[0-9]+/{print $2; exit}' "$CONF")
[ -n "${port:-}" ] || port=8080
ok "http_port ${port}"

# A failed IP lookup at install time leaves "acl NAME dst" with no value, which
# makes the whole file unparsable - and every other problem gets hidden behind it.
if grep -qE '^[[:space:]]*acl[[:space:]]+[A-Za-z_]+[[:space:]]+dst[[:space:]]*$' "$CONF"; then
  bad "an acl ... dst line has no address"
  if [ "$CHECK_ONLY" = "1" ]; then
    echo "       would fill it with this node's public address"
  else
    ip=$(curl -s --max-time 8 https://api.ipify.org | tr -d '[:space:]')
    [ -n "$ip" ] || ip=$(ip route get 8.8.8.8 2>/dev/null | awk '{print $7; exit}')
    if [ -n "$ip" ]; then
      sed -i -E "s|^([[:space:]]*acl[[:space:]]+[A-Za-z_]+[[:space:]]+dst)[[:space:]]*$|\1 $ip|" "$CONF"
      ok "acl repaired with $ip"; changed=1
    else
      warn "could not resolve a public address; left unchanged"
    fi
  fi
fi

# error_directory moved to "en" in Squid 5+; a stale "English" path kills startup.
ed=$(awk '/^[[:space:]]*error_directory[[:space:]]+/{print $2; exit}' "$CONF")
if [ -n "${ed:-}" ] && [ ! -d "$ed" ]; then
  bad "error_directory $ed does not exist"
  if [ -d /usr/share/squid/errors/en ]; then
    if [ "$CHECK_ONLY" = "1" ]; then
      echo "       would point it at /usr/share/squid/errors/en"
    else
      sed -i -E "s|^([[:space:]]*error_directory[[:space:]]+).*|\1/usr/share/squid/errors/en|" "$CONF"
      ok "error_directory -> /usr/share/squid/errors/en"; changed=1
    fi
  else
    warn "no /usr/share/squid/errors/en on this host either; check the squid version"
  fi
fi

parse_log=$(mktemp)
if /usr/sbin/squid -k parse -f "$CONF" >"$parse_log" 2>&1; then
  ok "config parses"
else
  bad "config does not parse:"
  grep -iE "fatal|error|Bungled" "$parse_log" | head -8 | sed 's/^/       /'
  rm -f "$parse_log"
  [ "$CHECK_ONLY" = "1" ] && exit 1
  warn "not starting squid until the config parses; see $parse_log saved as /var/log/squid-parse.log"
  cp "$parse_log" /var/log/squid-parse.log 2>/dev/null
  exit 2
fi
rm -f "$parse_log"

# ------------------------------------------------------------- 4. log perms ---
step "permissions"
if [ -d /var/log/squid ]; then
  owner=$(stat -c '%U' /var/log/squid)
  if [ "$owner" = "proxy" ]; then
    ok "/var/log/squid owned by proxy"
  else
    warn "/var/log/squid owned by $owner"
    if [ "$CHECK_ONLY" = "0" ]; then
      chown -R proxy:proxy /var/log/squid && { ok "chown proxy:proxy"; changed=1; }
    fi
  fi
fi

# --------------------------------------------------------------- 5. service ---
step "start"
if [ "$CHECK_ONLY" = "1" ]; then
  ss -ltnp 2>/dev/null | grep -E ":${port}([^0-9]|$)" || echo "       nothing listening on tcp/$port"
  echo
  echo "check-only run finished; no changes made"
  exit 0
fi

squid -z >/dev/null 2>&1 || true
systemctl daemon-reload
systemctl enable "$UNIT" >/dev/null 2>&1
systemctl reset-failed "$UNIT" >/dev/null 2>&1
systemctl restart "$UNIT"
sleep 3

state=$(systemctl is-active "$UNIT" 2>/dev/null)
if [ "$state" = "active" ] && ss -ltn 2>/dev/null | grep -qE ":${port}([^0-9]|$)"; then
  ok "$UNIT active, tcp/$port listening"
elif [ "$state" = "active" ]; then
  warn "$UNIT active but nothing on tcp/$port - check http_port in $CONF"
else
  bad "$UNIT is '${state:-unknown}', last 20 journal lines:"
  journalctl -u "$UNIT" -n 20 --no-pager | sed 's/^/       /'
fi

echo
if [ "$changed" = "1" ]; then
  echo "repairs applied; re-run with --check to confirm"
else
  echo "no changes were needed"
fi
