# Homelab mode: the default state of this machine. Windows (the win11 VM)
# only runs on request, and while it's off the host owns everything --
# all 16 CPUs, all 32 GiB, the RX 6700 XT, keyboard and mouse -- and the
# monitor shows the dashboard in homelab/.
#
#   win11.service    start = hand the GPU/CPUs/RAM to Windows and boot it,
#                    stop  = shut Windows down (OpenSSH inside it), give it
#                            all back, bring homelab.target up again.
#   homelab.target   everything that needs the 6700 XT while Windows is off:
#                    the kiosk, and later GPU workloads. A GPU workload joins
#                    it with
#                      wantedBy = [ "homelab.target" ];
#                      partOf = [ "homelab.target" ];
#                      unitConfig.ConditionPathExists = "!/run/homelab/windows";
#                    (the condition keeps a nixos-rebuild switch from starting
#                    it while Windows has the card).
#   dashboard        always on, on :80 (loopback for the kiosk, tailnet for
#                    everything else) and https://rishabh-nix.<tailnet>:443.
#
# Preview the dashboard on any machine with
#   python3 hosts/rishabh-nix/homelab/server.py --demo --port 8080
{ config, pkgs, lib, ... }:

let
  cpus = import ./cpu-layout.nix;
  stacks = import ./stacks.nix config.virtualisation.oci-containers.containers;

  gpu = "0000:2f:00.0";
  # Windows' OpenSSH, used to shut it down cleanly from outside: its admin
  # account and its name. Reached over Tailscale (MagicDNS); Windows
  # Firewall doesn't let SSH in over the LAN.
  winSsh = "rishabh@rishabh-pc";
  sshKey = "/var/lib/homelab/win11_ed25519";
  # 16 GiB in 2 MiB pages; matches <memory> in win11-template.xml.
  hugepages = 8192;
  hugepagesPath = "/sys/kernel/mm/hugepages/hugepages-2048kB/nr_hugepages";
  # Exists while Windows owns the GPU, so nothing restarts homelab.target.
  windowsMarker = "/run/homelab/windows";

  path = with pkgs; [ coreutils gnugrep gnused procps psmisc systemd libvirt openssh util-linux efibootmgr gawk ];

  # Shared by the start/stop scripts and the lifecycle monitor.
  common = ''
    export LC_ALL=C
    mkdir -p /run/homelab

    # Mode + message for the dashboard. Messages never contain quotes.
    set_state() {
      printf '{"mode":"%s","message":"%s","since":%s}\n' "$1" "$2" "$(date +%s)" > /run/homelab/state.json.tmp
      mv /run/homelab/state.json.tmp /run/homelab/state.json
      echo "homelab: $1 $2"
    }

    domstate() { virsh domstate win11 2>/dev/null || true; }

    # $1 = CPU list for the host, $2 = same as hex mask, $3 = 1 to keep the
    # VM cores out of deep C-states (cheap wakeups for the guest), 0 to let
    # them sleep normally.
    split_cpus() {
      # set-property takes one unit per call.
      for UNIT in system.slice user.slice init.scope; do
        systemctl set-property --runtime "$UNIT" AllowedCPUs="$1" || true
      done
      echo "$2" > /sys/devices/virtual/workqueue/cpumask 2>/dev/null || true
      echo "$2" > /proc/irq/default_smp_affinity 2>/dev/null || true
      # Some IRQs (kernel-managed ones) refuse a new affinity; that's fine.
      for IRQ in /proc/irq/*/smp_affinity_list; do echo "$1" > "$IRQ" 2>/dev/null || true; done
      for CPU in ${cpus.isolatedWords}; do
        for STATE in /sys/devices/system/cpu/cpu$CPU/cpuidle/state*/; do
          case "$(cat "$STATE/name" 2>/dev/null)" in
            POLL|C1) ;;
            *) echo "$3" > "$STATE/disable" 2>/dev/null || true ;;
          esac
        done
      done
    }

    # The firmware/amdgpu text console sits on the 6700 XT's framebuffer.
    console_bind() {
      for VT in /sys/class/vtconsole/vtcon*; do
        grep -q "frame buffer" "$VT/name" 2>/dev/null && echo "$1" > "$VT/bind" 2>/dev/null || true
      done
    }

    gpu_nodes() { ls /dev/dri/by-path/pci-${gpu}-* 2>/dev/null || true; }
    gpu_users() {
      NODES="$(gpu_nodes)"
      [ -n "$NODES" ] || return 0
      PIDS="$(fuser $NODES 2>/dev/null | tr -s ' ' '\n' | grep -E '^[0-9]+$' | sort -u | tr '\n' ' ' || true)"
      [ -n "$PIDS" ] && ps -o comm= -p $PIDS | sort -u | tr '\n' ' ' || true
    }

    # Undo everything win11.service start did. Safe to run twice: the
    # marker is gone after the first run.
    give_back() {
      [ -e ${windowsMarker} ] || return 0
      echo 1 > /proc/sys/kernel/panic_on_oops || true
      echo 0 > ${hugepagesPath} || true
      split_cpus "${cpus.all}" "${cpus.allMask}" 0
      if systemctl is-system-running 2>/dev/null | grep -qE 'stopping'; then
        rm -f ${windowsMarker}
        return 0
      fi
      # libvirt rebinds the GPU to amdgpu right after QEMU exits.
      for _ in $(seq 1 30); do
        readlink /sys/bus/pci/devices/${gpu}/driver 2>/dev/null | grep -q amdgpu && break
        sleep 1
      done
      # No console_bind 1 here: rebinding fbcon to the re-probed amdgpu
      # oopsed in fbcon_cursor on 6.18 (2026-12-12), dying with the console
      # lock held and wedging logind, VTs and reboot until a power cycle.
      rm -f ${windowsMarker}
      # Even without the GPU, the rest of homelab.target may still be useful.
      systemctl start --no-block homelab.target
      readlink /sys/bus/pci/devices/${gpu}/driver 2>/dev/null | grep -q amdgpu
    }
  '';

  start = pkgs.writeShellScript "win11-start" ''
    set -uo pipefail
    ${common}

    case "$(domstate)" in
      "shut off") ;;
      *) set_state windows ""; exit 0 ;;
    esac

    fail() {
      echo "win11 start failed: $1" >&2
      give_back || true
      set_state error "$1"
      exit 1
    }

    touch ${windowsMarker}
    # An oops shouldn't reboot the host out from under Windows; give_back
    # turns it back on.
    echo 0 > /proc/sys/kernel/panic_on_oops || true
    set_state starting "Handing the GPU to Windows"
    # One call, so it waits for every member's stop job, not just the target.
    systemctl stop homelab.target $(systemctl show -p Wants --value homelab.target)

    for _ in $(seq 1 10); do
      [ -z "$(gpu_users)" ] && break
      sleep 1
    done
    USERS="$(gpu_users)"
    [ -z "$USERS" ] || fail "GPU still in use by $USERS"
    console_bind 0

    set_state starting "Reserving memory"
    echo ${toString hugepages} > ${hugepagesPath}
    if [ "$(cat ${hugepagesPath})" -lt ${toString hugepages} ]; then
      sync
      echo 3 > /proc/sys/vm/drop_caches
      echo 1 > /proc/sys/vm/compact_memory
      echo ${toString hugepages} > ${hugepagesPath}
    fi
    GOT="$(cat ${hugepagesPath})"
    [ "$GOT" -ge ${toString hugepages} ] || fail "Only $((GOT / 512)) of $((${toString hugepages} / 512)) GB free for Windows"

    split_cpus "${cpus.housekeeping}" "${cpus.housekeepingMask}" 1

    set_state starting "Booting Windows"
    virsh start win11 || fail "Windows failed to start, see journalctl -u win11"
    set_state windows ""
  '';

  stop = pkgs.writeShellScript "win11-stop" ''
    set -uo pipefail
    ${common}

    case "$(domstate)" in
      "shut off") ;;
      crashed)
        # Already dead (on_crash=preserve kept it for inspection).
        virsh destroy win11 || true
        ;;
      *)
        set_state stopping "Shutting down Windows"
        if ! ssh -i ${sshKey} -o BatchMode=yes -o ConnectTimeout=5 \
             -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/var/lib/homelab/known_hosts \
             ${winSsh} 'shutdown /s /t 0'; then
          echo "OpenSSH shutdown failed; falling back to the ACPI power button" >&2
          virsh shutdown win11 || true
        fi
        for _ in $(seq 1 240); do
          [ "$(domstate)" = "shut off" ] && break
          sleep 1
        done
        if [ "$(domstate)" != "shut off" ]; then
          # Never force it. The lifecycle monitor finishes the handoff
          # whenever Windows does stop.
          set_state windows "Windows did not shut down. Shut it down from inside"
          exit 1
        fi
        ;;
    esac

    if give_back; then
      set_state homelab ""
    else
      set_state error "GPU did not return to Linux. Reboot to recover"
    fi
  '';

  # Finishes a handoff the stop script didn't, once the VM is really off.
  recover = pkgs.writeShellScript "win11-recover" ''
    set -uo pipefail
    ${common}
    [ -e ${windowsMarker} ] && [ "$(domstate)" = "shut off" ] || exit 0
    if give_back; then
      set_state homelab ""
    else
      set_state error "GPU did not return to Linux. Reboot to recover"
    fi
  '';
