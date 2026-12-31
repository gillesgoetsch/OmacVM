#!/bin/bash
# The runtime build's downloads (download_and_verify, obtain_and_verify in
# build-qemu-gpu-runtime.sh): one source after the other until a file has the
# pinned checksum, never a file without it (#907). Offline: a stand-in curl.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
script="$here/../../build-qemu-gpu-runtime.sh"
work=$(mktemp -d "${TMPDIR:-/tmp}/omacvm-archive-sources.XXXXXX")
trap 'rm -rf "$work"' EXIT
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

mkdir "$work/bin" "$work/cache"
printf 'the pinned file\n' > "$work/good"
printf 'the same files, packed anew\n' > "$work/repacked"
good=$(shasum -a 256 "$work/good" | awk '{ print $1 }')
# https://good, https://repacked: those files; https://down: an error, with half a file left
cat > "$work/bin/curl" <<'CURL'
#!/bin/bash
out='' url=''
while (($#)); do case $1 in --output) out=$2; shift ;; https://*) url=$1 ;; esac; shift; done
echo "$url" >> "$STUB/asked"
case $url in
  https://down*) head -c 4 "$STUB/good" > "$out"; echo "curl: (22) 429" >&2; exit 22 ;;
  *) cp "$STUB/${url#https://}" "$out" ;;
esac
CURL
chmod +x "$work/bin/curl"

{ echo 'die() { echo "die: $*" >&2; exit 1; }; log() { echo "log: $*"; }'
  sed -n '/^download_and_verify() {/,/^}/p;/^obtain_and_verify() {/,/^}/p' "$script"
} > "$work/lib.sh"

# t NAME WANTED_RC WANTED_SOURCES WANTED_TEXT CACHE URL [URL...]
t() {
  local name=$1 want_rc=$2 want_asked=$3 want_text=$4 cache=$5 first=$6 rc=0 out asked
  shift 6
  rm -f "$work/got"
  : > "$work/asked"
  out=$(STUB="$work" PATH="$work/bin:$PATH" /bin/bash -c 'set -euo pipefail; . "$1"; archive_cache=$2; shift 2
    label=$1 url=$2 sha=$3 got=$4; shift 4; obtain_and_verify "$label" "$url" "$sha" "$got" "$@"' \
    _ "$work/lib.sh" "$cache" "the archive" "$first" "$good" "$work/got" "$@" 2>&1) || rc=$?
  asked=$(tr '\n' ' ' < "$work/asked")
  if [[ $rc != "$want_rc" || $asked != "$want_asked" || $out != *"$want_text"* ]]; then
    bad "$name (rc $rc, asked: $asked)"; echo "$out" | sed 's/^/     /'; return
  fi
  if ((rc == 0)); then
    cmp -s "$work/got" "$work/good" || { bad "$name: not the pinned file"; return; }
  elif [[ -e $work/got ]]; then
    bad "$name: a file without the pinned checksum stayed"; return
  fi
  ok "$name"
}

t "the first source has it: the second is not asked" 0 "https://good " "Downloading the archive" "" https://good https://repacked
t "the first source packed it anew: the second" 0 "https://repacked https://good " "checksum mismatch" "" https://repacked https://good
t "the first source is down: the second" 0 "https://down https://good " "download failed: https://down" "" https://down https://good
t "no source has the pinned file" 1 "https://down https://repacked " "die: the archive checksum mismatch: expected $good" "" https://down https://repacked
t "one source, packed anew" 1 "https://repacked " "die: the archive checksum mismatch" "" https://repacked
t "one source, down" 1 "https://down " "die: the archive download failed" "" https://down
cp "$work/good" "$work/cache/got"
t "with an archive cache nothing is downloaded" 0 "" "Using cached the archive" "$work/cache" https://down https://down

# virglrenderer has two sources, both https, and the build hands over both
if grep -q '^virgl_url="https://sources.buildroot.net/' "$script" &&
   grep -q '^virgl_url_2="https://gitlab.freedesktop.org/' "$script" &&
   grep -q '^obtain_and_verify "virglrenderer source" "$virgl_url" "$virgl_sha256" "$virgl_archive" "$virgl_url_2"$' "$script"; then
  ok "virglrenderer: Buildroot's mirror, then GitLab"
else
  bad "virglrenderer: the build does not use both sources"
fi
# and so has libslirp
if grep -q '^slirp_url="https://gitlab.freedesktop.org/' "$script" &&
   grep -q '^slirp_url_2="https://gitlab.com/qemu-project/' "$script" &&
   grep -q '^obtain_and_verify "libslirp source" "$slirp_url" "$slirp_sha256" "$slirp_archive" "$slirp_url_2"$' "$script"; then
  ok "libslirp: freedesktop.org, then the QEMU project's mirror"
else
  bad "libslirp: the build does not use both sources"
fi
((fail == 0)) || { echo "archive sources: FAILED"; exit 1; }
echo "archive sources: ok"
