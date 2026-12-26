#!/usr/bin/env bash
#
# hysteria-5666-fix.sh - diagnose and repair the Hysteria (v1) node that serves
# udp/5666, i.e. the "Hysteria UDP :5666 - INACTIVE" row in the panel.
#
# Run on the node, as root:
#   curl -fsSL https://raw.githubusercontent.com/coxsbd/repo/main/hysteria-5666-fix.sh | sudo bash
# or
#   sudo bash hysteria-5666-fix.sh          # diagnose + repair
#   sudo bash hysteria-5666-fix.sh --check   # diagnose only, change nothing
#
# Why this exists
# ---------------
# apernet/hysteria now redirects to HyNetworks/hysteria and its "latest" release is
# app/v2.x (v2 binary). The :5666 config is Hysteria v1 (up_mbps / down_mbps / obfs /
# auth.mode). Whenever the installer ran without a pinned version - including
# update_all_protocols.sh calling ./install_server.sh bare - the v1 binary was
# replaced by a v2 one, v2 refused the v1 config, the unit exited and the panel
# showed INACTIVE. This script puts the v1 binary back, keeps the 5666 config,
# opens udp/5666 if a local firewall is blocking it, and verifies the listener.
set -u

CONFIG_DIR="/etc/hysteria"
CONFIG="$CONFIG_DIR/config.json"
UNIT="hysteria-server.service"
BIN="/usr/local/bin/hysteria"
V1_VERSION="${HYSTERIA_V1_VERSION:-v1.3.5}"
CHECK_ONLY=0
[ "${1:-}" = "--check" ] && CHECK_ONLY=1

ok()   { printf '  [ ok ] %s\n' "$*"; }
warn() { printf '  [warn] %s\n' "$*"; }
bad()  { printf '  [fail] %s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
changed=0

if [ "$(id -u)" -ne 0 ]; then
  echo "run as root" >&2
  exit 1
fi

# ---------------------------------------------------------------- 1. config ---
step "config"
port=5666
if [ -f "$CONFIG" ]; then
  p=$(grep -oE '"listen"[[:space:]]*:[[:space:]]*"[^"]*"' "$CONFIG" | grep -oE '[0-9]+' | head -1)
  [ -n "${p:-}" ] && port="$p"
  ok "$CONFIG present, listen udp/$port"
else
  bad "$CONFIG is missing - the 5666 stack has no server config"
  echo "       restore it from https://raw.githubusercontent.com/coxsbd/scripts/main/config.json"
  exit 1
fi

schema="v2"
grep -qE '"(up_mbps|down_mbps|obfs)"' "$CONFIG" && schema="v1"
ok "config schema: $schema"

# ---------------------------------------------------------------- 2. binary ---
step "binary"
bin_major="missing"
if [ -x "$BIN" ]; then
  ver=$("$BIN" -v 2>/dev/null | head -1)
  case "$ver" in
    *app/v2*|*v2.*) bin_major=2 ;;
    *v1.*)          bin_major=1 ;;
    *)              bin_major=unknown ;;
  esac
  ok "$BIN -> ${ver:-no version output} (major: $bin_major)"
else
  bad "$BIN is not installed"
fi

if [ "$schema" = "v1" ] && [ "$bin_major" != "1" ]; then
  bad "v1 config with a ${bin_major} binary - this is why the service exits"
  if [ "$CHECK_ONLY" = "1" ]; then
    echo "       would install $V1_VERSION"
  else
    url="https://github.com/apernet/hysteria/releases/download/$V1_VERSION/hysteria-linux-$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/')"
    tmp=$(mktemp)
    if curl -fL --retry 3 -o "$tmp" "$url" && [ -s "$tmp" ]; then
      install -m755 "$tmp" "$BIN" && { ok "installed $V1_VERSION"; changed=1; }
    else
      bad "download failed: $url"
    fi
    rm -f "$tmp"
  fi
fi

# ------------------------------------------------------------- 3. TLS files ---
step "tls"
cert=$(grep -oE '"cert"[[:space:]]*:[[:space:]]*"[^"]*"' "$CONFIG" | sed 's/.*"\([^"]*\)"$/\1/' | head -1)
key=$(grep -oE '"key"[[:space:]]*:[[:space:]]*"[^"]*"'  "$CONFIG" | sed 's/.*"\([^"]*\)"$/\1/' | head -1)
if [ -n "${cert:-}" ] && [ -f "$cert" ] && [ -n "${key:-}" ] && [ -f "$key" ]; then
  ok "cert/key in place ($cert)"