in
{
  # ---------------------------------------------------------
  # Windows on demand
  # ---------------------------------------------------------
  systemd.services.win11 = {
    description = "Windows 11 (owns the GPU while active)";
    # define-win11-vm is only wanted: with requires, a switch that restarts
    # it (any nixpkgs bump changes its script) would stop Windows too.
    wants = [ "define-win11-vm.service" "network-online.target" ];
    requires = [ "libvirtd.service" ];
    # Stop order on host shutdown is the reverse: Windows goes down over
    # SSH before the network or libvirtd do.
    after = [ "define-win11-vm.service" "libvirtd.service" "network.target" "network-online.target" ];
    inherit path;
    # A nixos-rebuild switch must never shut Windows down.
    restartIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = start;
      ExecStop = stop;
      # Runs even when ExecStop failed or was killed (it was SIGKILLed
      # mid-handoff on 2026-12-12). No-op after a clean stop: the marker is
      # gone by then.
      ExecStopPost = recover;
      TimeoutStartSec = "3min";
      TimeoutStopSec = "5min";
    };
  };

  # Notices Windows stopping by itself (shut down from inside, crash) and
  # hands everything back. Reboots from inside stay in Windows.
  systemd.services.win11-lifecycle-monitor = {
    description = "Return to homelab mode when Windows stops";
    wantedBy = [ "multi-user.target" ];
    after = [ "libvirtd.service" ];
    requires = [ "libvirtd.service" ];
    partOf = [ "libvirtd.service" ];
    inherit path;
    serviceConfig = {
      Restart = "always";
      RestartSec = "2s";
    };
    script = ''
      set -uo pipefail
      ${common}

      stdbuf -oL virsh event --all --loop --timestamp | while IFS= read -r EVENT; do
        case "$EVENT" in
          *"for domain"*win11*"Crashed"*)
            set_state crashed "Windows stopped responding"
            ;;
          *"for domain"*win11*"Stopped"*)
            (
              # on_reboot=restart resets in place, so guest reboots never
              # emit Stopped. No reboot marker: Windows Update reboots and
              # then shuts down, and a marker would swallow that shutdown.
              # The settle + domstate check covers any odd transient stop.
              sleep 5
              [ "$(domstate)" = "shut off" ] || exit 0
              # Stopping the unit runs the handoff (its ExecStop sees the VM
              # already off). Mid-start or mid-stop, the unit handles it
              # itself. Inactive with the marker still there means an earlier
              # stop gave up waiting: hand back directly.
              case "$(systemctl show -p ActiveState --value win11.service)" in
                active) systemctl stop --no-block win11.service ;;
                activating|deactivating) ;;
                *) [ -e ${windowsMarker} ] && ${stop} ;;
              esac
            ) &
            ;;
        esac
      done
    '';
  };

  # Key the host uses to ask Windows to shut down. Add the .pub line to
  # C:\ProgramData\ssh\administrators_authorized_keys in Windows (`win key`).
  systemd.services.homelab-ssh-key = {
    description = "Generate the key for shutting Windows down over SSH";
    wantedBy = [ "multi-user.target" ];
    unitConfig.ConditionPathExists = "!${sshKey}";
    serviceConfig.Type = "oneshot";
    script = ''
      mkdir -p /var/lib/homelab
      ${pkgs.openssh}/bin/ssh-keygen -q -t ed25519 -N "" -C "rishabh-nix homelab" -f ${sshKey}
    '';
  };

  systemd.services.homelab-baremetal = {
    description = "Reboot into bare-metal Windows once";
    inherit path;
    serviceConfig.Type = "oneshot";
    script = ''
      ${common}
      BOOTNUM="$(efibootmgr | awk 'BEGIN { IGNORECASE = 1 }
        /^Boot[0-9A-F]{4}/ && /Windows Boot Manager/ { b = $1; gsub(/^Boot|\*/, "", b); print b; exit }')"
      if [ -z "$BOOTNUM" ] || ! efibootmgr --bootnext "$BOOTNUM" >/dev/null; then
        set_state error "No Windows Boot Manager entry to boot into"
        exit 1
      fi
      # The reboot stops win11.service first, so a running VM shuts down cleanly.
      systemctl --no-block reboot
    '';
  };

  # ---------------------------------------------------------
  # Homelab mode: kiosk on the 6700 XT
  # ---------------------------------------------------------
  systemd.targets.homelab = {
    description = "Homelab mode (GPU workloads and the kiosk)";
    wantedBy = [ "multi-user.target" ];
    unitConfig.ConditionPathExists = "!${windowsMarker}";
  };

  # In homelab mode a kernel oops reboots the host after 10 s instead of
  # leaving it half-wedged (2026-12-12: an oops held the console lock and
  # locked out SSH until a power cycle). win11.service turns this off while
  # Windows runs. A switch that changes sysctls re-applies it mid-session.
  boot.kernel.sysctl = {
    "kernel.panic_on_oops" = 1;
    "kernel.panic" = 10;
  };

  systemd.tmpfiles.rules = [
    "d /run/homelab 0755 root root -"
    "d /var/lib/homelab 0700 root root -"
  ];

  # cage picks the 6700 XT only, never the Quadro (wlroots splits
  # WLR_DRM_DEVICES on ':', so it can't take the by-path name directly).
  services.udev.extraRules = ''
    SUBSYSTEM=="drm", KERNEL=="card*", KERNELS=="${gpu}", SYMLINK+="dri/homelab-gpu"
  '';

  users.users.kiosk = {
    isNormalUser = true;
    extraGroups = [ "video" "render" "input" ];
  };

  services.cage = {
    enable = true;
    user = "kiosk";
    environment.WLR_DRM_DEVICES = "/dev/dri/homelab-gpu";
    program = pkgs.writeShellScript "homelab-kiosk" ''
      PATH=${lib.makeBinPath (with pkgs; [ coreutils gnugrep gawk wlr-randr curl jq ])}

      # cage stretches the window across every monitor. Keep only the one
      # picked on the dashboard (/var/lib/homelab-dashboard/display, first
      # monitor by name if unset) and switch the rest off. Every 2 s it
      # compares the monitors actually on with that pick, not the list of
      # names: a monitor waking up got switched back on by cage without its
      # name ever leaving the list, which stretched the page across both.
      (
        while :; do
          STATE="$(wlr-randr --json 2>/dev/null)"
          OUTPUTS="$(printf '%s' "$STATE" | jq -r '.[].name' 2>/dev/null | sort)"
          ON="$(printf '%s' "$STATE" | jq -r '.[] | select(.enabled) | .name' 2>/dev/null | sort)"
          WANT="$(cat /var/lib/homelab-dashboard/display 2>/dev/null)"
          printf '%s\n' "$OUTPUTS" | grep -qx "$WANT" || WANT="$(printf '%s\n' "$OUTPUTS" | head -n1)"
          if [ -n "$OUTPUTS" ] && [ "$ON" != "$WANT" ]; then
            ARGS=""
            for O in $OUTPUTS; do
              if [ "$O" = "$WANT" ]; then ARGS="$ARGS --output $O --on"; else ARGS="$ARGS --output $O --off"; fi
            done
            echo "kiosk: on [$(echo $ON)], want [$WANT]"
            wlr-randr $ARGS
          fi
          sleep 2
        done
      ) &

      until curl -sf -o /dev/null http://127.0.0.1/; do sleep 1; done
      # Restarted when it dies, not exec'd: Chromium crashed (SIGTRAP in
      # WaylandToplevelWindow::SetWindowGeometry) when the picked monitor
      # switched off and the page moved to the other one, 2026-12-16; cage
      # didn't exit with it, so the screen stayed blank with only a cursor.
      while :; do
      ${pkgs.chromium}/bin/chromium \
        --kiosk --ozone-platform=wayland --no-first-run --noerrdialogs \
        --disable-infobars --disable-features=Translate --password-store=basic \
        --check-for-update-interval=31536000 \
        --renderer-process-limit=1 --disable-extensions \
        --disable-background-networking --disable-component-update \
        --hide-scrollbars \
        --disable-background-timer-throttling --disable-renderer-backgrounding \
        --disable-backgrounding-occluded-windows \
        http://127.0.0.1/
      echo "kiosk: chromium exited ($?), restarting"
      sleep 2
      done
    '';
  };

  # The kiosk's "Local shell" button: a login on tty9 (outside logind's
  # autovt range, so nothing else claims it). Logging out (`exit`) ends the
  # unit and puts the kiosk back on screen. The button restarts it, so a
  # session left behind is replaced, never resumed.
  # The kiosk is stopped while the shell runs and started fresh after:
  # resuming cage across a VT switch crashed Chromium and re-lit every
  # monitor.
  systemd.services.homelab-shell = {
    description = "Local login on the kiosk monitor";
    conflicts = [ "cage-tty1.service" ];
    after = [ "cage-tty1.service" ];
    unitConfig.ConditionPathExists = "!${windowsMarker}";
    # A rebuild must not kick you out of a running shell.
    restartIfChanged = false;
    environment.TERM = "linux";
    serviceConfig = {
      ExecStartPre = "${pkgs.kbd}/bin/chvt 9";
      ExecStart = "${pkgs.util-linux}/bin/agetty --noclear --login-program ${config.services.getty.loginProgram} - linux";
      ExecStopPost = [
        "-${pkgs.kbd}/bin/chvt 1"
        "-${pkgs.systemd}/bin/systemctl start --no-block cage-tty1.service"
      ];
      StandardInput = "tty";
      StandardOutput = "tty";
      TTYPath = "/dev/tty9";
      TTYReset = true;
      TTYVHangup = true;
      TTYVTDisallocate = true;
      UtmpIdentifier = "tty9";
      IgnoreSIGPIPE = false;
      SendSIGHUP = true;
    };
  };

  # tty1 belongs to the kiosk. getty.target wants a login on tty1, so a
  # switch that starts getty.target's wants started it, and cage (which
  # conflicts with it) stopped: deploys left a bare login on the monitor.
  # Not needed while Windows runs either: the GPU and monitors are Windows'.
  # The local login is tty9 (homelab-shell).
  systemd.services."getty@tty1".enable = false;
  systemd.services."autovt@tty1".enable = false;

  systemd.services.cage-tty1 = {
    wantedBy = [ "homelab.target" ];
    partOf = [ "homelab.target" ];
    after = [ "homelab-dashboard.service" ];
    # Keeps cage.nix's own /dev/tty1 condition; repeated conditions are ANDed.
    unitConfig.ConditionPathExists = lib.mkForce [ "/dev/tty1" "!${windowsMarker}" ];
    serviceConfig = {
      Restart = "always";
      RestartSec = "3s";
      # A wedged kiosk held up Start Windows for the default 90 s
      # (2026-12-16); there's nothing in it worth waiting for.
      TimeoutStopSec = "10s";
    };
  };

  # NZXT CAM's fan curves and day/night schedule while Windows is off
  # (homelab/fans.py). The controller's USB comes back with the handoff and
  # the in-kernel nzxt-smart2 driver takes it; Windows' CAM drives it again
  # once this stops (fans at 60% in between).
  systemd.services.homelab-fans = {
    description = "NZXT fan curves (CAM's schedule) in homelab mode";
    wantedBy = [ "homelab.target" ];
    partOf = [ "homelab.target" ];
    unitConfig.ConditionPathExists = "!${windowsMarker}";
    serviceConfig = {
      ExecStart = "${pkgs.python3}/bin/python3 ${./homelab/fans.py} --gpu ${gpu}";
      Restart = "always";
      RestartSec = "5s";
      # Root only for the sysfs writes; /sys stays writable under strict.
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateNetwork = true;
      NoNewPrivileges = true;
    };
  };

  # ---------------------------------------------------------
  # Dashboard (kiosk + remote control)
  # ---------------------------------------------------------
  users.users.homelab = {
    isSystemUser = true;
    group = "homelab";
  };
  users.groups.homelab = { };

  systemd.services.homelab-dashboard = {
    description = "Homelab dashboard";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    path = [ pkgs.systemd ];
    serviceConfig = {
      ExecStart = "${pkgs.python3}/bin/python3 ${./homelab}/server.py --port 80 --state-dir /var/lib/homelab-dashboard --config ${
        pkgs.writeText "homelab.json" (builtins.toJSON {
          inherit gpu;
          vmCpus = cpus.isolatedList;
          disks = [ "/" "/mnt/data4" "/mnt/ssd" ];
          stacks = lib.genAttrs stacks.names stacks.units;
        })
      }";
      # Remembers the kiosk's monitor; readable by the kiosk user.
      StateDirectory = "homelab-dashboard";
      StateDirectoryMode = "0755";
      User = "homelab";
      Group = "homelab";
      AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
      CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      Restart = "always";
    };
  };

  # The dashboard user may start/stop Windows, reboot/power off and switch the
  # monitor to a login prompt, nothing else.
  security.polkit.enable = true;
  security.polkit.extraConfig = ''
    polkit.addRule(function (action, subject) {
      if (action.id != "org.freedesktop.systemd1.manage-units" || subject.user != "homelab") return;
      var unit = action.lookup("unit"), verb = action.lookup("verb");
      if (unit == "win11.service" && (verb == "start" || verb == "stop")) return polkit.Result.YES;
      if (unit == "homelab-shell.service" && verb == "restart") return polkit.Result.YES;
      if ((unit == "reboot.target" || unit == "poweroff.target" || unit == "homelab-baremetal.service") && verb == "start")
        return polkit.Result.YES;
    });
  '';

  # :80 on the tailnet (and loopback), never the LAN: the dashboard can
  # power the machine off. HTTPS on :443 via tailscale serve.
  networking.firewall.interfaces.tailscale0.allowedTCPPorts = [ 80 ];
  systemd.services.homelab-tailscale-serve = {
    description = "Serve the dashboard over HTTPS on the tailnet";
    wantedBy = [ "multi-user.target" ];
    after = [ "tailscaled.service" ];
    wants = [ "tailscaled.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      # tailscaled may still be logging in.
      for _ in $(${pkgs.coreutils}/bin/seq 1 60); do
        ${config.services.tailscale.package}/bin/tailscale serve --bg --https=443 http://127.0.0.1:80 && exit 0
        ${pkgs.coreutils}/bin/sleep 2
      done
      exit 1
    '';
  };

  # Under contention on the shared housekeeping CPUs, the VM's own threads
  # (vhost-net carries Parsec) win over containers. A priority, not a cap.
  systemd.slices.machine.sliceConfig.CPUWeight = 1000;

  environment.systemPackages = [
    (pkgs.writeShellScriptBin "win" ''
      set -eu
      [ "$(id -u)" = 0 ] || exec /run/wrappers/bin/sudo "$0" "$@"
      case "''${1:-status}" in
        on)
          # Same warning as the dashboard's Start Windows (agentbox.nix).
          MSG="$(command -v agentbox >/dev/null && agentbox busy || true)"
          if [ -n "$MSG" ] && [ "''${2:-}" != --force ]; then
            echo "$MSG. Starting Windows stops them." >&2
            if [ -t 0 ]; then
              read -r -p "Start Windows anyway? [y/N] " ANSWER
              case "$ANSWER" in y|Y|yes) ;; *) exit 1 ;; esac
            else
              echo "Use 'win on --force' to start anyway." >&2
              exit 1
            fi
          fi
          exec systemctl start win11.service ;;
        off) exec systemctl stop win11.service ;;
        baremetal) exec systemctl start homelab-baremetal.service ;;
        key) cat ${sshKey}.pub ;;
        status) cat /run/homelab/state.json 2>/dev/null || echo '{"mode":"homelab"}' ;;
        *) echo "usage: win on [--force]|off|status|baremetal|key" >&2; exit 2 ;;
      esac
    '')
    (pkgs.writeShellScriptBin "reboot-to-windows" ''exec win baremetal'')
  ];
}
