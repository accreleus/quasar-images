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
BASE_IMAGE="${QUASAR_BASE_IMAGE_UNDER_TEST:-quasar-base:$TAG}"

assert_grep '^FROM registry\.fedoraproject\.org/fedora@sha256:' images/quasar-base/Dockerfile \
  "the base of the whole family must be digest-pinned, not a floating tag"
# No compiler or build toolchain in the RUNTIME base -- anything that needs one
# builds in a discarded stage (see quasar-steam-runtime's bwrap build).
#
# Two defects, both only visible once the check could fail at all. It was
# `! grep -Eq ...`, and bash does not apply errexit to a `!`-inverted command, so
# it could NEVER fail the script: a toolchain landing in the base would have
# sailed straight through the assertion written to stop it. And its pattern was
# unanchored against the whole file including comments, so the first thing it did
# once made live was match the word "makes" in a prose comment about tini. An
# assertion that is both inert and wrong is worse than none; it reads as cover.
refute_grep_text '(^|[^[:alnum:]_-])(gcc|gcc-c\+\+|make|cmake|clang|rustc|cargo|golang)([^[:alnum:]_.-]|$)' \
  'images/quasar-base/Dockerfile (instructions)' \
  "$(qv_dockerfile_instructions images/quasar-base/Dockerfile)" \
  "no compiler or build toolchain belongs in the runtime base; build it in a discarded stage"
qv_ensure_built quasar-base "$@"
labels="$(docker image inspect "$BASE_IMAGE" --format '{{json .Config.Labels}}')"
jq -e '.["org.quasar.image.contract"] == "1" and .["org.quasar.image.acceleration"] == "optional"' <<<"$labels" >/dev/null
# LC_ALL and LANGUAGE outrank LANG and every LC_*: the language and region format Quasar passes
# at launch (quasar#848) only take effect while the image sets neither.
lc_fail() { echo "FAIL: $*" >&2; exit 1; }
jq -e '[.[] | select(startswith("LC_ALL=") or startswith("LANGUAGE="))] == []' \
  <<<"$(docker image inspect "$BASE_IMAGE" --format '{{json .Config.Env}}')" >/dev/null \
  || lc_fail "$BASE_IMAGE sets LC_ALL or LANGUAGE; it overrides the launch's LANG and LC_*"
# The image's own default stays: a launch that passes no language runs in en_US.UTF-8.
jq -e 'index("LANG=en_US.UTF-8") != null' \
  <<<"$(docker image inspect "$BASE_IMAGE" --format '{{json .Config.Env}}')" >/dev/null \
  || lc_fail "$BASE_IMAGE does not default LANG to en_US.UTF-8"
# The next checks start the container the way quasar-entrypoint starts an app: a non-login bash.
# A login one would run Fedora's /etc/profile.d/lang.sh, which drops LC_ALL when it equals LANG and
# rewrites LANG after any locale warning, and so hides exactly what is tested here. They assert the
# RESOLVED value (`locale -k`, plus glibc's own "Cannot set ..." warning), not an echo of the variable.
resolved() {
  docker run --rm --entrypoint /bin/bash -e "$1" "$BASE_IMAGE" -c 'locale -k LC_TIME 2>&1 | grep -E "^d_fmt=|Cannot set"'
}
got="$(resolved LC_TIME=en_GB.UTF-8)"
[[ "$got" == 'd_fmt="%d/%m/%y"' ]] || lc_fail "LC_TIME=en_GB.UTF-8 passed at launch resolves to: $got"
# Two languages sampled (one Latin, one not); the other eleven are checked by `locale -a` below.
# Each must resolve to its own data, so its d_fmt differs from en_US's; the exact string is glibc's
# to change between releases and is not pinned (en_GB above is, as a fixed point).
ref="$(resolved LC_TIME=en_US.UTF-8)"
for loc in de_DE.UTF-8 ja_JP.UTF-8; do
  got="$(resolved "LANG=$loc")"
  [[ "$got" == d_fmt=* && "$got" != *$'\n'* && "$got" != "$ref" ]] \
    || lc_fail "LANG=$loc passed at launch resolves to: $got (en_US gives: $ref)"
