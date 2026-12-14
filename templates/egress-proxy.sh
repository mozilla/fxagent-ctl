#!/bin/bash
# egress-proxy.sh <base64 of egress-proxy.py> <host>...   Run as root on the runner, after the firewall (which leaves the
# agent user no way out) and the DNS filter. It opens HTTPS to the allowed names, through the proxy, and nothing else.
# Exit 1 when that does not hold: the agent never runs with a way around the list.
set -u
die() { echo "egress: $1" >&2; exit 1; }
port=15443 user=fxa-egress dir=/opt/fxa-egress
py="$1"; shift
command -v python3 >/dev/null && command -v curl >/dev/null || die "the proxy needs python3 and curl"
id "$user" >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin "$user" || die "no user for the proxy"
install -d -m 755 "$dir" && printf '%s' "$py" | base64 -d > "$dir/egress-proxy.py" && chmod 644 "$dir/egress-proxy.py" || die "could not install the proxy"

systemctl stop fxa-egress 2>/dev/null; systemctl reset-failed fxa-egress 2>/dev/null
systemd-run --quiet --unit=fxa-egress --uid="$user" --gid="$user" -p Restart=always -p RestartSec=1 -p StartLimitIntervalSec=0 \
  -p LimitNOFILE=65536 -p NoNewPrivileges=yes -p ProtectSystem=strict -p ProtectHome=yes -p PrivateTmp=yes \
  python3 -I "$dir/egress-proxy.py" "$port" "$@" || die "the proxy did not start"
for _ in $(seq 1 50); do (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && break; sleep 0.1; done
# The port must be the proxy's own: the agent could have taken it first.
owner="$(awk -v p="$(printf '0100007F:%04X' "$port")" '$2 == p && $4 == "0A" { print $8 }' /proc/net/tcp)"
[ -n "$owner" ] && [ "$owner" = "$(id -u "$user")" ] || die "port $port does not belong to the proxy"

iptables -t nat -N FXA_EGRESS 2>/dev/null || true
{ iptables -t nat -F FXA_EGRESS \
  && iptables -t nat -A FXA_EGRESS -d 127.0.0.0/8 -j RETURN \
  && iptables -t nat -A FXA_EGRESS -p tcp --dport 443 -j REDIRECT --to-ports "$port" \
  && { iptables -t nat -C OUTPUT -m owner --uid-owner agent -j FXA_EGRESS 2>/dev/null \
       || iptables -t nat -A OUTPUT -m owner --uid-owner agent -j FXA_EGRESS; } \
  && iptables -I OUTPUT 1 -d 127.0.0.1 -p tcp --dport "$port" -m owner --uid-owner agent -j ACCEPT; } || die "the proxy's redirect did not apply"

# Assert behaviour. The agent's own curl: an allowed name works, and the address of an allowed host opens no other name.
as_agent() { sudo -u agent curl -sS -o /dev/null --max-time 10 "$@" 2>/dev/null; }
as_agent https://github.com/ || { sleep 2; as_agent https://github.com/; } || die "agent user cannot reach github.com through the proxy"
for h in "$@"; do
  ip="$(getent ahostsv4 "$h" | awk 'NR == 1 { print $1 }')"
  [ -n "$ip" ] || continue
  # -k: a certificate error must not pass for a refusal.
  as_agent -k --resolve "example.com:443:$ip" https://example.com/ && die "agent user reached example.com at the address of $h"
done
as_agent -k https://1.1.1.1/ && die "agent user reached a bare address"
sudo -u agent timeout 4 bash -c 'exec 3<>/dev/tcp/1.1.1.1/80' 2>/dev/null && die "agent user reached a port other than 443"
exit 0
