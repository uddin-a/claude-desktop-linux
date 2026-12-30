#!/usr/bin/env bash
# Full test in throwaway podman containers, all at the same time: installs the
# previous release, upgrades it like a user would, changes versions, uninstalls.
# Downloads about 200 MB per container and takes several minutes.
#
#   tests/containers.sh                 every method
#   tests/containers.sh dnf launch      only these
#
# Methods: dnf zypper pacman generic apt, and launch (starts the app on Fedora).
# shellcheck disable=SC2016,SC2086,SC2329  # checks are strings that run through eval
set -uo pipefail
PROG=claude-desktop-linux
FEDORA=registry.fedoraproject.org/fedora:44

# ---- inside the container ----------------------------------------------------

failed=0
check() { if eval "$2"; then echo "PASS $1 (${SECONDS}s)"; else echo "FAIL $1 (${SECONDS}s)"; failed=1; fi; }
version() {
  case "$method" in
    dnf|zypper) rpm -q --qf '%{VERSION}' claude-desktop ;;
    pacman) pacman -Q claude-desktop | sed 's/.* //; s/-[0-9]*$//' ;;
    apt) dpkg-query -W -f='${Version}' claude-desktop ;;
    generic) cat /var/lib/$PROG/generic-version ;;
  esac
}
system_upgrade() {
  case "$method" in
    dnf) dnf -y upgrade claude-desktop ;;
    zypper) zypper -n update claude-desktop ;;
    pacman) pacman -Syu --noconfirm ;;
    apt) apt-get update; apt-get -y upgrade ;;
    generic) ;;
  esac >/tmp/upgrade.log 2>&1
}
run_sync() { systemctl start $PROG.service 2>/dev/null; }

lifecycle() {
  local new=$1 old=$2 app=/usr/lib/claude-desktop tool=/project/$PROG args=() left
  if [ "$method" = generic ]; then app=/opt/claude-desktop; args=(--method generic); fi

  if [ "$method" = generic ]; then
    # shellcheck disable=SC2034
    out=$($tool install "${args[@]}" -y "/cache/$old.deb" 2>&1)
    check "refuses to install while libraries are missing" '[[ $out == *libgtk-3.so.0* ]] && [ ! -e /opt/claude-desktop ]'
    dnf -y -q install gtk3 nss alsa-lib cups-libs mesa-libgbm libseccomp libcap-ng pipewire-libs at-spi2-atk libnotify libsecret libXtst >/dev/null 2>&1
  fi
  $tool install "${args[@]}" -y "/cache/$old.deb" >/tmp/install.log 2>&1 || tail -n 20 /tmp/install.log
  check "install from a file" "[ \"\$(version)\" = $old ]"

  if [ "$method" != apt ]; then
    check "update timer is on" "systemctl is-active -q $PROG.timer"
    if [ "$method" != generic ]; then
      printf '#!/bin/sh\nexit 7\n' | tee /usr/local/bin/createrepo_c >/usr/local/bin/repo-add
      chmod +x /usr/local/bin/{createrepo_c,repo-add}
      check "a failed update is reported" "! run_sync"
      rm /usr/local/bin/{createrepo_c,repo-add}
    fi
    check "the next check recovers" run_sync
  fi
  system_upgrade
  check "system upgrade installs the new release" "[ \"\$(version)\" = $new ]"
  check "sandbox helper is setuid root" "[ \"\$(stat -c '%a %u %g' $app/chrome-sandbox)\" = '4755 0 0' ]"
  case "$method" in
    dnf|zypper) check "package verifies" "rpm -V claude-desktop" ;;
    pacman)     check "package verifies" "pacman -Qkk claude-desktop >/dev/null 2>&1" ;;
  esac
  case "$method" in
    zypper) zypper -q -n install --no-recommends virtiofsd qemu-ovmf-x86_64 qemu-x86 >/dev/null 2>&1 ;;
    pacman) pacman -S --noconfirm virtiofsd edk2-ovmf qemu-system-x86 >/dev/null 2>&1 ;;
    dnf)    dnf -y -q install virtiofsd edk2-ovmf qemu-system-x86-core >/dev/null 2>&1 ;;
  esac
  $tool doctor "${args[@]}" >/tmp/doctor.log; check "doctor finds no problems" "[ $? = 0 ]"
  case "$method" in dnf|zypper|pacman)
    check "Cowork's tools are where the app looks" "grep -q 'ok.*QEMU, firmware and virtiofsd' /tmp/doctor.log" ;;
  esac
  [ "$failed" = 0 ] || cat /tmp/doctor.log

  $tool install "${args[@]}" -y "$old" >/tmp/pin.log 2>&1 || tail -n 20 /tmp/pin.log
  check "go back to a chosen version" "[ \"\$(version)\" = $old ]"
  if [ "$method" != apt ]; then check "the timer accepts that" run_sync; fi
  system_upgrade
  check "system upgrade keeps the chosen version" "[ \"\$(version)\" = $old ]"
  $tool update "${args[@]}" -y >/tmp/update.log 2>&1 || tail -n 20 /tmp/update.log
  check "'update' follows new releases again" "[ \"\$(version)\" = $new ]"

  $tool uninstall "${args[@]}" -y >/tmp/remove.log 2>&1; check "uninstall" "[ $? = 0 ]"
  left=$(ls -d $app /var/lib/$PROG /usr/local/bin/claude-desktop* /usr/bin/claude-desktop /etc/systemd/system/claude* \
    /etc/yum.repos.d/claude* /etc/zypp/repos.d/claude* /usr/share/applications/com.anthropic* \
    /usr/local/share/applications/com.anthropic* 2>/dev/null; grep claude /etc/pacman.conf 2>/dev/null)
  check "nothing is left behind${left:+: $left}" "[ -z '$left' ]"
}

