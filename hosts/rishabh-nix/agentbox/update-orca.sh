#!/bin/bash
# Install or update the Orca server in ~/.local/orca (latest release,
# checksum-verified). After an update the entrypoint's loop restarts it on
# the new version; if that doesn't come up, the previous one is put back.
set -euo pipefail
dir="$HOME/.local/orca"
base=https://github.com/stablyai/orca/releases/latest/download
tarball=orca-server-linux-x64.tar.gz
mkdir -p "$dir/dl" "$HOME/.local/bin"
cd "$dir/dl"
rm -f "$tarball" orca-server-sha256sums.txt
curl -fsSL --retry 3 -O "$base/$tarball" -O "$base/orca-server-sha256sums.txt"
# Exits non-zero when nothing matched too, so an unverified tarball never installs.
sha256sum --check --ignore-missing --quiet orca-server-sha256sums.txt

ver="$(sha256sum "$tarball" | cut -c1-16)"
prev="$(readlink "$dir/current" 2>/dev/null || true)"
if [ "$prev" = "$dir/$ver" ]; then echo "orca server: up to date"; exit 0; fi
rm -rf "$dir/$ver.tmp" && mkdir -p "$dir/$ver.tmp"
tar -xzf "$tarball" -C "$dir/$ver.tmp" --strip-components=1
rm -rf "$dir/$ver" && mv "$dir/$ver.tmp" "$dir/$ver"
ln -sfn "$dir/$ver" "$dir/current"
ln -sfn "$dir/current/bin/orca-ide" "$HOME/.local/bin/orca-ide"
echo "orca server: installed $ver"
[ -n "$prev" ] || exit 0   # first install: the entrypoint starts it next

# The server runs as node processes from its version's directory (never
# named orca-ide): the CLI's `serve` and the orcad-server it starts. The
# terminal daemon is left alone, so open terminals survive the restart.
stop_server() { pkill -f 'orcad/(out/cli/index\.js serve|orcad-server\.js)' || true; }
# Up means the new version itself is serving, not just something on the port.
up() { pgrep -f "$dir/$ver/orcad/orcad-server\.js" >/dev/null && (exec 3<>/dev/tcp/127.0.0.1/6768) 2>/dev/null; }
stop_server
for _ in $(seq 1 30); do
  sleep 2
  if up; then
    # Keep this version and the one before it.
    for d in "$dir"/*/; do
      d="${d%/}"
      case "$d" in "$dir/dl"|"$dir/current"|"$dir/$ver"|"$prev") ;; *) rm -rf "$d" ;; esac
    done
    exit 0
  fi
done
ln -sfn "$prev" "$dir/current"
stop_server
echo "orca server: $ver didn't come up, rolled back to $(basename "$prev")" >&2
exit 1
