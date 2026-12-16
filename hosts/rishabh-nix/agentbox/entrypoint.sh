#!/bin/bash
# agentbox's main process: headless display, status for the dashboard, and
# the Orca server (which runs the agents). /status is /run/agentbox on the host.
set -u
. /etc/profile.d/agentbox.sh
# Reset first: kill 0 signals this shell too, and re-entering the trap
# recursed until bash segfaulted on every container stop.
trap 'trap - TERM INT; kill 0' TERM INT
mkdir -p -m 0700 "$XDG_RUNTIME_DIR"
mkdir -p "$HOME/.local/bin"

# First start only; agentbox-update keeps them current after that.
[ -x "$HOME/.local/bin/claude" ] || curl -fsSL https://claude.ai/install.sh | bash
[ -x "$HOME/.local/bin/orca-ide" ] || update-orca

# The 6700 XT is the only GPU passed in.
WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 \
  WLR_RENDER_DRM_DEVICE="$(ls /dev/dri/renderD* | head -n1)" \
  sway -c /etc/agentbox/sway.conf &
for _ in $(seq 1 30); do [ -S /tmp/.X11-unix/X0 ] && break; sleep 1; done

# Status every 5 s: agents mid-turn, as Orca reports them (any agent CLI),
# and this container's own memory/CPU (its cgroup is /sys/fs/cgroup here).
(
  cpu_prev=""
  while :; do
    # null = couldn't ask Orca; the dashboard and `win on` treat it as busy.
    # ponytail: counts any object with state "working" in the JSON, since its
    # exact shape isn't documented; tighten once seen on a live server.
    working="$(timeout 4 orca-ide agent list --json 2>/dev/null \
      | jq '[.. | objects | select(.state? == "working")] | length' 2>/dev/null)"
    [ -n "$working" ] || working=null
    mem="$(cat /sys/fs/cgroup/memory.current 2>/dev/null || echo 0)"
    max="$(cat /sys/fs/cgroup/memory.max 2>/dev/null || echo max)"
    [ "$max" = max ] && max=null
    cpu_now="$(date +%s%N) $(awk '/^usage_usec/ { print $2 }' /sys/fs/cgroup/cpu.stat 2>/dev/null || echo 0)"
    cpu=null
    if [ -n "$cpu_prev" ]; then
      # Percent of the whole machine, like the dashboard's average load.
      cpu="$(awk -v a="$cpu_prev" -v b="$cpu_now" -v n="$(nproc)" 'BEGIN {
        split(a, x, " "); split(b, y, " "); dt = (y[1] - x[1]) / 1000
        printf("%.1f", (dt > 0 ? (y[2] - x[2]) / dt / n * 100 : 0)) }')"
    fi
    cpu_prev="$cpu_now"
    printf '{"t":%s,"working":%s,"mem":%s,"memMax":%s,"cpu":%s}\n' \
      "$(date +%s)" "$working" "$mem" "$max" "$cpu" > /status/status.json.tmp \
      && mv /status/status.json.tmp /status/status.json
    sleep 5
  done
) &

# Restarted whenever it exits: update-orca stops it to switch versions.
(
  while :; do
    # --mobile-pairing lets the phone pair directly over Tailscale (needs
    # all interfaces, hence 0.0.0.0; the host firewall still limits 6768 to
    # tailscale0).
    orca-ide serve --bind 0.0.0.0 --port 6768 --mobile-pairing --pairing-address "$(cat /status/pairing-address)"
    sleep 3
  done
) &
wait
