#!/bin/bash
# Undo setup.sh on one instance: leave the tailnet and remove every host change.
# Network policy is rolled back separately by dropping the instance from
# exit_node_instance_numbers and running a new tf-op plan. Run as root over the
# public/jump-host path, never over the tailnet: `tailscale down` would cut the
# session mid-script and leave a partial rollback.
#
#   ssh ... 'sudo -n bash -s' < scripts/exit-node/rollback.sh
set -euo pipefail

[ "$(id -u)" -eq 0 ] || { echo "must run as root" >&2; exit 1; }

if command -v tailscale >/dev/null; then
  tailscale down || true
  tailscale logout || true
fi

if [ -f /etc/systemd/system/tailscale-exit-firewall.service ]; then
  systemctl disable --now tailscale-exit-firewall.service || true
  rm -f /etc/systemd/system/tailscale-exit-firewall.service
  systemctl daemon-reload
fi

for args in "INPUT -p udp --dport 41641" "INPUT -i tailscale0" "FORWARD -i tailscale0" \
  "FORWARD -o tailscale0 -m state --state RELATED,ESTABLISHED"; do
  # shellcheck disable=SC2086
  while iptables -C $args -j ACCEPT 2>/dev/null; do iptables -D $args -j ACCEPT; done
done
rm -f /usr/local/sbin/tailscale-exit-firewall

rm -f /etc/sysctl.d/99-tailscale.conf
sysctl -q -w net.ipv4.ip_forward=0 net.ipv6.conf.all.forwarding=0

if dpkg -s tailscale >/dev/null 2>&1; then
  DEBIAN_FRONTEND=noninteractive apt-get purge -y -q tailscale
fi
rm -f /etc/apt/sources.list.d/tailscale.list /usr/share/keyrings/tailscale-archive-keyring.gpg

echo "rolled back: ip_forward=$(cat /proc/sys/net/ipv4/ip_forward)"
