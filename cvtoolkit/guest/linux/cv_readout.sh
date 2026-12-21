#!/bin/sh
# Encodes a guest file into empty file NAMES (hex) so the jump host can read it with
# vCenter ListFilesInGuest - no ESXi file transfer needed.
SRC="$1"; DIR="$2"; CAP="${3:-65536}"
rm -rf "$DIR"; mkdir -p "$DIR" || exit 1
if [ -f "$SRC" ]; then
    tail -c "$CAP" "$SRC" | od -An -v -tx1 | tr -d ' \n' | fold -w 200 | {
        i=0
        while read -r l || [ -n "$l" ]; do
            [ -n "$l" ] && : > "$DIR/$(printf '%05d' "$i")_$l"
            i=$((i+1))
        done
    }
    : > "$DIR/ok"
fi
exit 0
