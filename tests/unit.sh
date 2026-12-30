#!/usr/bin/env bash
# Fast tests: no root, no network, nothing installed. They run the real script
# against a small fake repository signed with a throwaway key.
# Needs: gpg, gpgv, xz, zstd. The rpm tests are skipped without rpmbuild.
#
#   tests/unit.sh            offline tests
#   tests/unit.sh --online   also compare the embedded key with Anthropic's
# shellcheck disable=SC2016,SC2001  # code in single quotes runs later, on purpose
set -uo pipefail
export LC_ALL=C
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
SCRIPT=${SCRIPT:-$PWD/claude-desktop-linux}
TMP=$(mktemp -d); trap 'gpgconf --homedir "$TMP/gpg" --kill all 2>/dev/null; rm -rf "$TMP"' EXIT
passed=0 failed=0

pass() { passed=$((passed + 1)); echo "  ok    $1"; }
fail() { failed=$((failed + 1)); echo "  FAIL  $1"; [ -z "${2:-}" ] || sed 's/^/          /' <<<"$2"; }
# is NAME EXPECTED ACTUAL
is() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected: $2"$'\n'"actual:   $3"; fi; }
# accepts NAME CODE / rejects NAME MESSAGE CODE - CODE runs with the script sourced
sandbox() { bash -c "source '$TMP/lib.sh'; source '$TMP/mocks.sh'; $1" 2>&1; }
accepts() { local out; if out=$(sandbox "$2"); then pass "$1"; else fail "$1" "$out"; fi; }
rejects() {
  local out
  if out=$(sandbox "$3"); then fail "$1" "it was accepted"
  elif [[ $out == *"$2"* ]]; then pass "$1"
  else fail "$1" "wrong error: $out"; fi
}

# --- fixtures ----------------------------------------------------------------

ar_member() { printf '%-16s%-12s%-6s%-6s%-8s%-10s`\n' "$1" 0 0 0 100644 "$(stat -c %s "$2")"; cat "$2"; [ $(($(stat -c %s "$2") % 2)) = 0 ] || echo; }

# make_deb OUT VERSION ARCH COMPRESSOR EXT
make_deb() {
  local d=$TMP/deb app
  rm -rf "$d"; app=$d/data/usr/lib/claude-desktop; mkdir -p "$d/control" "$app/resources/linux-mime" \
    "$app/resources/gnome-search-provider" "$d/data/usr/bin" "$d/data/usr/share/applications" "$d/data/usr/share/lintian"
  printf 'Package: claude-desktop\nVersion: %s\nArchitecture: %s\n' "$2" "$3" >"$d/control/control"
  printf '#!/bin/sh\n' >"$app/claude-desktop"; cp "$app/claude-desktop" "$app/chrome-sandbox"; chmod 755 "$app/claude-desktop" "$app/chrome-sandbox"
  echo '<mime-info/>' >"$app/resources/linux-mime/com.anthropic.Claude.xml"
  echo x >"$app/resources/gnome-search-provider/a.ini"; echo x >"$app/resources/gnome-search-provider/a.service"
  ln -s ../lib/claude-desktop/claude-desktop "$d/data/usr/bin/claude-desktop"
  printf '[Desktop Entry]\nExec=claude-desktop %%U\n[Desktop Action a]\nExec=claude-desktop "claude://x"\n' >"$d/data/usr/share/applications/c.desktop"
  [ -z "${EXTRA:-}" ] || { mkdir -p "$(dirname "$d/data/$EXTRA")"; echo x >"$d/data/$EXTRA"; }
  tar -C "$d/control" -c ./control | $4 >"$d/control.tar$5"
  tar -C "$d/data" -c . | $4 >"$d/data.tar$5"
  echo 2.0 >"$d/debian-binary"
  { printf '!<arch>\n'; ar_member debian-binary "$d/debian-binary"; ar_member "control.tar$5" "$d/control.tar$5"; ar_member "data.tar$5" "$d/data.tar$5"; } >"$1"
}

