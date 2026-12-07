#!/usr/bin/env bash
# Run in the player's dev shell with sway, swaymsg, grim, python3 and a built sibling editor.
set -euo pipefail
if [[ ${1-} != --inside ]]; then
  export PATCH_BAY_TEST_DIR
  PATCH_BAY_TEST_DIR=$(mktemp -d /tmp/patch-bay.XXXXXX)
  # shellcheck disable=SC2329 # Invoked by the EXIT trap in this branch.
  clean_root() {
    # Private bus activation may mount GVfs or the document portal until D-Bus exits.
    for _ in {1..100}; do
      if ! mountpoint -q "$PATCH_BAY_TEST_DIR/run/doc" && ! mountpoint -q "$PATCH_BAY_TEST_DIR/run/gvfs"; then
        rm -rf --one-file-system -- "$PATCH_BAY_TEST_DIR"; return
      fi
      sleep .1
    done
    echo "Private mount still active; leaving $PATCH_BAY_TEST_DIR" >&2
  }
  trap clean_root EXIT
  probe=$(cargo test --locked --bin wl-svg-bg --no-run --message-format=json | jq -r 'select(.profile.test and .executable) | .executable')
  cargo build --locked
  export HOME="$PATCH_BAY_TEST_DIR/home" XDG_CONFIG_HOME="$PATCH_BAY_TEST_DIR/config" XDG_RUNTIME_DIR="$PATCH_BAY_TEST_DIR/run" XDG_CACHE_HOME="$PATCH_BAY_TEST_DIR/cache" XDG_DATA_HOME="$PATCH_BAY_TEST_DIR/data" XDG_STATE_HOME="$PATCH_BAY_TEST_DIR/state"
  unset WAYLAND_DISPLAY WAYLAND_SOCKET DISPLAY SWAYSOCK I3SOCK NIRI_SOCKET WL_SVG_BG_SVG WL_SVG_BG_INPUT NOTIFY_SOCKET
  mkdir -m 700 "$XDG_RUNTIME_DIR" "$HOME"
  dbus-run-session -- bash "$0" --inside "$probe"
  exit
fi
root=${PATCH_BAY_TEST_DIR:?}
[[ $XDG_RUNTIME_DIR == "$root/run" && -z ${SWAYSOCK-} && -z ${WAYLAND_DISPLAY-} ]]
export WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_HEADLESS_OUTPUTS=1 GDK_BACKEND=wayland GSK_RENDERER=cairo GTK_A11Y=none GIO_USE_VFS=local LIBGL_ALWAYS_SOFTWARE=1 WEBKIT_DISABLE_DMABUF_RENDERER=1
sway -c /dev/null >"$root/sway.log" 2>&1 & compositor=$!
cleanup() { if [[ -n ${player-} ]]; then kill "$player" 2>/dev/null || :; fi; kill "$compositor" 2>/dev/null || :; }
trap cleanup EXIT
for _ in {1..100}; do
  for sock in "$XDG_RUNTIME_DIR"/sway-ipc.*.sock; do [[ -S $sock ]] && export SWAYSOCK="$sock"; done
  for sock in "$XDG_RUNTIME_DIR"/wayland-*; do [[ -S $sock ]] && export WAYLAND_DISPLAY="${sock##*/}"; done
  [[ -n ${SWAYSOCK-} && -n ${WAYLAND_DISPLAY-} ]] && break
  sleep .1
done
: "${SWAYSOCK:?headless compositor did not start}" "${WAYLAND_DISPLAY:?no private display}"
python3 - <<'PY'
import json, os, re, subprocess
from urllib.parse import urlencode
from urllib.request import urlopen, Request
exe = os.getenv('PATCH_BAY_EDITOR', '../wallpaper.studio.ui/target/debug/wallpaper-studio-ui')
with subprocess.Popen([exe,'--port','0'],stderr=subprocess.PIPE,text=True) as editor:
    try:
        url = editor.stderr.readline().strip().removeprefix('wallpaper-studio-ui: ')
        token = re.search(rb'name="token" value="([^"]+)"', urlopen(url).read())[1].decode()
        spin = 'icon.punk.rider.spin_rpm'
        cables = {spin:{'source':'cpu','map':{'kind':'range','out':[6,12]}}}
        data = urlencode({'icon':'punk',spin:'9','res-custom':'640x360','token':token,'cables':json.dumps(cables)}).encode()
        urlopen(Request(url+'save',data,{'Origin':url.rstrip('/')})).read()
    finally:
        editor.terminate()
PY
project="$XDG_CONFIG_HOME/wallpaper.studio.ui/active.json"
[[ -s $project ]]
"$2" --ignored --exact playback::wayland::changes_speed_and_hotplugs --nocapture
# A private datagram receiver plays systemd's side of Type=notify, for both
# supported paths and an invalid project. No socket or unit on the user bus.
python3 - "$project" <<'PY'
import os, socket, subprocess, sys
root = os.environ['PATCH_BAY_TEST_DIR']
for addr, path, valid in [(root+'/notify', sys.argv[1], True),
                          ('@picker-'+os.path.basename(root), 'noctalia-plugin/wl-svg-bg/examples/aurora.svg', True),
                          (root+'/invalid', 'tests/unsupported.json', False)]:
    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as receiver:
        receiver.bind('\0'+addr[1:] if addr.startswith('@') else addr)
        receiver.settimeout(8)
        with subprocess.Popen(['target/debug/wl-svg-bg'], env={**os.environ,'NOTIFY_SOCKET':addr,'WL_SVG_BG_INPUT':path}) as child:
            try:
                if valid:
                    assert receiver.recv(128) == b'READY=1' and child.poll() is None
                else:
                    assert child.wait(timeout=8) == 2
                    receiver.setblocking(False)
                    try: receiver.recv(128)
                    except BlockingIOError: pass
                    else: raise AssertionError('invalid project claimed readiness')
            finally:
                if child.poll() is None: child.terminate()
PY
grim "$root/empty.png"
WL_SVG_BG_INPUT="$project" target/debug/wl-svg-bg >"$root/player.log" 2>&1 & player=$!
painted=false
for _ in {1..60}; do
  sleep .2; kill -0 "$player"; grim "$root/live.png"
  if ! cmp -s "$root/live.png" "$root/empty.png"; then painted=true; break; fi
done
[[ $painted == true ]]
# Simulate a later Save. It must not be read at a subsequent sensor tick.
printf '{"version":2,"size":[640,360],"cables":{},"design":{}}' > "$root/replacement"
mv "$root/replacement" "$project"; sleep 2; kill -0 "$player"
! grep -q 'unsupported project version' "$root/player.log" || exit 1
kill "$player"; wait "$player" || :; unset player
if WL_SVG_BG_INPUT="$project" target/debug/wl-svg-bg 2>"$root/restart.log"; then exit 1; fi
grep -q 'unsupported project version' "$root/restart.log"
echo 'PASS: editor exit, phase continuity, hotplug, standalone player, restart boundary'
