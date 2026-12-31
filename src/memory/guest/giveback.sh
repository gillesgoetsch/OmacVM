#!/bin/sh
# OmacVM.app: gives the VM's cold file cache and its scattered free memory back
# to the Mac (ADR 0059). The app runs this from its own bundle through the
# guest agent, as root:
#   /bin/sh -c "$(cat giveback.sh)" giveback compressing|idle|cold|coldcache|compact|report
# compressing: macOS is compressing the VM. idle: the VM is quiet (the app saw
# QEMU use little CPU for a minute, macOS's pressure normal). cold: every 5
# minutes on the memory-optimized kernel, also while someone works (coldcache:
# the same without compaction, while macOS compresses the VM). compact: after
# macOS's warning made the VM drop its file cache, once the pressure is normal
# again and the VM quiet. report: numbers only.
# Prints one line of key=value for the app, at most 200 characters (sizes in MB).
# The cache: only file cache read once and not again (Linux's inactive file
# list; memory.reclaim with swappiness=0, oldest first), except the newest
# part, so the files read last stay: min(1 GB, an eighth of the VM) while
# macOS compresses, min(2 GB, a quarter) when idle. Never programs' memory,
# zram, swap or the balloon. The memory-optimized kernel (MGLRU) counts nearly
# all of its cache as inactive, so idle leaves its cache alone (act=mglru).
# cold (ADR 0080): MGLRU keeps the cache of each cgroup in up to 4 generations
# (/sys/kernel/debug/lru_gen). Their age doesn't say when a file was read, as
# a file just read goes into the oldest one. So each step opens a new
# generation, which moves all files nothing uses into the oldest, and writes
# down how many pages that has. New ones queue up behind them, so 5 minutes
# later exactly that many go and what came in since stays. Before Linux 7.4 a
# new generation turns their order around, so there, and with another format of
# the file, nothing goes (act=nogens). A stock kernel answers act=stock.
# Compaction (idle, cold and compact): free page reporting hands only free
# blocks of page_reporting_order (256 KiB) and up to QEMU; free memory in
# smaller blocks stays on the Mac. compact_memory moves pages in use to join
# them, so it runs only when 256 MB or more is in such blocks (cold: 1/32 of
# the VM more than the last one left) and the VM does not wait for memory (PSI
# memory some avg10 <= 0.10), at most 10 s, cold 2 s (SIGKILL stops it); never while
# macOS compresses the VM (moving pages makes macOS decompress them: not shown
# to be safe there, ADR 0059).
# The whole script stays under 25 s (the app waits 30 s), and only one runs at
# a time (flock): the VM goes on running it after the app stopped waiting.
# Linux reports the freed pages to QEMU (free page reporting); QEMU's reclaim
# fix gives them back to macOS.
R=${OMACVM_GIVEBACK_ROOT:-}   # tests: a fake /proc and /sys
P=${OMACVM_GIVEBACK_PAUSE:-1}
B=${OMACVM_GIVEBACK_BUDGET:-25}
A=${OMACVM_GIVEBACK_AGE:-300}   # seconds
mode=${1:-report}
export LC_ALL=C
mb() { awk -v k="$1:" '$1 == k { print int($2 / 1024); f = 1; exit } END { if (!f) print 0 }' "$R/proc/meminfo"; }
cache() { echo $(( $(mb 'Active(file)') + $(mb 'Inactive(file)') )); }
ms() { t=$(date +%s%N); case $t in *N) t=$(( $(date +%s) * 1000000000 )) ;; esac; echo $(( t / 1000000 )); }
avg10() { awk '$1 == "some" { for (i = 2; i <= NF; i++) if (sub(/^avg10=/, "", $i)) print $i + 0 }' "$R/proc/pressure/$1" 2>/dev/null; }
le() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 <= b + 0) }'; }
pg=$(getconf PAGESIZE 2>/dev/null || echo 4096)
order=$(cat "$R/sys/module/page_reporting/parameters/page_reporting_order" 2>/dev/null)
case $order in ''|-*|*[!0-9]*|4294967295) order=-1 ;; esac
rep=0
for f in "$R"/sys/bus/virtio/drivers/virtio_balloon/virtio*/features; do
  [ "$(cut -c6 "$f" 2>/dev/null)" = 1 ] && rep=1   # bit 5: VIRTIO_BALLOON_F_REPORTING
done
[ "$order" = -1 ] && rep=0
small() {   # free memory in blocks too small for free page reporting
  o=$order; [ "$o" -ge 0 ] || o=9
  awk -v o="$o" -v p="$pg" '
    /zone/ { for (i = 5; i <= NF && i - 5 < o; i++) s += $i * 2 ^ (i - 5) }
    END { print int(s * p / 1048576) }' "$R/proc/buddyinfo" 2>/dev/null
}
GEN=$R/sys/kernel/debug/lru_gen; LEFT=$R/run/omacvm-giveback.left; due=256
case $mode in compressing|idle|cold|coldcache|compact|report) ;; *) echo "act=usage"; exit 2 ;; esac
t0=$(ms); total=$(mb MemTotal); inact=$(mb 'Inactive(file)'); before=$(cache)
sf=$(small); sf=${sf:-0}; sfa=$sf; psi=$(avg10 memory); act=$mode; want=0; steps=0; cpt=skip; cms=0; lk=0
L=$R/run/omacvm-giveback.lock
if [ "$mode" != report ] && command -v flock >/dev/null 2>&1 && touch "$L" 2>/dev/null; then
  exec 9>>"$L"
  if flock -n 9; then lk=1; else act=locked; fi
