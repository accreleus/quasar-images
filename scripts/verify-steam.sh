#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

# shellcheck source=scripts/lib/verify-lib.sh
. "$root/scripts/lib/verify-lib.sh"
qv_init

# The image under test. `scripts/build.sh` tags what it builds with
# $QUASAR_IMAGE_TAG (default `dev`), so a verify script that hardcodes `:dev`
# silently checks a DIFFERENT image than the one just built -- which is exactly
# what happened on 2026-08-20: a freshly built quasar-steam passed every
# assertion while this script reported a failure, because it was reading a
# months-old `:dev` left on the box by another branch. Honour the same variable
# the builder uses, and allow an explicit override.
TAG="${QUASAR_IMAGE_TAG:-dev}"
STEAM_IMAGE="${QUASAR_STEAM_IMAGE:-quasar-steam:$TAG}"

echo "checking the session executables in $STEAM_IMAGE"
qv_image_has "$STEAM_IMAGE" \
  steam gamescope bwrap quasar-steam quasar-steam-client steamos-session-select dbus-daemon NetworkManager \
  seatd drm_info jq pipewire wireplumber pipewire-pulse

# Steam in Japanese, Korean or Chinese (the quasar#848 language setting) draws a box for every glyph
# without a CJK font. The font comes from quasar-base; fontconfig is where an image first has fc-list.
for lang in ja ko zh-cn; do
  families="$(docker run --rm --entrypoint /bin/bash "$STEAM_IMAGE" -c "fc-list :lang=$lang family | sort -u | wc -l")"
  [[ "$families" -ge 1 ]] || { echo "FAIL: $STEAM_IMAGE has no font for :lang=$lang; that UI language would draw boxes" >&2; exit 1; }
done
qv_pass "fontconfig finds a font for ja, ko and zh-cn"

