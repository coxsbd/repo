#!/usr/bin/env bash
#
# debian12/nana.sh
#
# This file was an empty placeholder (a single newline). Piping it into bash
# succeeded silently and did nothing, so a Debian 12 node could look "provisioned"
# while no protocol was actually configured - the same class of silent failure
# that left udp/5666 down.
#
# Debian 12 uses the same Hysteria v1 build and the same setup as Debian 13; there
# is no separate script body here, so say so instead of pretending to run.

echo "debian12/nana.sh is a placeholder and installs nothing." >&2
echo "Use install_server.sh from this repo for the Hysteria :5666 service:" >&2
echo "  ./install_server.sh install --version \${HYSTERIA_V1_VERSION:-v1.3.5}" >&2
echo "and the debian13/ helpers (connect.sh, disconnect.sh, auth_vpn, ws) for the rest." >&2
exit 1