done
# Every language the quasar settings offer has a real locale, and nothing else is installed. The
# list is LANGUAGES and REGION_FORMATS in the quasar repo's web/src/lib/region/options.ts.
have="$(docker run --rm --entrypoint /bin/bash "$BASE_IMAGE" -c 'locale -a')"
for loc in en_GB en_US en_AU de_DE fr_FR es_ES it_IT nl_NL pl_PL pt_BR sv_SE ru_RU ja_JP ko_KR zh_CN; do
  grep -qx "$loc.utf8" <<<"$have" || lc_fail "locale $loc.utf8 is not installed in $BASE_IMAGE"
done
packs="$(docker run --rm --entrypoint /bin/bash "$BASE_IMAGE" -c "rpm -qa --qf '%{NAME}\n' 'glibc-langpack-*' | sort")"
want="$(printf 'glibc-langpack-%s\n' de en es fr it ja ko nl pl pt ru sv zh)"
[[ "$packs" == "$want" ]] || lc_fail "langpacks differ from the offered languages: $(diff <(echo "$want") <(echo "$packs") | tr '\n' ' ')"
# A UI in Japanese, Korean or Chinese needs a CJK font or every glyph is a box (quasar#848). The base
# has no fontconfig (fc-list), so check the package and its file here; verify-steam.sh asks fc-list.
docker run --rm --entrypoint /bin/bash "$BASE_IMAGE" -c 'rpm -q google-noto-sans-cjk-vf-fonts >/dev/null && [ -s /usr/share/fonts/google-noto-sans-cjk-vf-fonts/NotoSansCJK-VF.ttc ]' \
  || lc_fail "$BASE_IMAGE has no CJK font (google-noto-sans-cjk-vf-fonts); Japanese, Korean and Chinese UIs would draw boxes"
qv_pass "LC_ALL and LANGUAGE are unset; a launch's LANG and LC_TIME resolve; the offered languages' locales are installed and no others"
docker run --rm --entrypoint /bin/bash "$BASE_IMAGE" -lc "$QV_GUARD"'
  getent passwd quasar | grep -q "^quasar:x:1000:1000:"
  getent group quasar | grep -q "^quasar:x:1000:"
'

result="$(docker run --rm -e PUID=1234 -e PGID=2345 -e HOME=/home/tester -e UMASK=027 "$BASE_IMAGE" /bin/sh -c 'id -u; id -g; printf "%s %s %s\\n" "$HOME" "$XDG_CONFIG_HOME" "$XDG_RUNTIME_DIR"; stat -c %a "$HOME"')"
[[ "$result" == $'1234\n2345\n/home/tester /home/tester/.config /tmp/quasar-runtime-1234\n750' ]]

# The folders the entrypoint prepares (quasar-entrypoint, own_dir). The home is the
# user's to arrange, so any level of any of them may be a symlink: what it points
# at keeps its owner, mode and content, and the command still runs as the user.
docker run --rm --entrypoint /bin/bash "$BASE_IMAGE" -c "$QV_GUARD"'
  set -euo pipefail
  h=/home/quasar sys=/opt/qv-system
  fail() { echo "FAIL: home folders: $*" >&2; cat /tmp/qv-err >&2; exit 1; }
  fresh() {
    rm -rf "$h" "$sys" /tmp/qv-* /tmp/quasar-runtime-1000
    install -d -o 1000 -g 1000 -m 0750 "$h"
    install -d -m 0755 "$sys"
  }
  start() {  # <case> [VAR=value...]: the real entrypoint, and the command ran as the user
    local name="$1" got; shift
    got="$(env "$@" /usr/local/bin/quasar-entrypoint /bin/sh -c "id -u" 2>/tmp/qv-err </dev/null)" \
      || fail "$name: the entrypoint did not reach the command"
    [[ "$got" == 1000 ]] || fail "$name: the command ran as $got"
  }
  sys_unchanged() {
    [[ "$(stat -c "%u:%g %a" "$sys")" == "0:0 755" && -z "$(ls -A "$sys")" ]] \
      || fail "$1: the linked directory is now $(stat -c "%u:%g %a" "$sys"), holding: $(ls -A "$sys")"
  }
  is() {  # <case> <path> <uid:gid mode>
    [[ "$(stat -c "%u:%g %a" "$2")" == "$3" ]] || fail "$1: $2 is $(stat -c "%u:%g %a" "$2"), want $3"
  }

  # A symlink to a system directory on each level.
  while read -r link vars; do
    fresh
    setpriv --reuid=1000 --regid=1000 --clear-groups mkdir -p "$(dirname "$link")"
    ln -s "$sys" "$link"
    start "$link $vars" $vars
    sys_unchanged "$link $vars"
  done <<EOF
