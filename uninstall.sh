#!/usr/bin/env bash
#
# lanting-pack-browser — what `lanting pack remove browser` runs, as root
#
# Removes what setup.sh installs. `lanting pack` itself deletes only the
# mounts that were not there before the pack, so not the directory of an
# install taken over from an earlier setup.sh. System packages stay, and so
# does /opt/lanting/node, which setup.sh made up to 0.1.0 and other packs
# may use.

set -euo pipefail

TARGET=/opt/lanting/playwright-cli
COMMAND=/usr/local/bin/playwright-cli

if [ "$(readlink "$COMMAND")" = "$TARGET/playwright-cli" ]; then
    rm -f "$COMMAND"
fi
rm -rf "$TARGET"