# make_repo DIR VALID_UNTIL - signs whatever Packages file is in DIR
make_repo() {
  local d=$1/dists/stable p=main/binary-amd64/Packages
  printf 'Suite: stable\nValid-Until: %s\nMD5Sum:\n 00 1 %s\nSHA256:\n %s 1 %s\n' "$2" "$p" "$(sha256sum <"$d/$p" | cut -d' ' -f1)" "$p" >"$d/Release"
  rm -f "$d/Release.gpg"; gpg --homedir "$TMP/gpg" --batch -q -u "${SIGNER:-good}" --armor --detach-sign -o "$d/Release.gpg" "$d/Release"
}

mkdir -m 700 "$TMP/gpg"
for who in good evil; do
  gpg --homedir "$TMP/gpg" --batch -q --passphrase '' --quick-gen-key "$who" ed25519 sign never 2>/dev/null || { echo "cannot create a test key"; exit 1; }
done
KEY=$(gpg --homedir "$TMP/gpg" --export good | base64)

# The script with its constants made replaceable.
sed 's/^readonly //' "$SCRIPT" >"$TMP/lib.sh"
REPO=$TMP/repo; pool=$REPO/pool; mkdir -p "$pool" "$REPO/dists/stable/main/binary-amd64"
make_deb "$pool/new.deb" 1.10.0 amd64 'xz -0' .xz
make_deb "$pool/old.deb" 1.9.0 amd64 'zstd -q' .zst
make_deb "$TMP/gz.deb" 1.0 amd64 gzip .gz
make_deb "$TMP/plain.deb" 1.0 amd64 cat ''
make_deb "$TMP/arm.deb" 1.0 arm64 cat ''
for spec in 1.9.0:amd64:old 1.10.0:amd64:new 1.11.0:arm64:arm; do
  IFS=: read -r v a f <<<"$spec"; file=$pool/$f.deb; [ -f "$file" ] || file=$TMP/$f.deb
  printf 'Package: claude-desktop\nVersion: %s\nArchitecture: %s\nFilename: pool/%s.deb\nSHA256: %s\n\n' "$v" "$a" "$f" "$(sha256sum <"$file" | cut -d' ' -f1)"
done >"$REPO/dists/stable/main/binary-amd64/Packages"
FUTURE=$(date -Ru -d '+10 days')
make_repo "$REPO" "$FUTURE"

