#!/bin/sh
# Homo Correctus: copy the script into REAPER's Scripts folder (Scripts/HomoCorrectus). Run from anywhere.
# Register it once in REAPER (Actions → New action → Load ReaScript…, or the scratch registration script).
cd "$(dirname "$0")/.." || exit 1
DEST="$HOME/Library/Application Support/REAPER/Scripts/HomoCorrectus"
mkdir -p "$DEST/lib"
cp HomoCorrectus.lua "$DEST/"
cp lib/*.lua "$DEST/lib/"
echo "installed to $DEST"
