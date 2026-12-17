#!/bin/bash
# lib/core/net.sh -- network facts shared by tools and the status snapshot.
#
# One reader for the phone's LAN address. n8n used to own this lookup, which is why
# the status document could not tell the app where the editor lives without sourcing
# a tool module. The order matters on Termux: wlan0's inet is the address a browser on
# another device can reach, while `ip route get` prints the trailing `uid <n>` on some
# Android builds (8x, 2026-12-14), which is not an address.

toolkit_lan_ip() {
    local ip
    ip=$(ip -4 addr show wlan0 2>/dev/null \
        | awk '/inet /{sub(/\/.*/,"",$2); print $2; exit}')
    [ -n "$ip" ] || ip=$(ip -4 route get 1.1.1.1 2>/dev/null \
        | awk '{for(i=1;i<=NF;i++) if ($i=="src"){print $(i+1); exit}}')
    printf '%s' "$ip"
}
