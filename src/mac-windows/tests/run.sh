#!/bin/bash
# iPhone simulators without a Mac and without a desktop: the window's connection and
# keys with the sanitizers (client-test.c), omacvm-mac with a stand-in ssh
# (command-test.sh) and the VM step, which builds the window (install-test.sh). Needs
# the libraries of guest/build.sh, and jq.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
t=$(mktemp -d)
trap 'rm -rf -- "${t:?}"' EXIT
# shellcheck disable=SC2046
cc -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined -fno-sanitize-recover=all -I"$here/../guest" -o "$t/client-test" "$here/client-test.c" "$here/../guest/"{link,keys}.c \
  $(pkg-config --cflags --libs xkbcommon)
"$t/client-test" 2>"$t/log" || { cat "$t/log"; exit 1; }
"$here/command-test.sh"
"$here/install-test.sh"
