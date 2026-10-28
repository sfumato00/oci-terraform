#!/bin/bash
# Turn an existing mud-proxy instance into a Tailscale exit node, in place.
#
# cloud-init cannot do this: any metadata.user_data change replaces every
# instance (see the 10-27-oci-tailscale-exit-node task research). Run as root:
#
#   ssh ... 'sudo install -m 600 /dev/stdin /root/ts.key' < ~/.ts-exitnode.key
#   ssh ... 'sudo -n bash -s -- oci-kr-exit-04' < scripts/exit-node/setup.sh
#
# The auth key is read with --auth-key=file: and shredded afterwards, so it
# never appears in argv, the environment, or this script's output.
# Idempotent: re-running only fills in whatever is missing.
set -euo pipefail

TS_HOSTNAME="${1:?usage: setup.sh <tailscale-hostname> [keyfile]}"
KEYFILE="${2:-/root/ts.key}"
trap '[ -f "$KEYFILE" ] && shred -u "$KEYFILE"' EXIT

[ "$(id -u)" -eq 0 ] || { echo "must run as root" >&2; exit 1; }

# ── Package ──────────────────────────────────────────────────────────────────
if ! command -v tailscale >/dev/null; then
  . /etc/os-release
  curl -fsSL "https://pkgs.tailscale.com/stable/ubuntu/${VERSION_CODENAME}.noarmor.gpg" \
    -o /usr/share/keyrings/tailscale-archive-keyring.gpg
  curl -fsSL "https://pkgs.tailscale.com/stable/ubuntu/${VERSION_CODENAME}.tailscale-keyring.list" \
    -o /etc/apt/sources.list.d/tailscale.list
  apt-get update -q
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q tailscale
fi

# Keep tailscaled's chains in the same iptables ruleset as the OCI image's
# trailing REJECT rules instead of relying on backend auto-detection.
if ! grep -q '^TS_DEBUG_FIREWALL_MODE=' /etc/default/tailscaled; then
  echo 'TS_DEBUG_FIREWALL_MODE=iptables' >> /etc/default/tailscaled
  systemctl restart tailscaled
fi
systemctl enable --now tailscaled

# ── Forwarding ───────────────────────────────────────────────────────────────
cat > /etc/sysctl.d/99-tailscale.conf <<'EOF'
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
EOF
sysctl -q -p /etc/sysctl.d/99-tailscale.conf

# ── Host firewall ────────────────────────────────────────────────────────────
# Same pattern as cloud-init's mud-proxy-firewall: a oneshot that re-inserts
# ACCEPTs ahead of the image's REJECTs on every boot, leaving rules.v4 alone.
cat > /usr/local/sbin/tailscale-exit-firewall <<'EOF'
#!/bin/sh
set -eu

allow() {
  chain="$1"; shift
  iptables -C "$chain" "$@" -j ACCEPT 2>/dev/null ||
    iptables -I "$chain" 1 "$@" -j ACCEPT
}

allow INPUT -p udp --dport 41641
# DNS from exit-node clients arrives on tailscale0 via peerapi.
allow INPUT -i tailscale0
allow FORWARD -i tailscale0
allow FORWARD -o tailscale0 -m state --state RELATED,ESTABLISHED
EOF
chmod 0755 /usr/local/sbin/tailscale-exit-firewall

cat > /etc/systemd/system/tailscale-exit-firewall.service <<'EOF'
[Unit]
Description=Allow Tailscale exit-node traffic past the OCI image REJECT rules
After=netfilter-persistent.service network-pre.target
Before=tailscaled.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/tailscale-exit-firewall
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable tailscale-exit-firewall.service
systemctl restart tailscale-exit-firewall.service

# ── Join tailnet ─────────────────────────────────────────────────────────────
if tailscale status >/dev/null 2>&1; then
  tailscale set --advertise-exit-node --hostname="$TS_HOSTNAME"
else
  [ -s "$KEYFILE" ] || { echo "not logged in and no auth key at $KEYFILE" >&2; exit 1; }
  tailscale up \
    --auth-key="file:$KEYFILE" \
    --advertise-exit-node \
    --advertise-tags=tag:exitnode \
    --hostname="$TS_HOSTNAME"
fi

# ── Summary ──────────────────────────────────────────────────────────────────
echo "tailscale: $(tailscale version | head -1), ip $(tailscale ip -4)"
echo "ip_forward=$(cat /proc/sys/net/ipv4/ip_forward)"
iptables -S FORWARD | head -4