launch() {
  /project/$PROG install -y "/cache/$1.deb" >/tmp/install.log 2>&1 || tail /tmp/install.log
  dnf -y -q install xorg-x11-server-Xvfb dbus-daemon procps-ng xdotool >/dev/null 2>&1
  useradd -m tester
  # Harmless, and easy to recognise in the process list.
  install -D -o tester -g tester <(echo '--force-device-scale-factor=1.25') /home/tester/.config/claude-desktop-flags.conf
  chown tester: /home/tester/.config
  cat >/tmp/launch.sh <<'IN'
export DISPLAY=:9 HOME=/home/tester XDG_RUNTIME_DIR=/tmp/run; mkdir -m 700 /tmp/run
Xvfb :9 -screen 0 1280x800x24 >/dev/null 2>&1 & sleep 2
claude-desktop >/tmp/app.log 2>&1 &
for _ in $(seq 40); do xdotool search --name '^Claude$' >/dev/null 2>&1 && break; sleep 1; done
sleep 8; xdotool search --name '^Claude$' >/tmp/window; pgrep -af '/usr/lib/claude-desktop/claude-desktop' >/tmp/processes
IN
  runuser -u tester -- dbus-run-session bash /tmp/launch.sh >/dev/null 2>&1
  check "a Claude window is open" "[ -s /tmp/window ]"
  check "its page is running" "grep -q -- --type=renderer /tmp/processes"
  check "launch options are used" "grep -q -- 'claude-desktop --force-device-scale-factor=1.25' /tmp/processes"
  check "Chromium's sandbox is on" "! grep -q -- '--no-sandbox' /tmp/processes"
}

if [ "${1:-}" = --inside ]; then
  method=$2
  if [ "$method" = launch ]; then launch "$3"; else lifecycle "$3" "$4"; fi
  exit "$failed"
fi