fi
if [ "$rep" = 0 ] && [ "$act" != report ] && [ "$act" != locked ]; then act=norep
elif [ "$act" = compressing ] || [ "$act" = idle ]; then
  if [ "$mode" = idle ]; then keep=$(( total / 4 )); [ "$keep" -le 2048 ] || keep=2048
  else keep=$(( total / 8 )); [ "$keep" -le 1024 ] || keep=1024; fi   # the newest cold cache stays
  want=$(( inact - keep )); [ "$want" -ge 0 ] || want=0
  io=$(avg10 io)
  if [ "$mode" = idle ] && ! { le "${psi:-0}" 0.10 && le "${io:-0}" 1.00; }; then act=busy
  elif [ "$mode" = idle ] && case $(cat "$R/sys/kernel/mm/lru_gen/enabled" 2>/dev/null) in ''|0x0000) false ;; esac; then act=mglru
  elif [ "$want" -lt 64 ]; then act=none
  else
    act=reclaim; f=$R/sys/fs/cgroup/memory.reclaim; left=$want
    [ -f "$f" ] || act=refused
    while [ "$act" = reclaim ] && [ "$left" -gt 0 ]; do
      n=$left; [ "$n" -le 1024 ] || n=1024
      if ! err=$( { printf '%s swappiness=0' $(( n * 1048576 )) > "$f"; } 2>&1 ); then
        # The kernel does not know swappiness= (before Linux 6.11): EINVAL.
        case $err in *"nvalid argument"*) [ "$steps" -gt 0 ] || act=refused ;; esac
        break   # anything else (EAGAIN: nothing more it could take): stop
      fi
      steps=$(( steps + 1 )); left=$(( left - n ))
      [ $(( $(ms) - t0 )) -lt $(( (B - 5) * 1000 )) ] || break
      [ "$left" -le 0 ] || sleep "$P"
    done
    # No cold-only way: while macOS compresses, the whole cache, as at macOS's
    # warning; idle leaves it.
    [ "$act" = refused ] && [ "$mode" = compressing ] && sync && echo 1 > "$R/proc/sys/vm/drop_caches" && act=drop
  fi
