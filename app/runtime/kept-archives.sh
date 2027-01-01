#!/bin/bash
# Sourced by build-qemu-gpu-runtime.sh and build-kosmickrisp.sh. The pinned
# archives they download stay in kept_archives (a folder in .build for each),
# so a rebuild after a changed patch asks none of their servers again.

# SHA FILE: puts the archive of an earlier build at FILE, if it is the pinned one.
take_kept() {
  local kept="$kept_archives/${2##*/}"
  [[ -f $kept && $(shasum -a 256 "$kept" | awk '{ print $1 }') == "$1" ]] || return 1
  log "Using ${2##*/} from an earlier build"
  install -m 0644 "$kept" "$2"
}

# FILE: keeps a verified download.
keep() {
  local kept="$kept_archives/${1##*/}"
  mkdir -p "$kept_archives"
  install -m 0644 "$1" "$kept.part"
  mv -f "$kept.part" "$kept"
}

# DIR: only the archives this build has in DIR stay.
keep_only() {
  local kept
  for kept in "$kept_archives"/*; do
    [[ -e "$1/${kept##*/}" ]] || rm -f -- "$kept"
  done
}
