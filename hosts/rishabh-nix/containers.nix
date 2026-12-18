{ config, lib, pkgs, ... }:

let
  # HTTPS for each stack: https://<app>.<tailnet>.ts.net. Tailnet-only, never Funnel.
  # Each stack's Caddy terminates TLS with a cert it fetches from its sidecar's tailscaled
  # (shared socket below), on :443 and plain http://<app> on :80. Not `tailscale serve`:
  # that terminates TCP in tailscaled's gVisor netstack even in kernel-TUN mode, ~0.5 MB/s
  # vs ~3 MB/s through Caddy on the same path (2026-12-13). samechan is the exception, below.
  tsServe = port: pkgs.writeText "ts-serve-${toString port}.json" (builtins.toJSON {
    TCP."443".HTTPS = true;
    Web."\${TS_CERT_DOMAIN}:443".Handlers."/".Proxy = "http://127.0.0.1:${toString port}";
  });

  # One Tailscale sidecar per stack (`name` becomes its tailnet hostname).
  # `serve` is a port for `tailscale serve` HTTPS, or null when the stack's
  # Caddy does HTTPS. Every container of the stack joins its network
  # namespace with --network=container:tailscale-<name>.
  sidecar = name: serve: extra: {
    image = "tailscale/tailscale:latest";
    environmentFiles = [ config.sops.templates."tailscale.env".path ];
    environment = {
      TS_HOSTNAME = name;
      TS_STATE_DIR = "/var/lib/tailscale";
      # Default path, so Caddy's Tailscale cert lookup finds it in the shared dir.
      TS_SOCKET = "/var/run/tailscale/tailscaled.sock";
      # The image defaults to userspace networking (gVisor netstack), which
      # capped tailnet clients at ~1 MB/s (2026-12-13; host tailscaled did
      # 3+ MB/s on the same path). Kernel TUN, inside the sidecar's own netns.
      TS_USERSPACE = "false";
      # Kernel mode points the shared netns at 100.100.100.100 (host's
      # resolv.conf), but the image defaults accept-dns off, so that resolver
      # has no upstreams and SERVFAILs every public name (2026-12-18: hokago
      # metadata lookups all failing). Accept the tailnet's resolvers.
      TS_ACCEPT_DNS = "true";
      # Default is the image's iptables-legacy, which this nftables-only
      # kernel rejects ("can't initialize iptables table `filter'"), failing
      # router config on every start. nftables mode uses netlink, no binary.
      TS_DEBUG_FIREWALL_MODE = "nftables";
    } // lib.optionalAttrs (serve != null) {
      TS_SERVE_CONFIG = "/config/serve.json";
    };
    volumes = [
      "/var/lib/tailscale-${name}:/var/lib/tailscale"
      "/run/tailscale-${name}:/var/run/tailscale"
    ] ++ lib.optional (serve != null) "${tsServe serve}:/config/serve.json:ro";
    extraOptions = [
      "--device=/dev/net/tun"
      "--cap-add=NET_ADMIN"
      "--cap-add=NET_RAW"
    ];
  } // extra;

  # https://<name>.<tailnet>.ts.net on :443 and plain http://<name> on :80,
  # both proxied to the app's port inside the sidecar. The https:// catch-all
  # only ever gets certs from tailscaled (on-demand, no ACME), so the tailnet
  # name never has to be written down here.
  proxy = name: port: {
    image = "caddy:alpine";
    dependsOn = [ "tailscale-${name}" ];
    extraOptions = [ "--network=container:tailscale-${name}" ];
    volumes = [
      "/run/tailscale-${name}:/var/run/tailscale"
      "${pkgs.writeText "Caddyfile-${name}" ''
        {
        	admin off
        }
        https:// {
        	tls {
        		get_certificate tailscale
        	}
        	reverse_proxy 127.0.0.1:${toString port}
        }
        http:// {
        	reverse_proxy 127.0.0.1:${toString port}
        }
      ''}:/etc/caddy/Caddyfile:ro"
    ];
  };

  # hokago and hokago-worker see the same config and library.
  hokagoVolumes = [
    "/var/lib/hokago/config:/config"
    "/mnt/data4/YouTube/Movies:/media/movies:ro"
    "/mnt/data4/YouTube/TV:/media/tv:ro"
    "/mnt/data4/YouTube/Anime:/media/anime:rw"
    "/mnt/data4/YouTube/K-Drama:/media/kdrama:ro"
  ];