$h/.config
$h/.cache
$h/.local
$h/.local/share
$h/deep XDG_CONFIG_HOME=$h/deep/a/b
$h/deep/a XDG_CONFIG_HOME=$h/deep/a/b
$h/deep/a/b XDG_CONFIG_HOME=$h/deep/a/b
$h/run XDG_RUNTIME_DIR=$h/run/rt
$h/run/rt XDG_RUNTIME_DIR=$h/run/rt
/tmp/quasar-runtime-1000
/tmp/qv-run XDG_RUNTIME_DIR=/tmp/qv-run/rt
/tmp/qv-run/rt XDG_RUNTIME_DIR=/tmp/qv-run/rt
EOF

  # A new home. Root hooks and quasar-gpu-init (a stand-in: the base has none) see
  # neither the home nor the folders in it.
  fresh
  for f in /etc/quasar/init.d/99-qv-env.sh /usr/local/bin/quasar-gpu-init; do
    printf "#!/bin/bash\nenv | grep -E \"^(HOME|XDG_)\" > /tmp/qv-env-\${0##*/}\n" > "$f"
    chmod 0755 "$f"
  done
  start fresh
  is fresh "$h/.local" "1000:1000 750"
  for f in 99-qv-env.sh quasar-gpu-init; do
    [[ "$(cat "/tmp/qv-env-$f")" == HOME=/root ]] || fail "$f ran as root with: $(cat "/tmp/qv-env-$f")"
  done
  rm /etc/quasar/init.d/99-qv-env.sh /usr/local/bin/quasar-gpu-init

  # A home left by another PUID.
  fresh
  mkdir -p "$h/.config" "$h/.local/share"
  chmod 0750 "$h/.config" "$h/.local"
  chown -R 1234:1234 "$h"
  start other-uid
  for d in "$h" "$h/.config" "$h/.local" "$h/.local/share"; do
    is other-uid "$d" "1000:1000 750"
  done

  # Root-owned levels in the home go to the user.
  fresh
  mkdir -p "$h/.local/share"
  start root-owned
  is root-owned "$h/.local" "1000:1000 755"
  is root-owned "$h/.local/share" "1000:1000 750"
  is root-owned "$h/.config" "1000:1000 750"
  is root-owned /tmp/quasar-runtime-1000 "1000:1000 700"

  # A symlink of the user to their own folder keeps working.
  fresh
  setpriv --reuid=1000 --regid=1000 --clear-groups mkdir "$h/big"
  ln -s "$h/big" "$h/.local"
  start own-link
  [[ -L "$h/.local" ]] || fail "own-link: ~/.local is no longer the symlink"
  is own-link "$h/big/share" "1000:1000 750"

  # Outside the home the folder itself goes to the user, and below a directory that a
  # group can write also the levels made for it; a level that was there keeps its
  # owner.
  fresh
  install -d -m 0755 /srv/qv-plain /run/qv-rt
  install -d -m 0775 /srv/qv-group
  install -d -m 0755 /srv/qv-group/old
  start outside XDG_CONFIG_HOME=/srv/qv-plain/cfg XDG_DATA_HOME=/srv/qv-group/a/data \
    XDG_CACHE_HOME=/srv/qv-group/old/cache XDG_RUNTIME_DIR=/run/qv-rt
  is outside /srv/qv-plain "0:0 755"
  is outside /srv/qv-plain/cfg "1000:1000 750"
  is outside /srv/qv-group/a "1000:1000 750"
  is outside /srv/qv-group/a/data "1000:1000 750"
  is outside /srv/qv-group/old "0:0 755"
  is outside /srv/qv-group/old/cache "1000:1000 750"
  is outside /run/qv-rt "1000:1000 700"

  # A relative path is refused.
  for v in HOME XDG_CONFIG_HOME XDG_RUNTIME_DIR; do
    if env "$v=some/dir" /usr/local/bin/quasar-entrypoint true 2>/tmp/qv-err </dev/null; then
      fail "$v=some/dir was accepted"
    fi
    grep -q "must be absolute paths" /tmp/qv-err || fail "$v=some/dir: no message"
  done