# ---- on the host -------------------------------------------------------------

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
command -v podman >/dev/null || { echo "podman is needed"; exit 1; }
cache=${XDG_CACHE_HOME:-$HOME/.cache}/$PROG-tests; logs=$(mktemp -d); mkdir -p "$cache"
trap 'rm -rf "$logs"' EXIT
mapfile -t versions < <("./$PROG" versions --method generic | sed 's/ .*//' | head -n2)
[ ${#versions[@]} -eq 2 ] || { echo "cannot get the list of releases"; exit 1; }
arch=$(case "$(uname -m)" in x86_64) echo amd64 ;; *) echo arm64 ;; esac)
for v in "${versions[@]}"; do   # the script under test verifies these files
  if [ ! -f "$cache/$v.deb" ]; then
    curl -fsS -o "$cache/$v.part" "https://downloads.claude.ai/claude-desktop/apt/stable/pool/main/c/claude-desktop/claude-desktop_${v}_$arch.deb" &&
      mv "$cache/$v.part" "$cache/$v.deb"
  fi &
done; wait
find "$cache" -name '*.deb' ! -name "${versions[0]}.deb" ! -name "${versions[1]}.deb" -delete

options=(--rm --cpus 4 --security-opt "label=disable" -v "$PWD:/project:ro" -v "$cache:/cache:ro")
inside=(bash /project/tests/containers.sh --inside)
with_systemd() { # METHOD IMAGE SETUP
  local name=cdl-test-$1-$$
  podman run -d --name "$name" --systemd=always "${options[@]}" "$2" bash -c "$3; exec /usr/lib/systemd/systemd" >/dev/null || return 1
  for _ in $(seq 180); do
    podman container exists "$name" || { echo "FAIL the container stopped"; return 1; }
    podman exec "$name" systemctl is-system-running 2>/dev/null | grep -qE 'running|degraded' && break
    sleep 1
  done
  timeout 900 podman exec "$name" "${inside[@]}" "$1" "${versions[@]}"; local result=$?
  podman stop -t 1 "$name" >/dev/null
  return $result
}
run() {
  case "$1" in
    dnf)     with_systemd dnf $FEDORA 'dnf -y -q install systemd; echo install_weak_deps=False >>/etc/dnf/dnf.conf' ;;
    generic) with_systemd generic $FEDORA 'dnf -y -q install systemd shared-mime-info' ;;
    zypper)  with_systemd zypper registry.opensuse.org/opensuse/tumbleweed:latest 'zypper -q -n install --no-recommends systemd; echo solver.onlyRequires=true >>/etc/zypp/zypp.conf' ;;
    # The image leaves out documentation, which would make 'package verifies' fail.
    pacman)  with_systemd pacman docker.io/library/archlinux:latest 'sed -i "/^NoExtract/d" /etc/pacman.conf; pacman -Sy --noconfirm >/dev/null 2>&1' ;;
    apt)     timeout 900 podman run "${options[@]}" docker.io/library/debian:12 bash -c 'echo "APT::Install-Recommends \"false\";" >/etc/apt/apt.conf.d/99test; exec "$@"' _ "${inside[@]}" apt "${versions[@]}" ;;
    launch)  timeout 600 podman run --shm-size 1g --security-opt seccomp=unconfined "${options[@]}" $FEDORA "${inside[@]}" launch "${versions[@]}" ;;
    *) echo "FAIL unknown method $1"; return 1 ;;
  esac
}

[ $# -gt 0 ] || set -- dnf zypper pacman generic apt launch
declare -A pids; result=0
for m in "$@"; do run "$m" >"$logs/$m" 2>&1 & pids[$m]=$!; done
for m in "$@"; do
  if wait "${pids[$m]}"; then status=passed; else status=FAILED result=1; fi
  echo "== $m: $status"
  if [ $status = passed ]; then grep '^PASS' "$logs/$m" | sed 's/^PASS/  ok  /'; else cat "$logs/$m"; fi
done
exit $result
