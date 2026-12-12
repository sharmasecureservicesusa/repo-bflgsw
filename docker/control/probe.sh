#!/bin/sh
# Liveness probe for the control sidecar: both supervisor-managed
# daemons must be alive. Tailscale connectivity is intentionally NOT
# checked here (link flaps are reconciled by the entrypoint loop and
# must not restart the container).
pgrep -x sshd >/dev/null 2>&1 || exit 1
pgrep -x tailscaled >/dev/null 2>&1 || exit 1
exit 0