'
assert_grep '"\$\(/usr/bin/pwd -P; echo \.\)" ==' overlay/usr/local/bin/quasar-entrypoint \
  "each level must be compared with the kernel's current directory; the builtin pwd repeats the shell's own idea of the path"
qv_pass "the entrypoint prepares the home folders as the user's own, whatever is a symlink there"

# Input-device perms hook: gamepad nodes (udev ID_INPUT_JOYSTICK=1) open to
# 0666; keyboard/mouse/pointer and record-less nodes stay untouched so the
# in-container app can never open (and EVIOCGRAB-starve) the compositor-owned
# virtual keyboard/mouse.
docker run --rm --entrypoint /bin/bash "$BASE_IMAGE" -lc "$QV_GUARD"'
  set -euo pipefail
  mkdir -p /dev/input /run/udev/data
  mknod /dev/input/event5 c 13 69 && chmod 0600 /dev/input/event5
  mknod /dev/input/event6 c 13 70 && chmod 0600 /dev/input/event6
  mknod /dev/input/event7 c 13 71 && chmod 0600 /dev/input/event7
  mknod /dev/input/event8 c 13 72 && chmod 0600 /dev/input/event8
  mknod /dev/input/event9 c 13 73 && chmod 0600 /dev/input/event9
  printf "E:ID_INPUT=1\nE:ID_INPUT_JOYSTICK=1\n" > /run/udev/data/c13:69
  printf "E:ID_INPUT=1\nE:ID_INPUT_MOUSE=1\n" > /run/udev/data/c13:70
  printf "E:ID_INPUT=1\nE:ID_INPUT_KEYBOARD=1\n" > /run/udev/data/c13:71
  printf "E:ID_INPUT=1\nE:ID_INPUT_JOYSTICK=1\nE:ID_INPUT_KEYBOARD=1\n" > /run/udev/data/c13:73
  /etc/quasar/init.d/15-input-device-perms.sh
  [[ "$(stat -c %a /dev/input/event5)" == 666 ]] # gamepad opened
  [[ "$(stat -c %a /dev/input/event6)" == 600 ]] # mouse untouched
  [[ "$(stat -c %a /dev/input/event7)" == 600 ]] # keyboard untouched
  [[ "$(stat -c %a /dev/input/event8)" == 600 ]] # no udev record: untouched
  [[ "$(stat -c %a /dev/input/event9)" == 600 ]] # joystick+keyboard combo: untouched
'

# DRI device-group hook: the app user must END UP a member of each /dev/dri
# node's owning group, because the uid/gid drop uses `setpriv --init-groups`,
# which rebuilds the supplementary set from /etc/group and therefore discards
# the gids Docker granted via `--group-add`. Without membership the app runs as
# uid 1000 with no access to renderD*, Vulkan falls back to llvmpipe, and
# gamescope aborts on the missing VK_EXT_physical_device_drm.
#
# gid 0 is the deliberate exception: a 0660 root:root node is a misconfigured
# host and must stay broken rather than be papered over by handing the app user
# root-group membership.
docker run --rm --entrypoint /bin/bash "$BASE_IMAGE" -lc "$QV_GUARD"'
  set -euo pipefail
  mkdir -p /dev/dri
  mknod /dev/dri/renderD128 c 226 128 && chown 0:991 /dev/dri/renderD128 && chmod 0660 /dev/dri/renderD128
  mknod /dev/dri/card0      c 226 0   && chown 0:0   /dev/dri/card0      && chmod 0660 /dev/dri/card0
  mknod /dev/dri/renderD129 c 226 129 && chown 0:995 /dev/dri/renderD129 && chmod 0666 /dev/dri/renderD129
  /etc/quasar/init.d/10-dri-device-groups.sh
  groups="$(id -nG quasar)"
  grep -qw quasar-dri-991 <<<"$groups"          # 0660 root:<gid 991> -> granted
  if grep -qw root <<<"$groups"; then           # gid 0 -> NEVER granted
    echo "FAIL: the app user was granted root-group membership" >&2; exit 1
  fi
  if getent group 995 >/dev/null; then          # world-rw -> nothing to grant
    echo "FAIL: a group was created for a world-rw node" >&2; exit 1
  fi
  rm -rf /dev/dri                               # no /dev/dri at all -> no-op
  /etc/quasar/init.d/10-dri-device-groups.sh