docker run --rm --entrypoint /bin/bash "$STEAM_IMAGE" -lc "$QV_GUARD"'
  steam=/usr/local/bin/quasar-steam
  client=/usr/local/bin/quasar-steam-client

  # Launcher-owned graceful shutdown (quasar-images#1): no setsid/setpgid
  # anywhere (everything stays in tini'"'"'s direct descendant tree -- the
  # 6551fe8 FATAL was EPERM from a group-kill against a setsid-reshaped
  # group), and a trap that sends a single SIGTERM to the steam ELF process
  # (resolved via $HOME/.steam/steam.pid, falling back to `pgrep -x steam`) --
  # the PROVEN clean-quit mechanism (live-tested 2026-07-20). `steam.sh
  # -shutdown` is forwarded to the running instance over Steam'"'"'s client IPC
  # and silently ignored in this container, so it must never appear here.
  # NOTE: negative assertions must use explicit if/exit, not "! grep -q ...".
  # bash'"'"'s errexit (set -e) does not fire on a command whose exit status is
  # inverted by !, so "! grep -q ..." would silently PASS (never even print
  # a failure) if setsid/-g were reintroduced -- caught in review.
  if grep -q "setsid" "$steam"; then
    echo "FAIL: setsid present in $steam" >&2
    exit 1
  fi
  if grep -q "setpgid" "$steam"; then
    echo "FAIL: setpgid present in $steam" >&2
    exit 1
  fi
  # Same EPERM-FATAL class as setsid/-g: a negative-pid kill (group-kill) or
  # a signal-named group-kill (kill -TERM -$pid) targets the whole process
  # group, which is EPERM under --cap-drop ALL/no CAP_KILL against a
  # reshaped group -- must never be reintroduced.
  if grep -qE '"'"'kill[^|]* -- -|kill -[A-Z]+ -[0-9$]'"'"' "$steam"; then
    echo "FAIL: group-kill (negative-pid kill) present in $steam" >&2
    exit 1
  fi
  if grep -q -- "-shutdown" "$steam"; then
    echo "FAIL: steam.sh -shutdown present in $steam (proven ineffective -- forwarded to the running instance and ignored)" >&2
    exit 1
  fi
  grep -q "trap on_term TERM INT" "$steam"
  grep -q "resolve_steam_pid" "$steam"
  grep -q "steam.pid" "$steam"
  grep -q "pgrep -x steam" "$steam"
  grep -q "QUASAR_STEAM_SHUTDOWN_TIMEOUT:-8" "$steam"
  grep -q "QUASAR_STEAM_GAMESCOPE:-1" "$steam"

  # No baked UI-mode default: the UI mode comes from the catalog Steam
  # runtime preset (STEAM_STARTUP_FLAGS=-bigpicture); QUASAR_STEAM_UI_MODE
  # only selects a mode as an explicit opt-in.
  if ! grep -qF '"'"'ui_mode="${QUASAR_STEAM_UI_MODE:-}"'"'"' "$steam"; then
    echo "FAIL: launcher does not leave QUASAR_STEAM_UI_MODE unset by default (baked UI-mode default)" >&2
    exit 1
  fi
  if grep -q "QUASAR_STEAM_UI_MODE:-bigpicture" "$steam"; then
    echo "FAIL: launcher bakes in a bigpicture UI-mode default" >&2
    exit 1
  fi
  if grep -q 'STEAM_STARTUP_FLAGS:--bigpicture' "$client"; then
    echo "FAIL: steam-wrapper bakes in a bigpicture fallback" >&2
    exit 1
  fi

  # Game-foreground invariant: -gamepadui must never appear without the full
  # SteamOS deck-session unit (a partial gamepadui config pins focus to the UI).
  if grep -q -- "-gamepadui" "$steam"; then
    grep -q -- "-gamepadui -steamos3 -steampal -steamdeck" "$steam"
  fi

  # Steam must bind Gamescope Xwayland, not the nested Wayland socket. Display
  # wiring (DISPLAY export + outer-WAYLAND_DISPLAY unset) moved from the
  # steam-wrapper client into the quasar-steam launcher itself (52b55e2, the
  # GOW ready-socket handshake) -- this assertion was checking the wrong file
  # and had gone stale (silently, since it is a bare assertion with no FAIL
  # message: a failure here aborts the whole script under set -e with no
  # diagnostic, discovered while proving the group-kill fix green end-to-end).
  grep -q "unset WAYLAND_DISPLAY" "$steam"

  # The patched gamescope replaces the packaged binary but must still resolve every
  # library the RPM dependencies provide.
  if ldd /usr/bin/gamescope | grep -q "not found"; then
    echo "FAIL: the patched gamescope has unresolved libraries" >&2
    exit 1
  fi

  # Direct display (quasar#457). The GBM scanout code is in the binary AND was
  # compiled with HAVE_GBM=1: the hint naming the switch is logged only from
  # inside the #if HAVE_GBM block, so it is absent from a build where meson did
  # not find libgbm (the ConVar itself would still be there, doing nothing).
  if ! grep -aqF "gamescope_drm_gbm_scanout=1" /usr/bin/gamescope; then
    echo "FAIL: gamescope lacks the GBM scanout path (gamescope-gbm-scanout.patch not applied, or built without libgbm)" >&2
    exit 1
  fi
  if ! ldd /usr/bin/gamescope | grep -q "libgbm\.so"; then
    echo "FAIL: gamescope is not linked against libgbm; the GBM scanout switch would do nothing" >&2
    exit 1
  fi
  # ...and the environment can reach that ConVar (3.16.24 backport): without it
  # the launcher'"'"'s gamescope_drm_gbm_scanout=1 is silently ignored.
  if ! grep -aqF "Overriding from environment variable" /usr/bin/gamescope; then
    echo "FAIL: gamescope lacks gamescope-convar-env-override.patch; gamescope_<convar> variables would be ignored" >&2
    exit 1
  fi
  # seatd from an init hook, and only in direct mode (the behaviour is pinned by
  # verify-steam-launcher.sh); its socket path is fixed in seatd 0.9.x.
  for hook in /etc/quasar/init.d/24-steam-direct-device-groups.sh /etc/quasar/init.d/25-steam-direct-seatd.sh; do
    if [ ! -x "$hook" ]; then
      echo "FAIL: $hook missing or not executable" >&2
      exit 1
    fi
    grep -q "QUASAR_DIRECT_DISPLAY" "$hook"
  done
  seatd -h 2>&1 | grep -q -- "-u <user>"
  # Direct-mode sound: the helper that starts PipeWire, WirePlumber and the
  # Pulse shim inside Steam'"'"'s session bus (behaviour: verify-steam-launcher.sh).
  test -x /usr/local/libexec/quasar-steam/direct-session
  grep -q "pipewire-pulse" /usr/local/libexec/quasar-steam/direct-session
  grep -q "unset PULSE_SERVER PULSE_SINK PULSE_SOURCE PULSE_COOKIE" "$steam"
  grep -q "QUASAR_DIRECT_DISPLAY" "$steam"

  # ALSA-only clients route to the injected PulseAudio sink.
  test -f /etc/asound.conf
  grep -q "type pulse" /etc/asound.conf

  # 32-bit graphics userspace is present (NVIDIA driver libs are injected at runtime).
  test -e /usr/lib/libGL.so.1

  # 32-bit NVIDIA driver volume (issue #375): ldconfig must be told where to
  # look at /opt/quasar/nvidia-lib32, additive to the toolkit'"'"'s 64-bit injection into
  # the standard system paths — no driver libs are baked into the image.
  test -f /etc/ld.so.conf.d/90-quasar-nvidia-volume.conf
  grep -q "^/opt/quasar/nvidia-lib32$" /etc/ld.so.conf.d/90-quasar-nvidia-volume.conf
  grep -q "nvidia_32bit_volume" /usr/local/bin/quasar-gpu-init

  # The Quasar driver volume is the THIRD NVIDIA injection shape (alongside the
  # GOW /usr/nvidia volume and the container toolkit) and it needs its GBM
  # backend published into Mesa'"'"'s backend directory, or libgbm silently falls
  # back to Mesa, Mesa has no driver for nvidia-drm, Xwayland refuses glamor on
  # llvmpipe, and Steam'"'"'s CEF GPU process crash-loops -- the flickering Big
  # Picture logo that never reached a sign-in screen. The function must exist
  # AND be invoked: it shipped defined-but-never-called once, which validated as
  # a no-op with the bug fully intact.
  grep -q "nvidia_quasar_volume()" /usr/local/bin/quasar-gpu-init
  grep -qE "^nvidia_quasar_volume$" /usr/local/bin/quasar-gpu-init

  # D-Bus system bus + NetworkManager hook (quasar-images#4), inherited from
  # quasar-steam-runtime. This image turns it off by default (quasar#741, see the
  # ENV check below); the hook stays so QUASAR_STEAM_SYSTEM_SERVICES=1 can bring
  # NM back, and must stay safe when it does.
  hook=/etc/quasar/init.d/20-steam-system-services.sh
  test -x "$hook"
  grep -q "dbus-daemon --system" "$hook"
  grep -q "NetworkManager" "$hook"
  # The host system bus must never be mounted in -- the bus is created here.
  if grep -q "/var/run/dbus\|--mount.*system_bus_socket" "$hook"; then
    echo "FAIL: $hook references a host D-Bus socket; the bus must be created in-container" >&2
    exit 1
  fi
  # NM must stay a read-only observer: no auto-created DHCP profile on a docker
  # bridge network (no DHCP server there; an activation attempt can flush the
  # address docker assigned).
  test -f /etc/NetworkManager/conf.d/00-quasar.conf
  grep -q "^no-auto-default=\*" /etc/NetworkManager/conf.d/00-quasar.conf
