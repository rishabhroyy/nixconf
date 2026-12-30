# agentbox: one long-lived rootless podman container (Ubuntu) where coding
# agents work, driven through the Orca server inside it (Orca's desktop or
# phone app, over Tailscale). It runs only in homelab mode: starting Windows
# stops it, Windows shutting down brings it back.
#
#   Everything is on the SATA SSD, nothing on the root disk:
#     /mnt/ssd/agent              agent's home: podman's storage (image + the
#                                 container's layer, i.e. whatever agents
#                                 apt-install), logs, build temp
#     /mnt/ssd/agent/home         the container's /home/dev: repos, worktrees,
#                                 Orca data, agent logins, caches
#   /run/agentbox                 status for the dashboard (status.json from
#                                 inside, update.json from agentbox-update)
#
#   agentbox shell | root | pair | pair-mac | logs | update | reset | busy
#
# First time: `agentbox shell`, log in to your agent CLIs (claude, gh auth
# login, ...), then pair: `agentbox pair` (QR for the phone app) and
# `agentbox pair-mac` (access link for the Mac app).
{ config, pkgs, lib, ... }:

let
  uid = 1500;
  root = "/mnt/ssd/agent";
  gpu = "0000:2f:00.0";
  windowsMarker = "/run/homelab/windows";
  orcaPort = 6768;
  # A Containerfile change gets a new image tag (its store hash), and the
  # container is recreated from it.
  src = ./agentbox;
  image = "localhost/agentbox:${builtins.substring 11 12 "${src}"}";

  # /run/wrappers: setuid newuidmap/newgidmap, which rootless podman needs.
  path = [ "/run/wrappers" ] ++ (with pkgs; [ coreutils util-linux podman jq gnugrep config.services.tailscale.package ]);
  common = ''
    export XDG_RUNTIME_DIR=/run/user/${toString uid}
    # podman as agent; build temp on the SSD (it defaults to /var/tmp).
    p() { runuser -u agent -- env TMPDIR=${root}/tmp podman "$@"; }
  '';

  start = pkgs.writeShellScript "agentbox-start" ''
    set -euo pipefail
    ${common}
    install -d -o agent -g users -m 0700 ${root} ${root}/home ${root}/logs ${root}/tmp
    install -d -o agent -g users -m 0755 /run/agentbox
    rm -f /run/agentbox/status.json

    # Orca's pairing links point at the tailnet address (tailscaled may
    # still be coming up at boot).
    for _ in $(seq 1 60); do
      TSIP="$(tailscale ip -4 2>/dev/null | head -n1)" && [ -n "$TSIP" ] && break
      sleep 2
    done
    [ -n "''${TSIP:-}" ] || { echo "agentbox: no tailnet address" >&2; exit 1; }
    echo "$TSIP" > /run/agentbox/pairing-address

    RENDER="$(readlink -f /dev/dri/by-path/pci-${gpu}-render)"
    [ -c "$RENDER" ] || { echo "agentbox: 6700 XT render node missing" >&2; exit 1; }

    p image exists ${image} || p build -t ${image} ${src}
    if p container exists agentbox; then
      # Recreated (packages installed by hand are lost, home stays) only
      # for a new image or a renumbered render node, which --device fixes
      # at creation.
      HAVE="$(p inspect -f '{{.ImageName}} {{range .HostConfig.Devices}}{{.PathOnHost}}{{end}}' agentbox)"
      [ "$HAVE" = "${image} $RENDER" ] || p rm -f agentbox
    fi
    if ! p container exists agentbox; then
      # 6768 is published on every host address, but the firewall only
      # opens it on tailscale0 (below), same as the dashboard's :80.
      p create --name agentbox --hostname agentbox --init \
        --userns keep-id:uid=1000,gid=1000 --user 1000:1000 \
        --group-add keep-groups --device "$RENDER" \
        --memory 16g --pids-limit 16384 --shm-size 2g \
        -v ${root}/home:/home/dev -v /run/agentbox:/status \
        -p ${toString orcaPort}:${toString orcaPort} \
        --log-driver k8s-file --log-opt path=${root}/logs/agentbox.log --log-opt max-size=50mb \
        ${image}
      # Earlier agentbox images are still tagged, so prune alone keeps them.
      p images --format '{{.Repository}}:{{.Tag}}' --filter reference=localhost/agentbox \
        | grep -vxF ${image} | xargs -r runuser -u agent -- podman rmi >/dev/null 2>&1 || true
      p image prune -f >/dev/null || true
    fi
    exec runuser -u agent -- podman start --attach agentbox
  '';

  # Prints why starting Windows (or an update) would interrupt agents, or
  # nothing. Shared by the dashboard's logic (server.py agentbox_view), the
  # nightly update and `win on`.
  busy = pkgs.writeShellScript "agentbox-busy" ''
    systemctl is-active -q agentbox.service || exit 0
    S=/run/agentbox/status.json
    T="$(jq -r '.t // 0' $S 2>/dev/null || echo 0)"
    # Stale or missing: still starting, nothing can be mid-task yet.
    [ $(( $(date +%s) - T )) -lt 20 ] || exit 0
    W="$(jq -r '.working' $S)"
    case "$W" in
      null) echo "Couldn't check whether agents are working" ;;
      0) ;;
      1) echo "1 agent working" ;;
      *) echo "$W agents working" ;;
    esac
  '';

  # Nightly: apt upgrade, Claude Code, npm globals, Orca server. Never while
  # an agent is mid-task; `agentbox update` forces it.
  update = pkgs.writeShellScript "agentbox-update" ''
    set -uo pipefail
    ${common}
    # Up means its status is fresh, not just the unit active: the unit is
    # active the moment it starts, and returning from Windows starts it in
    # the same second as this timer's catch-up run.
    T="$(jq -r '.t // 0' /run/agentbox/status.json 2>/dev/null || echo 0)"
    [ $(( $(date +%s) - T )) -lt 20 ] || { echo "agentbox isn't up yet, trying again later"; exit 0; }
    U=/run/agentbox/update.json
    if [ "''${1:-}" != --force ]; then
      # Once a day (the timer tries 5 times a night).
      [ "$(jq -r 'if .ok then .t else 0 end' $U 2>/dev/null || echo 0)" -gt "$(( $(date +%s) - 20 * 3600 ))" ] && exit 0
      BUSY="$(${busy})"
      [ -z "$BUSY" ] || { echo "$BUSY, trying again later"; exit 0; }
    fi
    LOG=${root}/logs/update.log
    {
      date
      p exec -u root agentbox sh -c 'apt-get update -q && apt-get -y -q -o Dpkg::Options::=--force-confold full-upgrade && apt-get -y -q autoremove && apt-get clean' &&
      # --before: only versions at least 7 days old, so a freshly hijacked
      # release (the 2026 npm worms) gets caught and pulled before we take it.
      # Works on any npm, unlike min-release-age in the image's /etc/npmrc.
      p exec agentbox bash -lc 'claude update && npm -g update --before="$(date -u -d "7 days ago" +%FT%TZ)" && update-orca'
    } > "$LOG" 2>&1
    RC=$?
    if [ $RC = 0 ]; then MSG=""; else MSG="$(tail -n1 "$LOG" | tr -d '"\\' | cut -c1-120)"; fi
    printf '{"t":%s,"ok":%s,"message":"%s"}\n' "$(date +%s)" "$([ $RC = 0 ] && echo true || echo false)" "$MSG" > $U.tmp && mv $U.tmp $U
    exit $RC
  '';
