#!/usr/bin/env bash
#
# Installs the pack's archive with `lanting pack`, opens a page, updates it
# with changed settings, has an update fail, and removes it. Run on a machine
# to throw away, as a user with sudo:
#
#   CI=true bash test/install.sh lanting-pack-browser-0.2.0.tar.gz

set -euo pipefail

[ "${CI:-}" = true ] || { echo "only on a machine to throw away, with CI=true" >&2; exit 2; }
archive="$(readlink -f "$1")"
target=/opt/lanting/playwright-cli
record=/etc/lanting/packs/browser.toml
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

ok() { printf 'ok   %s\n' "$*"; }
die() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

# The archive as version $1, after the command $2 is run in its files.
repack() {
    rm -rf "$work/files"
    mkdir "$work/files"
    tar -xzf "$archive" -C "$work/files" --strip-components=1
    sed -i "s/^version = .*/version = \"$1\"/" "$work/files/pack.toml"
    (cd "$work/files" && eval "$2")
    tar -czf "$work/browser-$1.tar.gz" -C "$work/files" .
    printf '%s' "$work/browser-$1.tar.gz"
}

browse() {
    (
        cd "$work"
        playwright-cli open https://example.com > open.txt
        grep -q 'Page Title: Example Domain' open.txt
        playwright-cli snapshot --filename=page.yml > /dev/null
        grep -q 'link' page.yml
        playwright-cli close > /dev/null
        rm -rf .playwright-cli
    ) || die "$1"
    ok "$1"
}

sudo lanting pack install "$archive" --unsigned-ok --yes
grep -q '^installed_by' "$record" || die "no record"
browse "installed: opens a page"

sudo sed -i 's/^max_browsers=.*/max_browsers=5/' "$target/settings.conf"
runtime="$(readlink "$target/current")"
(cd "$work" && playwright-cli open https://example.com > /dev/null)
sudo lanting pack install "$(repack 900.0.0 'echo >> runtime/package-lock.json')" --unsigned-ok --yes
grep -qx 'max_browsers=5' "$target/settings.conf" || die "the settings were not kept"
[ "$(readlink "$target/current")" != "$runtime" ] || die "the runtime was not replaced"
[ ! -e "$target/$runtime" ] || die "the runtime before was left"
! pgrep -f "$target/$runtime" || die "a browser of the runtime before was left open"
browse "updated: settings kept, opens a page"

runtime="$(readlink "$target/current")"
broken="$(repack 900.0.1 'echo >> runtime/package-lock.json; echo >> runtime/package-lock.json; sed -i s/^NODE_SHA256_X64=./NODE_SHA256_X64=0/ setup.sh')"
if sudo lanting pack install "$broken" --unsigned-ok --yes; then
    die "an archive of Node.js with another SHA-256 was installed"
fi
[ "$(readlink "$target/current")" = "$runtime" ] || die "a failed update changed the runtime"
[ -z "$(sudo find "$target" -maxdepth 1 -name '.work.*')" ] || die "a failed update left files"
browse "an update that fails leaves the version before working"

sudo lanting pack remove browser --yes
for path in "$target" /usr/local/bin/playwright-cli /var/lib/lanting/packs/browser "$record"; do
    if [ -e "$path" ] || [ -L "$path" ]; then die "$path was left"; fi
done
ok "removed"
