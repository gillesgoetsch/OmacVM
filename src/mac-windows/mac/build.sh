#!/bin/bash
# Builds the Mac helper. Needs the Command Line Tools, and no Xcode.
#   build.sh OUTDIR
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
swiftc -O -swift-version 5 -import-objc-header "$here/Private.h" -o "${1:?OUTDIR}/omacvm-mac-window" "$here"/*.swift
