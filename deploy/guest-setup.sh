#!/usr/bin/env bash
# guest accounts on central's box: bubblewrap + the nftables output rule that keeps gid 1003 (ccguest) off this box and the tailnet (lan is open since 08.12.).
# live rule is added next to the others, never a full reload (flush ruleset would drop tailscale's tables)
set -e
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
command -v bwrap >/dev/null || apt-get install -y bubblewrap
getent group ccguest >/dev/null || groupadd -g 1003 ccguest
[ "$(getent group ccguest | cut -d: -f3)" = 1003 ] || { echo "ccguest is not gid 1003, centrald won't start guest sessions"; exit 1; }
if ! nft list chain inet filter output | grep -q 'skgid 1003.*192.168.1.10.*reject'; then
  # centrald itself on loopback: ask-async of the guest's own session (token per session)
  nft add rule inet filter output meta skgid 1003 ip daddr 127.0.0.1 tcp dport { 7878, 7879 } accept
  nft add rule inet filter output meta skgid 1003 ip daddr { 127.0.0.0/8, 192.168.1.10, 100.64.0.0/10, 169.254.0.0/16 } reject
  nft add rule inet filter output meta skgid 1003 ip6 daddr { ::1, fe80::/10 } reject
fi
grep -q 'skgid 1003' /etc/nftables.conf || echo "add the same four rules to the output chain in /etc/nftables.conf, or they are gone after a reboot"
# file-reptile for guests: frv in /usr/bin (inside every jail), root timer makes one token per account
install -m 755 "$(dirname "$0")/frv" /usr/bin/frv
install -m 755 "$(dirname "$0")/fr-guest-tokens" /usr/local/sbin/fr-guest-tokens
cp "$(dirname "$0")"/fr-guest-tokens.service "$(dirname "$0")"/fr-guest-tokens.timer /etc/systemd/system/ && systemctl daemon-reload && systemctl enable --now fr-guest-tokens.timer