elif [ "$act" = cold ] || [ "$act" = coldcache ]; then
  # An eighth of the VM always stays as cache.
  act=cold
  case $(cat "$R/sys/kernel/mm/lru_gen/enabled" 2>/dev/null) in
    ''|0x0000) act=stock ;;
    *) steps=nogens
      if awk -F. '{ exit $1 * 100 + $2 < 704 }' "$R/proc/sys/kernel/osrelease"; then
      steps=$(timeout -s KILL $(( B - 13 )) awk -v gen="$GEN" -v sink="${OMACVM_GIVEBACK_TELL:-cat > '$GEN'}" -v seen="$R/run/omacvm-giveback.seen" -v stat="$R/proc/vmstat" -v zones="$R/proc/zoneinfo" \
         -v age=$(( A * 1000 )) -v mb=$(( 1048576 / pg )) -v room=$(( (before - total / 8) * 1048576 / pg )) -v least=$(( total * 4096 / pg )) -v secs=$(( B - 17 )) '
      # Reads the file. Any line the kernel docs do not have ends it all.
      function look(l, a, n, c, id, ok, r) {
        split("", young); split("", first); split("", all); split("", f)
        while ((r = (getline l < gen)) > 0) {
          n = split(l, a, " "); ok = 0
          if (a[1] == "memcg" && a[2] ~ /^[0-9]+$/) { c = a[2]; id = "" }
          else if (a[1] == "node" && n == 2 && a[2] ~ /^[0-9]+$/ && c != "") id = c " " a[2]
          else if (n == 4 && id != "" && l !~ /[^0-9 ]/) {
            if (!(id in first)) first[id] = a[1]
            young[id] = a[1]; ms[id] = a[2]; f[id, a[1]] = a[4]; all[id] += a[4]; ok = 1
          } else break
        }
        close(gen); if (r || !ok) { print "nogens"; exit }
      }
      function tell(cmd) { print cmd | sink; close(sink) }
      # Seconds: srand answers the seed before, which is the time.
      function now() { srand(); return srand() }
      # File pages the kernel took so far. A drop of the whole cache counts as more than there are.
      function gone(l, a, n) {
        while ((getline l < stat) > 0) { split(l, a, " "); n += a[1] == "pgsteal_file" ? a[2] : a[1] == "drop_pagecache" ? a[2] * 1e9 : 0 }
        close(stat); return n + 0
      }
      # File pages in all memory zones but the top one that has some.
      function low(l, a, z, c, n) {
        while ((getline l < zones) > 0) { split(l, a, " "); if (a[1] == "Node") z++; if (a[1] ~ /^nr_zone_(in)?active_file$/) { c[z] += a[2]; n += a[2] } }
        close(zones); while (z && !c[z]) z--; return n - c[z]
      }
      BEGIN {
        # gawk goes on when the kernel refuses a command.
        PROCINFO["NONFATAL"] = 1
        end = now() + secs; look()
        while ((getline l < seen) > 0) if (split(l, a, " ") == 1) base = l; else had[++h] = l
        close(seen); printf "" > seen; lost = gone() - base; if (lost < 0) lost = 1e18; d = low()
        for (i = 1; i <= h; i++) {
          split(had[i], a, " "); id = a[1] " " a[2]; s = a[4]
          # The kernel takes the oldest first too, and new pages may have come in their place.
          k = a[5] - lost
          # The kernel opened a generation itself: the number no longer fits.
          if (young[id] != a[3]) continue
          if (ms[id] < age) { print id, a[3], s, k > seen; keep[id]; continue }
          # New pages below it would go first.
          for (g = first[id]; g < s; g++) if (f[id, g] > 0) k = 0
          # What there is no time for is still the oldest at the next step.
          for (z = d; k > 0 && room > 0 && now() < end; ) {
            # An eviction empties the top zone first, new pages too. With more than a few new ones the old in the lower zones wait.
            if (z && (f[id, s] - k) * 8 > z) { k -= z; z = 0; continue }
            n = int(k / 16); if (n < 8 * mb) n = 8 * mb; if (n > k) n = k; if (n > room) n = room
            # Out of the generation: taken or, as in use, moved to a younger one. New pages coming in meanwhile hide some.
            was = f[id, s]; t = gone(); tell("- " id " " s " 0 " n); look(); t = gone() - t
            if ((was -= f[id, s]) < t) was = t
            if (was <= 0) break
            k -= was; room -= was; steps++
          }
        }
        for (id in young) if (all[id] >= least && !(id in keep)) { tell("+ " id " " young[id]); new[id] = young[id] + 1; asked = 1 }
        if (asked) look()
        for (id in new) if (young[id] == new[id]) {
          asked = 0
          for (s = first[id]; s <= young[id] - 2; s++) if (f[id, s] > 0) { print id, young[id], s, f[id, s] > seen; break }
        }
        # Not one new generation: the kernel does not take the commands.
        if (asked) { print "nogens"; exit }
        print gone() > seen; print steps + 0
      }' 2>/dev/null); fi
      case $steps in ''|*[!0-9]*) act=${steps:-killed}; steps=0 ;; esac
      # Compaction leaves some small blocks each time, so it is due again when 1/32 of the VM more is there than it left.
      sf=$(small); sf=${sf:-0}; sfa=$sf; psi=$(avg10 memory); left=$(cat "$LEFT" 2>/dev/null); case $left in ''|*[!0-9]*) left=0 ;; esac
      [ "$left" -le "$sf" ] || { left=$sf; echo "$left" > "$LEFT"; }
      due=$(( left + total / 32 )) ;;
  esac
fi
case $mode:$act in idle:reclaim|idle:none|idle:refused|idle:mglru|cold:cold|cold:nogens|compact:compact)
  # cold: someone may be working.
  m=10; [ "$mode" != cold ] || m=2
  c=$(( B - ($(ms) - t0) / 1000 )); [ "$c" -le $m ] || c=$m
  if [ "$sf" -lt "$due" ]; then cpt=small
  elif [ "$lk" = 0 ] || [ ! -e "$R/proc/sys/vm/compact_memory" ] || ! command -v timeout >/dev/null 2>&1; then cpt=no
  elif [ -z "$psi" ]; then cpt=nopsi
  elif ! le "$psi" 0.10; then cpt=busy
  elif [ "$c" -lt 2 ]; then cpt=time
  else
    c0=$(ms)
    timeout -s KILL "$c" sh -c 'echo 1 > "$1"' sh "$R/proc/sys/vm/compact_memory" 2>/dev/null
    case $? in 0) cpt=ran ;; 137) cpt=cap ;; *) cpt=fail ;; esac
    cms=$(( $(ms) - c0 )); sfa=$(small)
    # Stopped after it joined a lot: the next step goes on while 1/32 of the VM is left.
    case $mode:$cpt:$(( sf - sfa > 255 )) in cold:cap:1) echo 0 > "$LEFT" ;; cold:*) echo "$sfa" > "$LEFT" ;; esac
  fi ;;
esac
rf=$(awk -v p="$pg" '$1 == "workingset_refault_file" { print int($2 * p / 1048576) }' "$R/proc/vmstat" 2>/dev/null)
after=$(cache); got=$(( before - after )); [ "$got" -ge 0 ] || got=0
echo "mode=$mode act=$act want=$want got=$got cache=$before cache_to=$after small=$sf small_to=$sfa cpt=$cpt cpt_ms=$cms psi=${psi:-na} rf=${rf:-0} rep=$rep order=$order steps=$steps secs=$(( ($(ms) - t0) / 1000 ))"