# Connectivity check must be configured or NM reports "limited" on the bridge
# device and every NM-gated app (Plasma applet, Discover, Steam) plays offline.
grep -q "^uri=http://nmcheck.gnome.org/check_network_status.txt" /etc/NetworkManager/conf.d/00-quasar.conf
'

# Steam runs without the system bus and NetworkManager (quasar#741): NM in a
# container never marks the interface as the default route, and Steam's login
# then waits out a 10 s / 20 s network timeout on every start.
docker image inspect "$STEAM_IMAGE" --format '{{json .Config.Env}}' \
  | jq -e 'index("QUASAR_STEAM_SYSTEM_SERVICES=0") != null' >/dev/null \
  || { echo "FAIL: $STEAM_IMAGE must default QUASAR_STEAM_SYSTEM_SERVICES=0 (quasar#741)" >&2; exit 1; }

labels="$(docker image inspect "$STEAM_IMAGE" --format '{{json .Config.Labels}}')"
jq -e '.["org.quasar.image.contract"] == "1" and .["org.quasar.image.acceleration"] == "required"' <<<"$labels" >/dev/null

# Base ENTRYPOINT must not run tini with -g: with -g, tini forwards signals
# via a group-kill that is EPERM-fatal against the unprivileged (no CAP_KILL)
# reshaped process group -- the reconstructed 6551fe8 regression. Graceful
# shutdown is the launcher's job now (on_term() above), not tini's group-kill.
base_dockerfile="$root/images/quasar-base/Dockerfile"
assert_file "$base_dockerfile" "the base Dockerfile is what defines the ENTRYPOINT under test"
# refute_grep, not "!"-inverted grep: the inverted form is inert under errexit
# and would silently pass if -g were reintroduced.
refute_grep '^ENTRYPOINT \["/usr/bin/tini", "-g"' "$base_dockerfile" \
  "tini -g forwards signals by group-kill, which is EPERM-fatal without CAP_KILL"
assert_grep '^ENTRYPOINT \["/usr/bin/tini", "--", "/usr/local/bin/quasar-entrypoint"\]' "$base_dockerfile" \
  "the base entrypoint must be tini exec-ing quasar-entrypoint directly"

echo "quasar-steam structural checks passed"