in
{
  users.users.agent = {
    isNormalUser = true;
    inherit uid;
    home = root;
    createHome = false; # made by agentbox-start, only once the SSD is mounted
    hashedPassword = "!";
    shell = "${pkgs.shadow}/bin/nologin";
    # render: the 6700 XT inside the container (--group-add keep-groups).
    extraGroups = [ "render" "video" ];
    # Rootless podman needs agent's systemd user session (see svc-sandbox
    # in sandbox-podman.nix).
    linger = true;
  };

  # That session writes into the home dir, so never onto a bare mountpoint.
  systemd.services."user@${toString uid}" = {
    overrideStrategy = "asDropin";
    requires = [ "mnt-ssd.mount" ];
    after = [ "mnt-ssd.mount" ];
  };

  systemd.services.agentbox = {
    description = "Coding agents' container (Orca server)";
    wantedBy = [ "homelab.target" ];
    partOf = [ "homelab.target" ];
    unitConfig.ConditionPathExists = "!${windowsMarker}";
    requires = [ "mnt-ssd.mount" "user@${toString uid}.service" ];
    after = [ "mnt-ssd.mount" "user@${toString uid}.service" "network-online.target" "tailscaled.service" ];
    wants = [ "network-online.target" ];
    inherit path;
    serviceConfig = {
      ExecStart = start;
      ExecStop = "${pkgs.util-linux}/bin/runuser -u agent -- ${pkgs.podman}/bin/podman stop -t 30 agentbox";
      Environment = "XDG_RUNTIME_DIR=/run/user/${toString uid}";
      Restart = "on-failure";
      # podman start --attach exits 143 on the stop's SIGTERM; that's a clean stop.
      SuccessExitStatus = "143";
      RestartSec = "10s";
      TimeoutStartSec = "30min"; # the first image build
      TimeoutStopSec = "60s";
    };
  };

  systemd.services.agentbox-update = {
    description = "Update everything inside agentbox";
    after = [ "agentbox.service" ];
    inherit path;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = update;
    };
  };
  systemd.timers.agentbox-update = {
    wantedBy = [ "homelab.target" ];
    partOf = [ "homelab.target" ];
    # 03:30, 04:30, 05:30, 06:30 and 07:30 every day; the first idle one
    # updates. Persistent: a night spent in Windows catches up on return.
    timerConfig = {
      OnCalendar = "*-*-* 03..07:30:00";
      Persistent = true;
    };
  };

  networking.firewall.interfaces.tailscale0.allowedTCPPorts = [ orcaPort ];

  environment.systemPackages = [
    (pkgs.writeShellScriptBin "agentbox" ''
      set -eu
      [ "$(id -u)" = 0 ] || exec /run/wrappers/bin/sudo "$0" "$@"
      export PATH=${lib.makeBinPath path}:$PATH
      ${common}
      case "''${1:-}" in
        shell) exec runuser -u agent -- podman exec -it agentbox bash -l ;;
        root) exec runuser -u agent -- podman exec -it -u root agentbox bash -l ;;
        # Phone (QR, 10 min) and Mac (access link, 1 h); both over Tailscale.
        pair) exec runuser -u agent -- podman exec agentbox bash -lc "orca-ide pair --mobile --address $(cat /run/agentbox/pairing-address)" ;;
        pair-mac) exec runuser -u agent -- podman exec agentbox bash -lc "orca-ide pair --address $(cat /run/agentbox/pairing-address)" ;;
        busy) exec ${busy} ;;
        logs) exec tail -f ${root}/logs/agentbox.log ;;
        update) exec ${update} --force ;;
        reset)
          # Back to a clean image; /home/dev (repos, logins) is kept.
          systemctl stop agentbox.service
          p rm -f agentbox
          exec systemctl start agentbox.service ;;
        *) echo "usage: agentbox shell|root|pair|pair-mac|logs|update|reset|busy" >&2; exit 2 ;;
      esac
    '')
  ];
}