'
# Direct display (quasar#453): /dev/input is the HOST's directory, bind-mounted,
# so no base hook may change a node's permissions there. Group membership, if an
# image needs it, is that image's own direct-mode hook.
docker run --rm --entrypoint /bin/bash "$BASE_IMAGE" -lc "$QV_GUARD"'
  set -euo pipefail
  mkdir -p /dev/input /run/udev/data
  mknod -m 0660 /dev/input/event21 c 13 85 && chgrp 4242 /dev/input/event21
  printf "E:ID_INPUT=1\nE:ID_INPUT_JOYSTICK=1\n" > /run/udev/data/c13:85
  QUASAR_DIRECT_DISPLAY=1 /etc/quasar/init.d/15-input-device-perms.sh
  [[ "$(stat -c %a /dev/input/event21)" == 660 ]] # host joystick node: untouched
  QUASAR_DIRECT_DISPLAY=true /etc/quasar/init.d/15-input-device-perms.sh
  [[ "$(stat -c %a /dev/input/event21)" == 666 ]] # not exactly 1: the gamepad rule as before
'

# Direct display (quasar#453): the node agent does not hand in the host's udev
# control socket (container root could steer the host's udevd through it), so the
# base makes an empty placeholder: libudev only checks that the path exists before
# it listens for hotplug. Never in a nested session, never over an existing path.
docker run --rm --entrypoint /bin/bash "$BASE_IMAGE" -lc "$QV_GUARD"'
  set -euo pipefail
  rm -f /run/udev/control
  /etc/quasar/init.d/14-direct-udev-control.sh
  [[ ! -e /run/udev/control ]]                  # nested: nothing made
  QUASAR_DIRECT_DISPLAY=1 /etc/quasar/init.d/14-direct-udev-control.sh
  [[ -f /run/udev/control && ! -s /run/udev/control ]]
  [[ "$(stat -c %u%a /run/udev/control)" == 0444 ]]
  echo keep > /run/udev/control
  QUASAR_DIRECT_DISPLAY=1 /etc/quasar/init.d/14-direct-udev-control.sh
  [[ "$(cat /run/udev/control)" == keep ]]       # an existing path is left alone
'

# Engine groups (quasar #428): the node-agent names in QUASAR_APP_ENGINE_GROUPS
# the gids the app user must hold that no --group-add can deliver past the
# --init-groups drop (gid 0 on rootless Docker). Checked through the real
# entrypoint, post-drop: named -> held; unset or malformed -> not held.
engine_groups() {
  docker run --rm "$@" "$BASE_IMAGE" /bin/sh -c 'id -G'
}
held="$(engine_groups -e QUASAR_APP_ENGINE_GROUPS=0,4242)"
grep -qw 0 <<<"$held" || { echo "FAIL: named gid 0 not held after the drop: $held" >&2; exit 1; }
grep -qw 4242 <<<"$held" || { echo "FAIL: named gid 4242 not held after the drop: $held" >&2; exit 1; }
held="$(engine_groups)"
if grep -qw 0 <<<"$held"; then
  echo "FAIL: the app user holds gid 0 with QUASAR_APP_ENGINE_GROUPS unset: $held" >&2; exit 1
fi
for value in "" "0,x" "0;id" " 0" "-1,0" "0,"; do
  held="$(engine_groups -e "QUASAR_APP_ENGINE_GROUPS=$value")"
  if grep -qw 0 <<<"$held"; then
    echo "FAIL: the app user holds gid 0 from a malformed QUASAR_APP_ENGINE_GROUPS='$value': $held" >&2; exit 1
  fi
done

# The GPU contract check must observe what the APPLICATION observes. Run as
# root it holds CAP_DAC_OVERRIDE and opens a 0660 DRM node whatever its group
# is, so it reported `"result":"pass"` on hosts where the app user then got
# llvmpipe -- a check that reads as cover.
assert_grep 'setpriv .*--init-groups -- /usr/local/bin/quasar-gpu-probe' \
  overlay/usr/local/bin/quasar-entrypoint \
  "the GPU probe must run post-drop as the app user, not as root: as root it cannot fail the way a session fails"

echo "quasar-base lifecycle checks passed"
