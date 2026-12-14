# Parallels, UTM and VMware Fusion VMs that OmacVM set up on this Mac before
# 3.4.0 (sourced by vm.sh; bash 3.2). OmacVM 3.4.0 retired those routes: it
# names such a VM and says so, and never changes, starts or reaches it (no SSH,
# no prlctl, utmctl or vmrun call, no read of those apps' files: only OmacVM's
# own records). Never added back without the owner's explicit consent (AGENTS.md).
#   retired_list [NAME...]    NAME<TAB>parallels|utm|fusion<TAB>retired, one per VM
#   route_retired TYPE        true for parallels, utm and fusion
#   retired_message NAME TYPE [MORE]  the one text for such a VM (MORE: one
#                             sentence after "it keeps running as it is.")
#   retired_stop NAME TYPE [MORE]     that text (JSON with JSON=1) and exit 3
# Test: src/tests/retired-routes.sh

RETIRED_IN=3.4.0
RETIRED_URL=https://github.com/gillesgoetsch/omacvm#retired-routes

route_retired() { case $1 in parallels|utm|fusion) return 0 ;; esac; return 1; }

retired_name() {   # TYPE -> how the person knows that app
  case $1 in parallels) echo Parallels ;; utm) echo UTM ;; fusion) echo "VMware Fusion" ;; *) echo "$1" ;; esac
}

retired_message() {   # NAME TYPE [MORE]
  printf "'%s' is a %s VM. OmacVM %s retired Parallels, UTM and VMware Fusion: OmacVM no longer changes or updates this VM, and nothing in it was changed; it keeps running as it is.%s To stay up to date, move to OmacVM.app: omacvm build makes a new VM there, then copy your files over. How: %s" \
    "$1" "$(retired_name "$2")" "$RETIRED_IN" "${3:+ $3}" "$RETIRED_URL"
}

retired_json_str() {
  local s=$1
  s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\t'/\\t}; s=${s//$'\n'/\\n}; s=${s//$'\r'/}
  printf '"%s"' "$s"
}

retired_stop() {   # NAME TYPE [MORE]: exit 3 (a person decides: move to OmacVM.app)
  local m; m=$(retired_message "$1" "$2" "${3:-}")
  if [[ ${JSON:-0} == 1 ]]; then
    printf '{"error": "route-retired", "route": "%s", "vm": %s, "retired_in": "%s", "message": %s}\n' \
      "$2" "$(retired_json_str "$1")" "$RETIRED_IN" "$(retired_json_str "$m")"
  else
    echo "omacvm: $m" >&2
  fi
  exit 3
}

# retired_pinned TYPE NAME: OmacVM set this VM up here (it remembered the VM's
# SSH host key; the same file name as vm_pin's).
retired_pinned() {
  [[ -f "$OMA_PINS/$1-$(printf %s "$2" | tr -c 'A-Za-z0-9._-' _)-$(printf %s "$2" | cksum | cut -d' ' -f1)" ]]
}

# retired_list [NAME...]: from OmacVM's own records only, never another app's
# VM library, settings or command (#884: VMware Fusion's library named a VM in
# ~/Documents; macOS refused the Bridge's run that read it, and its message
# broke the Bridge's VM list). The UTM VMs OmacVM saw (its own list) with a
# pin; for each NAME asked about, a Parallels or Fusion VM of that name that
# OmacVM set up here (its pin). Parallels and Fusion VMs are not listed by
# name otherwise: OmacVM never kept their names.
retired_list() {
  # The test identity has only its own app's VMs.
  [[ ${OMACVM_TEST_IDENTITY:-} == 1 ]] && return 0
  local n t
  # A subshell without set -e and pipefail: no record is an empty list, not
  # the end of the caller.
  ( set +e +o pipefail
  {
    while IFS= read -r n; do
      [[ -n $n ]] && retired_pinned utm "$n" && printf '%s\tutm\tretired\n' "$n"
    done < <(cat "$OMA_SUPPORT/utm-vms" 2>/dev/null)
    for n in "$@"; do
      [[ -n $n ]] || continue
      for t in parallels fusion; do
        retired_pinned "$t" "$n" && printf '%s\t%s\tretired\n' "$n" "$t"
      done
    done
  } | awk -F'\t' '!seen[$1 FS $2]++' )
  return 0
}

retired_build_message() {
  printf 'OmacVM %s retired Parallels, UTM and VMware Fusion: omacvm build makes OmacVM.app VMs (--vm-type app). How to move: %s' \
    "$RETIRED_IN" "$RETIRED_URL"
}