cat >"$TMP/mocks.sh" <<MOCKS
SIGNING_KEY='$KEY' BASE_URL=$REPO NEED_MB=1 METHOD=dnf ARCH=x86_64 DEB_ARCH=amd64
STATE=$TMP/state SELF_DEST=$TMP/none
WORK=\$(mktemp -d "$TMP/work.XXXXXX")
# Same arguments as curl, but it reads files.
fetch() {
  local outs=() urls=() i
  while [ \$# -gt 0 ]; do case "\$1" in -o) outs+=("\$2"); shift ;; -*) ;; *) urls+=("\$1") ;; esac; shift; done
  for i in "\${!urls[@]}"; do cp -- "\${urls[i]}" "\${outs[i]}" 2>/dev/null || return 22; done
}
os() { os_ids() { echo " \$OS "; }; have() { true; }; METHOD=''; OS=\$1; detect; echo "\$METHOD"; }
MOCKS

# --- tests -------------------------------------------------------------------

echo "Static checks"
if command -v shellcheck >/dev/null; then
  if out=$(shellcheck "$SCRIPT" tests/*.sh); then pass "shellcheck"; else fail "shellcheck" "$out"; fi
else echo "  skip  shellcheck is not installed"; fi
fpr=$(sed -n "/^readonly SIGNING_KEY='/,/^'/p" "$SCRIPT" | sed '1d;$d' | base64 -d | gpg --homedir "$TMP/gpg" --show-keys --with-colons 2>/dev/null | awk -F: '/^fpr/{print $10}')
is "embedded key has the documented fingerprint" 31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE "$fpr"
is "fingerprint shown to users is the same" "$fpr" "$(sed -n 's/^readonly KEY_FINGERPRINT=//p' "$SCRIPT")"
if [ "${1:-}" = --online ]; then
  is "Anthropic still publishes this key" "$fpr" "$(curl -fsS https://downloads.claude.ai/claude-desktop/key.asc | gpg --homedir "$TMP/gpg" --show-keys --with-colons 2>/dev/null | awk -F: '/^fpr/{print $10}')"
fi

echo "Signature and checksums"
accepts "a correctly signed release" 'get_deb; [ "$VERSION" = 1.10.0 ]'
accepts "a file that is in the signed index" "DEB_FILE=$pool/old.deb; get_deb; [ \"\$VERSION\" = 1.9.0 ]"
rejects "a file that is not in the index" "does not match any" "DEB_FILE=$TMP/gz.deb; get_deb"
cp -r "$REPO" "$TMP/r1"; echo >>"$TMP/r1/dists/stable/Release"
rejects "a modified Release file" "not signed by" "BASE_URL=$TMP/r1; get_deb"
cp -r "$REPO" "$TMP/r2"; echo >>"$TMP/r2/dists/stable/main/binary-amd64/Packages"
rejects "a modified package list" "checksum mismatch in the package index" "BASE_URL=$TMP/r2; get_deb"
cp -r "$REPO" "$TMP/r3"; echo >>"$TMP/r3/pool/new.deb"
rejects "a modified package" "checksum mismatch in the downloaded" "BASE_URL=$TMP/r3; get_deb"
cp -r "$REPO" "$TMP/r4"; SIGNER=evil make_repo "$TMP/r4" "$FUTURE"
rejects "a signature from another key" "not signed by" "BASE_URL=$TMP/r4; get_deb"
cp -r "$REPO" "$TMP/r5"; make_repo "$TMP/r5" "$(date -Ru -d '-1 day')"
rejects "an expired index (replay of old data)" "expired" "BASE_URL=$TMP/r5; get_deb"
cp -r "$REPO" "$TMP/r6"; rm "$TMP/r6/dists/stable/Release.gpg"
rejects "a missing signature" "cannot reach" "BASE_URL=$TMP/r6; get_deb"

echo "Choosing a release"
is "sorted by version, other architectures ignored" "1.9.0 1.10.0" "$(sandbox "fetch_index; releases | cut -d' ' -f1 | xargs")"
accepts "a specific version" 'WANT=1.9.0; get_deb; [ "$VERSION" = 1.9.0 ]'
rejects "an unknown version" "there is no release 9.9" 'WANT=9.9; get_deb'
rejects "too little disk space" "not enough disk space" 'NEED_MB=999999999; get_deb'

echo "Reading .deb files"
for f in "$pool/new.deb" "$pool/old.deb" "$TMP/gz.deb" "$TMP/plain.deb"; do
  is "member of $(basename "$f")" "Package: claude-desktop" "$(sandbox "deb_member $f control.tar | tar -xO ./control | head -n1")"
done
head -c 300 /dev/urandom >"$TMP/junk.deb"; head -c 400 "$pool/new.deb" >"$TMP/cut.deb"
rejects "a file that is not a .deb" "is not a .deb" "VERIFY=0 DEB_FILE=$TMP/junk.deb; get_deb"
rejects "a truncated .deb" "" "VERIFY=0 DEB_FILE=$TMP/cut.deb; get_deb; make_stage"
rejects "a .deb for another architecture" "not built for amd64" "VERIFY=0 DEB_FILE=$TMP/arm.deb; get_deb"
EXTRA=etc/x make_deb "$TMP/etc.deb" 1.0 amd64 cat ''
rejects "a .deb with files outside /usr" "layout of the .deb has changed" "VERIFY=0 DEB_FILE=$TMP/etc.deb; get_deb; make_stage"

echo "Preparing files"
is "menu entries use the full path" "2" "$(sandbox "get_deb; make_stage 2>/dev/null; grep -c '^Exec=/usr/bin/claude-desktop ' \$WORK/stage/usr/share/applications/c.desktop" | tail -n1)"
accepts "MIME type and search provider are packaged" 'get_deb; make_stage; cd $WORK/stage/usr/share; [ -f mime/packages/com.anthropic.Claude.xml ] && [ -f gnome-shell/search-providers/a.ini ] && [ -f dbus-1/services/a.service ] && [ ! -e lintian ]'
accepts "openSUSE gets firmware links" 'METHOD=zypper; get_deb; make_stage; [ -L $WORK/stage/usr/share/OVMF/OVMF_CODE_4M.fd ]'
accepts "Fedora gets no firmware links" 'get_deb; make_stage; [ ! -e $WORK/stage/usr/share/OVMF ]'
rejects "generic install with missing libraries, before changing anything" "libfoo.so.1" "METHOD=generic GENERIC_DIR=$TMP/opt; missing_libs() { echo libfoo.so.1; }; get_deb; make_stage; install_generic"
is "nothing was written by it" no "$([ -e "$TMP/opt" ] && echo yes || echo no)"

echo "Launch options"
mkdir -p "$TMP/home/.config"
printf '#!/bin/sh\nprintf "[%%s]" "$@"\n' >"$TMP/fake-app"; chmod +x "$TMP/fake-app"
sandbox "write_launcher $TMP/launcher $TMP/fake-app"
started() { (cd / && env -u XDG_CONFIG_HOME HOME="$TMP/home" sh "$TMP/launcher" "$@"); }
if command -v shellcheck >/dev/null; then
  if out=$(shellcheck "$TMP/launcher"); then pass "launcher passes shellcheck"; else fail "launcher passes shellcheck" "$out"; fi
fi
is "no options file" '[claude://x?a=1&b=2][a b]' "$(started 'claude://x?a=1&b=2' 'a b')"
printf '# comment --no\n  # indented --no\n--one --two=*\n\n--three\n' >"$TMP/home/.config/claude-desktop-flags.conf"
is "options come first, comments and * are left alone" '[--one][--two=*][--three][a b]' "$(started 'a b')"
: >"$TMP/home/.config/claude-desktop-flags.conf"
is "an empty options file" '[x]' "$(started x)"
accepts "the launcher replaces the link from the .deb" 'get_deb; make_stage; f=$WORK/stage/usr/bin/claude-desktop; [ ! -L $f ] && [ -x $f ] && grep -qx "exec /usr/lib/claude-desktop/claude-desktop \"\$@\"" $f'
accepts "the /opt method starts the copy in /opt" 'METHOD=generic; get_deb; make_stage; grep -q "^exec /opt/claude-desktop/claude-desktop " $WORK/stage/usr/bin/claude-desktop'

echo "Account check"
account() { sandbox "id() { echo 1000; }; HOME=$TMP/user; unset XDG_CONFIG_HOME; check_leftovers; echo problems=\$PROBLEMS"; }
has() { if [[ $3 == *"$2"* ]]; then pass "$1"; else fail "$1" "$3"; fi; }
apps=$TMP/user/.local/share/applications; mkdir -p "$apps" "$TMP/user/.config"
has "a new account without settings files" "problems=0" "$(account)"
echo 'X-Claude-Generated=true' >"$apps/com.anthropic.Claude.desktop"
has "the menu entry that Claude writes itself is fine" "problems=0" "$(account)"
echo 'Exec=/old/claude' >"$apps/com.anthropic.Claude.desktop"
has "an older launcher is reported" "older launcher overrides" "$(account)"
echo 'x-scheme-handler/claude=other.desktop' >"$TMP/user/.config/mimeapps.list"
has "sign-in links that open another program are reported" "open other.desktop" "$(account)"
has "doctor reaches the end on a new account" "Updates" "$(sandbox "id() { echo 1000; }; HOME=$TMP/empty; unset XDG_CONFIG_HOME; installed_version() { :; }; cmd_doctor")"

echo "Graphics check"
graphics() { sandbox "id() { echo 1000; }; HOME=$TMP/home; unset XDG_CONFIG_HOME; graphics_cards() { printf '%s\n' '$TMP/card-a amdgpu' '$TMP/card-b nvidia'; }; crashed_card() { :; }; $1; check_graphics; echo problems=\$PROBLEMS"; }
has "nothing to report" "problems=0" "$(graphics :)"
mkdir -p "$TMP/home/.config/Claude" "$TMP/home/.config/autostart"
echo '{ "isHardwareAccelerationAutoDisabled": true }' >"$TMP/home/.config/Claude/claude_desktop_config.json"
out=$(graphics :)
has "crashes are a problem" "problems=1" "$out"
has "both cards are listed when the bad one is unknown" "card-a   (use the amdgpu card)
             --render-node-override=$TMP/card-b   (use the nvidia card)" "$out"
ln -s renderD128 "$TMP/card-a"; ln -s renderD129 "$TMP/card-b"
out=$(graphics "crashed_card() { echo $TMP/renderD128; }")
has "the card that crashed is left out, and named" "The amdgpu card is not listed" "$out"
has "the other card is still suggested" "(use the nvidia card)" "$out"
if [[ $out == *"(use the amdgpu card)"* ]]; then fail "the bad card is not suggested" "$out"; else pass "the bad card is not suggested"; fi
is "reading the card from a crash record" /dev/dri/renderD128 "$(sandbox "journalctl() { echo '/x --type=renderer'; echo '/x --type=gpu-process --a --render-node-override=/dev/dri/renderD128 --b'; }; crashed_card")"
is "no crash records" "" "$(sandbox 'journalctl() { return 1; }; crashed_card')"
echo '--ozone-platform=x11' >"$TMP/home/.config/claude-desktop-flags.conf"
has "with an option set, it says how to turn acceleration on" "uncheck Disable Hardware Acceleration" "$(graphics :)"
echo 'Exec="/usr/lib/claude-desktop/claude-desktop" --startup' >"$TMP/home/.config/autostart/claude-desktop.desktop"
has "a login entry that skips the options" "starting at login ignores" "$(graphics :)"

echo "Detecting the distribution"
while IFS='|' read -r ids want; do is "$ids" "$want" "$(sandbox "os '$ids'" | tail -n1)"; done <<'LIST'
fedora|dnf
rhel fedora|dnf
rocky rhel centos fedora|dnf
opensuse-tumbleweed opensuse suse|zypper
arch|pacman
endeavouros arch|pacman
steamos arch|generic
debian|apt
linuxmint ubuntu debian|apt
void|generic
LIST
rejects "NixOS" "NixOS cannot run" 'os nixos'
rejects "glibc that is too old" "needs glibc 2.34" 'getconf() { echo glibc 2.31; }; os debian'
rejects "a system without glibc" "another C library" 'getconf() { return 1; }; os alpine'
rejects "an unsupported processor" "only published for" 'uname() { echo riscv64; }; os fedora'

echo "Dependencies"
is "missing tools map to package names" "rpm-build gnupg2" "$(sandbox 'have() { case $1 in rpmbuild|gpgv) return 1;; esac; }; missing_tools | xargs')"
is "missing https certificates are noticed" "ca-certificates" "$(sandbox 'CA_FILES="/nonexistent"; missing_tools')"
rejects "missing tools without root" "install these packages first: curl" 'have() { [ $1 != curl ]; }; ensure_tools'

echo "Command line"
cli() { local out; out=$("$SCRIPT" "${@:3}" 2>&1); if [[ $out == *"$2"* ]]; then pass "$1"; else fail "$1" "$out"; fi; }
cli "--help" "Usage:" --help
cli "--version" "claude-desktop-linux " --version
cli "unknown command" "unknown command 'nope'" nope
cli "unknown option" "unknown option '--nope'" --nope
cli "missing file" "no such file: x.deb" install x.deb
cli "command that takes no argument" "takes no argument" status 1.0

echo "Building an rpm"
if command -v rpmbuild >/dev/null && command -v rpm2cpio >/dev/null; then
  accepts "build" "get_deb; build_package; cp \$WORK/out/*.rpm $TMP/"
  rpm=$TMP/claude-desktop-1.10.0-$(sed -n "s/^readonly PKGREL=\([0-9]*\).*/\1/p" "$SCRIPT").x86_64.rpm
  is "sandbox helper is setuid root" "-rwsr-xr-x root root" "$(rpm -qp --qf '[%{FILEMODES:perms} %{FILEUSERNAME} %{FILEGROUPNAME} %{FILENAMES}\n]' "$rpm" 2>/dev/null | awk '/chrome-sandbox/{print $1,$2,$3}')"
  is "does not claim shared folders" "" "$(rpm -qpl "$rpm" | grep -xE '/usr(/bin|/lib|/share|/share/applications)?')"
  EXTRA='usr/lib/claude-desktop/a%b' make_deb "$TMP/odd.deb" 1.0 amd64 cat ''
  rejects "file names with a meaning in rpm file lists" "unexpected file names" "VERIFY=0 DEB_FILE=$TMP/odd.deb; get_deb; build_package"
else echo "  skip  rpmbuild is not installed"; fi

echo; echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