in
{
  # samechan's container runs as uid 1000 (node) and keeps all its data here
  systemd.tmpfiles.rules = [
    "d /var/lib/samechan 0700 1000 1000 -"
    "d /var/lib/samechan-hindsight 0700 root root -" # Hindsight's Postgres
  ];

  # BBR + fq: cubic backs off hard on jittery remote paths (tailnet RTT
  # swung 18-150 ms on 2026-12-13). Container netns inherit init_net's
  # congestion control when created, so sidecars pick it up on (re)start.
  boot.kernelModules = [ "tcp_bbr" ];
  boot.kernel.sysctl = {
    "net.core.default_qdisc" = "fq";
    "net.ipv4.tcp_congestion_control" = "bbr";
  };

  # Enable Docker
  virtualisation.docker.enable = true;
  # Weekly `docker system prune`: stopped containers, dangling images (old
  # tags left behind by update-containers), unused networks, build cache.
  # No --all (would delete images of stacks that are merely stopped, which
  # then re-pull a possibly newer :release on start) and no --volumes.
  virtualisation.docker.autoPrune = {
    enable = true;
    dates = "weekly";
  };
  virtualisation.oci-containers.backend = "docker";

  # Tailscale Sidecars and Services
  # No CPU or memory caps: with Windows off they get the whole machine, and
  # while it runs homelab.nix keeps them on the housekeeping CPUs, where the
  # VM's own threads outrank them (machine.slice's CPUWeight there).
  virtualisation.oci-containers.containers = {
    # ---------------------------------------------------------
    # Immich
    # ---------------------------------------------------------
    tailscale-immich = sidecar "immich" null {
      ports = [ "2283:2283" ];
    };

    immich-server = {
      image = "ghcr.io/immich-app/immich-server:release";
      dependsOn = [ "tailscale-immich" "immich-redis" "immich-database" ];
      extraOptions = [
        "--network=container:tailscale-immich"
      ];
      # Automatically loaded via SOPS Templates from configuration.nix
      environmentFiles = [ config.sops.templates."immich.env".path ];
      environment = {
        # Sidecar containers share tailscale-immich's network namespace,
        # so container-name DNS doesn't resolve -- must use 127.0.0.1.
        # v4: IMMICH_MACHINE_LEARNING_URL is deprecated; this locks the
        # setting in the web UI (env > config file > UI).
        IMMICH_CONFIG_MACHINE_LEARNING_URLS = "http://127.0.0.1:3003";
      };
      volumes = [
        "/home/rishabh/immich/photos:/usr/src/app/upload"
        # Regenerable output lives on the SATA SSD; originals, backups and
        # the database stay on the NVMe. Same container paths, so the paths
        # stored in Immich's database don't change.
        "/mnt/ssd/immich/thumbs:/usr/src/app/upload/thumbs"
        "/mnt/ssd/immich/encoded-video:/usr/src/app/upload/encoded-video"
        # v4: ephemeral, re-downloadable data (reverse geocoding first).
        "/mnt/ssd/immich/cache:/cache"
        "/mnt/data4/Photos/Photos/iPhone_Photos:/usr/src/app/external/iphone_photoprism_backup:ro"
        "/mnt/data4/Photos/cameras:/usr/src/app/external/camera_ssd:ro"
      ];
    };

    immich-machine-learning = {
      image = "ghcr.io/immich-app/immich-machine-learning:release-cuda";
      dependsOn = [ "tailscale-immich" ];
      extraOptions = [
        "--network=container:tailscale-immich"
        "--device=nvidia.com/gpu=all"
      ];
      environmentFiles = [ config.sops.templates."immich.env".path ];
      volumes = [
        "/mnt/ssd/immich/model-cache:/cache"
      ];
    };

    immich-redis = {
      image = "docker.io/valkey/valkey:9@sha256:3add1a336a920ea54770a001ab6feb3da5fceea96a40373a3a2cd469b815f0b7";
      dependsOn = [ "tailscale-immich" ];
      extraOptions = [
        "--network=container:tailscale-immich"
      ];
    };

    immich-database = {
      # Cluster lives in data/19 since the pg14 -> pg19 upgrade (Dec 2026);
      # the entrypoint finds it there.
      image = "ghcr.io/immich-app/postgres:19-vectorchord1.5.0@sha256:863f1c5e9c787db7f8f3e3317eec2207d64d56e4798ef66b5cc7462f11e5cef4";
      dependsOn = [ "tailscale-immich" ];
      extraOptions = [
        "--network=container:tailscale-immich"
        "--shm-size=128mb"
      ];
      environmentFiles = [ config.sops.templates."immich.env".path ];
      environment = {
        POSTGRES_INITDB_ARGS = "--data-checksums";
      };
      volumes = [
        "/home/rishabh/immich/db:/var/lib/postgresql/data"
      ];
    };

    immich-proxy = proxy "immich" 2283;

    # ---------------------------------------------------------
    # Hokago
    # ---------------------------------------------------------
    tailscale-hokago = sidecar "hokago" null {
      # Loopback-only -- 127.0.0.1, never 0.0.0.0 or the LAN IP. A
      # narrower binding than routing through the Tailscale sidecar
      # below: nothing running directly on this host needs to leave the
      # machine to reach a container running on it.
      ports = [ "127.0.0.1:3211:3000" ];
    };

    hokago-postgres = {
      image = "postgres:17-bookworm";
      dependsOn = [ "tailscale-hokago" ];
      extraOptions = [
        "--network=container:tailscale-hokago"
      ];
      environmentFiles = [ config.sops.templates."hokago.env".path ];
      environment = {
        POSTGRES_USER = "hokago";
        POSTGRES_DB = "hokago";
        PGDATA = "/var/lib/postgresql/data/pgdata";
      };
      volumes = [
        "/var/lib/hokago/db:/var/lib/postgresql/data"
      ];
    };

    hokago-valkey = {
      image = "valkey/valkey:8-bookworm";
      dependsOn = [ "tailscale-hokago" ];
      extraOptions = [
        "--network=container:tailscale-hokago"
      ];
      # The BullMQ queue is ephemeral: no RDB/AOF persistence, so no host
      # volume, and writes are never blocked by a failed background save.
      cmd = [
        "--save"
        ""
        "--appendonly"
        "no"
        "--stop-writes-on-bgsave-error"
        "no"
      ];
    };

    # Migrations run before boot (postgres has no tables on first start) --
    # a pre-migrate pg_dump snapshot makes every migration reversible
    # in-place, mirroring hokago's own docker-compose.yml.
    hokago = {
      image = "ghcr.io/rishabhroyy/hokago:latest";
      dependsOn = [ "tailscale-hokago" "hokago-postgres" "hokago-valkey" ];
      extraOptions = [
        "--network=container:tailscale-hokago"
        "--device=nvidia.com/gpu=all"
      ];
      environmentFiles = [ config.sops.templates."hokago.env".path ];
      environment = {
        VALKEY_URL = "redis://127.0.0.1:6379";
        HOKAGO_CONFIG_DIR = "/config";
        HOKAGO_WEB_ROOT = "/app/web";
        PORT = "3000";
        TZ = "America/Los_Angeles";
        HOKAGO_TRUST_PROXY = "true";
      };
      cmd = [ "sh" "-c" ''mkdir -p /config/db-backups && f=/config/db-backups/pre-migrate-$(date +%Y%m%d-%H%M%S).sql.gz && pg_dump --no-owner "postgresql://hokago:$POSTGRES_PASSWORD@127.0.0.1:5432/hokago" | gzip > "$f"; [ "$(wc -c < "$f")" -gt 100 ] || rm -f "$f"; find /config/db-backups -name 'pre-migrate-*.sql.gz' -mtime +14 -delete; pnpm --filter @hokago/db run migrate:deploy && exec node apps/api/dist/index.js'' ];
      volumes = hokagoVolumes;
    };

    hokago-worker = {
      image = "ghcr.io/rishabhroyy/hokago:latest";
      dependsOn = [ "hokago" ];
      extraOptions = [
        "--network=container:tailscale-hokago"
        "--device=nvidia.com/gpu=all"
      ];
      environmentFiles = [ config.sops.templates."hokago.env".path ];
      environment = {
        VALKEY_URL = "redis://127.0.0.1:6379";
        HOKAGO_CONFIG_DIR = "/config";
      };
      cmd = [ "sh" "-c" "exec node apps/worker/dist/index.js" ];
      volumes = hokagoVolumes;
    };

    # Jellyfin-compatible API for Infuse: http://hokago:8096 on the tailnet.
    # Stateless translator over the hokago API -- no env file, mounts or GPU.
    hokago-jellyfin = {
      image = "ghcr.io/rishabhroyy/hokago:latest";
      dependsOn = [ "hokago" ];
      extraOptions = [
        "--network=container:tailscale-hokago"
      ];
      environment = {
        HOKAGO_API_URL = "http://127.0.0.1:3000";
        HOKAGO_JELLYFIN_PORT = "8096";
      };
      cmd = [ "sh" "-c" "exec node apps/jellyfin/dist/index.js" ];
    };

    hokago-proxy = proxy "hokago" 3000;

    # ---------------------------------------------------------
    # Portainer
    # ---------------------------------------------------------
    tailscale-portainer = sidecar "portainer" null { };

    portainer = {
      image = "portainer/portainer-ce:latest";
      dependsOn = [ "tailscale-portainer" ];
      extraOptions = [
        "--network=container:tailscale-portainer"
      ];
      volumes = [
        "/var/run/docker.sock:/var/run/docker.sock"
        "/var/lib/portainer:/data"
      ];
    };

    portainer-proxy = proxy "portainer" 9000;

    # ---------------------------------------------------------
    # Copyparty
    # ---------------------------------------------------------
    tailscale-copyparty = sidecar "copyparty" null { };

    copyparty = {
      image = "copyparty/ac:latest";
      dependsOn = [ "tailscale-copyparty" ];
      extraOptions = [
        "--network=container:tailscale-copyparty"
        "--user=1000:100"
      ];
      environment = {
        PRTY_CONFIG = "/copyparty.conf";
        TZ = "America/Los_Angeles";
      };
      volumes = [
        "/mnt/data4:/w"
        "/mnt/ssd:/s"
        "/var/lib/copyparty:/cfg"
        "${config.sops.templates."copyparty.conf".path}:/copyparty.conf:ro"
      ];
    };

    copyparty-proxy = proxy "copyparty" 3923;

    # ---------------------------------------------------------
    # Samechan (private image -- pulled with rishabh's gh login, see
    # samechanDocker in configuration.nix)
    # ---------------------------------------------------------
    tailscale-samechan = sidecar "samechan" 8787 { };

    # Local embeddings for samechan (CPU is plenty). samechan pulls the
    # model into it on first use.
    samechan-ollama = {
      image = "ollama/ollama:latest";
      dependsOn = [ "tailscale-samechan" ];
      extraOptions = [
        "--network=container:tailscale-samechan"
      ];
      environment = {
        OLLAMA_HOST = "127.0.0.1:11434";
      };
      volumes = [
        "/var/lib/samechan-ollama:/root/.ollama"
      ];
    };

    # Hindsight's database: Postgres + pgvector. Loopback only inside the
    # sidecar's network, so trust auth (no password to manage).
    samechan-hindsight-db = {
      image = "pgvector/pgvector:pg18";
      dependsOn = [ "tailscale-samechan" ];
      extraOptions = [
        "--network=container:tailscale-samechan"
      ];
      environment = {
        POSTGRES_USER = "hindsight";
        POSTGRES_DB = "hindsight";
        POSTGRES_HOST_AUTH_METHOD = "trust";
      };
      cmd = [ "postgres" "-c" "listen_addresses=127.0.0.1" ];
      volumes = [
        "/var/lib/samechan-hindsight/db:/var/lib/postgresql"
      ];
    };

    # Hindsight: samechan's long-term memory store (API-only image, embedder/reranker baked
    # in, runs offline). Its model calls go to samechan's bridge on 127.0.0.1:8790,
    # which forwards them over NEAR E2EE; one path per job for cost tracking.
    samechan-hindsight = {
      image = "ghcr.io/vectorize-io/hindsight-api:1.2.0";
      dependsOn = [ "tailscale-samechan" "samechan-hindsight-db" ];
      extraOptions = [
        "--network=container:tailscale-samechan"
        "--stop-timeout=75"
      ];
      environment = let bridge = "http://127.0.0.1:8790"; in {
        HINDSIGHT_API_HOST = "127.0.0.1"; # default 0.0.0.0 would be tailnet-exposed
        HINDSIGHT_API_DATABASE_URL = "postgresql://hindsight@127.0.0.1:5432/hindsight";
        HINDSIGHT_API_WORKER_ID = "samechan";
        HINDSIGHT_API_LLM_PROVIDER = "openai";
        HINDSIGHT_API_LLM_API_KEY = "bridge"; # not a secret: loopback-only bridge
        HINDSIGHT_API_LLM_MODEL = "samechan"; # the bridge picks the actual model
        HINDSIGHT_API_LLM_BASE_URL = "${bridge}/memory/v1";
        HINDSIGHT_API_RETAIN_LLM_BASE_URL = "${bridge}/retain/v1";
        HINDSIGHT_API_CONSOLIDATION_LLM_BASE_URL = "${bridge}/observe/v1";
        HINDSIGHT_API_REFLECT_LLM_BASE_URL = "${bridge}/reflect/v1";
        HINDSIGHT_API_MENTAL_MODEL_REFRESH_LLM_BASE_URL = "${bridge}/reflect/v1";
        HINDSIGHT_API_LLM_TIMEOUT = "300";
        HINDSIGHT_API_SKIP_LLM_VERIFICATION = "true";
        HINDSIGHT_API_LLM_TRACE_ENABLED = "false"; # would store prompts
        HINDSIGHT_API_LLM_CACHE_AFFINITY = "none";
        HINDSIGHT_API_MCP_ENABLED = "false";
        # rank by fused retrieval (semantic + keyword + graph + time) instead of the bundled CPU cross-encoder,
        # which took ~30 s per recall here (186 candidates x 3 parallel queries on the 5800X)
        HINDSIGHT_API_RERANKER_PROVIDER = "rrf";
        HINDSIGHT_API_DEFAULT_TIMEZONE = "America/Los_Angeles";
        HF_HUB_OFFLINE = "1";
        TRANSFORMERS_OFFLINE = "1";
        TZ = "America/Los_Angeles";
      };
    };

    samechan = {
      image = "ghcr.io/rishabhroyy/samechan:latest";
      dependsOn = [ "tailscale-samechan" "samechan-ollama" ];
      extraOptions = [
        "--network=container:tailscale-samechan"
      ];
      environment = {
        TZ = "America/Los_Angeles";
      };
      volumes = [
        "/var/lib/samechan:/data"
      ];
    };

    # No Caddy for samechan: HTTPS via `tailscale serve` only (its sidecar passes 8787), the
    # one path that sets Tailscale-User-Login, which samechan's optional tailnet lock checks (an :80
    # proxy would pass a forged header straight through).

  };
}