else
  warn "configured cert/key not readable (cert=${cert:-none} key=${key:-none})"
  found=""
  for c in "$CONFIG_DIR/server.crt" /etc/openvpn/easy-rsa/keys/server.crt /etc/openvpn/server.crt /etc/ssl/private/server.crt; do
    [ -f "$c" ] || continue
    for k in "$CONFIG_DIR/server.key" "${c%.crt}.key" /etc/openvpn/easy-rsa/keys/server.key /etc/openvpn/server.key; do
      if [ -f "$k" ]; then found="$c:$k"; break 2; fi
    done
  done
  if [ -n "$found" ]; then
    c=${found%%:*}; k=${found##*:}
    ok "found a usable pair: $c / $k"
    if [ "$CHECK_ONLY" = "1" ]; then
      echo "       would repoint cert/key in $CONFIG"
    else
      sed -i "s|\"cert\"[[:space:]]*:[[:space:]]*\"[^\"]*\"|\"cert\": \"$c\"|; s|\"key\"[[:space:]]*:[[:space:]]*\"[^\"]*\"|\"key\": \"$k\"|" "$CONFIG"
      ok "repointed cert/key"; changed=1
    fi
  else
    warn "no cert/key pair found; generate one (openssl req -x509 -newkey rsa:2048 -nodes ...)"
  fi
fi

# --------------------------------------------------------------- 4. auth cmd ---
step "auth"
cmd=$(grep -oE '"cmd"[[:space:]]*:[[:space:]]*"[^"]*"' "$CONFIG" | sed 's/.*"\([^"]*\)"$/\1/' | head -1)
if [ -n "${cmd:-}" ]; then
  case "$cmd" in
    /*) target="$cmd" ;;
    *)  target="$CONFIG_DIR/${cmd#./}" ;;
  esac
  if [ -x "$target" ] && [ -s "$target" ]; then
    ok "auth command $cmd resolves to $target"
  else
    warn "auth command $cmd does not resolve to an executable at $target"
    for cand in /etc/openvpn/login/auth_vpn /usr/local/bin/auth_vpn /etc/openvpn/auth_vpn; do
      if [ -x "$cand" ]; then
        ok "found $cand"
        if [ "$CHECK_ONLY" = "1" ]; then
          echo "       would link it to $target"
        else
          cp -f "$cand" "$target" && chmod 755 "$target" && { ok "installed $target"; changed=1; }
        fi
        break
      fi
    done
  fi
fi

# ------------------------------------------- 4b. service-account access ------
# The unit runs as User=hysteria, so a root-only key is invisible to it: as root
# `[ -f ]` passes, the unit still dies with a TLS load error. Check ownership and
# mode rather than readability.
step "service account"
if id hysteria >/dev/null 2>&1; then
  hyst_group=$(id -gn hysteria)
  for f in "${key:-}" "${cert:-}" /etc/openvpn/login/config.sh "$CONFIG_DIR/config.sh" "$CONFIG_DIR/db-base"; do
    [ -n "$f" ] || continue
    [ -f "$f" ] || continue
    mode=$(stat -c '%a' "$f" 2>/dev/null)
    grp=$(stat -c '%G' "$f" 2>/dev/null)
    if [ "$mode" = "640" ] && [ "$grp" = "$hyst_group" ]; then
      ok "$f is ${mode} ${grp}:${hyst_group}"
      continue
    fi
    warn "$f is ${mode} $(stat -c '%U' "$f" 2>/dev/null):${grp} - hysteria cannot read it"
    if [ "$CHECK_ONLY" = "1" ]; then
      echo "       would chgrp $hyst_group and chmod 640"
      continue
    fi
    chgrp "$hyst_group" "$f" 2>/dev/null && chmod 640 "$f" && { ok "$f -> 640 ${hyst_group}"; changed=1; }
  done
  # Directory traverse: /etc/openvpn is 700 root:root on every deployed node, so a
  # 640 key inside it is still unreachable for the service account.
  for d in /etc/openvpn /etc/openvpn/login /etc/openvpn/easy-rsa /etc/openvpn/easy-rsa/keys; do
    [ -d "$d" ] || continue
    dmode=$(stat -c '%a' "$d" 2>/dev/null)
    dgrp=$(stat -c '%G' "$d" 2>/dev/null)
    if [ "$dmode" = "710" ] && [ "$dgrp" = "$hyst_group" ]; then
      ok "$d is ${dmode} ${dgrp}"
      continue
    fi
    warn "$d is ${dmode} ${dgrp} - ${hyst_group} cannot traverse into it"
    if [ "$CHECK_ONLY" = "1" ]; then
      echo "       would chgrp $hyst_group and chmod 710"
      continue
    fi
    chgrp "$hyst_group" "$d" 2>/dev/null && chmod 710 "$d" && { ok "$d -> 710 ${hyst_group}"; changed=1; }
  done

  # .auth.sh must stay executable for the service group, so it is handled apart
  auth="$CONFIG_DIR/.auth.sh"
  if [ -f "$auth" ] && [ "$(stat -c '%G' "$auth" 2>/dev/null)" != "$hyst_group" ]; then
    warn "$auth is not owned by group ${hyst_group}; the service cannot execute it"
    if [ "$CHECK_ONLY" = "1" ]; then
      echo "       would chgrp $hyst_group and chmod 750"
    else
      chgrp "$hyst_group" "$auth" 2>/dev/null && chmod 750 "$auth" && { ok "$auth -> 750 ${hyst_group}"; changed=1; }
    fi
  fi
else
  warn "no 'hysteria' system user; the unit's User= line names another account - check it manually"
fi

# ------------------------------------------------------------- 5. firewall ---
step "firewall udp/$port"
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  if ufw status 2>/dev/null | grep -qE "(^|[[:space:]])$port/udp"; then
    ok "ufw already allows $port/udp"
  elif [ "$CHECK_ONLY" = "1" ]; then
    warn "ufw is active and does not allow $port/udp"
  else
    ufw allow "$port/udp" >/dev/null 2>&1 && { ok "ufw allow $port/udp"; changed=1; }
  fi
elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
  if firewall-cmd --list-ports 2>/dev/null | grep -q "$port/udp"; then
    ok "firewalld already allows $port/udp"
  elif [ "$CHECK_ONLY" = "1" ]; then
    warn "firewalld is active and does not allow $port/udp"
  else
    firewall-cmd --permanent --add-port="$port/udp" >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1 && { ok "firewalld opened $port/udp"; changed=1; }
  fi
elif command -v iptables >/dev/null 2>&1; then
  policy=$(iptables -S INPUT 2>/dev/null | awk '$1=="-P"{print $3}')
  if iptables -C INPUT -p udp --dport "$port" -j ACCEPT 2>/dev/null; then
    ok "iptables already accepts $port/udp"
  elif [ "$policy" = "DROP" ] || [ "$policy" = "REJECT" ]; then
    if [ "$CHECK_ONLY" = "1" ]; then
      warn "INPUT policy is $policy and $port/udp is not accepted"
    else
      iptables -I INPUT -p udp --dport "$port" -j ACCEPT && { ok "iptables: inserted ACCEPT for $port/udp"; changed=1; }
    fi
    warn "that rule is not persistent; save it (netfilter-persistent save) or add it to your host firewall"
  else
    ok "INPUT policy is ACCEPT, no rule needed"
  fi
fi

# --------------------------------------------------------------- 6. service ---
step "service"
if [ "$CHECK_ONLY" = "1" ]; then
  state=$(systemctl is-active "$UNIT" 2>/dev/null)
  echo "       $UNIT: ${state:-unknown}"
  ss -lunp 2>/dev/null | grep -E ":${port}([^0-9]|$)" || echo "       nothing listening on udp/$port"
  echo
  echo "check-only run finished; no changes made"
  exit 0
fi

systemctl daemon-reload
systemctl enable "$UNIT" >/dev/null 2>&1
systemctl reset-failed "$UNIT" >/dev/null 2>&1
systemctl restart "$UNIT"
sleep 3

state=$(systemctl is-active "$UNIT" 2>/dev/null)
if [ "$state" = "active" ] && ss -lun 2>/dev/null | grep -qE ":${port}([^0-9]|$)"; then
  ok "$UNIT active, udp/$port bound"
else
  bad "$UNIT is '${state:-unknown}' and udp/$port is not bound - last 25 journal lines:"
  journalctl -u "$UNIT" -n 25 --no-pager | sed 's/^/       /'
fi

echo
if [ "$changed" = "1" ]; then
  echo "repairs applied; re-run with --check to confirm"
else
  echo "no changes were needed"
fi
