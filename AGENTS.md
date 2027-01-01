# AGENTS.md: operating manual for coding agents

## Start here

OmacVM = Omarchy (omarchy-mac, Arch Linux ARM) in a VM on an Apple Silicon Mac,
made to feel native. One command, `omacvm`, builds and looks after the VM in
OmacVM.app (its own QEMU, in `app/`). Small Mac helpers (Bridge, Gestures,
Omanotch) pass the Mac's hardware to the VM, with a token.

**Where things are** (all of it: section 3)

| Path | What |
|---|---|
| `omacvm`, `src/cmd/` | The command and its subcommands |
| `src/lib/` | Mac-side libraries: finding VMs (OmacVM.app's, and the retired ones), signing |
| `src/guest/` | The VM side: `install.sh` (root, idempotent) and `check.sh` |
| `src/<feature>/` | One folder per feature, `mac/` and `guest/` inside; the list is `src/features.tsv` |
| `src/omanotch/` | Omanotch, the bar beside the notch (`git subtree`, history kept, [own README](src/omanotch/README.md)) |
| `app/` | OmacVM.app: Swift launcher, QEMU runtime build, patches in `app/runtime/patches/` |
| `docs/` | For users; `docs/notes/findings.md` for developers |

**Rules that matter**

- The Mac side runs on macOS's `/bin/bash` 3.2: no `declare -A`, `mapfile`,
  `${x,,}`.
- Code changes go through a PR; CI (`.github/workflows/check.yml`) must pass.
  One concern per PR, one change per commit, plain messages
  ([CONTRIBUTING.md](CONTRIBUTING.md)).
- Installers are idempotent. Every feature has a line in `omacvm check`. The
  new-feature checklist is in section 9.
- The guest is untrusted on the Mac side: check sizes, counts and state of
  everything it sends.
- Never edit `/usr/share/omarchy`; Omarchy 4's Hyprland config is Lua.
  Section 8 lists the other dead ends: read it before trying the obvious.
- Only a person grants macOS permissions, installs the VM apps or picks a
  password. Hand it over (exit 3), never work around it.
- No personal data in the repo.
- OmacVM is OmacVM.app only. Parallels, UTM and VMware Fusion were retired in
  3.4.0: a VM there that OmacVM set up is refused (exit 3), never touched,
  and found only from OmacVM's own records, never those apps' files
  (`src/lib/retired.sh`, #884). Never add a retired route back, in code or docs,
  without the owner's explicit consent (`src/tests/no-retired-routes.sh`).

**Test without touching the person's setup**

- No VM needed: the CI steps ([CONTRIBUTING.md](CONTRIBUTING.md#test-your-change)),
  `./omacvm build --plan --json --vm-type app`, `src/omanotch/mac/test.sh`.
- Use your own VM, named for the test (`--vm-name "OmacVM Test-<topic>"`), never
  the person's. Check it with `./omacvm check --vm NAME --json` (read-only,
  but for OmacVM's record of a feature switched outside OmacVM, which it fixes
  to the real state; without `--vm` it picks the person's VM). `--no-mac` on `build` and `apply`
  leaves the Mac's installed helpers as they are.
- Ask before anything that changes the Mac side: `src/mac/install.sh`,
  `omacvm update`, `omacvm uninstall`, `build` or `apply` without `--no-mac`
  (`build` ends in `apply`). They replace or remove the person's Bridge,
  Gestures and Omanotch.
- Never rebuild an app bundle that is running. Don't switch Spaces, go full
  screen or inject input on a Mac someone is using.
- Done means section 1 holds and `omacvm check --vm NAME` passes. Then shut
  down and delete your test VMs.

The rest of this file: how to set OmacVM up for a person (section 0), how the
full setup is built, how the pieces talk to each other, how to
verify it, and what has already been tried and does not work.

## 0. Recipes: setting OmacVM up for someone

Install: `curl -fsSL https://raw.githubusercontent.com/gillesgoetsch/omacvm/main/install.sh | bash -s -- --no-start`
(clones to `~/.omacvm`, puts `omacvm` on the PATH, installs Xcode's command
line tools first on a fresh Mac, which needs the person to click Install in
macOS's window; `--no-start` keeps it from opening the interactive setup).
OmacVM.app is installed by `omacvm build` after asking (with `--yes` it stops
with the exact command, exit 3).
Everything goes through `./omacvm` (or `omacvm` once `install.sh` put it on
the PATH). Without a terminal it never asks: give options, read `--json`.
Exit codes: 0 done, 1 failed, 2 usage (a missing option is named), 3 needs a
person (the message says what), 4 failed and rolled back (`--transaction`). Only the person can grant macOS permissions
or choose their password: hand those over, never work around them.

- **New VM**:
  1. `omacvm vms --json` (what exists) and
     `omacvm build --plan --json --vm-type app [--feature scroll-momentum=on ...]`:
     resources within the licence, `resource_tiers` (what each
     `--resources` tier gives on this Mac), features, `needs_human`, and
     `command`. The VM name defaults to "Omarchy", or the next free
     "Omarchy N" when a VM of that name exists.
  2. Show the person the plan and explain the choices: the resource tiers; each feature (`omacvm features --json` has
     titles and summaries; without `--vm` it also reads a running VM's state,
     so pass `--vm NAME` whenever there are VMs). Ask for their password (never invent one) and
     what they want changed. macOS-native scroll momentum (`scroll-momentum`)
     is experimental and on by default; it only ever takes a trackpad's
     scrolling (mice scroll one to one), so a Mac with only mice is unaffected.
     `prebuilt.available` in the plan: a prebuilt VM exists (same major
     version, up to this one; only when the installed app has
     `scripts/prebuilt-vm.sh`); offer it (`--prebuilt`: a 3.5-6 GB download, then a few
     minutes) or a build here (`--build`, the default with `--yes`).
  3. Run `command` with `OMACVM_PASSWORD` set (10-30 minutes:
     `minutes` in the plan; run it in the background and follow its output). Exit 3 = something to install first.
  4. Hand over the `needs_human` steps, then `omacvm check --vm NAME --json`
     until `ok` (the person must be logged in to Omarchy; `needs_human: true`
     entries are theirs). With several VMs, Omanotch serves one at a time: an
     Omanotch failure on the others is expected, and `check` exits 1 for it.
- **Where a VM's features are kept**: an OmacVM.app VM's folder has the
  record in its `features` file (the app reads it at each start); every VM
  has a copy in `/etc/omacvm/env`. `omacvm apply` (and so `enable`,
  `disable`, the control centre's jobs) writes both; the app's Fast network
  button writes the `fast-network` file and the record. `vm.env`'s
  `FEATURES` is only the setup's choice for the first apply, which takes it
  out. An app VM's folder also has `mac-setup` ("token <hash>": which Mac's
  Bridge token `omacvm apply` gave the VM; `src/lib/mac-setup.sh`). The fast network (the app's switch) and autologin (any SDDM
  `[Autologin] User=`, also a file OmacVM did not write) keep their real
  state: `omacvm features`, `check` and `apply` read it and fix the record
  ("fixed the record"). Never edit the record by hand.
- **Switch a feature** on an existing VM: `omacvm features --vm NAME --json`,
  then `omacvm enable|disable FEATURE... --vm NAME --yes`, then
  `omacvm check --vm NAME --json`. Dependencies are handled (scroll-momentum brings
  gestures, bridge off takes wallpaper).
- **CPUs and memory** of an existing VM: `omacvm resources --vm NAME --json`
  (what it has, `limits`, `resource_tiers`), then
  `omacvm resources --vm NAME --resources low|balanced|high|best` or
  `--cpus N --memory-gb N`: written to `vm.env`, applies on the next start.
  A name twice in the VMs folder: exit 2. Memory above the Mac's Best tier is allowed:
  `warning` in the JSON (a `Warning:` line in text) says what it leaves
  macOS; pass it on to the person, and never lower their setting unasked.
- **Graphics** of an OmacVM.app VM: `omacvm graphics --vm NAME --json`
  (`graphics`: opengl|vulkan|auto, `next_start`, `this_start` from qemu.log,
  `driver_ready`), then `omacvm graphics --vm NAME opengl|vulkan|auto`:
  written to the VM folder's `graphics` file, applies on the next start; a
  running VM that gets Vulkan builds its Venus driver at once.
- **Full screen including notch** of an OmacVM.app VM (FullPanel, experimental; the app's
  **Start in** picker: Window / Full screen, notch via Omanotch / Full screen including notch,
  no Omanotch needed): `omacvm fullscreen --vm NAME --json` (`notch`: native|fullpanel,
  `next_start` with the reason when native: not ready (Omanotch on, then Update VM), the app
  starts VMs in a window, or this Mac's built-in display has no notch now; `this_start` from
  qemu.log), then
  `omacvm fullscreen --vm NAME notch|standard` (= `omacvm notch --vm NAME fullpanel|native`):
  from the next start. Window is the app's `startFullScreen` off (every VM). Omanotch stays on
  in the VM (its bar does the strip). With the lid closed (external displays only) a start uses
  the notch the app measured last on this Mac (the app's internal setting `builtinNotch`, this
  Mac's only; `defaults delete org.omacvm.app builtinNotch` forgets it; `OmacVM --notch` in the
  app's `Contents/MacOS` prints what a start would use) and is meant to cover the strip once the
  lid is open and the window on the MacBook's display (#716; so far only QEMU's tests show that
  step: the M1 row with the built-in switched off ended before it came back, and no real lid
  row has run).
  Skip the notch (off by default, either full screen): `omacvm notch --vm NAME --skip on|off`,
  at once in a running VM; `--json` says `skip` and `skip_ready` (the VM's bar can do it).
  Full-screen apps use the notch strip (off by default, Full screen including notch only, #890):
  `--apps on|off`, at once in a running VM; `--json` says `apps` and `apps_ready`.
- **OmacVM cannot get into the VM**: `omacvm apply --vm NAME`. Exit 3 with a
  command in the message = the person runs that command once in the VM's
  terminal (it adds OmacVM's SSH key), then apply again. An OmacVM.app VM
  that knows only another Mac's key: starting it once in the app does the same.
  An OmacVM.app VM folder copied to another Mac has none of that Mac's helpers
  and the other Mac's token: the app says so before a start and offers Update
  VM (`omacvm apply --vm NAME` does the same); `omacvm check` says it in its
  "Mac setup" line.
- **Update**: `omacvm update` (all running OmacVM VMs) or `--vm NAME`.
- **A Parallels, UTM or VMware Fusion VM** (retired in 3.4.0): `omacvm vms`
  lists it as retired; every command on it exits 3 with the move text
  (`--json`: `"error": "route-retired"`); `update --vm` on it (also its control
  centre's update job) first brings only the Mac's helpers up to date, so they
  stop serving it at once. Help the person move: `omacvm build`,
  then copy their files (README, the retired-routes section).
- **Something is off**: `omacvm check --json`, then section 7 below.

## 1. Definition of done

A build is done when all of this holds:

1. The VM is in OmacVM.app's VMs folder (`omacvm vms`) and boots to SDDM /
   the Omarchy desktop from its NVMe disk; GRUB default entry = stock
   `linux-aarch64`, or `linux-aarch64-thp` when the memory-optimized kernel
   was chosen (`--thp-kernel`).
2. `ssh -i ~/.ssh/omacvm root@<ip>` works (key only; ufw allows 22 from the VM
   network's /24).
3. `/etc/omacvm/env` names the VM type, the Mac's address, the VM's name
   (`OMACVM_VM_NAME_B64`) and the feature choices (`OMACVM_FEATURE_<name>=on|off`, every feature of
   `src/features.tsv`); `/usr/local/share/omacvm/VERSION` = `src/VERSION`;
   `omacvm check --vm <name>` passes.
4. Display: in full screen (Virtual-2, ... at each display's size
   and scale) while "Use external displays" is on (with one display switched
   to macOS and a Mac app in front, a move over the VM on another display
   still moves the VM's pointer, without taking the keyboard:
   `omacvm-cocoa-pointer-hover*.patch`, ADR 0015's addendum); `omacvm-displays status`
   in the VM shows the switch, the Mac's arrangement and Hyprland's outputs;
   `$XDG_RUNTIME_DIR/omacvm/builtin` names the MacBook's output, which
   Omanotch (NOTCH, the parked bar) follows.
5. On the Mac: `lsof -nP -iTCP -sTCP:LISTEN` shows 47830 (Gestures) and 47831
   (Bridge) on 127.0.0.1 (and 192.168.77.1 with the fast network);
   `launchctl list | grep omacvm` shows bridge and gestures.
6. In the guest as the desktop user: `omacvm-bridge state` prints the Mac's
   Wi-Fi with an SSID (Location Services granted), `omacvm-bridge audio` the
   Mac's devices, `omacvm-bridge bluetooth` its Bluetooth devices; the bar
   shows `omacvm.bluetooth`, `omacvm.wifi`, `omacvm.audio`,
   `omacvm.workspaces` in the slots of the stock widgets.
7. Changing Omarchy's background sets the Mac's wallpaper (bridge log
   `/wallpaper from …`).

## 2. Environment

| Requirement | Value |
|---|---|
| Host | Apple Silicon (M1 or newer), macOS 15+ (verified 15.7.4, MacBook Pro M4 Max) |
| Tools | A checkout: Xcode Command Line Tools (swiftc, clang, swift, python3, git). OmacVM.app's own omacvm: none (it carries python3, its Mac helpers and the Swift answers: `src/lib/tools.sh`); never run a Command Line Tools stub (`/usr/bin/python3`, `swift`, `git` ...) on its route: on a Mac without them each one opens macOS's install window (`src/tests/no-clt.sh`) |
| Network | ~1.4 GB try-omarchy download (live installer) + Arch Linux ARM and Omarchy packages |
| Disk | ~30 GB free for the build (peaks about 25 GB) on the VMs folder's drive (`src/lib/space.sh`); the VM's disk is expanding and grows as it is used |

## 3. Repository map

The root holds only the entry points (`omacvm`, `install.sh`), the docs and
`docs/` (graphics, route pages, benchmarks, findings), and `app/` (OmacVM.app, its own
build); everything else lives in `src/`: the commands in
`src/cmd/`, one folder per feature, and the install plumbing (`guest/`, `mac/`,
`lib/`, `vm/`). Keep it that way: a short root keeps the README near the top on
GitHub.

| Path | What |
|---|---|
| `omacvm` | The command: dispatches to `src/cmd/*.sh` (`build`, `apply`, `check`, `vms`, `update`, `resources`, `features`/`enable`/`disable` → `features.sh`, no command → `home.sh`, the menu; without a terminal it prints the help, exit 2). Resolves its own symlink, so it works from the PATH |
| `install.sh` | Bootstrap: clones to `~/.omacvm` (or links the clone it runs from), symlinks `omacvm` into Homebrew's bin (else `~/.local/bin`), starts it on `/dev/tty` (works piped from curl) |
| `src/VERSION` | OmacVM's version; copied into the VM with `src/` (what `omacvm vms` reports per VM); also OmacVM.app's version |
| `app/` | OmacVM.app (`git subtree` of the former omacvm-app repo, history kept): `app/` the launcher (Swift, `swift build`), `runtime/` QEMU's build scripts and patches (GPL-2.0: this public repo is the source offer), `scripts/create-vm.sh` (the build the app and `omacvm build --vm-type app` run), `scripts/build-app.sh` (takes `src/` as committed; `--release` needs a clean tree; the commit goes into Info.plist `OmacVMCommit`), `scripts/sign-app.sh` (build-app.sh's signing: Developer ID with `OMACVM_SIGN_ID`, else ad hoc; `release.sh` signs an app built on another Mac with it), `scripts/package-release.sh` (`dist/OmacVM-<version>.zip` + `.sha256` for the GitHub release `v<version>`). Its own README and THIRD_PARTY_NOTICES |
| `src/lib/app.sh` | OmacVM.app from the Mac: its VMs (`app_list`, `app_ip`, `app_start`), the installed app (`app_bundle`: the app whose omacvm runs, else OmacVM.app by name, then a renamed install, test/bench/RC/lane copies last, the newest within each; `app_boot_app`: never an app older than the VM's `omacvm-version`, never while another copy of the app is open: it would take the start), `app_create`, and the download (`app_published`, `app_install`, `app_install_cmd`; curl sets no quarantine) |
| `src/net/mac/` | The fast network for OmacVM.app (feature `fast-network`, opt-in): `omacvm-netd.c`, a root daemon (launchd socket `/var/run/org.omacvm.netd.sock`) that gives OmacVM.app's QEMU (`-netdev stream`) one isolated vmnet shared-mode interface per connection on its own `192.168.77.0/24` (macOS's default `192.168.64.0/24` refuses isolated interfaces while another VM app uses it) after checking the caller's user and code signature, with a back-off after vmnet failures (each failed start leaks a descriptor in macOS's InternetSharing), and a VPN NAT: while a VM is on it, NAT for networks macOS's sharing does not cover (a VPN connected later) in its own pf anchor `com.apple/org.omacvm.netd` (routing socket, `pfctl -E`/`-X` reference, state `/var/run/org.omacvm.netd.nat`); `install.sh` installs the copy built and signed inside the app (`Contents/Library/LaunchServices`, by `build-app.sh`; built here only for older apps), `--status` (+ `vpn-nat: IF` line), `--remove` (this Mac user; the service when none is left), `OMACVM_ADMIN_PROMPT=gui` for macOS's password dialog (the app's Fast network button, its question before a start, `FastNetwork.turnOn/turnOff`), `=none` for everything the Bridge runs for a VM (never root, exit 3); `--protocol` (`NETD_PROTOCOL`): an installed daemon of the same protocol serves a newer app (`KNOWN_BUILDS` for builds without it); `test.sh` offline tests. For app VMs the VM's `fast-network` file is the switch (button, apply, check). The app picks vmnet or slirp per start (`FastNetwork.swift`, `logs/network`) and swaps to a hot-plugged user-network card and back while the VM runs (`Runner.watchFastNetwork`); `app_ip` then finds the VM in `/var/db/dhcpd_leases` by the MAC on the running QEMU's command line (`app_vm_mac`), never the `fast-network` file (the next start's switch) |
| `src/lib/version.sh` | OmacVM's version order (`version_cmp`, `version_lt`: 3.0.10 > 3.0.9, a pre-release older than its release) and the downgrade guard (`omacvm_downgrade`): `apply`, `enable`/`disable` and `update` stop with exit 3 before changing anything when the VM has a newer OmacVM than the omacvm that runs (an old `~/.omacvm` checkout beside a newer OmacVM.app, #233); `--allow-downgrade` goes back on purpose. The `omacvm` entry script warns when OmacVM.app is newer than the checkout that runs (`omacvm_app_newer`). `src/tests/version-guard.sh`. `src/lib/follow-release.sh`: install.sh's `~/.omacvm` (`git config omacvm.follow release`; unset on main = an install before 3.0.9) follows releases, not `main` (#291): `update` and `install.sh` move it to GitHub's latest release tag, or OmacVM.app's version when newer, only forward and only to a tag that has this file; local changes, `omacvm.follow ref` (`OMACVM_REF`) or another clone: never moved. `src/tests/follow-release.sh` |
| `src/features.tsv` | **The feature list**: name, default (`on`/`off`/`notch`/`laptop`: on with a battery), sides, tags (`experimental`, `slow`, `notch`, `laptop`, `app-only`), needs, title, summary. `feature_default`/`feature_available` in `src/lib/features.sh` turn defaults and tags into on/off and reasons (with `NOTCH` and the VM's `TYPE`). Read by `src/lib/features.sh` (Mac, bash 3.2), `src/guest/install.sh` (VM), `features.sh`; a new feature also needs its case in `build.sh` (`feature_flag`, question), the VM installer and the checks |
| `src/lib/vm.sh` | Finding VMs (`vms_list [NAME]`: OmacVM.app's VMs, then the retired ones of `src/lib/retired.sh`), `vm_type`, `resolve_vm` (no name: the app's "Omarchy", else its only running VM; it starts a stopped VM only for a change (`start`) to a VM named with `--vm`, never one picked by default; a retired VM: exit 3), `vm_probe` (user, version, env, features set up before 2.0), `ssh_setup_command` |
| `src/lib/retired.sh` | The retired Parallels, UTM and VMware Fusion VMs (3.4.0): `retired_list [NAME...]` (from OmacVM's own records only: the UTM names it saw with a pinned host key, and for a NAME asked about a Parallels or Fusion VM with a pin; no `prlctl`, no Fusion library or `.vmx`: #884: macOS kept the Bridge's run from a `.vmx` in ~/Documents, and the error broke its VM list; nothing is read, run or started), `retired_stop` (the one text, `--json`: `route-retired`, exit 3). Tests: `src/tests/retired-routes.sh`, `src/tests/no-retired-routes.sh` |
| `src/cmd/build.sh` | Nothing → finished VM. Interactive questionnaire (`src/lib/setup.sh`, bash 3.2, reads `/dev/tty`): OmacVM.app (a missing one is downloaded after asking: `OmacVM-<version>.zip` of this OmacVM's GitHub release, checked against the release's signed `OmacVM-appcast.json` (SHA-256, size, Developer ID teams), into ~/Applications; no zip for this version: exit 3; `--yes`: exit 3 with the command), VM name if taken, resources Low/Balanced/High/Best (`tier_values`: Best leaves max(8 GB, ¼) for macOS + GPU), one checklist of every feature in `features.tsv` (defaults on, experimental ones marked), user/full name, summary, password. Options: `--vm-type app --vm-name --resources --cpus --memory-gb --disk-gb --home-gb --user --full-name --hostname` (`--vm-type parallels|utm|fusion`: exit 2, retired), `--feature NAME=on|off` / `--FEATURE` / `--no-FEATURE`, `--yes --dry-run --plan --json`; `OMACVM_PASSWORD` for `--yes`. New VMs are Omarchy 4.5 stable (`omarchy_route`; omarchy-mac 4.0 only with `OMACVM_TEST_OMARCHY=4.0`, tests; `src/tests/omarchy-route.sh`). Ends with one `apply` call (Mac side, VM side, Omanotch). vm.env into OmacVM.app's VMs folder (`app_vms_root`: ~/OmacVM unless set in the app; `app_vms_roots` also lists older folders and the old hidden one), the app's own `Contents/Resources/scripts/create-vm.sh` builds the VM (password on stdin), then the same `apply` |
| `src/cmd/check.sh` + `src/guest/check.sh` | Read-only feature check, Mac side then guest side over SSH (`bash -s` of `src/guest/check.sh`, so it works on VMs with an older copy). One line per feature, exit 1 on any FAIL (WARN = works on a fallback, e.g. an app VM's Vulkan on MoltenVK because KosmicKrisp could not run; it does not fail the check); `--json` (guest side `--tsv`) with `needs_human` and `feature` (the `features.tsv` name, "" = general; set with `FEATURE=` before the lines) per check; `--mac-only` skips the guest. Add a line here for every new feature |
| `src/cmd/apply.sh` | OmacVM onto a running VM (a stopped one is started only when named with `--vm`, else exit 3): reads the VM (`vm_probe`), merges `--feature` changes (dependencies via `features_fix`), installs the Mac side those features need (`src/mac/install.sh --quiet`, `--omanotch` with that feature), copies the bridge token, the VM's control key (control-centre on), an app VM's folder SSH key (`src/guest/ssh-key.sh`: the user's `~/.ssh` written as the user, never as root) and `src/` to `/usr/local/share/omacvm` (unpacked beside the old copy, swapped in when complete; same layout there, without `src/`), runs `src/guest/install.sh` with every feature explicit. `--reinstall F` repairs one feature (its Mac helper with `--force-app`, `guest/install.sh --only F`); `--transaction` (the control centre's jobs) goes back to the old copy and features on failure and exits 4; `--yes` asks nothing. No SSH access: exit 3 with the command for the VM's terminal; another SSH host key than the one remembered: exit 3 (`--reset-host-key` after a rebuild) |
| `src/cmd/gestures.sh` | `omacvm gestures`: OmacVM Gestures' Mac-wide settings for every route, the same keys as the app window and the control centre (`/omacvm/settings/gestures` on the Bridge): `escape pointer\|all` (`EscapeSwipe`; `focused` and `display` are aliases of `pointer`), `swipe-out on\|off` (`SwipeOut`, #342), `mouse-swipe 3\|4` (`MouseSwipeFingers`), `--json`; the test identity's domain with `OMACVM_TEST_IDENTITY=1`. Test `src/tests/gestures-settings.sh` |
| `src/cmd/graphics.sh` + `src/lib/graphics.sh` | `omacvm graphics`: OmacVM.app's Graphics setting (the VM folder's `graphics` file: opengl, vulkan, auto). The same rules as the app's `Graphics.swift` (Automatic: Vulkan on macOS 26+ with KosmicKrisp in the app and the VM's Venus driver there, `venus-ready` from apply; the Venus host memory window from the memory plan); `src/tests/graphics-setting.sh` checks both agree |
| `src/cmd/notch.sh` + `src/lib/notch.sh` | `omacvm fullscreen` / `omacvm notch`: OmacVM.app's full screen including notch per VM (the app's Start in picker with `startFullScreen`) (the VM folder's `notch-mode` file: `fullpanel`, none = native; FullPanel, experimental, #339, ADR 0044). The same rules as the app's `NotchArea.swift` (FullPanel only with the setting, "Start in full screen", a notch and `fullpanel-ready` from apply with Omanotch on; else native and why; the notch: now, or with no built-in display online the one the app remembered for this Mac, `notch_mac_state` = `mac-notch builtin` + the app's `builtinNotch`, #716); qemu.log `OmacVM: notch area: ...` per start, QEMU's `omacvm: full panel: strip covered|strip lost|display change:|strip not back` (check reads them: ok, warn, warn until "strip covered", warn with "leave full screen and enter it again", or the menu bar setting for "menu bar always shown"); after a display change (the built-in gone and back) the strip comes back once the displays settle, one checked AppKit relayout of the tile, at most 3 per display change, each new one its own (`omacvm-cocoa-fullpanel-retake*.patch`; "strip taken again ..." not read by check; a Split View tile's shape always stays lost; `app/runtime/Tests/display/test-fullpanel-retake.sh`, `src/tests/fullpanel-check.sh`); a full screen on a display without a camera housing is a check skip; the main window entering full screen on one (the lid closed at the start) is armed late and takes the strip the same way once on the MacBook's display, only on the panel size its notch was measured on (`OMACVM_FULLPANEL_PANEL`; `omacvm-cocoa-fullpanel-late-arm*.patch`, `test-fullpanel-late-arm.sh`, ADR 0044's #716 section). A FullPanel start: `OMACVM_FULLPANEL=1` for QEMU (`omacvm-cocoa-fullpanel*.patch`), SMBIOS `omacvm.fullpanel=LxRxHxWxD` (Mac points) into host.env, no Omanotch link; notchcast's unit skips the boot, Omanotch's bar (patch v34) sits in the strip of the built-in output (hidden: see-through, still reserving the strip, so the wallpaper shows there). Every Omarchy scale there (#355): the VM's display agent sends `{"scale": s}` (Omarchy's `omarchy_monitor_scale`, or the panel button just pressed: `omacvm-displays scale`, which waits for the new size, then writes `omarchy_monitor_scale` (Omarchy's clean value for that size) and runs display-sync; never Omarchy's command for Virtual-1: Omarchy 4.5's `persist_scale` writes its own one-line rule `hl.monitor({ output = "Virtual-1", mode = "preferred", position = "auto", scale = S })`, whose `preferred` mode undid the Mac's size; that exact rule is read as Omarchy's scale by display-sync, `omacvm_app.lua` and the agent, and the agent moves it into the local at its start; any other rule naming an output stays the user's, #738); QEMU gives the guest the panel's size rounded up to the next size that fits (`omacvm-cocoa-fullpanel-scale*.patch`, at most 7 px more), shown scaled onto the panel, and keeps the scale in the VM folder's `fullpanel-scale` (1/120 steps) for the next start. Test builds: `OMACVM_TEST_NOTCH_GEOMETRY` (a made-up notch on the mini). `src/tests/notch-setting.sh` checks both sides agree. Skip the notch: the folder's `notch-skip` (`--skip on\|off`), `notch-skip-ready` from apply; the app's Runner passes a change to a running VM within seconds (NotchSkipLive), the bar (patch v34, `notchSkipPlace`) lays out only bars with a notch role; Omarchy's hidden indicators open where they are when they fit there, else left of the housing (`peekAt`, a Translate on their hidden block; their slot then lies under its neighbours); decisions stick until a width is 12 pt past the edge; Omarchy 4.5's tray counts with its drawer open (it grows as the drawer slides; placed by the width of the moment it jumped over the housing mid-slide and back, v39; in the centre section too: `CenterBox.notchRest`) and the right side's overflow keeps clear of the room 4.5's indicator peek opens into left of the housing (`notchBeside`'s third number; the peek takes the hover of what lies there); tests: `test_bar_patch.py` Matrix, TrayBesideTheNotch (every MacBook, macOS size and Omarchy scale) |
| `src/cmd/resources.sh` + `src/lib/resources.sh` | `omacvm resources`: a VM's CPUs and memory, read (`res_get`) and changed (`res_set`) as `CPUS`/`MEM_MB` in the VM folder's vm.env. Tiers and limits from `src/lib/setup.sh` (`mac_specs`, `tier_values`), as the build. Memory above the Best tier (`tier_best_mem`): a `Warning:` line and `"warning"` in `--json` (`mem_warning`, also `omacvm check`'s "Activity Monitor" row; the words of OmacVM.app's `ResourceLimits.warning`), never a change. Refuses a name twice in the VMs folder; a retired VM: exit 3. Test: `src/tests/resources.sh` (fixtures and a stand-in 16 GB Mac) |
| `src/cmd/features.sh` | `features` (list, `--json`, or a checklist in a terminal: `src/lib/checklist.sh`, the alternate screen drawn whole on every key and size change, every row cut to one line, a long list scrolls; `src/tests/features-checklist.sh` in a pseudo-terminal, #292), `enable`/`disable`; changes go through `apply.sh` |
| `src/cmd/update.sh`, `vms.sh`, `home.sh` | `update`: git pull (clean clone only, then re-exec), Mac side as installed (Omanotch included; also for `--vm` naming a retired VM, which then exits 3 untouched; a VM whose move to Omarchy 4.5 is not over: `--vm` stops (exit 3), else it is skipped), OmacVM.app when installed and older than `src/VERSION` and that zip is published (in place, its install name kept; not while the app or one of its VMs runs), `apply --no-mac` on every running OmacVM VM. `vms`: table or `--json`. `home.sh`: the menu |
| `src/mac/install.sh`, `src/mac/uninstall.sh` | Mac side: bridge, gestures, Omanotch (uninstall also removes the retired Parallels clipboard helper `clip-in` of 3.3 and older) (`--omanotch`, its own `mac/install.sh`); an app whose sources and options are unchanged since its install is skipped (stamps in `~/Library/Application Support/omacvm/installed`, `--force`). `--status VM_DIR` installs nothing: is this Mac set up for that app VM (`src/lib/mac-setup.sh`) |
| `app/scripts/move-vm.sh`, `src/lib/omarchy-move.sh` | OmacVM.app's Move to Omarchy 4.5 (app only, D9: no `omacvm` command): `move-vm.sh VM_DIR plan\|run\|undo\|delete-backup\|keep\|settle\|status`, the VM off. `run`: 1 the Mac's checks (APFS by a test clone, free = disk.img's allocated bytes + 10 GB reserve + 4 GB downloads, no disk job), 2 shut down (the app powers a running VM down first), 3 the backup (`cp -c`), 4 a headless start and apply (`OMACVM_MOVE_RUN=1`, kernel kept; SSH key fix as Update VM), 5 the guest's `omarchy-move.sh preflight --json`, `start`, `status --json` every 8 s (plutil reads it; a part over 30 min, downloads/switch/update 90, is asked to stop), 6 a restart into the new system (the move replaced the running kernel's modules), then apply again, 7 another restart, check `status` done and `record` 4.5 (written to `omarchy`), 8 shut down; the guest's `/var/log/omacvm-move-45.log` and `omacvm-system-update.log` are copied to `logs/move-4.5.log` and `logs/move-system-update.log`. Each apply's output is `logs/move-apply.log`, the nine before it `move-apply.log.1`-`.9` (#771); its reason takes apply's last `ERROR:` or `error:` line (the copy names its failed part). The app gone mid-move (crashed, killed): the script stops at the next safe point; the journal's `boot` (kern.boottime) keeps a pid from before a restart from counting as a running move. The script itself killed (an app crash that takes it, a logout) leaves its headless QEMU running (`qemu_pid` in the journal): `settle` (the app at launch for every VM and when the window shows one; `run`, `undo` and `keep` before they act) finds only a process with this VM's disk and the move's serial console (`logs/move-console.log`), asks the guest to stop at a safe point and asks its `status` again until its move no longer runs (3 minutes, 16 inside the package switch: never a shutdown while it switches; a guest that does not answer from step 5 on, its last polled word (`guest_state`, `guest_phase`) not over, gets its own stop time too: the shutdown waits 960 s, `OMACVM_MOVE_SWITCH_SECONDS`, before QEMU is ended, as does the move's own shutdown when SSH does not take it), takes the guest's last word (`commit_started`, `resumable`, both ways) into the journal, then shuts it down over SSH and by ACPI and ends it if it does not go; the card says "Stopping the move" meanwhile (`settle_pid`), then Resume or Undo. The guest's word decides Resume: when the Mac did not hear its last word after the switch began (the VM stopped or went silent while the last poll said "inside the switch", or the journal still says running after a power loss), the journal has `ask_guest=1`, the card offers Resume, and Resume boots the VM and asks `status --json` before anything changes (also on every Resume from step 5 on): resumable true goes on, false is Undo only. A VM stopped at GRUB's prompt (`grub>` on its console) fails at once, Undo only (`no-boot`). After every boot or restart each call to the guest is tried again while ssh itself fails (exit 255), the VM runs and shows no GRUB prompt, for up to 120 s (`OMACVM_MOVE_SSH_SECONDS`; apply-vm.sh's first SSH likewise with `OMACVM_APPLY_SSH_SECONDS`, one try when unset): a VM can let SSH in once after its boot and then not for a moment (v340-m2 kill-pre); the reason says ssh's own word (`ssh_why`), a failed apply its own ERROR line. A restart (steps 6 and 7) counts once the VM answers with a new boot id. Exit 4 from the guest's preflight or start means go on later: the network, or `pacman-busy` (another pacman in the VM, contract v5; exit 3 on a first run, also Resume), whose reason does not send the person to the network. Right before step 5 sends `start` the journal's `guest_state`/`guest_phase` from an earlier run are cleared, so a settle after a crash before the first poll gives the guest its 960 s. A VM still going away is waited for (30 s, `OMACVM_MOVE_GONE_SECONDS`) before a refusal; reasons never carry process lines (`logs/move-in-use.log` has them). Journal `move-4.5` per step; Resume reruns from 1 (the backup kept, preflight skipped once the guest's package switch began, the guest's move skipped once its own status says done); a failure inside that switch, as the guest says, is Undo only. The app's own update waits while a move runs, also between its VM starts ("The move to Omarchy 4.5 runs", `MoveFiles.running`); `VMDisk.change` and the disk jobs at a start refuse while the journal is open. `undo`: only a finished backup (`backup_at`): the journal says `undoing` first (cut off there, the card offers only Undo: no Resume on a backup whose EFI vars may be back already, no Keep or Delete), the records back, vm.env's DISK_GB only, efi-vars.fd, then rename() of the backup's disk.img over the live one (the commit point), the journal, the folder (cut off and run again: still right); a backup cut short in step 3 is only removed. `keep`: only once the guest said its package switch is done (`guest_switch`, its status's `switch`, taken at every poll and last word; the card: `OmarchyMove.canKeep`): before that the VM is between 4.0 and 4.5, Resume or Undo; a kept VM without its backup that is not on 4.5 gets the card (and `run`) again. apply tells a kept VM (journal kept or done-final: the guest's `omarchy-move.sh keep`, after the copy) and stops at once (exit 3) on an app VM whose guest says `pending` (the probe's `OMACVM_MOVE_PENDING=1`), except the move's own apply (`OMACVM_MOVE_RUN=1`). `delete-backup`: only on the person's click (sheet with the size: APFS private bytes of the clone, `getattrlist` ATTR_CMNEXT_PRIVATESIZE, = what rm frees, measured on the mini; right after a move it is near 0: btrfs writes new blocks, the old ones stay shared until Omarchy's discard frees them in the VM). Storage's "Size on the Mac" counts the backup at those bytes. While the journal is open (running, failed, interrupted, undoing), Start, Update VM, disk changes, a move to another drive and apply/update (exit 3, `move_open`) wait; a backup also holds back a shrink and a move to another drive. `build-app.sh` installs it (`src/tests/app-scripts.sh`: every script the app runs is in it). Test `src/tests/app-move-vm.sh` (stand-in QEMU and guest) |
| `src/lib/bridge-lookup.sh` | `omacvm check`'s "Bridge finds this VM" line (#884): what OmacVM Bridge itself gets when it looks the VM up (its own run of `omacvm vms --json`, a program of its own to macOS), not what the terminal gets. Asks the running Bridge as OmacVM.app's relay does: `GET /omacvm/updates` for that VM on `relay.sock` with the relay key, a request every Bridge with that socket knows (no new one, nothing new for a guest). Asked again while the Bridge says it is looking (30 s) or refuses (12 s: its next look). fail with the Bridge's reason, and its log's last "gave no list" of 10 minutes except with `--mac-only` (what the VM's control centre gets: that line can name files on the Mac); skip without the socket, on 404 or another protocol. `src/tests/bridge-lookup.sh` runs it against the Bridge's own `control.swift` (`src/bridge/mac/tests/lookup`) |
| `src/lib/mac-setup.sh` | What a VM needs from the Mac it runs on: one map of features to Mac helpers (`mac_helper_of`, `mac_helpers_needed`; `apply` installs by it), the VM folder's `mac-setup` record (`mac_setup_write`: a hash of the Bridge token apply gave the VM; a Mac moved with Migration Assistant keeps its token) and `mac_setup_state DIR`: ok, none, setup (helpers missing, not running, too old, or the VM set up on another Mac: another token, or no record and no control centre key here; fix Update VM, or the app first for a VM with a newer OmacVM), login-items (installed, launchd does not load it), permission (a helper waiting for Accessibility/Input Monitoring over 60 s; one macOS started without a log gives none). Read by `src/mac/install.sh --status` (OmacVM.app before each start: `MacSetup`, `MacSetupAsk.swift`, the question with Update VM or the System Settings pane, Later per VM and app version, the window's red notice and the header's Update VM, qemu.log `OmacVM: Mac helpers: ...`; test hook `OMACVM_TEST_HELPERS_ANSWER=update\|later`) and `omacvm check` ("Mac setup"). Test `src/tests/mac-setup.sh` |
| `src/guest/install.sh` | Guest side, root, idempotent. Takes `--vm-type app` only (a retired type: exit 2), writes `/etc/omacvm/env`, runs the features and OmacVM.app's own parts. `default-keyring.sh` (also run by the prebuilt first boot): Omarchy's default keyring (no password) for a home without keyrings (restarts a running gnome-keyring, which would not see it), never another default for a home with its own; check line "keyring"; `src/tests/default-keyring.sh`. `shell-colors.py` (every route, #376): Qt 6.12's QtQuick has a `Color` singleton that hides Omarchy's (`qs.Commons`) in every file importing plain QtQuick, so the shell draws empty; it imports QtQuick 6.11 (marked `// omacvm #376`) in Omarchy's shell files and the user's plugin clones that use bare `Color`, only on a Qt with that singleton (else the marked lines go back), again from the pacman hook `zz-omacvm-shell-colors.hook` after Omarchy or Qt updates; check line "shell colours" (the colour errors in the running shell's log); `src/tests/shell-colors.sh`. OmacVM's own QML reaches Omarchy's Color as `Commons.Color` (`import qs.Commons as Commons`; also the row omacvm.monitor adds). Upstream Omarchy says `Commons.Color` itself from October 2026 (omacom/omarchy#14553): its files are left as they are, clones of older plugins still get the import (#14672). `omarchy-targets.sh` (every route, omacom/omarchy-mac#741): omarchy-mac's installer and omarchy update ask Omarchy's repo for `omarchy/hyprtoolkit` and `omarchy/hyprland-guiutils`, which it has not built for ARM since 2026-10-18 ("target not found"); a marked block in `arm-package-sources.sh` leaves out the targets the synced `[omarchy]` repo lacks (Arch Linux ARM's builds, same sonames, fill in; repo list unreadable: upstream's targets), and adds each versioned dependency of the repo's `hyprland` that the repo has (`aquamarine>=0.16.0-1.2` since 2026-12, Arch Linux ARM has 0.16.0-1: without it omarchy update stopped with "unable to satisfy dependency"), in `/usr/share/omarchy` from `--hook` and the pacman hook `zz-omacvm-omarchy-targets.hook`, in the installer's checkout only for the install (`omarchy-install.sh`; `build.sh` and `create-vm.sh` copy the script in first); `src/tests/omarchy-targets.sh`. `hypr-vm.sh` (every route, #630): `omacvm_vm.lua` in `~/.config/hypr`, required from `hyprland.lua` (the file first, then the line: one reload), Hyprland settings every route needs, each with why and when it can go; now Hyprland 0.57's `quirks:skip_non_kms_dmabuf_formats` off (virtio-gpu's plane takes XRGB8888 only, so the on default left apps no format with alpha), only when `hl.get_config` says the key exists and is on and the user's files do not name it; check line "transparent panels"; `src/tests/dmabuf-alpha.sh`. `system-update` takes OMARCHY_PATH as Omarchy's env-bootstrap does (dev link in `/etc/omarchy.conf`, else the package; the home checkout only without the package) and runs it under bash: `script(1)` starts `$SHELL -c`, and a login shell's startup files can reset OMARCHY_PATH/PATH (#742) |
| `src/prebuilt/` | Prebuilt VMs (`docs/prebuilt.md`): `make-image.sh app [build generalize package repack upload clean]` makes one (the app's `create-vm.sh`: placeholder user `omacvmuser`, nothing of the Mac), `guest/generalize.sh` strips it in the VM, `guest/omacvm-firstboot` + its service (before SDDM: grows the disk, user from the OMACVM-SEED ISO or console questions, home from `/var/lib/omacvm/prebuilt/home`), `guest/first-update` (the first `apply` of such a VM runs it before the features: Omarchy's own update via `guest/system-update`, as the image's package list is as old as the image and the mirrors keep only the newest versions; a new kernel restarts the VM first), `lib.sh` (lookup on GitHub releases `prebuilt-*`: newest image, same major, version up to ours; download, unpack the disk, seed ISO), `unpack.py` (the disk out of the tar stream: full size first, every write inside it, so APFS never fills a gap with zeros; bounded by free space and the image's data; `tar -xS` and `dd conv=sparse` sometimes took 61 GB; tests lower the free space it and the space check see with `OMACVM_TEST_FREE_FILE`, never by filling a volume), `manifest.py`, `sha512crypt.py` (`$6$` hash, for the app). `make-image.sh app` runs the app's `create-vm.sh` with `OMACVM_CREATE_IMAGE=1`, headless, disk.img only ( `OMACVM_PREBUILT_APP=/path/OmacVM.app`: that app's own scripts and runtime instead of the checkout's runtime build), `app/scripts/prebuilt-vm.sh` (the app's twin of `create-vm.sh`: download, unpack, seed, headless first boot, apply) |
| `src/vm/base-install.sh` | In the live system: GPT + btrfs on the NVMe disk, pacstrap, locale/keyboard/user, GRUB. Pacstrap takes Omarchy's Arch Linux ARM snapshot (`arm-stable-mirror.omarchy.org`, no `[aur]`), so base and Omarchy 4.5 match (`OMACVM_OMARCHY=4.5`). With a home disk (the disk whose serial is `omacvm-home`, ADR 0077): xfs on that whole disk at `/home`, no `@home`, `xfsprogs`, and `GRUB_DISABLE_LINUX_PARTUUID=false` (the first boots have no initramfs, and two NVMe disks swap their names between starts) |
| `src/vm/omarchy-install.sh` | In the new system: Omarchy 4.5 from its packages as its ISO sets a machine up (omarchy-settings, omarchy + `omarchy-pkg-defaults aarch64`, `omarchy-apply-system`, `omarchy-provision-user --force`), channel stable, through `omarchy-move.sh` (keyring, repos, pacman); GRUB, kernel and disk stay `base-install.sh`'s; platform must be `aarch64`; SSH rule for the Mac's network. Tests only (`OMACVM_TEST_OMARCHY=4.0`, `omarchy_route`): omarchy-mac 4.0's `install.sh --channel $OMARCHY_MAC_CHANNEL`, unattended, for the move matrix's 4.0 bases (`create-vm.sh` sets the channel: `stable` if omarchy-mac has published that release, else `rc`, `omarchy_channel`). An existing VM keeps the lane its pacman.conf names |
| `src/guest/omarchy-move.sh` | Omarchy 4.5 (merges omarchy-mac into Omarchy) on Omarchy's own aarch64 repos: new OmacVM.app VMs and the move of a 4.0 VM. Repo files and Omarchy's package key are 4.5.0's, byte for byte, in `src/guest/omarchy-45/` (platform `aarch64`: never the aarch64-apple files, no omarchy-mac lane, no second mirror; a file the snapshot lists but lacks: the lists again, one more try, then that exact file from Arch Linux ARM into the cache, `pacman` subcommand). The move (root, `/var/lib/omacvm/move-4.5/` journal, unit `omacvm-move-45`): `preflight --json` (refuses with a code: already-moved, not-omarchy-40, apple-platform, not-qemu, pacman-busy, low-space, guest-old, repos-unreachable ...), `start`, `run`, `status --json`, `stop`, `record`; steps protect (`src/guest/keep-explicit`: the keep list `src/guest/keep-packages.txt` and everything it depends on in pacman's database now, marked explicit: 4.5 removes orphans on every update; also at the end of every `guest/install.sh` on 4.5 and around `system-update`), initramfs, keyring (a new one: Arch Linux ARM's + Omarchy's key; omarchy-mac's out), repos, download, commit (omarchy + omarchy-settings with the whole system, `-Suu`, obsidian for obsidian-appimage; omarchy-mac 4.0's `@factory` subvolume removed after it with every subvolume inside it, or Omarchy 4.5's Factory Reset would go back to 4.0; one that cannot go stays with a warning, never stops the move; cut off in here: `status` says `switch` cut-before (runs again), cut-done (pacman wrote it all: the same packages again from the cache, then on) or half (Undo only), read from pacman's database; another pacman never counts as the move's; a unit stop signals only the move, never pacman), platform (omarchy-hw-platform = aarch64), mpv, vulkan, kernel (modules, initramfs, DKMS, GRUB), update (`system-update`), report (`result.json`: removed, foreign, the user's own pacman.conf lines). Exit 0/1/2/3 refused/4 run again. OmacVM.app drives it (`app/scripts/move-vm.sh`, backup and Undo on the Mac). `guest/install.sh` refuses while it runs; while a move that began is not past its switch (`pending`) it changes nothing: exit 0 for the move's own apply (`OMACVM_MOVE_RUN=1`, a Resume's Update VM), exit 5 for any other (apply records nothing), and `system-update`, `pkg-add` and the Venus build change no package. `keep` (apply, while the Mac's journal says kept or done-final): a move stopped after its switch is over in the VM (`kept`, status `kept`, check reads 4.5); before the switch is done it refuses (exit 3: Resume or Undo). Test: `src/tests/omarchy-move.sh` |
| `src/vm/progress.sh` | Sent in front of the two above by OmacVM.app: pacman's output -> `{"omacvm_progress": 1, ...}` lines (package n of N, download bytes from the cache size); raw lines as `\| line` for the step log |
| `src/lib/mac.sh` | Mac helpers: `gssh` (SSH with the VM's pinned host key), keys, the Bridge token, `wait_ssh`, `lease_ip` |
| `src/guest/omacvm-omanotch.service` | The omanotch feature: one-shot user unit that runs `/usr/local/share/omacvm/omanotch/guest/install.sh` in the first desktop session (it needs Hyprland running), skipped once `~/.local/bin/notchcast` exists. `src/guest/install.sh` removes notchcast when that copy changed (stamp `~/.local/state/omacvm/omanotch`; Python's `__pycache__` left out, `src/tests/omanotch-stamp.sh`), so it installs again |
| `src/omanotch/` | Omanotch (`git subtree`, history kept): `mac/` (Omanotch.app, Swift; `mac/test.sh` = offline tests), `guest/` (`notchcast`, the bar, background and display panel patches, `notchbar.lua`; `guest/tests` = offline tests). The patches know omarchy-mac's shell, upstream Omarchy's newer one (October 2026: notch floor, a bar thickness per screen, BackgroundMedia, `Commons.Color`), Omarchy 4.5's (bar patch v37: `is_45`; a notch role's window is its strip, the three centre sections around the camera housing, 4.5's peek left of the centre box; a strip click presses the parked bar's twin of the item NOTCH shows there, as each copy's widgets keep their own state, e.g. the update icon; v39: the window maps again when the notch park ends, as the parked 1 px window could keep its size on a 4.0 VM, #727; v43: on 4.5 the NOTCH bar takes `omarchy.workspaces` from the copy's own `widgets/Workspaces.qml` (`workspaces-patch.py`), as 4.5 loads Omarchy's widgets from its registry, not the copy, only for Omarchy's own entry, `notchbar state`'s `workspaces`: copy, omarchy or none, #760) and Omarchy 4.6's (bar patch v45: `is_46`; the bar surface is its strip and settles behind a clear frame, which a notch role's window skips; no `ScreenMoveRemap` (#877), ours remaps; the bar windows' Variants is `panels`; no mist on the parked bar or NOTCH, FullPanel's as deep as its strip; the indicators keep their own hover, and the strip and the bar's hover add theirs, `notchPeekOn`; the background patch leaves 4.6's own late-output reveal as it is): where an anchor differs, each form is listed (`replace_variant`); Omarchy's own files of all four in `src/tests/omarchy-shell` (also `src/tests/notch-wallpaper.sh`, `src/tests/omarchy-shell.sh`). Toasts under the bar (parked: only the gap; OmacVM.app's FullPanel: the strip's height + the gap): the bar's `barSizeFor` (newer Omarchy asks it), `guest/omanotch-notifications.sh` on an older notification service. The bar and background clones follow Omarchy's updates like Omarchy's own plugins (`guest/copies.py`, installed to `~/.local/lib/omanotch`, run by `install.sh`, the user unit `omanotch-copies.service` at each login and from OmacVM's pacman hook `zz-omacvm-omanotch-copies.hook` after an update): Omarchy's new plugin with the patch again, merged three ways (`git merge-file`) with the clone against what was written last (`~/.local/state/omanotch/copies/<name>/written`), shell lines of shell-colors.py not counted; overlap or a patch that does not fit: the clone stays as it is (check WARN `bar copy`); a clone without a record (3.1.11 and older) is made new once, kept first as `~/.config/omarchy/plugins/.$USER.bar.before-3.1.13` when it differed (WARN with the path for 14 days or until deleted; shell-colors.py skips dot folders); the shell restarts and must load it (no errors on its path, the bar's notchbar IPC) or every changed file goes back (`guest/tests/test_copies.py`). Its own README. Work on it here; github.com/gillesgoetsch/omanotch is archived and points here |
| `src/lib/install-plugin.sh`, `src/lib/omacvm-plugins` | Omarchy shell plugin install; validates the copy first, writes nothing when the folder has it already, queues until the shell runs (first login); restarts the shell once when a plugin's files changed. While the session is locked (`src/guest/session-lock.sh`) the copy waits in `~/.local/state/omacvm/plugins-staged/<id>` and `src/guest/restart-shell.sh`'s job after the unlock puts it in place (section 8). Tests: `src/tests/plugin-lock.sh`, `src/tests/restart-shell.sh`, `src/tests/lock-rules.sh` |
| `src/lib/sign.sh` | Signs Mac apps with `designated => identifier "<id>"`, so TCC grants survive rebuilds |
| `src/control/` | Feature `control-centre` (docs/adr/0030-0032): `omacvm` in the VM, a Textual TUI (`omacvm_cc/tui.py`; `state.py` = the pure status rules, `controller.py` = data, `bridge.py` = the client with the Bridge's proof, `report.py` + `collect.py` = report a problem with redaction and a gate, also run by the Mac's `omacvm report` with macOS's python3 3.9, or OmacVM.app's 3.13 on a Mac without the Command Line Tools: keep it 3.9-compatible). `omacvm status [--json]`, `omacvm report`, `omacvm notify` (user timer: one notice per new version unless update checks are off), `omacvm extra-brightness [on\|off] [--json]` (OmacVM.app's Extra brightness over the control port, answered by the app itself: `/omacvm/app/extra-brightness`, `ExtraBrightnessGuest` in `OmacVMWindow/ExtraBrightness.swift`, ADR 0031; only while that VM's window is in front), `omacvm sound [read \| press NAME \| mode NAME GROUP OPTION \| balance PERCENT [OUTPUT] \| allow] [--json]` (the audio panel's AirPlay speakers, headphone modes and balance, answered by the app itself: `/omacvm/app/sound`, `OmacVMSound`, ADR 0076; a read or a press opens Control Center off screen for about a second, so every POST only while that VM's window is in front, and only with its feature bridge on). Guest install (`guest/install.sh`): Textual from OmacVM's own wheels (`vendor/`, pinned with `SHA256SUMS`, unpacked by `omacvm_cc/vendor.py` into the user's `~/.cache/omacvm/python/`; no pacman: a VM older than the mirrors gets every file as a 404), `/usr/local/bin/omacvm`, root socket `omacvm-check.socket` (runs `guest/check.sh --tsv` for the desktop user, nothing read from the caller), desktop entry, a marked row in `~/.config/omarchy/extensions/omarchy-menu.jsonc`, bar plugin `plugins/omacvm.control`. Tests: `tests/` (pytest + Textual Pilot against `tests/fakes.py`), `tests/vm_e2e.py` drives the real TUI in a test VM |
| `src/release/` | Update manifests (ADR 0032): `parts.tsv` (files → parts, first match wins, `core` last), `manifest.py digests|build|parts`, `sign.swift keygen|sign|verify` (Ed25519), `release-key.sh sign|team|teams|spare` (signs with the Keychain key and checks it), `keys.py` (verify on the command line: plain-python Ed25519, either key, kept spares). `omacvm apply` writes the digests it installed to the VM's `/etc/omacvm/installed.json`. Release keys: `src/lib/release-key.pub` (main) and `release-key-spare.pub`, either one signs; documents carry `kind` and `devid_teams`; who holds the private halves and how to rotate: `docs/release-keys.md`. A release: `release.sh` (every step, `--dry-run`, rollback; `docs/releasing.md`). An app built at M on a Mac without the keys: `OMACVM_RELEASE_APP_FROM=DIR` (absolute; `DIR/OmacVM.app` + `DIR/build.log`): step build checks it against M and signs it with M's `sign-app.sh` instead of building, step image runs on the app's own runtime (`docs/releasing.md`, "An app built on another Mac"). Tests use `OMACVM_FEED_URL` + `OMACVM_FEED_KEY` (Bridge), `OMACVM_APPCAST_KEY` (app test builds), `OMACVM_RELEASE_TEST_KEYS` (command line), all throwaway keys |
| `src/lib/helpers.sh` | OmacVM.app's prebuilt Bridge, Gestures and Omanotch (`Contents/Helpers`, Developer ID; `app/scripts/build-app.sh` builds and signs them): `src/mac/install.sh` installs them (`install.sh --prebuilt`) when built from the same sources, else builds (with Xcode's Command Line Tools; without them it says so and builds nothing); `src/tests/prebuilt-helpers.sh` |
| `src/lib/tools.sh` | Apple's developer tools without Xcode's Command Line Tools (sourced by `mac.sh` and `app/scripts/vm-common.sh`): `clt_has` (asks `xcode-select -p` first, never a stub), `tools_python` / `tools_path` (macOS's python3 with the tools, else OmacVM.app's `Contents/Resources/python` from `app/scripts/fetch-python.sh`, first on PATH; `PYTHONDONTWRITEBYTECODE=1`, so nothing is written into the signed app), `mac_tool NAME` (the app's own built `Contents/Resources/tools/NAME` when this omacvm is part of an app, else `swift src/*/NAME.swift` from the checkout, else the installed app's built copy, also when that Swift run fails, e.g. on an SDK the compiler does not support, #387: mac-notch, mac-clock, mac-free-gb). Tests: `src/tests/no-clt.sh` (stand-ins for every stub), `src/tests/mac-tools.sh` (the order and the fallback) |
| `src/bridge/` | OmacVM Bridge: `mac/*.swift` (OmacVMBridge.app), `guest/` (client, shared event stream, OSD follower, nightlight and Wi-Fi QR command replacements, `omacvm-timezone`: root service, the VM's zone follows the Mac's `timezone` events (`GET /timezone`, at the stream's start and on `NSSystemTimeZoneDidChange`) with `timedatectl set-timezone`; the zone it set last in `/var/lib/omacvm/timezone`, another zone in the VM = set by hand, kept until the VM is on the Mac's again; state `/run/omacvm/timezone` for the check's "time zone"; `src/tests/timezone.sh`), `plugins/omacvm.{wifi,audio,wifiqr,nightshift}`. External display brightness (feature `external-brightness`): `mac/external-brightness.swift` (DDC/CI over IOAVService, Apple displays over DisplayServices, found per display at run time; one serial queue, coalesced writes), `mac/external-model.swift` (steps, DDC packets, which display; `mac/test.sh` offline, `--live` on this Mac's displays, always restoring), `/display/external*` in the API, `guest/omacvm-ddcutil` as `/usr/local/bin/ddcutil` in the VM so Omarchy's own DDC path asks the Bridge (`src/tests/external-brightness.sh`); the output on the built-in display too, which the Bridge sets through DisplayServices by its id (`OutputBrightness`, no osd event, `MediaKeys.vmSet` for OwnSteps): Omarchy's brightness slider. The Apple logo's light (feature `logo-light`, on with a lit logo: `mac_logo`, `bklb-backlight` in the IORegistry): `/logo`, `mac/logo-model.swift` (the modes, curves, breath and `LogoPlayer`, which plays a mode beside corebrightnessd: it yields to every write not its own and fades back in), `mac/logo.swift` (the PWM, CoreBrightness looked up at run time, `LogoLight`: auto again once no VM runs, and when the Bridge stops), `guest/omacvm-logo` in the VM; `src/tests/logo-light.sh` offline, `--live` on this Mac's logo. Night light: the Mac's Night Shift only; the guest install hides Omarchy's NightLight indicator (`items` of `omarchy.indicators` in `shell.json`, original kept in `~/.local/state/omacvm/nightlight-indicator`, restored with bridge=off; Omarchy's default list read from the installed widget: `guest/nightlight-indicator.sh`) and stops `hyprsunset`. `mac/control_policy.swift` + `control.swift`: the control centre's fixed request list under `/omacvm/` (ADR 0031; the VM is worked out from the peer address via `omacvm vms --json` and proves itself by signing each request with its own key, which never leaves it, jobs run the CLI named in `~/Library/Application Support/omacvm/cli` (written only by the installed checkout, `cli_for_bridge` in `src/lib/mac.sh`: a worktree that runs `src/mac/install.sh` does not take it over; `OMACVM_SET_CLI=1` forces it; OmacVM.app takes it from a checkout with an older OmacVM, and a checkout never takes it from a newer omacvm: `cli_file_app`, `ControlCLI.swift`) with posix_spawn, own session, responsibility disclaimed so macOS's Local Network privacy lets its ssh through; job files in `omacvm-bridge/jobs/`); `mac/tests/run.sh` tests the policy |
| `src/gestures/` | OmacVM Gestures: `mac/omacvm-gestures.c` (MultitouchSupport + event tap, created again when an OmacVM VM comes to the front; at start it waits for its permissions on the run loop (every 3 s and on macOS's Accessibility notice; a grant in a sleep loop was never seen, #330), listens only then, and starts again once (LaunchAgent: exit 75, KeepAlive; started by macOS: `open`) when a new copy of itself (`--permissions`) may make the tap and it may not (`mac/test-wait.c`); output to /dev/null (started by macOS) goes to its log, which starts with `starting (pid N)`; never enabled or created without Accessibility: a permission taken away (Accessibility, or Input Monitoring or "control the computer" = `CGPreflightPostEventAccess` when the tap was made with it; those two cost ~5 ms of tccd each and are asked off the main thread every 10 s) removes the tap and stops the trackpads at once, back when it is granted again, #192 (the Bridge's media-key tap and QEMU's full-grab tap, `omacvm-cocoa-tap-permission.patch`, likewise; QEMU's goes on whichever of the two it was made with, as OmacVM.app may hold only "control the computer"); ⌃⌥ Esc (exact modifiers; the old ⌃⌥⌘ Esc still works through 3.0.x, the guest names the new one once per VM, then it is removed) moves the focused display out of the VM with macOS's own Space shortcut, a display the pointer is not on with a Dock swipe (the shortcut posted by Gestures moved the display the pointer was on before its warp, 2026-10-24) (`EscapeSwipe` = `all` in `org.omacvm.gestures`: every display), and back; focused = with OmacVM.app's VM on two or more displays the one with Hyprland's focus (the guest answers `Q` with `D x y w h`, where that output sits in OmacVM.app's arrangement, or `D -`; `guest/test-focus.py`; Omarchy does not warp the pointer on a keyboard focus change), else, with no answer in 0.15 s (older guests, not waited for again) or one display, the pointer's; back in (in macOS) the pointer's display, into the VM's Space there (any of its windows', not only the main one's); shortcut off or Space unchanged = a Dock swipe (macOS 15 ignores the shortcut from the notched display's full-screen Space); still no way out = a log line (no notice in Omarchy), never out of full screen; Swipe out to macOS (#342, `SwipeOut`, off by default): macOS's Space follows the fingers (`swipe-take.h`): after `X on 2` the guest says on every workspace change (Hyprland's event socket) where a swipe of fingers going left or right would go (`E <l> <r>`, `guest/test-swipe-out.py`; `E - -` on every display while the Mission Control plugin's overview is up, Hyprland's submap `mac-mission-control`, also asked on each `submap>>` event) and, at once and after each config reload, which finger counts and ways switch workspaces (`G 4lr`, `G -`: `workspace_swipes()` reads Hyprland's `hl.gesture` lines in the order Hyprland runs its Lua config; Hyprland has no query for them; unreadable = no `G` = any 3+ fingers; Omarchy 4.6's own ones, functions in `default/hypr/gestures.lua`, are known by their exact text (`OMARCHY_STEP`): 3 fingers left/right = `r-1`/`r+1`, the other way round than Hyprland's swipe and through empty workspaces, so `E` follows `Ways.steps`; 4 fingers take the window along and never swipe out; Hyprland keeps Omarchy's over a later `horizontal` line without an error, 0.56.2 to 0.57.2; `--swipes HOME` says it all for check's "workspace swipes" line, `src/tests/workspace-swipes.sh`; `guest/omacvm_gestures.lua`, loaded above Omarchy's defaults in the user's `hyprland.lua`, wraps `hl.gesture` around Omarchy's file and unsets one of Omarchy's gestures when a later line, whoever's, asks for the same fingers and way: OmacVM's 3 and 4 sideways, the Mission Control plugin's 4 up and down; the reader's `gives_way` is the same rule, change both; a VM updated from 4.5 has none of Omarchy's gestures, as Omarchy's migration `1793179949.sh` takes OmacVM's lines for the person's and writes `omarchy_default_gestures = false`; `guest/test-omarchy-swipes.py`); a swipe with such a count (or a Magic Mouse swipe with its `MouseSwipeFingers` count) that begins with a way out and a macOS Space on that side is held back from the guest until its way is clear (2 % of the trackpad's width, mostly sideways), outward it drives the Dock's own swipe (Began/Changed, Ended or Cancelled at the lift: back when the fingers go back, finished past half a Space or with a flick; one Space per half the width, hidden `SwipeOutTravel`), any other way all of it goes to the guest; macOS 27 reads the Dock swipe only as an IOHIDEvent attached to the event (`dockSwipeEvent`, older macOS the fields, whose progress sign is not documented: the learned `SwipeSign` of the escape combo counts for this swipe too (a MacBook Pro on macOS 15.7 reads it the other way, 2026-10-17), a swipe that lands on the other side flips and keeps it, and a first miss in a row tries the other way once); macOS not following (a finished swipe did not change the Space) = the one step after all (`leaveToward`), twice in a row = the one step at the lift from then on (logged; CGSManagedDisplayIsAnimating cannot tell from the helper: it said no while the Space followed); the capture check waits while such a swipe runs (macOS's move shows other windows); guests from 3.1.0-3.1.5 (after `X on`) say `X left|right` at the lift and get the one step; nothing without a Space there; the test identity's helper plays made-up frames from `OMACVM_TEST_REPLAY_DIR/next.tsv` (a Mac without a trackpad); a late Space change is looked for before the next step (one press, one Space); Mission Control only on a double press (twice within 0.4 s); `mac/test-escape.c` tests it against a made-up world of displays and Spaces; hides no pointer: OmacVM.app's QEMU hides it over the VM itself, keeps its image empty while hidden (`omacvm-cocoa-cursor-stays-hidden.patch`; a second hider showed it again, 2026-10-19; the helper's own hider for the retired VM apps went in 3.4.0); a Magic Mouse's two-finger sideways swipe = three virtual fingers (workspaces), its one-finger flick = Back/Forward keys, `mac/mouse-model.h` + `mac/test-mouse.c`; macOS's Three Finger Drag on (`TrackpadThreeFingerDrag` in `com.apple.AppleMultitouchTrackpad` or the Magic Trackpad's `com.apple.driver.AppleBluetoothMultitouch.trackpad`, read with the capture check, at most once a second) = three-finger frames stay macOS's (nothing to the guest, macOS's gesture events pass, no swipe out with three), four and more go to the VM, `mac/test-three-drag.c`; offline tests `mac/test.sh`), `guest/omacvm-gestures` (uinput touchpad; Glide), `guest/glide.sh` + `guest/omacvm_glide.lua` (Glide's Hyprland settings and Chromium flag). The scroll momentum's tuning history: `docs/experiments/trackpad-scrolling.md`, analysis scripts in `docs/experiments/scroll-analysis/` |
| `src/display/` | `mac-notch.swift`: the notch, as the Mac reports it |
| `src/app/guest/` | OmacVM.app's VM side: `omacvm-display-sync` (each output follows its Mac window or display: mode, scale by EDID (the modeline's whole-MHz clock rounded up and the back porches widened so the refresh is never below the Mac's: 59.994 Hz made Chrome drop ~1 % of 60 fps VP9 frames; `Refresh` in its test), position from the Mac's arrangement; Omarchy's zoom for Virtual-1, independent saved zoom for secondary outputs), `omacvm-displays` (user service on virtio port `org.omacvm.display`: hello and the switch to QEMU, the arrangement from it, Hyprland's outputs back for the pointer; `external on\|off\|toggle`, `status`; `desktop`: a `grim -s 0.1 -t png` grab of each Mac display that should show the wallpaper, read by a small PNG reader in the file (8- or 16-bit RGB or RGBA): more than 97 % below the top tenth with nothing drawn, Hyprland's `misc:background_color` or alpha 0 (HDR's capture copy, section 8), gets the shell restarted and fails check's "desktop" line; `src/app/guest/tests/test_omacvm_displays.py`), `omacvm-media` (user service on virtio port `org.omacvm.media`, AirPods and media controls: the VM's MPRIS players through Gio once the app's switch is on, the state of the player that played last to the app, its play/pause/next/previous back, never PlayPause; `status`; `src/app/guest/tests/test_omacvm_media.py`; ADR 0058), `monitor-widget/` (bar widget `omacvm.monitor` = Omarchy's display panel built from the installed Omarchy plus MAC DISPLAYS "Use external displays" and, under BRIGHTNESS, the Mac's Extra brightness: Omarchy's `ToggleSwitch` in a row, section `extra`, (i) with `PanelToolTip`, state from `omacvm extra-brightness`; left out when the installed Omarchy lacks those parts or anchors; rebuilt by the agent after an Omarchy update), clipboard, guest agent, notch strip; `omacvm_egl.c` (OmacVM's glvnd EGL vendor library, `/usr/local/lib/libEGL_omacvm.so.0` before Mesa's in every app VM, rebuilt at each apply in the VA shim's block; the desktop's own processes skip it): apps' video imports to the VA shim (ADR 0063), and in a process named `ghostty` alone `LIBGL_ALWAYS_SOFTWARE=1` for Mesa's `eglInitialize` and gone right after (Ghostty needs OpenGL 4.3, virgl gives 4.1; a driver variable already set wins; ADR 0064), or, when the app asks (host.env `OMACVM_GLZINK=1`: the experimental switch Ghostty on the Mac's GPU, Vulkan on KosmicKrisp), no `/run/omacvm/gl-zink-off` (a lost Venus context in this boot) and no `MESA_GL_VERSION_OVERRIDE` of the person's, `MESA_LOADER_DRIVER_OVERRIDE=zink MESA_GL_VERSION_OVERRIDE=4.3` the same way (Mesa keeps that version for the process; where Zink cannot start Mesa takes llvmpipe itself); after the call the driver Mesa took (`eglGetDisplayDriverName`) goes to one stderr line and `$XDG_RUNTIME_DIR/omacvm/ghostty-gl` ("PID ASKED GOT WHY", read by check); on Zink `eglExportDMABUFImageMESA` that Mesa answers yes without an fd (its fd query fails and egl_dri2.c ignores it) says no, so GTK no longer builds a texture of an unset fd each frame (`src/app/guest/tests/egl-vendor.sh`, check line "Ghostty", `src/tests/ghostty-check.sh`); `hypr-capture/` (#579): Hyprland's `cm_helpers.glsl`, one per release (`0.56.2/`, `0.57.0/`, `0.57.2/`), with the same two hunks marked OmacVM into `/usr/local/share/hypr/shaders/` (read before Hyprland's built-in copy, at its start and `hyprctl reloadshaders`): PQ/HLG windows in the SDR copy every screenshot, hyprpicker and portal share reads at SDR white 203 nits (was 80), window shares mapped to the share's white before the clamp; installed only while `/usr/bin/Hyprland` was built from that release's tag and carries the five shader files in its `original` byte for byte (`guard.py`; the first folder that fits), pacman hooks on the path (pre: out, post: the new release's file if one fits; else the "uncovered" text names the installed `hyprland` package from pacman's database and the releases with a fix), a running Hyprland of that binary reloaded as its user; another file of those five names in `/usr/share/hypr/shaders/` or beside ours keeps it out; `hypr-capture.sh --status USER\|--remove` (until the next Update VM or Hyprland update); check line "HDR captures"; `src/tests/hypr-capture.sh` (with every shader variant through glslangValidator) |
| `src/workspaces/` | Per-display workspaces: `monitor_workspaces.lua` (Virtual-1 IDs 1..10, Virtual-N (N-1)\*10+1..; an unplugged display's workspaces park on Virtual-1 and go back on replug), bindings, `plugins/omacvm.workspaces`, `tests/` (park and unpark against a fake Hyprland) |
| `src/battery/` | The Mac's battery (feature `battery`): DKMS module `omacvm_battery` (BAT0, ADP0; from try-omarchy, GPL-2.0-only), root agent `omacvm-battery` (OmacVM.app's virtio port `org.omacvm.battery`), UPower never suspends for it. Mac side: OmacVM.app's `HostBattery.swift` and `NativeBatteryBridge.swift`. Its README |
| `src/wallpaper/` | Guest `omacvm-wallpaper` (path unit) → `POST /wallpaper` on the bridge |
| Video decoding (OmacVM.app) | Guest VA-API (Mesa virgl) → virglrenderer's video protocol → VideoToolbox backend (`app/runtime/patches/virgl-videotoolbox-decode.patch`: `src/vrend/virgl_video_vt.c`; SPS/PPS rebuilt for H.264, VPS/SPS/PPS for HEVC with an explicit short-term RPS rewritten into every slice header (VA-API omits the SPS's sets), AV1 frames cut from the temporal unit by the first tile's offset (with film grain also into the buffer the guest shows, its `film_grain_target`: `virgl-video-av1-film-grain.patch`), VP9 frames as they come; bit-exact against FFmpeg's software decoding; IOSurface → GPU copy into the guest's textures; pictures finish beside QEMU's GPU thread, from a serial queue per decoder, and planes and fences wait for theirs: `virgl-videotoolbox-decode-async.patch`, `OMACVM_VIDEO_DECODE_SYNC=1` = the old wait). VM side in `src/app/guest/install.sh`: `vainfo`, VA driver shim `omacvm_drv_video.c` (`LIBVA_DRIVER_NAME=omacvm`, `/usr/local/lib/dri`: NV12 surfaces only, AV1 only for Chromium-based processes, exportable surfaces of their real size for Chromium's processes when the runtime says `omacvm.vaexport=1`: Chrome checks the dma-buf size of the ARGB frames it converts to, `OMACVM_VA_EXPORT=1|0`; Chromium told a largest size of 1920 (`OMACVM_VA_MAX`, 0: none) only with a runtime that does not say `omacvm.vadecasync=1`; with one, Chromium's decoders wait for each picture after `vaEndPicture` (a fenced empty command on the display's DRM file; `OMACVM_VA_DECODE_WAIT=1|0`); Chromium's converted ARGB frames fill their rounded planes (RGB imports at the rounded size, the video processing regions rewritten, `OMACVM_VA_FILL=1|0`): call tiles not squeezed; with a runtime that says `omacvm.valogical=1` every 4:2:0 surface Mesa makes at a size not a multiple of 16 is declared to the Mac at its own size (a NOP payload, `virgl-resource-logical-size.patch`, ADR 0061; `OMACVM_VA_LOGICAL=1|0`; Mac `OMACVM_VIDEO_LOGICAL=0`): apps that sample the planes (mpv, Chrome on Wayland) draw exactly the picture, no repeated last row; video processing from a declared source gets its region scaled by Mesa's size over the declared one (every process; Chromium's fill leaves it alone) and a converting `vaGetImage` reads an import of the planes at the picture's size; surfaces the decoder asks at the coded size (H.264 not a multiple of 16, HEVC not of 8; VA-API has no crop) get the size the app's EGL import asks for: an EGL vendor library in front of Mesa's (`omacvm_egl.c`, `/etc/glvnd/egl_vendor.d/10_omacvm.json`, ADR 0063; not loaded by Hyprland, Xwayland, quickshell (Omarchy's shell and lock screen), hyprlock, sddm-greeter; no devices of its own) hands video-format dma-buf imports to the shim's `omacvm_va_dmabuf_imported_v1` when the shim is loaded in that process, and the shim declares the planes of a surface the app exported through it (its `vaExportSurfaceHandle` hook notes the dma-bufs) when the size changes; a decoding or encoding context never begins a picture in a surface made from the app's memory, where Mesa's virgl driver crashes: `VA_STATUS_ERROR_INVALID_SURFACE`, also for that picture's `vaRenderPicture`/`vaEndPicture` (an error instead of a crash); imports and codec contexts are remembered until destroyed, no table limit; `OMACVM_VA_IMPORT_GUARD=0` (tests); an H.264 decoder's picture coded interlaced (`frame_mbs_only_flag` 0: fields, MBAFF) is refused at `vaRenderPicture` with `VA_STATUS_ERROR_UNIMPLEMENTED`, its slices and `vaEndPicture` too (the Mac's hardware decoder does not take it, VideoToolbox's software decoder gave green or wrong pictures; Mesa gets only its `vaBeginPicture`; the app decodes on the CPU), `OMACVM_VA_INTERLACED=1` (tests); tests `src/app/guest/tests/va-shim-surfaces.sh`, `va-shim-decode-wait.sh`, `va-shim-vpp-fill.sh`, `va-shim-import-decode.sh`, `va-shim-interlaced.sh`, `va-shim-logical.sh`, `egl-vendor.sh`), Firefox pref. QEMU env: `OMACVM_VIDEO_DECODE=0`, `OMACVM_VIDEO_DEBUG=1`, `OMACVM_VIDEO_AV1=1` (the app sets it when the VM folder has `video-decode` = `av1`, written by `apply`). Guest profile numbers are Mesa ≥ 26's (`OMACVM_VIRGL_VIDEO_ABI=legacy`). `docs/video-decode.md` |
| Chromium video (OmacVM.app) | Feature `chromium-video` (tag `app-only`: on in OmacVM.app VMs, off elsewhere). Arch Linux ARM's Chromium has no VA-API, only V4L2 (ADR 0025). `src/vdec/guest/`: kernel module `omacvm-vdec` (DKMS, `module/`: V4L2 stateful decoder, no decoding of its own; CAPTURE = single-plane ARGB (`V4L2_PIX_FMT_ABGR32`) dmabufs the daemon hands in; protocol in `module/omacvm-vdec.h` (`OVD_VERSION`: daemon and module of different builds refuse each other, daemon exit 3), control device `/dev/omacvm-vdec`; instance ids cyclic (never reused); max 8 open, 256 unread messages per decoder; daemon gone = errors, not hangs; its poll `ovd_poll` says EPOLLERR only when neither queue streams or the daemon failed the decoder, and `inst_fail_all` wakes a sleeping poll: Chromium 153 drops a wait that gets EPOLLERR, and with the kernel's `v4l2_m2m_fop_poll` (EPOLLERR while nothing is queued) a clip's end and a size change stood still, 3.2.15 and older) + `omacvm-vdecd` (FFmpeg VA-API decode, GL pass NV12→ARGB into GBM buffers, EGL fences with a 1 s timeout; buffers rounded up to even, and for an odd-size picture the Mac is told its size before Chromium gets them (`vdecd-logical.h`: an OMLS NOP on the daemon's render node, only with `omacvm.valogical=1`, `OMACVM_VA_LOGICAL=0`; Chromium imports the picture's part and virgl drops that size; `src/tests/vdecd-logical.sh`); one failing video fails alone, also one whose first 3 pictures VA-API refuses (`AVERROR(EIO)` before the first picture, counted from each START: `vdecd-refused.h`, `src/tests/vdecd-refused.sh`), since Chromium falls back to the CPU only before its first picture; H.264 + VP9, HEVC only with `OMACVM_VDEC_HEVC=1` since Chromium 153's stateful V4L2 decoder lacks it; service `omacvm-vdecd` as user `omacvm-vdec`, `WatchdogSec=5`, status in `/run/omacvm-vdec/status`, `OMACVM_VDEC_DEBUG=1`; GPU not usable at start = the daemon waits 0 s -> 118 s (count in `/run/omacvm-vdec/gpu-tries`, `RuntimeDirectoryPreserve=restart`, cleared when ready), then exit 4, `RestartSec=2` (flat: crashes still restart in 2 s); exit 127 (a library gone) is not restarted; pacman hook `95-omacvm-vdecd.hook` (any `usr/lib/*.so*`) → `vdecd.sh hook`: built again when a library in its own NEEDED is gone (new FFmpeg soname), started when down or not ready; `vdecd.sh why` = the check's reason (last run only, `_SYSTEMD_INVOCATION_ID`); `vdecd.sh vafail` = the "video decoding" FAIL line when `vaInitialize` failed; test `src/tests/vdecd-down.sh`). Module update while an app has it open: installed, loaded at the next VM start (`omacvm check` says so). DKMS helpers shared with battery/camera: `src/guest/dkms.sh`. `chromium-flags.py` (as the user) adds `AcceleratedVideoDecoder` and the `no-av1` extension (YouTube sends VP9) to the last `--enable-features`/`--load-extension`, and `OnBeginFrameThrottleVideo` to the last `--disable-features` (viz's per-video BeginFrame throttle froze YouTube VP9's first frame-length guess, 16.75 ms, as the screen's interval: no cadence, ~1 % of 60 fps frames dropped in bursts; ADR 0025 addendum 3.5.0), of `~/.config/chromium-flags.conf`, marker `~/.local/state/omacvm/chromium-v4l2-flags.json`. "Chromium (WebGPU)" turns the decoder off for itself (`--disable-accelerated-video-decode` on X11, `src/tests/venus-driver.sh`): Graphite cannot draw its buffers on Venus, and the first frame restarted the GPU process (3.2.14 and older). WirePlumber rule `50-omacvm-vdec.conf` (`/etc/wireplumber/wireplumber.conf.d/`): WirePlumber 0.5 hangs, and links no sound, on a V4L2 device it cannot open (the decoder without a ready daemon), so it leaves the decoder alone; `install.sh` restarts a running WirePlumber once when the rule is new, before it loads the module, never during a call (`in_call`: a running `Stream/Input/Audio` node; then the module waits for the next VM start). `70-omacvm-vdec.rules`: the misc device `/dev/omacvm-vdec` belongs to the daemon and starts it (`TAG+="systemd"`, `SYSTEMD_WANTS`) whenever the module loads, also late (`src/tests/vdec-wireplumber.sh`). `install.sh USER on|off` from `guest/install.sh` (app VMs). Test: `test/vdec-test.c` (V4L2 like Chromium vs FFmpeg software; `--churn`, `--early-drain`, `--expect-fail`, `--stall`, `--flood`, `--hold-all-at-eos`: Chromium's wait at a stream's end). `docs/video-decode.md` |
| `src/camera/` | Feature `camera` (from try-omarchy): guest `omacvm-camera` (user service) feeds `/dev/video42` "Mac Camera" (v4l2loopback via DKMS, `exclusive_caps`) and asks the Mac for frames only while v4l2loopback reports a reader: OmacVM.app's virtio port `org.omacvm.camera` (`src/bridge/mac/camera.swift`, linked into `app/app/Sources/OmacVM`). Each start makes a new capture session with the camera picked then (`pickCamera`: the built-in one unless suspended, the lid closed; else macOS's default; else the first connected); gone (`wasDisconnected`), suspended (`isSuspended`, macOS 14+), interrupted or no frame for 5 s = stopped and started again (2 s, up to 30 s) while a VM reads, at once when a camera is connected; `src/bridge/mac/test-camera.sh`. `omacvm-camera --status` for the check |
| `src/keyboard/` | `mac-layout.sh` (macOS input source → XKB), guest layout + Cmd+V paste |
| `src/ime/` | Feature `mac-ime` (experimental, off, OmacVM.app only; docs/adr/0043-mac-ime.md, #273 by @Vocllum): the Mac's input methods type in Omarchy. `guest/addon/`: an Fcitx5 module (C++, `protocol.cpp` = the port's JSON lines, no Fcitx5 in it) in Omarchy's own Fcitx5: focus, field kind and caret (Hyprland logical pixels: a RelativeRect caret plus `j/activewindow`'s origin; when Fcitx5's `program()` is not the window's process (`/proc/PID/exe`'s file name or 15 bytes of `comm`) or there is no window, the origin of that process's topmost `j/layers` layer holding the caret (Omarchy 4.5's menu, #357), else as before; both requests in one 150 ms budget; else the window's box with `exact:false`) to the Mac, preedit and commit into the focused field; `guest/install.sh USER on\|off\|--status` builds it in the VM as package `omacvm-fcitx5-ime` (PKGBUILD, again when its sources or Fcitx5's version change), the port's udev rule (`uaccess`), `GTK_IM_MODULE=fcitx` in `~/.config/environment.d/90-omacvm-ime.conf` (unset for Fcitx5 itself: drop-in `~/.config/systemd/user/omarchy-fcitx5.service.d/90-omacvm-ime.conf`, else it shows a tip to unset it) and `--enable-wayland-ime` in existing Chromium/Electron flag files (marker `~/.local/state/omacvm/ime-flags`). Mac side: virtio port `org.omacvm.ime` (nr 8) and `OMACVM_IME_SOCKET` only when the VM's record says on at its start (`OmacVMFeatures/MacIME.swift`, MacLinks), QEMU's window code as `NSTextInputClient` (`omacvm-cocoa-ime.patch`, rules in `omacvm-cocoa-ime-logic.patch`), the app's switch row `MacIMERow.swift` (runs its own `omacvm enable\|disable mac-ime` while the VM runs). Tests: `src/ime/tests/run.sh`, `app/runtime/Tests/keys/test-ime.sh`, `swift run features-tests` |
| `src/missioncontrol/` | Feature `mission-control` (off by default, Omarchy 4.5, needs `gestures`; docs/features.md#mission-control): the Mac Mission Control plugin by @gillesgoetsch (MIT, github.com/gillesgoetsch/omarchy-mac-mission-control). `plugin/mac.missioncontrol/` = the files of the commit in `PIN` byte for byte (`SHA256SUMS`; `sync.sh TAG` pins a release, never edit them: a change goes to the plugin's repository first). `guest/install.sh USER on\|off\|--repair\|--status on\|off`: on = `lib/install-plugin.sh` (a git clone of the owner's own is only enabled, never written by this step; `shell-colors.py` on every apply still patches a pre-1.0.1 one on Qt 6.12) plus a new-config-error rollback; off only with the marker `~/.local/state/omacvm/missioncontrol` (OmacVM switched it on): reset, disable (shell.json when the shell does not answer), OmacVM's copy removed and one `hyprctl reload`, both not under the lock; every shell/Hyprland call under `timeout`. App row `MissionControlRow.swift` (Input; `OmacVMFeatures/MissionControl.swift`), tag `omarchy-45` (`feature_available`, `state.local_avail`). Tests: `src/missioncontrol/tests/run.sh`, `swift run features-tests`, control centre pytest |
| `src/drop/` | Feature `drag-drop` (experimental, off, OmacVM.app only; docs/drag-and-drop.md, ADR 0069): files dropped on the VM's window. Mac side: QEMU's window takes the drop only with `OMACVM_DROP_SOCKET` and after the app says `ready` (`omacvm-cocoa-drop*.patch`, rules `ui/omacvm-drop.h`: files only, 1-256, no folders), opens them off the main thread and passes descriptors (`SCM_RIGHTS`, frames of 32); `OmacVMDrop` (`DropServer`: peer pid check, hello lease 45 s; `DropStage`: `fclonefileat` or a copy keeping 10 GB free into `<VM>/drop/<id>/`; `DropWire`: the lines) and `DragDropRow.swift`; port `org.omacvm.drop` (nr 10), read-only 9p share `omacvm-drop` as the very last device (`DropPlan.finish`). `guest/`: `omacvm-drop` (user service: hello every 15 s, per drop the app under the pointer or `~/Downloads`), `omacvm-drop-at.c` (Wayland drag from a transparent overlay, built at apply), `omacvm-drop-share` (`ro,cache=loose` at `/run/omacvm/drop`), `install.sh USER on\|off\|--status`. Tests: `swift run drop-tests`, `src/drop/tests/run.sh`, `app/runtime/Tests/drop/test-drop.sh`, VM rows `src/tests/e2e/drag-drop.sh` (M1 kit) |
| `src/fido/` | Feature `security-key` (experimental, off, OmacVM.app only; docs/security-key.md; from try-omarchy, MIT): a USB FIDO key on the Mac for the VM. `guest/omacvm-fido` (root, unprivileged after setup): a UHID "Mac FIDO key" relayed over port `org.omacvm.fido` (nr 11, protocol 2 frames); it sends HELLO when an app writes, PING every 2 s, BYE 1.5 s after the last close; its udev rule starts it when the port shows. Mac side `app/app/Sources/OmacVMFIDO` (Swift 6): `FIDOHostCore` (no I/O) takes the supported USB key with the lowest registry ID at each HELLO (seized), lease 10 s, a second HELLO within 1 s gets BYE unless the VM's own BYE ended the session; it gives the key back with CTAPHID unlock, cancel and INIT (never to an unplugged key) on BYE, lease, sleep or the channel's end; only FIDO's own CTAPHID commands reach the key (`FIDOCommandPolicy`: PING, MSG, LOCK, INIT, WINK, CBOR, CANCEL; a maker's 0xC0-0xFF commands get ERR_INVALID_CMD from the Mac); `NativeFIDOBridge` runs it on its own thread for the Runner (`startSecurityKey`: no key while the VM's record says off). The guest's unit: `CapabilityBoundingSet=CAP_SETUID CAP_SETGID`, `DevicePolicy=closed` with `/dev/uhid` and `char-virtio-portsdev`, no network, `ProtectSystem=strict`, `SystemCallFilter=@system-service` (`modprobe uhid` with `+`). Tests: `swift run fido-tests` (with a model-based random event-order test and random bytes into every parser), `src/fido/tests/run.sh` |
| `src/mac-windows/` | Feature `mac-windows` (experimental, off, OmacVM.app only; docs/mac-windows.md): the iPhone, iPad and Apple Watch simulators of a Mac as Hyprland windows. `guest/omacvm-mac` (bash) lists and opens them over the user's own ssh, named with `omacvm-mac use HOST`; OmacVM sets nothing up on that Mac, so its own Mac works the same way. It copies `mac/` to `~/Library/Caches/org.omacvm.mac-windows/<hash>` there and the window runs `mac/serve UDID` over ssh, which builds the Swift helper once. Window and helper speak framed messages on its stdin and stdout (`guest/wire.h`, `mac/Wire.swift`: change both). `guest/omacvm-mac-window.c`: a Wayland client in one thread, FFmpeg decodes and draws on the CPU, a fixed size until the first picture so that Hyprland floats it. `mac/`: reads CoreSimulator's framebuffer, encodes HEVC and sends SimulatorKit's own HID messages (private interfaces, no macOS permission, no window). Xcode 27's Device Hub takes a booted simulator's input unless `SimulatorInput.keep()` was there first. `serve` shuts down a simulator that the helper started (env `OMACVM` in it). Tests: `src/mac-windows/tests/run.sh` |
| `src/animations/` | Feature `fewer-animations` (experimental, off; docs/features.md): a window's border takes its new colour at once on a focus change. OmacVM's own `guest/omacvm_animations.lua` (Hyprland's `border` and `borderangle` animations off, nothing else) in `~/.config/hypr/`, required from the user's `hyprland.lua` (file first, then the line; off: the line, then the file; the user's lines kept byte for byte); Hyprland reloads on those writes (`hyprctl reload` only when the line was there and the file missing). `guest/install.sh USER on\|off\|--status` (`on\|off\|partial\|none`; exit 3 without a Lua config). Omarchy 4.0 and 4.5 alike; Omarchy's own no-animations toggle (its menu) is never touched. Why: Hyprland damages both whole windows while a border colour animates (multirect counts: 79 % whole-screen draws on pointer-across-windows, 37 % with the border animation off; MacBook Air M2 -0.433 W) |
| `src/youtube-vp9/` | Feature `youtube-vp9` (experimental, off, OmacVM.app only, tag `no-av1`: offered only where `mac-av1.swift` (VideoToolbox, run time) says the media engine has no AV1 decoder; docs/video-decode.md#prefer-vp9-on-youtube-experimental): Prefer VP9 on YouTube. `guest/install.sh on\|off\|--status` packs `vdec/guest/no-av1` into `/usr/local/lib/omacvm/youtube-vp9.crx` with `guest/crx3.py` (CRX3, openssl, key made in the VM once: `/var/lib/omacvm/youtube-vp9.pem`) and names it in `/usr/share/google-chrome/extensions/<id>.json` and `/usr/share/chromium/extensions/<id>.json` (Chrome's external extensions on Linux: no policy, no flag). Chrome updates such a copy only on a new version: a change to the no-AV1 files needs a new manifest version (src/tests/youtube-vp9.sh pins them) |
| `src/memory/`, `src/kernel/` | zram/sysctl/THP-defrag/MGLRU (the zram cap installed as `/etc/systemd/zram-generator.conf.d/95-omacvm.conf`, after Omarchy 4.5's `90-omarchy.conf`); `memory/guest/giveback.sh`: the VM's cold file cache while macOS compresses the VM (`compressing`) or the VM is idle (`idle`), idle then a KILL-capped compaction of its free memory, never while macOS compresses (`compact` alone after the warning's drop, once the pressure is normal and the VM quiet) (OmacVM.app runs it from its bundle through the guest agent; `GPUMemoryWatch` + `OmacVMDesktop/MemoryGiveBack.swift` decide when (idle: QEMU's CPU over the last minute, macOS's pressure normal; `OMACVM_GIVEBACK_IDLE=0` off), only with a QEMU whose binary has the reclaim fix's text `MemoryGiveBack.reclaimMarker` (off in 3.2.11, on from 3.2.12) and until that QEMU writes "reclaim=keeps" to `logs/memory-reclaim`; `logs/memory-giveback`; ADR 0059; `src/tests/memory-giveback.sh`; the QEMU side: `qemu-hvf-free-page-reclaim-reusable.patch`, ADR 0062, `src/tests/memory-reclaim.sh`; Activity Monitor's second count of what QEMU touched: `qemu-hvf-own-view-sweep.patch`, ADR 0066, `src/tests/memory-dcount.sh`); opt-in memory-optimized kernel (THP always + MGLRU) from ALARM's PKGBUILD, built only with `--thp-kernel`; a newer ALARM release is built only when asked (`omacvm apply`/`update` ask in a terminal, `--kernel` builds without asking, `--yes` and no terminal keep the VM's kernel; OmacVM.app's Update VM prints `ASK kernel HAVE LATEST CPUS LOW HIGH` and reads `build` or `later` on stdin: Build Now / Later in the update screen, a build adds three times its estimate to the update's time; `src/kernel/alarm.sh`, `src/tests/kernel-ask.sh`). ALARM's stock `linux-aarch64` has `# CONFIG_TRANSPARENT_HUGEPAGE is not set` and `# CONFIG_LRU_GEN is not set` (verified 7.2.8), so the THP/MGLRU tmpfiles lines are no-ops there (systemd-tmpfiles skips missing files) |
| `src/disk/` | No I/O scheduler on the VM's own disks, every route (#778): `guest/61-omacvm-io-scheduler.rules` in `/etc/udev/rules.d`, read after Omarchy 4.5's `60-omarchy-io-scheduler.rules` (kyber on every disk, again on every change event), sets `none` on QEMU's NVMe (`ATTRS{model}=="QEMU NVMe Ctrl"`) and virtio (`vd*`) disks while `/etc/omacvm/env` is there; USB disks (`sd*`) keep Omarchy's choice. `guest/install.sh` (a system step of `src/guest/install.sh`, beside memory) puts it in place and triggers a change on those disks; `omacvm check` "disk scheduler"; test `src/tests/disk-scheduler.sh` |
| Feature switches | `src/guest/install.sh --feature NAME=on\|off` for every feature in `src/features.tsv`, kept in `/etc/omacvm/env`; `omacvm apply` passes all of them (also `--[no-]FEATURE`). omanotch=on: `omacvm-omanotch.service` installs Omanotch from the copy of `src/omanotch` in the session (now if Hyprland runs, else at the next login), again when that copy changed; the clone earlier versions made in `~/.local/share/omanotch` is removed; off: `src/guest/off.sh` (Omanotch's own `guest/uninstall.sh` in the session, its files also without one, and an install queued for the next login). scroll-momentum ("glide" in the code; the old key in /etc/omacvm/env still maps to it): `gestures/guest/glide.sh` on/off (`omacvm_glide.lua` required from `hyprland.lua`, `--disable-smooth-scrolling` in existing `chromium-flags.conf`/`chrome-flags.conf`, marker `~/.local/state/omacvm/glide-flags` so off removes only what it added). no-idle-lock=on (called idle-lock before 3.0.1, on and off the other way round; old names and values are read through `feature_alias`/`feature_old_value` in `src/lib/features.sh`, `FLIPPED_OLD_NAMES` in the control centre, and are never written) = Omarchy's own Stay Awake file (`~/.local/state/omarchy/indicators/stay-awake`, watched by the shell) plus an OmacVM marker so turning it back on never undoes a user's own Stay Awake. bridge=off disables the clones (Omarchy restores its stock widgets; nobody logged in: at the next login, `pending-plugins-off`) and removes the client. battery: `battery/guest/install.sh on|off`; chromium-video: `vdec/guest/install.sh USER on|off`; Gestures off: the VM's daemon is disabled (it also typed Cmd as Super), so the VM does not connect to the Mac's Gestures. `--keys-only` on the Mac app is a Mac-wide off switch |
| `src/icon/` | `omacvm.svg` is the one icon (⌘ loops around Omarchy's mark): `make-icns.sh` renders it with AppKit (`render.swift`) + `iconutil` into both apps' `Contents/Resources/OmacVM.icns`. OmacVM.app's looks (`appIconTheme`): `app/app/Sources/OmacVMIcon` (`IconTheme`, `IconArt`: one drawing for the window's header, the launcher's Dock icon, QEMU's (a PNG) and `OmacVMDockTile`, the Dock tile plug-in in `Contents/PlugIns` (`NSDockTilePlugIn`), which macOS loads into its Dock helper while the app is in the Dock and which draws the look, read from the app's defaults, while the app is not running; the app posts `org.omacvm.app.iconTheme.changed` when it changes). The bundle's icon file is never changed. Test: `swift run icon-tests` |
| `docs/` | Index `docs/README.md`. `images/`: README graphics (hand-written SVG + SMIL;) `routes/app.md` (OmacVM.app), `guide.md` (build and everyday use in full), `how-it-works.md`, `features.md`, `benchmarks/README.md` (method + results: OmacVM.app against the Mac; tools in `src/bench/`), `troubleshooting.md` (user problems: symptom, cause, fix, code), `notes/findings.md` (developer findings: reviews, measuring pitfalls, VM app internals), `experiments/` |

## 4. Architecture

```
Mac (macOS)                                         VM (Arch Linux ARM + Omarchy)
───────────                                         ─────────────────────────────
OmacVMBridge.app   :47831 on 127.0.0.1 ◀── HTTP ─── omacvm-bridge (curl, SSE) ← omacvm-bridge-events ← bar widgets,
  CoreWLAN, CoreAudio,  (QEMU's 10.0.2.2)         omacvm-bridge-osd → omarchy-osd,
  CoreBrightness, media-key event tap,              omarchy-toggle-nightlight, omarchy-network-qr,
  keychain, wallpaper                               omacvm-wallpaper (POST /wallpaper)
  (the retired routes' addresses: the move text only, mac/retired.swift)
OmacVMGestures.app :47830 on the same   ◀── TCP ─── omacvm-gestures (root, uinput touchpad, scroll momentum)
Omanotch.app (src/omanotch) :47811     ◀────────── notchcast
OmacVM.app: virtio port org.omacvm.battery ─────▶ omacvm-battery (root) → module → BAT0 → UPower
OmacVM.app (QEMU's window code): virtio port ◀───▶ omacvm-displays (user) → omacvm-display-sync → Hyprland
  org.omacvm.display: arrangement out; hello, "Use external displays", Hyprland's outputs,
  the outputs showing a video ("inhibit") back
OmacVM.app (QEMU's window code, mac-ime on only): ◀▶ Omarchy's Fcitx5 + OmacVM's module → the focused text field
  org.omacvm.ime: focus, field kind, caret in; preedit, commit, cancel from the Mac's input method out
OmacVM.app (launcher, macOS's Now Playing): ◀───▶ omacvm-media (user) → MPRIS players (Gio)
  org.omacvm.media: hello, the player's state in; hello (the switch), play/pause/next/previous out
```

- The Mac is **10.0.2.2** on QEMU's user network (its 127.0.0.1) and
  **192.168.77.1** on the fast network. The guest's
  `/etc/omacvm/env` holds `OMACVM_VM_TYPE` and `OMACVM_HOST`; the client, the
  gestures daemon (EnvironmentFile) and the widgets use it.
- Mac listeners bind those addresses only, never 0.0.0.0; one listener per
  address, re-bound when the bridge interface comes and goes. The bridge needs
  `Authorization: Bearer <token>` (`~/Library/Application Support/omacvm-bridge/token`
  → guest `~/.config/omacvm-bridge/token`, 0600). API: `src/bridge/README.md`.
- Full-screen capture (media keys, gestures): OmacVM.app's VM in front, and its
  window covers a display (the strip beside the notch excepted).
- Gestures protocol (one line each, `src/gestures/mac/omacvm-gestures.c`
  header): both sides first prove they know the Bridge's token (`C`, `M`,
  then the guest's `R <gestures> <glide> <proof> <name>`; the VM's name in
  base64, `OMACVM_VM_NAME_B64` in `/etc/omacvm/env`, from `omacvm apply`).
  Daemons from 2.4 and 2.5 say `H <gestures> <glide> <token> <name>` (the
  token itself) and are still let in; daemons without a token (2.3 and older)
  are refused until `omacvm update`. All VMs of one app share its network, so
  the helper reads the title of the app's front window (Accessibility) and
  sends frames, keys, the capture state and the escape combo's `Q` only to the VM whose name it holds
  (the exact name first, else the longest name in the title); without a match
  (older daemons, a VM renamed since its last `omacvm apply`) to every VM of
  that app. The helper captures the trackpad only when those VMs all want it,
  and the scroll momentum (a trackpad's scroll events dropped, `A`/`W`/`P`
  sent, every two-finger frame forwarded) only when they all want that.
  Which scroll is a trackpad's: `mac/scroll-model.h`, per event (phases and
  momentum of a scroll made while a trackpad has two fingers on it); wheel
  mice, smooth-scrolling mice and a Magic Mouse always pass to the VM app.
- OmacVM.app's keyboard: while QEMU's window has the keyboard (full grab, app
  active, window key) macOS's global shortcuts are off
  (CGSSetGlobalHotKeyOperatingMode, `omacvm-cocoa-system-shortcuts.patch`;
  logic in `omacvm-cocoa-shortcuts-logic.patch`, tested against macOS's whole
  list by `app/runtime/Tests/keys/test-shortcuts.sh` and in a real QEMU by
  `src/tests/vm-shortcuts.sh`). The switch belongs to QEMU's window-server
  connection (macOS restores it when QEMU dies); a watchdog thread turns it
  on after 2 s without the main thread. Off by default since 2.9.1 (not
  always handed back on the Mac mini): `macShortcuts` (org.omacvm.app,
  default true) → `OMACVM_MAC_SHORTCUTS=1` keeps them with macOS; false
  turns the switch on. Gestures' tap still takes ⌃⌥ Esc (and the old ⌃⌥⌘ Esc) first;
  QEMU's tap lets both through to it (omacvm-cocoa-escape-combo-tap.patch); the Bridge
  still routes media keys. Keyboard sharing apps (Synergy, Deskflow, #350): the
  window's switch `shareKeyboard` (org.omacvm.app, off by default; the test identity's
  org.omacvm.app.test) puts QEMU's tap (`OMACVM_KEYS_LAST=1`,
  `omacvm-cocoa-keys-last.patch`), Gestures' and the Bridge's media-key tap at the
  end of the chain (kCGTailAppendEventTap) instead of the head, so the sharing app
  sees the keys first (docs/troubleshooting.md, 34). The guest's modifier keys
  follow each key event's flags, left or right from the NX_DEVICE* bits, never
  flipped (`omacvm-cocoa-modifier-state*.patch`, ui/omacvm-modifiers.h, #412:
  with Universal Control Shift went up the moment it went down); only
  a key going down or a modifier changing presses one, a key going up only
  releases, a pointer event changes none (its flags can lag the keyboard,
  omacom/try-omarchy#421; `app/runtime/Tests/keys/test-modifier-state.sh`).
  So a key-up QEMU never sees is put right only by the let-gos: another app
  in front, the main window resigning key, Touch ID's panel, and the screen
  locking, the displays sleeping or another user's session
  (`omacvm-cocoa-keys-lock-let-go.patch`, `Tests/keys/test-keys-lock.sh`).
  Not covered: Universal Control taking the keyboard to another Mac while a
  modifier is down (it can stay down in the guest until the next key; not tested).
  Caps Lock: one
  press when the Mac's flag and the guest's lock differ; a change of the
  guest's Caps Lock LED (virtio-input EV_LED, QEMU's LED notifier with the LED
  mask) is the answer to a press of ours or the guest's own lock, so a lock
  the guest lost (a new session, a restart inside the VM) comes back at the
  next event. Num Lock and Scroll Lock changes are ignored. The virtio
  keyboard reports its start (DRIVER_OK, no LED changed: a press before it
  went nowhere, the LED wins) and a reset one reports no LED lit
  (`omacvm-virtio-input-leds-reset.patch`). Whether the guest's Caps Lock
  key locks is learnt from our presses (its LED answers within 2 s, no Shift
  around it); a key that does not lock (Omarchy 4.0: Compose, Caps Lock on
  both Shifts) gets one press per change of the Mac's flag, whatever the LED
  does, and so does one not known yet. Where it locks, a lock set in the
  guest stays until the Mac's flag changes; a press with Shift held that gets no
  answer (Omarchy 4.5: Shift + Caps Lock = Compose) leaves the guest's lock
  until the Mac's flag changes (`omacvm-cocoa-caps-lock*.patch`,
  ui/omacvm-capslock.h, #784, `app/runtime/Tests/keys/test-caps-lock.sh`;
  QEMU must keep exactly one keyboard). The tap deletes
  every key and modifier change the VM took from macOS's event stream; the one
  exception: with mac-ime on, while an input method has the keys, a Shift change
  also goes on to macOS (an input method's lone-Shift switch, #357): the tap
  decides before handleEvent, the VM gets it in the tap, and the input method
  gets the copy macOS gives back, which handleEvent takes by key code and
  direction (never its time stamp or CGEvent: on a real Mac neither matches)
  and never gives to the VM (`omacvm-cocoa-ime-shift*.patch`, ADR 0043;
  `test-ime-shift.sh`). Never let other modifier changes through: chords would
  look like lone or double modifier presses to macOS (#655's first form). Never
  give the input method a passed Shift in the tap: it then has it before macOS
  delivered it and WeChat Input does not switch (#655, 2026-11-01).
- Escape combo (Gestures): NEVER take the VM out of full screen or hide it
  (user, 2026-10-05). Out = macOS's own "Move left/right a space" shortcut
  (symbolic hotkeys 79/81, read per press: key, modifiers, enabled), posted
  at the HID level once the combo's keys are up, marked 0x0BAC0E5C (our tap
  and QEMU, `omacvm-cocoa-keys-for-macos.patch`, let it through), toward the
  Space the display showed before (`cameFrom`). Each move is checked: not
  moved or shortcut off → a Dock swipe (macOS 15 ignores the shortcut from
  the notched built-in's full-screen Space; the user's log 2026-10-06), then
  the other direction once; still not moved, or no Spaces info → one log
  line, nothing else: no notice in Omarchy (user, 2026-10-12; helpers up to
  3.0.18 sent `N <why>`), NEVER Mission Control (user, 2026-10-06).
  Swipe out to macOS (`SwipeOut`) moves the Space with the fingers (macOS's
  own Dock swipe, posted by Gestures), else the same way out, toward that
  side; no Space there = nothing, silently. Back in: the shortcut, else the VM's window to the front. An
  OmacVM.app window with the
  keyboard: the combo gives it to the app from before / Finder
  (`COMBO_WINDOW_OUT`), again in macOS brings the window back.
- Bridge media keys: the tap is at `.cghidEventTap` (macOS 27 sends volume
  only there). Brightness keys reach no tap on macOS 27: `hid-keys.swift`
  reads them with IOHIDManager (not seized; Input Monitoring): F1/F2 through
  the keyboard's own `FnFunctionUsageMap` (IORegistry; none on an Apple
  keyboard, also Bluetooth vendor 0x004C: Apple's F1/F2 default) and
  `com.apple.keyboard.fnState`, or the consumer/Apple brightness usages;
  acted on only with an OmacVM.app VM in front (`MediaRoute`), deduplicated
  against the tap (`BrightnessOnce`), and not stepped again when macOS
  changed the display itself (`OwnSteps`: not when the Bridge stepped it
  itself meanwhile). Held keys repeat at macOS's key repeat speed.
- AirPods and media controls (OmacVM.app, `mediaControls`, ADR 0058): while
  the VM's player plays, the launcher (not QEMU: macOS names a helper by its
  signing id, `org.omacvm.app.qemu`) holds `MPRemoteCommandCenter` targets
  and `MPNowPlayingInfoCenter` (`NowPlaying.swift`; rules in `OmacVMMedia`'s
  `MediaClaim`, `swift run media-tests`), so AirPods, Control Center and play
  keys that reach macOS go to the VM's player over `org.omacvm.media` (nr 9,
  every start). The Bridge's keys with the VM in front never reach macOS, and
  QEMU's tap takes no media keys: a press never counts twice. Rules on the
  main thread, the port read on its own thread, writes `MSG_DONTWAIT`; Now
  Playing is given up first in the Runner's QEMU-exit handler (the launcher
  outlives a crash). qemu.log `OmacVM: media controls: ...` (the switch at
  each start, claim, command, release with why; never a title); check line
  "media controls".
- The Mac's display on for a video (OmacVM.app, ADR 0070, no switch):
  `omacvm-displays` sends `{"inhibit": ["Virtual-1", ...]}` every 10 s while
  a window inhibits idle on Wayland (Hyprland's `inhibitingIdle`) with no
  `idle_inhibit` window rule (`j/getprop`: 0), on a shown workspace of an
  output that is on, not under another full-screen window, the session
  unlocked, and, if Chromium-based, only while its process holds a display
  wake lock (`DisplayLocks`: the agent serves `org.freedesktop.ScreenSaver`
  on the session bus, where Chromium tells only those; callers neither
  Chromium- nor Firefox-based get an error) or as the system's Chromium 157+; Firefox (`libxul.so` beside the
  program) gets a cookie for every reason, and its window counts without a
  Wayland inhibit while its process holds a "Playing video" or "Screen lock"
  lock (or their names in a language pack installed with that Firefox,
  `browser/extensions/langpack-*.xpi`; an error would move all of Firefox's locks off the name for good);
  for such a window the agent also holds Omarchy's own idle with its child
  `quickshell -p /usr/local/lib/omacvm/omacvm-awake.qml` (`GuestAwake`, a 1x1
  IdleInhibitor surface made once 2 s after it maps, as Hyprland 0.56 rechecks
  inhibitors only when one is made or goes; it quits when the 25 s lease in
  `$XDG_RUNTIME_DIR/omacvm/guest-awake` goes stale,
  ADR 0072); `[]` once when it ends. QEMU
  (`omacvm-cocoa-video-awake*.patch`, ui/omacvm-video-awake.h) holds
  PreventUserIdleDisplaySleep "OmacVM: the VM is playing video" while a
  listed output's window can be seen (guest-pause's sight), the VM runs and the list is under 30 s old; released on `[]`, the
  lease, out of sight, channel close, VM stop and before the Mac sleeps;
  powerd timeout 45 s, re-armed every 10 s. Never a system-sleep assertion;
  Stay Awake and no-idle-lock are never sent. qemu.log `OmacVM: video awake:
  ...`; `omacvm-displays status` `"inhibit"`. Tests `test-video-awake.sh`,
  `test_omacvm_displays.py`; `OMACVM_VIDEO_AWAKE=0` off,
  `OMACVM_TEST_VIDEO_SEEN=1` for hidden test windows on a locked test Mac
  (the test lock stands for the Mac's own).
- SSH: `gssh` checks each VM's host key, remembered the first time OmacVM sets
  the VM up (`~/Library/Application Support/omacvm/known_hosts/`, `vm_pin`);
  another key stops with exit 3 and `omacvm apply --vm NAME --reset-host-key`.
  OmacVM.app VMs are reached with their folder's key first (`ssh-key`,
  `app_ssh_key`). A VM that knows only another Mac's key (set up there, or
  before 3.0.12) gets the folder's key through the guest agent, without SSH
  (`VMKey.swift`; the guest script, key checks and texts in
  `OmacVMWindow/SSHRepair.swift`): root's `authorized_keys` only, the key as
  an argument, `systemctl try-restart sshd` only after an add (clears sshd's
  PerSourcePenalties, keeps open sessions). At each window start, before the
  feature switches made while the VM was stopped (qemu.log
  `OmacVM: SSH: ... added` only when it was missing). In Update VM, whose
  headless QEMU has the agent's port at the window's path: `wait_ssh 300
  refused` stops at the first "Permission denied", `FIX ssh-key` on stdout,
  the app answers on fd 3 (added, present, noagent, failed). Not fixed:
  `SSHKEY refused`, then the failed screen's Copy Command (`ssh_setup_command
  app` with the folder key, built by the app, never taken from the output)
  with an (i); a VM that turns the key down shuts down by ACPI
  (`qmp system_powerdown`). Tests: `src/tests/update-vm-watch.sh`,
  `swift run window-tests`.
- Scroll momentum in the guest (feature `scroll-momentum`, called Glide in the code and
  the experiment: the `Glide` class, `glide.sh`, `omacvm_glide.lua`, `OMACVM_GLIDE_*`): two-finger frames go through a One Euro
  filter (rigid spacing, so libinput never reads a pinch); below 80 mm/s the
  raw movement (× `RAW_SCALE` × self-calibration × scroll direction), above
  160 mm/s macOS's accelerated `A` deltas (× `POINT_UNITS`), smoothstep in
  between; after the lift the virtual fingers stay down and macOS's momentum
  (`W`) drains with τ = 25 ms, capped at 1000 mm/s (libinput's touch-jump
  limit), lifting 0.5 s after the last movement; `P` (macOS saw a magnify)
  restarts the touch as raw fingers once their spacing has changed by 5.5 mm and
  1.3 times what their centre moved (a flick can get a `P` too, #901; `test-glide.py`),
  beginning with the spacing from before the pinch: libinput wants 1.5 mm more from each
  finger, or small pinches and one with a resting finger are lost. Frames ≥ 3 ms apart; a lift and a new
  touch never share a frame. Virtual pad 1 × 1 m, the real trackpad in its
  middle. `omacvm_glide.lua`: `scroll_factor = 0.328 × 3.3 × 2 / scale` for the
  virtual trackpad, `scroll_touchpad = 1/3.3` for Chromium/Electron windows.
- Disk: GPT on NVMe: 2 GiB EFI at `/boot` + btrfs `@ @home @log` (+ `@factory`
  and snapper from omarchy-mac), `noatime,compress=zstd:1,space_cache=v2,discard=async`.
  GRUB (omarchy-mac's restore tooling expects it), normal and `--removable`.
  What the VM frees goes back to the Mac (QEMU `discard=unmap` punches holes
  in disk.img): `src/guest/disk-space.sh`, run by `apply.sh` at every full
  apply once the VM side worked, has snapper keep 2 update snapshots once
  (`KEEP`; omarchy-mac's 5 held deleted files for 5 updates; a number set by
  hand stays), `fstrim.timer` on, then btrfs's cleaner and a trim, both
  waited for (at most a minute together); `@factory` stays (factory reset). Check line "freeing disk space";
  `src/tests/disk-space.sh`. Check line "free space": WARN under 10 GiB free on `/`, where Omarchy's
  update stops (`omarchy-update-requires-free-space`, the same `df` reading).
  OmacVM.app's QEMU turns each guest flush into `fcntl(F_BARRIERFSYNC)`
  (`qemu-darwin-disk-flush-barrier.patch`, ADR 0053; `OMACVM_DISK_FLUSH=full|fsync`), qemu.log
  "OmacVM: disk flush: ...", check line "disk flush"; `src/tests/disk-flush.sh`,
  `app/runtime/Tests/disk/test-flush.sh`.
  A home disk (experimental, off by default; a build option like the disk's size, not a feature: the setup's
  Home disk row, `omacvm build --home-gb N` or its Custom questions; new VMs only, never a prebuilt one,
  ADR 0077): `HOME_GB` in vm.env,
  `data.img` in the VM's folder as a second NVMe disk (serial `omacvm-home`, the system
  disk's options, no boot index; the last disk in `Runner.arguments` and in every
  `qemu_headless`: `HomeDisk.swift`, `vm-common.sh`'s `HOME_DISK`; 2 queues at most, as each takes one of the
  VM's about 50 interrupt vectors and graphics lost its own from 16 vCPUs on), xfs on the whole disk with
  the label `omacvm-home`, fstab `LABEL=omacvm-home /home xfs noatime,discard,x-systemd.growfs`
  (`src/vm/base-install.sh`; no `@home` then). Larger only: the window's Home disk row
  (`DiskRow(home:)`, `VMDisk.growHome`), and systemd grows xfs at the mount. Check line
  "home disk"; `src/tests/home-disk.sh`, `swift run window-tests`. Never find a disk by its
  name: two NVMe disks get nvme0n1 and nvme1n1 in the order they answer (by serial, label,
  UUID or PARTUUID).
- Kernel: stock `linux-aarch64`, booted as `/boot/vmlinuz-linux` (a copy of
  its `/boot/Image`, kept current by a pacman hook, `src/kernel/stock-kernel.sh`:
  only that name pairs with `initramfs-linux.img` in GRUB and grub-btrfs);
  with `--thp-kernel` also `linux-aarch64-thp`
  (`/boot/vmlinuz-linux-aarch64-thp`, GRUB default via `GRUB_TOP_LEVEL`), stock as fallback. Cmdline
  `loglevel=3 quiet mitigations=off nowatchdog`.

### OmacVM.app's VM window (`SettingsView.swift`, docs/design/settings-3.1)

Sections in order: General, Display (then Battery: the Battery saver group, under Display's sidebar item), Input, Output (the sound, from 3.1.17), Sharing & Devices, Storage & Updates.

Every setting in the window, where it is kept, its default and whether it is
per VM or for the app (every VM). The window reads them again when it comes to
the front, so `omacvm` and the control centre changes show; 3.1 kept 3.0's keys,
so an update keeps every choice. App-wide keys are in the app's domain
(`org.omacvm.app`; the test identity `org.omacvm.app.test`) or Gestures'
(`org.omacvm.gestures`; the test identity `org.omacvm.test.gestures`). VM files
are in the VM's folder. `OmacVM --settings-dump` prints them all as the window
reads them; `src/tests/app-settings.sh` checks defaults, relaunches, two VMs,
3.0's files and the CLI. `OmacVM --render-vm-window DIR` (`swift build`, CI)
draws the window offscreen for made-up VMs, light and dark, and exits 1 when a
part leaves the window's sides, the settings are wider than their column (the
sidebar moves; GitHub's macos-15 shows scroll bars always: put
`-AppleShowScrollBars Always` before `--render-vm-window` to draw it so
anywhere), a sheet or popover is taller than the window,
or the memory warning is missing 2 GB above this Mac's Best tier, lies outside
its card or the window, or shows at Best (`DIR/heights.txt` says which); a
new note or (i) gets a `layoutProbe` and a picture there.

| Setting | Key or file | Default | Scope |
|---|---|---|---|
| Resources | `vm.env` `CPUS`, `MEM_MB` (`omacvm resources`) | the tier chosen at setup (Balanced) | VM |
| VM CPU clock saver (experimental; Battery saver group) | `vcpuClockSaver` (bool; QEMU, which runs as the app, reads and watches it live (KVO); `OMACVM_VCPU_CLOCK_SAVER=1\|0` decides for a QEMU not started as the app or a test; `gpuSafeMode` sets `0`; `qemu-hvf-vcpu-clock-saver*.patch`, `omacvm-cocoa-vcpu-clock-saver.patch`, `include/qemu/omacvm-vcpu-clock-saver.h`: every vCPU thread joins one `AudioWorkIntervalCreate` work interval, never started (QoS, priority, timer tier kept), so macOS sets their clock by their own load, not the window's; a change reaches each vCPU as `async_run_on_cpu` work and it joins or leaves on its own thread; leaves before its thread ends; a failed join is not tried again until off; never on in a run: nothing queued or loaded; qemu.log `OmacVM: vCPU clock saver: on, N of M vCPUs (why)\|off (why)\|not available: ... (why)` (why: `the switch`, `OMACVM_VCPU_CLOCK_SAVER`, `not started as the app`); `omacvm check` "VM CPU clock saver" ok / warning; rare dropped video frames accepted for this opt-in (USER-1114a); ADR 0073; tests `app/runtime/Tests/vcpu/test-vcpu-clock-saver.sh`, `src/tests/vcpu-clock-saver-check.sh`) | `false` | app |
| Graphics | `graphics`: `auto`, `opengl`, `vulkan` (`omacvm graphics`) | `auto` (no file) | VM |
| WebGPU and GPU compute (with Vulkan) | `features` `gpu-compute=on\|off` (`omacvm enable\|disable gpu-compute`, the control centre); switched while the VM is stopped: + `gpu-compute-pending`, set up at the next start (as Mac input) | on (no word = on) | VM |
| Graphics without QEMU's lock | `gpuOffMainLoop` (bool; hidden `gpuMainLoop` and `gpuSafeMode` force it off; read at each start; ADR 0046) | `true` (3.1.18 to 3.1.25: `false`, experimental; switch from 3.1.19) | app |
| Vulkan windows without a copy | `vkWindowsNoCopy` (bool; hidden `vkWindowsCopy` and `gpuSafeMode` force it off; read at each start; QEMU env `OMACVM_VK_WINDOWS=iosurface`, KosmicKrisp only; ADR 0047) | `true` (3.1.24 and 3.1.25: `false`, experimental) | app |
| Closing the window | `closeAction`: `shutdown`, `keepRunning`, `ask` (QEMU: `OMACVM_CLOSE_ACTION`) | `shutdown` | app |
| Start in: Window / Full screen | `startFullScreen` (bool) | `true` | app |
| Start in: Full screen including notch | `notch-mode`: `fullpanel` (`omacvm fullscreen`) | native (no file) | VM |
| Skip the notch (with a notch; its (i) has a picture) | `notch-skip`: `on` (`omacvm notch --skip on\|off`, the control centre); the VM gets it at each start (SMBIOS `omacvm.notchskip=1`) and while it runs (guest agent: `/run/omacvm/notch-skip`) | off (no file) | VM |
| Full-screen apps use the notch strip (with a notch; under Skip the notch; #890) | `notch-apps`: `on` (`omacvm notch --apps on\|off`; no control centre row); only Full screen including notch: Omanotch's bar patch (v46, `notchApps`) parks FullPanel's bar while a window on that display is in full screen, so the window reaches the top edge, instead of the black strip; the VM gets it at each start (SMBIOS `omacvm.notchapps=1` -> host.env `OMACVM_NOTCHAPPS=1`) and while it runs (guest agent: `/run/omacvm/notch-apps`, `Runner.watchNotchSwitch`); `notch-apps-ready` from apply; qemu.log `OmacVM: full-screen apps use the notch strip: on` | off (no file) | VM |
| (no row) The guest's scale, for Full screen including notch's next start | `fullpanel-scale`: 1/120 steps, written by QEMU from the VM's display agent (#355) | none (the panel's own size) | VM |
| (no row) The built-in display's notch, for Full screen including notch with the lid closed | `builtinNotch`: "<mac> LxRxHxWxD", <mac> = 16 hex digits of a SHA-256 of the Mac's IOPlatformUUID; written by the app whenever it measures a notch (launch, display change, VM start), used only with no built-in display online and only on that Mac (#716, ADR 0044) | none | app |
| Keep the Dock and hot corners away | `keepDockAway` (bool) | `true` | app |
| HDR and 10-bit colour (experimental; only shown with a display that can show HDR) | `hdr` (bool, the key it had while hidden; `gpuSafeMode` keeps it off; read at each start: with a display that can show HDR, SMBIOS `omacvm.deepcolor=1` and QEMU env `OMACVM_GL_EDR=1`; qemu.log `OmacVM: HDR: on\|off (why)` (only when the switch was on at that start: no line = started with it off); a restart inside the VM keeps QEMU and that start's value, so while the VM runs with the other value the row says so, in orange and before GPU safe mode's line, which also counts only from the next start (`HDRNote` in `OmacVMWindow`, read from that line; `swift run window-tests`); in the VM `omacvm-display-sync` runs Virtual-1 PQ and gives every window `tonemap = "clamp"`, else Chrome looked gray; screenshots and shares of PQ windows at SDR white through `src/app/guest/hypr-capture/` (check line "HDR captures", #579); with deep colour the driver's connectors take Hyprland's HDR output metadata (`linux-virtio-gpu-hdr-metadata.patch`), so Omarchy's recorder (gpu-screen-recorder over KMS) makes SDR of the PQ screen (check line "HDR recordings"; display-sync's SDR rule for Virtual-1 keeps `supports_hdr = 1` and `omacvm_app.lua` sets `render:cm_auto_hdr = 0`, so that metadata follows display-sync's mode); while Extra brightness is on the guest is told `edr` 1 and its PQ frames end at SDR white, ADR 0050; test builds: `OMACVM_TEST_EDR=potential,headroom` counts as an HDR display at start (potential above 1), so a hidden test VM on an SDR Mac gets HDR, ADR 0049) | `false` | app |
| HDR only in full screen (experimental; Battery saver group, only shown with a display that can show HDR, the switch only with HDR on and not in GPU safe mode) | `hdrFullScreenOnly` (bool; QEMU, which runs as the app, reads and watches it live (KVO) only for a start with HDR; `OMACVM_HDR_FULL_SCREEN_ONLY=1` for a QEMU not started as the app; on: Virtual-1's layout entry has `"hdr_follow": true` and `omacvm-displays` writes `sdr\|pq\|off\|declined: why` to `$XDG_RUNTIME_DIR/omacvm/display-sync/hdr-follow` and runs `omacvm-display-sync --hdr` (only the HDR part of Virtual-1's last rule, outside the loop guard): 8-bit sRGB (`bitdepth = 8, cm = "srgb"`, `supports_hdr = 1`) while no window on Virtual-1 is in Hyprland's full screen (mode 2, shown workspace or special workspace), today's PQ rule while one is, at once into full screen, 2 s after, never two switches within 1.5 s; declines (PQ as before) on `render:cm_auto_hdr`, `render:direct_scanout`, `quirks:prefer_hdr` or an own Virtual-1 rule in monitors.lua, or a refused 8-bit rule; QEMU tags each frame by its depth, never draws a frame into surfaces of the other colour (`omacvm-cocoa-present-depth-hold.patch`, held to the hold-off's end, unconditional with HDR), never draws a new depth's first frame (Hyprland's undrawn buffer of the format change: held until the guest's next flush, at most 200 ms; `omacvm-cocoa-present-depth-first.patch`, `OMACVM_GL_DEPTH_FIRST=0` draws it), and while the frames are 8-bit tells the guest the headroom the display had while PQ showed (else its most, capped 16; `omacvm-cocoa-hdr-follow*.patch`, `ui/omacvm-hdr-follow.h`); off: layout, headroom and rule exactly as before; qemu.log `cocoa: HDR in full screen only: on (...)\|off (HDR as before)`, a minute line of SDR <-> PQ switches, `cocoa: present: a PQ\|sRGB frame held ...`, `cocoa: present: a new depth's first frame (8-bit\|10-bit) held ...`; check's "HDR output" line names the state or the reason; ADR 0074) | `false` | app |
| Extra brightness (experimental; only shown with a display above 2x EDR headroom, potential > 2.05) | `extraBrightness` (bool; written only by the person's switches: this row, the VM's Display panel or `omacvm extra-brightness` (the app's answer on the control port) and `defaults write`; a start, stop, update, HDR, GPU safe mode or a display without the headroom only read it, so it stays as set (`src/tests/app-settings.sh` (f)); QEMU, which runs as the app, reads and watches it live (KVO, again when the window is seen); `OMACVM_EXTRA_BRIGHT=1` for a QEMU not started as the app; `gpuSafeMode` keeps it off; the VM's frames up to 2x in extended linear sRGB surfaces with EDR; wins over HDR: PQ frames decoded, clipped at SDR white, the guest told `edr` 1 while on; `omacvm-cocoa-extra-brightness*.patch`; qemu.log `cocoa: extra brightness: on, 2.00x\|held back by macOS, 1.40x` (`, over HDR` with PQ) `\|not on this display\|off (why)`; test builds: `OMACVM_TEST_EDR=potential,headroom` (also the guest's HDR headroom); ADR 0050) | `false` | app |
| Pause drawing while hidden (experimental; Battery saver group) | `pauseWhileHidden` (bool; QEMU, which runs as the app, reads and watches it live (KVO); `OMACVM_GUEST_PAUSE=1\|0` decides for a QEMU not started as the app or a test; `omacvm-cocoa-guest-pause*.patch`, ui/omacvm-guest-pause.h: once none of the main window can be seen for 2 s (occlusion: minimised, covered, another Space, closed with Keep running; or the screen locked, the displays asleep, another user on the console) the guest's display agent gets `{"unseen": ["Virtual-1"]}` on org.omacvm.display (only an agent whose hello says `"pause": 1`) and turns that display off with Hyprland's DPMS (not while a screencast of it or any window share runs, nor in the 3 s after its start or a lost event socket; only displays it turned off itself go on again; list in `$XDG_RUNTIME_DIR/omacvm/paused-displays`, turned on by a restarted agent; while one is off it also holds Hyprland's `misc:mouse_move_enables_dpms` and `misc:key_press_enables_dpms` off (Omarchy turns both on, and Hyprland then turns EVERY display on at any move or key: with the VM on two displays each move on the other one woke the paused one and the Mac's next "unseen" turned it off again), only those that were on (`j/getoption`: `bool` in Hyprland 0.56, `int` before; another answer: left alone), set with `eval hl.config(...)`, off again after a `configreloaded`, back when nothing is paused, when another display goes off by itself (the guest's idle: input wakes it as usual) and at the agent's next start (`$XDG_RUNTIME_DIR/omacvm/paused-wake`); `omacvm-displays pause` (`wake_off`); check's "every Mac display" line), `{"unseen": []}` at once when seen again, the window keeping its last picture until the guest's first frame (at most 1 s); the channel drops lines it cannot write at once, so "unseen" is a lease said again every 5 s (no word for 15 s: the agent turns its displays on) and "seen" again every 0.25 s until the first frame (at most 5 s); qemu.log `OmacVM: pause drawing while hidden: on\|off (...)`, each word for the guest and what became of it (`told the VM to stop drawing ...`, `told the VM to draw again after N s (its display went off\|did not go off)`, `... but the VM was not told (its display channel is closed\|its display agent has not said hello\|... cannot pause\|the display channel did not take the line)`; only when that changes, so the lease adds none, at most 20 lines in 10 minutes; out of sight for 2 s with nobody to tell: once) and per pause `omacvm: guest drawing: paused for N s ...; frames again A and B ms after it was seen`; the agent's journal says once per cause why an unseen display is not off (a window share with its name, a share of that display, no answer from Hyprland, a refused DPMS request with Hyprland's answer, a display the guest had turned off itself; at most 10 lines a minute); test `app/runtime/Tests/display/test-guest-pause.sh`, `src/app/guest/tests/test_omacvm_displays.py`) | `false` | app |
| Pointer on its own layer (experimental; Battery saver group) | `pointerPlane` (bool; read at each start: SMBIOS `omacvm.pointerplane=2` (`=1` from 3.2.4 and older: its QEMU showed the pointer on the main window only, so the loader then takes the stock driver); the VM's `omacvm-virtio-gpu-load` loads OmacVM's virtio-gpu driver with `cursor_plane=1` (a cursor plane on every output; never with the hidden `macPointer`: it needs the hotspot; the 10-bit formats only with HDR: `deep_color=1`), and `omacvm_app.lua` puts the pointer on the cursor plane when the running driver shows it; QEMU's cursor layer shows it over the main window and a pointer layer over each other display's window (`omacvm-cocoa-pointer-heads*.patch`, #554: an output without a plane got no pointer at all), with Extra brightness at the frames' gain (half floats, EDR: `omacvm-cocoa-pointer-bright*.patch`); qemu.log `OmacVM: pointer layer: asked\|off (why)` (the check line says what runs); check line "Pointer layer"; ADR 0054) | `false` | app |
| Pointer on its own layer (experimental) | `pointerPlane` (bool; read at each start: SMBIOS `omacvm.pointerplane=2` (`=1` from 3.2.4 and older: its QEMU showed the pointer on the main window only, so the loader then takes the stock driver); the VM's `omacvm-virtio-gpu-load` loads OmacVM's virtio-gpu driver with `cursor_plane=1` (a cursor plane on every output; never with the hidden `macPointer`: it needs the hotspot; the 10-bit formats only with HDR: `deep_color=1`), and `omacvm_app.lua` puts the pointer on the cursor plane when the running driver shows it; QEMU's cursor layer shows it over the main window and a pointer layer over each other display's window (`omacvm-cocoa-pointer-heads*.patch`, #554: an output without a plane got no pointer at all), with Extra brightness at the frames' gain (half floats, EDR: `omacvm-cocoa-pointer-bright*.patch`); qemu.log `OmacVM: pointer layer: asked\|off (why)` (the check line says what runs); check line "Pointer layer"; ADR 0054) | `false` | app |
| Mac pointer for the VM (experimental, hidden) | `macPointer` (bool, no switch: `defaults write org.omacvm.app macPointer -bool true`; read at each start: QEMU env `OMACVM_HW_CURSOR=1` and SMBIOS `omacvm.hwcursor=1`; QEMU makes the image on virtio-gpu's cursor plane the Mac's own cursor (`omacvm-cocoa-hw-cursor*.patch`), so macOS moves the pointer; the plane shows only to a compositor that sends the pointer's hotspot, so the VM builds Omarchy's aquamarine again with `src/app/guest/aquamarine/aquamarine-cursor-plane-hotspot.patch` (`omacvm-aquamarine-build`: Omarchy's recipe of the installed version, pinned by commit and sha256 in `src/app/guest/aquamarine/recipes` (no pin: no build), only the library kept, in `/usr/local/lib/omacvm/aquamarine/<version>`; by `omacvm apply` in a start that asks and by hand; no pacman hook; once Omarchy's own library sends the hotspots, nothing built and `OMACVM_MAC_POINTER=omarchy`), and `omacvm-app-host` hands it to Hyprland only in a start that asks and only a build of the installed version (`/run/omacvm/mac-pointer.env`, read by the compositor's unit and `omacvm_app.lua`); else Omarchy's library and Hyprland's own pointer, never the pointer layer; check line "Mac pointer"; ADR 0075; `src/tests/aquamarine-build.sh`) | `false` | app |
| Ghostty on the Mac's GPU (experimental; under Graphics) | `ghosttyGPU` (bool; read at each start: `Settings.ghosttyGPUStart` -> `GhosttyGPU.start` in `OmacVMWindow`, on only with the switch, no GPU safe mode, Venus at that start and KosmicKrisp as its Vulkan driver (`Graphics.vulkanDriverKind`); SMBIOS `omacvm.glzink=1` (host.env `OMACVM_GLZINK=1`), and the VM's EGL vendor library starts Ghostty on Zink over Venus with OpenGL 4.3 instead of llvmpipe (ADR 0064's amendment); qemu.log `OmacVM: Ghostty on the Mac's GPU: on\|off (why)` only while the switch is on; the row says what the running VM's start did, as the HDR row (`GhosttyGPU.subtitle`); check line "Ghostty" names the driver Mesa took; `swift run window-tests`, `src/tests/app-settings.sh` (h)) | `false` | app |
| Copy only what changed | `partialPresent` (bool; read at each start, `Settings.partialPresentStart(hdr:)`: not in GPU safe mode, with `OMACVM_GL_PRESENT=layer` or an inherited `OMACVM_GL_PRESENT_DAMAGE=0`, and not for an HDR start until its check on an HDR display (ADR 0051's addendum); QEMU env `OMACVM_GL_PRESENT_DAMAGE=1` (an inherited `=check` stays) and SMBIOS `omacvm.damage=1` (the VM's `omacvm-virtio-gpu-load` loads OmacVM's driver for its damage fix before Linux 7.4; ADR 0049's 2026-11-16 amendment, held for the owner's go): QEMU draws only the box the VM changed since a surface's last draw; qemu.log `OmacVM: partial present: on\|off (why)` and once a minute `partial present, last N s:` (frames in part, in full and why, the boxes' size); `omacvm check` "Copy only what changed"; `src/tests/app-settings.sh` (g2), `src/tests/partial-check.sh`; ADR 0051) | `true` (3.5.0) | app |
| Draw only what changed (experimental; Battery saver group) | `presentTiles` (bool; read at each start, `Settings.presentTilesStart`: not in GPU safe mode or with `OMACVM_GL_PRESENT=layer`; QEMU env `OMACVM_GL_PRESENT_TILES=1` and SMBIOS `omacvm.damage=1`, so the VM's `omacvm-virtio-gpu-load` loads OmacVM's virtio-gpu driver for its Linux 7.4 damage fix (a 7.4 kernel has it: stock); the fix is built into OmacVM's driver, not an option, so HDR and the pointer layer send the changed parts with this switch off too, and QEMU without tiles draws whole frames; a frame that changed in at most 12 256x256 tiles goes to WindowServer as those tiles, each drawn with the viewport inside its own surface (the tile program and `omacvm_pt_tex_rect` in `ui/omacvm-present-tiles.h`; 3.2.14 squeezed the tiles right of x 4096 on pictures wider than 4352 pixels, section 8; `Tests/display/test-present-tiles-gl.m`, `--gpu` on a test Mac); qemu.log `OmacVM: tiled present: on\|off (why)` and once a minute `tiled present, last minute:`; check line "Changed parts"; `src/tests/app-settings.sh` (g); the release row `src/tests/e2e/present-locked.sh`; ADR 0055) | `false` | app |
| Show frames directly (experimental; Battery saver group; #864) | `presentDirect` (bool; read at each start, `Settings.presentDirectStart`: not in GPU safe mode or with `OMACVM_GL_PRESENT=layer`; QEMU env `OMACVM_GL_PRESENT_DIRECT=1`, removed when off (an inherited one too); virglrenderer reads it once: on, a guest scanout buffer (2D, one level, BGRX/BGRA 8-bit or 10-bit, not QEMU's own y_0_top ones, at most 16384 a side) is an IOSurface bound as a RECTANGLE texture, and QEMU puts the one flushed on the layer as it is after virgl's fence for the guest's last write (`virgl-scanout-iosurface.patch`, `omacvm-cocoa-present-direct.patch`); a write into a buffer still in use moves it to a spare IOSurface with a GPU copy (at most 3 a buffer; spares and the samplers' 2D shadows charged to the GPU budget as display memory, past it at most 512 MB for all buffers, then none); drawn as before: extra brightness, a scanout of part of the buffer, GPU safe mode's layer, second outputs; off, no IOSurface buffer, every frame drawn as before; qemu.log `OmacVM: direct present: on\|off (why)` (only with the switch on), virgl's `scanout buffers as IOSurfaces (QEMU shows them directly): on\|off`, QEMU's `the guest's IOSurface frames, last minute:`; test hook `OMACVM_TEST_PACE_CHECK=1`; `src/tests/app-settings.sh` (g1)) | `false` | app |
| Battery saver (experimental; its own card after Display; `BatterySaverGroup.swift`, rules in `OmacVMFeatures/BatterySaver.swift`, design docs/design/battery-saver.md) | none of its own: the top switch of VM CPU clock saver, Pause drawing while hidden, Fewer animations, HDR only in full screen, Prefer VP9 on YouTube, Pointer on its own layer, Draw only what changed and Show frames directly (in that order, indented under it when open). On while any shown one is on; its line says `n of m on.` (shown ones; a greyed-out one counts, a hidden one does not); on turns on every shown one that is not greyed out (never HDR for HDR only in full screen), off turns off every shown one that is on, each through its own path (the app's keys; the two VM features through `FeatureSwitch`: record + pending file while stopped, one `omacvm enable\|disable F...` while it runs). Open or closed: `batterySaverExpanded` (bool, app-wide window chrome, no row, not in `--settings-dump`). `OmacVM --battery-saver on\|off\|status --vm NAME` runs the top switch without a window and prints the group's state as JSON (the e2e rows). `swift run features-tests`, pictures `page-4-battery-saver-closed`, `page-5-battery-saver-open`, `popover-5-battery-saver` | off (all eight off) | app + VM |
| Escape combo | Gestures `EscapeSwipe`: `pointer`, `all` (also the control centre, `omacvm gestures`) | `pointer` (Focused monitor) | app |
| Magic Mouse swipe (with a Magic Mouse) | Gestures `MouseSwipeFingers`: 3, 4 | 4 | app |
| Keyboard access | macOS: Accessibility ("control the computer") for the app; asked only from the window's Allow… (QEMU makes its full-grab tap only when already allowed, `omacvm-cocoa-tap-no-ask.patch`: no macOS dialog at a VM start) | asked | Mac |
| Mac input | `features` `mac-ime=on` (+ `mac-ime-pending` while stopped) | off | VM |
| Drag and drop files | `features` `drag-drop=on` (+ `drag-drop-pending` while stopped); qemu.log `OmacVM: drag and drop: on (waiting for the VM)\|off` and per drop `OmacVM: drop: ...` (counts, sizes, never names); check line "drag and drop" | off | VM |
| USB security key (experimental; Sharing & Devices; OmacVM.app only) | `features` `security-key=on` (+ `security-key-pending` while stopped; `omacvm enable\|disable security-key`); only a start with it on gets the `org.omacvm.fido` port (nr 11, `MacLinks.securityKey`) and the Mac side's thread (`Runner.startSecurityKey`, `OmacVMFIDO`); the guest's `omacvm-fido` relay from `src/fido/guest/install.sh`; check line "USB security key" (a FAIL for leftovers while off); docs/security-key.md, `src/fido/` above | off | VM |
| Fewer animations (experimental; Battery saver group) | `features` `fewer-animations=on` (+ `fewer-animations-pending` while stopped); check line "Fewer animations" | off | VM |
| Prefer VP9 on YouTube (experimental; Battery saver group, only shown on a Mac without an AV1 decoder, `Mac.decodesAV1`, or while on) | `features` `youtube-vp9=on` (+ `youtube-vp9-pending` while stopped; test builds: `OMACVM_TEST_AV1=hw\|no` for the row, `OMACVM_MAC_AV1=hw\|no` for the command); check line "Prefer VP9 on YouTube" | off | VM |
| The Apple logo's light (opt-in; Display; only shown on a Mac with a lit logo, `Mac.hasLitLogo`: `bklb-backlight` in the IORegistry, or while on; #844 #845) | `features` `logo-light=on` (+ `logo-light-pending` while stopped; the start's apply sets the Bridge's `logo_light`, which loads CoreBrightness only while true); check line "logo light" | off | VM |
| Swipe out to macOS | Gestures `SwipeOut` (bool); hidden `SwipeOutTravel` (trackpad widths per Space, 0.15-1.5) | `false`; 0.5 | app |
| Mac key layout (Input card; only for a VM whose layout has an XKB Mac variant: de, ch de/fr, fr, gb, it, nl, pt, se, dk, fi, is) | vm.env `KEYBOARD` of that VM (`'de mac'` on, `'de'` off; `MacKeyLayout` in OmacVMFeatures, the pairs are `src/keyboard/mac-layout.sh`'s, `src/keyboard/test.sh` compares them); read by `omacvm apply` (Update VM), so it counts from the next one; right Option = level 3 (`level3(ralt_switch)`), left Option stays Alt; es and no keep the PC layout (XKB has no `es(mac)`, `no(mac)` has no level 3 key) (#784) | on for VMs set up from 3.6.0, off (PC layout) for VMs before | app + VM |
| Keyboard sharing apps | `shareKeyboard` (bool; QEMU's `OMACVM_KEYS_LAST=1` at each start; Gestures and the Bridge read it when they make their taps) | `false` (3.0.18: defaults only; switch from 3.1.23) | app |
| Touch display (experimental; Input; only shown on a Mac with a touch display, `Mac.hasTouchDisplay` = `TouchDisplay.connected()`, or while on; #843) | `touchDisplay` (bool; read at each start: with a touch display, QEMU's `-device virtio-multitouch-pci` last of its arguments and env `OMACVM_TOUCH=1` (else `0`: no recognizer, `omacvm-cocoa-touch.patch`); `OMACVM_TOUCH_SCREEN=1\|0` overrides the switch for tests; qemu.log `OmacVM: touch screen: on\|off (why)`) | `false` | app |
| Sound on its own thread | `audioThread` (bool; hidden `audioMainLoop`, `audioClassic` force it off; read at each start; the playback buffers follow the Mac's output (#548): a start with a Bluetooth/AirPlay output uses the main loop's queue, 44.1 kHz 512 frames (`AudioPath.threadWirelessOptions`), a switch to one while it runs 512 frames (the app's size file, `OMACVM_AUDIO_OUT_FRAMES_FILE`, `AudioOutputSize`), a refused start the next size (`qemu-sdl-audio-out-size*.patch`); check line "sound buffers") | `true` (from 3.1.17; 3.1.16 `false`) | app |
| AirPods and media controls | `mediaControls` (bool; the launcher watches it (KVO), so it counts at once in a running VM; the VM is macOS's Now Playing app while its player plays: `NowPlaying.swift`, ADR 0058; qemu.log `OmacVM: media controls: on\|off` at each start; check line "media controls") | `true`; the test identity `false` (a test VM never takes the person's AirPods) | app |
| Camera (Sharing & Devices; shown while the VM's `camera` feature is on) | `cameraID` and `cameraName` (strings: macOS's unique ID and the name; `CameraPreference` in `src/bridge/mac/camera.swift`, also `defaults write org.omacvm.app cameraName NAME`); `pickCamera` takes the chosen camera while it can be used (by its ID, else by its name: a USB or display camera's ID holds its port), else Automatic; read at every camera start, a change re-picks a running camera at once (`CameraPreference.changed`), the chosen camera connected while another runs switches to it, and one that gives no picture (a virtual camera whose app is not running) is skipped until the VM stops reading or it connects again; `--settings-dump` `camera` (the name or `automatic`); `src/bridge/mac/test-camera.sh`, `src/tests/app-settings.sh` | Automatic (no keys) | app |
| Mac folder | `mac-folder` (the folder's path) | off (no file) | VM |
| USB devices | `usb-enabled`, remembered devices `usb.json`; while on, QEMU's app menu has "USB Devices…" (`OMACVM_USB_REQUEST`, `omacvm-cocoa-usb-menu.patch`: QEMU yields its activation to the app, which opens its list, USBRun.showList) | off | VM |
| Fast network | `fast-network` + `features` `fast-network=on` | off | VM |
| Disk | `disk.img`'s length, `vm.env` `DISK_GB`; `disk-jobs`, `disk-resize` | 64 GB at setup | VM |
| Home disk (experimental; the setup: Off or a size, off while Download is chosen; the VM window: only for a VM built with one, larger only) | `data.img`'s length, `vm.env` `HOME_GB` (also `omacvm build --home-gb N`; the line is what says the VM has one) | none (no line: `/home` on `disk.img`) | VM |
| Move to Omarchy 4.5 (no switch: a card under the header on every Omarchy 4.0 VM, not dismissable; while the backup is kept, Storage's "Omarchy 4.0 backup" row) | `omarchy` (written by apply from the guest's `omarchy-move.sh record`: `4.5.0 aarch64 stable`, `4.0.3rc4 omarchy-mac rc`; no file = offered, the guest's preflight decides), `move-4.5` (the journal, `format=1`: `state` running, failed, interrupted, undoing, done, kept, undone or done-final, `step` of 8, `pid`, `qemu_pid`, `settle_pid`, `boot`, `resumable`, `commit_started`, `ask_guest`, `guest_state`, `guest_phase`, `backup_at`, `reason`), `before-omarchy-4.5/` (APFS clones of disk.img and efi-vars.fd, the small records, README.txt; until Delete Backup…, on the card or the backup row), `move-4.5.stop` (Stop and Quit); `app/scripts/move-vm.sh`, `OmarchyMoveCard.swift`, rules `OmacVMWindow/OmarchyMove.swift` (`swift run window-tests`), `src/tests/app-move-vm.sh`, pictures `window-move-*`, `sheet-move-*` | offered on 4.0 | VM |
| VMs folder | `vmsRoot`, `otherVMsRoots` | `~/OmacVM` | app |
| omacvm in Terminal | a link to the app's `omacvm` on the PATH | not installed | Mac |
| Check for updates once a week | `~/Library/Application Support/omacvm/settings.json` `update_checks` (shared with the control centre) | `true` | app |
| The icon's look (click the header's icon) | `appIconTheme`: `default` or an Omarchy theme's id; in the Dock from the launcher, QEMU and, while the app is not running, the Dock tile plug-in (`src/icon/` row) | `default` | app |

## 5. Build pipeline (omacvm build)

1. Questionnaire (see `build.sh` above); keyboard, timezone, language from the
   Mac.
2. OmacVM.app's own `create-vm.sh` (`app_create`): the live installer
   (try-omarchy, pinned in `src/vm/live/release.sh`), `src/vm/base-install.sh`,
   `src/vm/omarchy-install.sh` (temporary NOPASSWD + `verifypw=any` sudo,
   removed by trap; SSH firewall rule kept even if ufw cannot apply it live);
   the password goes in on stdin and is hashed in the VM.
3. `src/cmd/apply.sh` with every feature explicit: Mac side, token, `src/`,
   `src/guest/install.sh` (Omanotch included); reboot.

`--prebuilt` replaces step 2 with the app's `prebuilt-vm.sh`: download the
image (the newest GitHub release `prebuilt-*` with an image of the same major
version up to this one, parts checked by SHA-256), unpack the disk, a seed ISO
(OMACVM-SEED: user, hash, root key, hostname, keyboard, timezone, language,
the Mac's network), headless first boot (`omacvm-firstboot` before SDDM),
then step 3.
Images: `src/prebuilt/make-image.sh app` (`docs/prebuilt.md`); run it from
a copy of the checkout, not from one you edit (bash reads scripts as it goes).

## 6. Standard procedures

- **Build**: `./omacvm build` or unattended with `OMACVM_PASSWORD=… ./omacvm build --yes …` (`--plan --json` first).
- **Update**: `./omacvm update` (pull, Mac side, every running OmacVM VM; keeps feature choices); one VM: `./omacvm apply --vm <name>`.
- **Features**: `./omacvm features|enable|disable … --vm <name>`.
- **Try the questionnaire**: `./omacvm build --dry-run`; scripted with `expect` for tests (it reads `/dev/tty`).
- **Scroll momentum diagnostics**: Mac helper `-v --record` (`src/gestures/mac/install.sh -v --record`, back without), guest `OMACVM_GLIDE_DEBUG=1` / `OMACVM_GLIDE_RECORD=1` in a systemd drop-in for `omacvm-gestures`; `docs/experiments/scroll-analysis/`.
- **SSH**: `ssh -i ~/.ssh/omacvm -p <port> root@127.0.0.1` (the VM folder's
  `SSH_PORT`; on the fast network its address from `/var/db/dhcpd_leases`, `app_ip`).
- **As the desktop user over SSH**: `sudo -u <user> env XDG_RUNTIME_DIR=/run/user/1000 bash -c 'source /usr/share/omarchy/default/bash/env-bootstrap; <cmd>'`
  (`hyprctl`/`grim` also need `WAYLAND_DISPLAY=wayland-1` and `HYPRLAND_INSTANCE_SIGNATURE=$(ls /run/user/1000/hypr | head -1)`).
- **Screenshot the guest**: `grim -o Virtual-1` as above.
- **Camera**: in the VM `omacvm-camera --status`, `journalctl --user -u omacvm-camera`,
  `ffmpeg -f v4l2 -i /dev/video42 -frames 30 -f null -` (reads it, so the Mac's camera turns on); the
  Bridge's log `camera:` lines. Without the camera permission (or to test the path):
  `OMACVM_CAMERA=test` in the Bridge's or the app's environment sends a moving test picture.
- **Microphone**: as the desktop user `pw-record --rate 48000 --channels 1 /tmp/m.wav` for a few seconds;
  all zeros = the VM's app has no microphone permission (or no sound card: `pactl list short sources`).
- **Bridge from the guest**: `omacvm-bridge state|audio|display|events`; from the Mac:
  `curl -H "Authorization: Bearer $(cat ~/Library/Application\ Support/omacvm-bridge/token)" http://127.0.0.1:47831/state`.
- **Permissions**: Location Services (bridge), Accessibility (bridge, gestures), Input Monitoring
  (gestures), none for Omanotch, Camera (OmacVM.app; asked when a Linux app
  first uses it), Microphone (the VM's app). Reset: `tccutil reset Accessibility org.omacvm.bridge` (and `org.omacvm.gestures`,
  `ListenEvent`), then `launchctl kickstart -k gui/$(id -u)/org.omacvm.<app>`.
  OmacVM.app's key tap: an old "control the computer" entry (`kTCCServicePostEvent`, tied to an earlier build;
  tccd: "Failed to match existing code requirement ... kTCCServicePostEvent") refuses it whatever Accessibility shows;
  the app clears its own (`KeyAccess.reset`), by hand `tccutil reset PostEvent org.omacvm.app`.
- **Test identity (one per Mac, granted once)**: macOS keys a grant on the bundle id and the signing team, so
  every renamed or ad hoc test copy asks again, while copies of `org.omacvm.app.test` at any path and of any
  build share its grants (2026-10-26: 8 copies of 3 builds on the mini, all allowed). A lane's own id
  (`org.omacvm.app.test.<lane>`) is a new app to macOS with no grants (`src/tests/e2e/relabel.sh` refuses it;
  the release kits' r322-r324 made 54 "would like to control this Mac" dialogs in 36 hours). Local Network is kept per id
  and folder instead: a new build copied over a folder that has an answer keeps it (as an update does), a new build
  in a new folder (`apps/<sha>/`) is asked again (2026-10-26, mini; troubleshooting 42). Kits that start new builds
  on a Mac someone uses copy them over one fixed folder. Test with only this one:
  `OMACVM_SIGN_ID=<Developer ID> app/scripts/build-app.sh --test-identity --install` builds "OmacVM Test"
  (`org.omacvm.app.test`) and copies it over `~/Applications/OmacVM Test.app`; its helpers in
  `Contents/Helpers` are "OmacVM Test Bridge" (`org.omacvm.test.bridge`, port 47931,
  `~/Library/Application Support/omacvm-test-bridge`) and "OmacVM Test Gestures" (`org.omacvm.test.gestures`,
  port 47930, settings domain `org.omacvm.test.gestures`). The test Bridge and Gestures take only OmacVM
  Test.app's VMs, the normal ones only the others (the Bridge reads the app a VM runs from, Gestures the VM's
  code signature `<bundle id>.qemu`; a development build's QEMU is every helper's). Its VMs reach Omanotch on 47911 only: a test Omanotch
  (src/omanotch/mac build, launched with `--args -port 47911 -bridgeDir omacvm-test-bridge`; never `defaults write
  ch.gillesgoetsch.omanotch`, which is the person's Omanotch's) on a Mac without the user's. Start a helper with `open` (so macOS checks its own
  grant, not the Terminal's); small tools without a bundle run as children of your shell (the Terminal's grants).
  Never `src/mac/install.sh` from a test: that installs over the user's helpers. If one runs anyway with the test
  identity or another HOME, every helper LaunchAgent gets an `org.omacvm.test.*` label (`omacvm_label` in
  `src/lib/labels.sh`; launchd has one GUI session per user, whatever HOME says), never a production one
  (`src/tests/test-labels.sh`). The test app's own
  `Contents/Resources/omacvm/omacvm` (and its VM scripts) run by hand is the test identity too (src/lib/identity.sh).
  Its VMs folder is its own `vmsRoot` (`defaults write org.omacvm.app.test vmsRoot DIR`), else
  `~/OmacVM Test VMs`; never `~/OmacVM`, the old hidden place or another folder of the installed app (a setting
  that names one is not used: `TestVMs` in `VMPick.swift`, `app_vms_root` in `src/lib/app.sh`). `--vm NAME`
  that is not there starts nothing. No test build (any non-release bundle id) starts, updates or resizes a VM of
  the installed app, and it hands a start only to its own copy; `app_start` with the test identity needs a test app
  with `OmacVMTestVMs` (build-app.sh) and never opens the installed app by bundle id. Destructive test hooks (`OMACVM_TEST_DISK_GB`, `OMACVM_RESTART_FORCE`,
  `--update-restart`) act only on a VM directly in the build's own `vmsRoot`. e2e harnesses source
  `src/tests/e2e/test-vms.sh`: `e2e_settings_save`/`_restore` for the settings they change, `e2e_vm_guard`
  before every start.
  Before every publish a release runs the on-screen test `src/tests/e2e/onscreen.sh` on each test Mac's macOS
  (window size, Update VM, a switch with the VM stopped, full screen, the Mac's cursor over the VM, leftovers;
  docs/releasing.md); it moves the pointer and clicks only while nobody uses that Mac. Each locked test
  Mac also runs `src/tests/e2e/present-locked.sh`: the real present at 5K and 6K with "Draw only what
  changed" checked, the test app's window on a virtual display made for the run (only while the
  session is locked; `app/scripts/dev/virtual-display.m --while-locked` goes when it unlocks, the test
  app killed first). It and the other e2e
  harnesses ask again before every step (`src/tests/e2e/person.sh`: input not theirs; an idle remote session is the owner from elsewhere and does not count) and wait
  while someone is there; `--pause-ci` stops the test Mac's CI runners for the run (`ci-runners.sh`).
- **Logs**: `~/Library/Logs/omacvm-{bridge,gestures}.log`; guest
  `journalctl --user -u omacvm-bridge-osd` (and `-u omacvm-bridge-events`, the shared event stream), `journalctl -u omacvm-gestures`,
  Omarchy shell `/run/user/1000/quickshell/by-id/*/log.log`.
- **Uninstall**: `src/mac/uninstall.sh [--purge]`; delete the VM in OmacVM.app.

## 7. Failure modes

The less obvious ones, with causes and where the fix lives, are in
`docs/troubleshooting.md`.

| Symptom | Cause | Fix |
|---|---|---|
| OmacVM.app: after an Omarchy update to Mesa 26.3 (4.0 VMs on the live ALARM mirror, 2026-11) the desktop is black, `logs/qemu.log` says "failed to dispatch GET_PIPE_RESOURCE_LAYOUT: 22" for Hyprland, Xwayland, quickshell | the runtime told the guest capset bit 19 (the macOS tap's CORE_PROFILE_ONLY); Mesa 26.3 reads it as upstream's QUERY_FORMAT_MODIFIER and asks a layout for every shared texture, which a runtime without GBM refuses: the context is lost | the runtime's `virgl-caps-format-modifier-bit.patch` (bit 19 off; `Tests/virgl/test-caps-format-modifier.c`); update the app, then restart the VM |
| Black screen at start, journal: `Couldn't open a GBM device` | partial update: Mesa newer than its LLVM (`ldd /usr/lib/gbm/dri_gbm.so` shows "not found") | full `pacman -Syu`, or `pacman -U` the old Mesa from the cache; `src/guest/gbm-guard test` (docs/troubleshooting.md, 27) |
| `omacvm apply`/`enable`/`disable`/`update`: "has OmacVM X, this omacvm is Y ... does not go back" (exit 3) | an older omacvm runs (an old `~/.omacvm` checkout first on the PATH, beside a newer OmacVM.app) | the app's own `Contents/Resources/omacvm/omacvm`, or `omacvm update` first; `--allow-downgrade` only to go back on purpose |
| `omacvm check`: Omanotch not connected, Mac log says "another guest is connected" | Omanotch serves one VM at a time | close or stop `notchcast` in the other VM |
| Bar widgets missing after a fresh build | the Omarchy shell was not running at install time | queued; `omacvm-plugins.service` enables them at the first login |
| `OMARCHY_PATH is not set` from omarchy commands run as root/sudo | no Omarchy env | `source /usr/share/omarchy/default/bash/env-bootstrap` first |
| A command replacement in `/usr/local/bin` is ignored by the bar | the Omarchy shell runs with `/usr/share/omarchy/bin` (symlinks to /usr/bin) first on PATH; Hyprland does not | call `/usr/local/bin/...` by full path from QML (see `omacvm.wifiqr`) |
| `Target not found` / "handler will not be used" for a widget's IPC | a clone kept the stock widget's IPC target | give clones their own target (`omacvm.wifi`) |
| Updated widget does not change | a running shell keeps loaded plugins | `src/lib/install-plugin.sh` flags changes; `src/guest/install.sh` restarts the shell (`guest/restart-shell.sh`; locked: right after the unlock) |
| Omarchy's lock screen without a password field after `omacvm update`/`apply` on a locked VM (3.2.12 and older); journal: "Session lock object was destroyed without unlocking", "lock-stranded: recovering", "lock-pending: screen-stabilizing" | omarchy-mac 4.0.3's shell reloads every plugin, its lock screen too, on a write under `~/.config/omarchy/plugins` or a `rescanPlugins` call; the new lock screen never gets the lock Hyprland still holds | shut the VM down and start it again; from 3.2.13 nothing is written or rescanned under the lock (section 8; docs/troubleshooting.md, 46) |
| Disabling an old clone brings the stock widget back next to the new one | `clonedFrom` hand-back | rename ids in `shell.json` instead, or disable the stock widget |
| SSIDs null, `location_authorized: false` | Location Services not granted (new bundle id or reset) | Privacy & Security › Location Services |
| In the VM Graphics and the control centre say "needs the Mac", Touch ID asks for the password, while `omacvm vms` on the Mac shows the VM | the Bridge's own look at the VMs fails or lacks this VM: macOS keeps files or the network from it that Terminal may use (#884) | `omacvm check` "Bridge finds this VM" gives the Bridge's reason; `~/Library/Logs/omacvm-bridge.log`, `control: omacvm vms --json gave no list: ...` |
| Media keys still show the macOS popup | Accessibility missing (`permissions:` line, `omacvm check`), no VM in front, or capture switched off in the bridge menu | `media keys:` / `media key ...: to macOS:` lines in the bridge log |
| Build stops right after the Omarchy install | Omarchy enables ufw; new SSH connections from the Mac are refused | `src/vm/omarchy-install.sh` adds the rule while its own session is open |
| `ERROR: problem running` from ufw | rule stored but not applicable live right after the install | ignored on purpose; verified with `ufw show added` |
| OmacVM.app: the VM freezes for seconds or a minute; the guest logs RCU stalls on some CPUs, `omacvm-vdecd` watchdog timeouts, "no word from the Mac for 15 s" | macOS ran out of free memory: those vCPUs wait in macOS's kernel for a free page (others run on); often a VM holding most of the Mac | `logs/qemu.log` "OmacVM: stall: vCPUs ... stood still ... waiting for memory (Mac: compressor and swap N MB/s ...)" (memory only when the Mac paged then; else "blocked in macOS's kernel"), `logs/vm-stalls`, `omacvm check` "VM stalls"; give the VM less memory (`omacvm resources`); "main loop stalled ... in a GPU run without the BQL" is QEMU's graphics thread, not the vCPUs (docs/troubleshooting.md, 45; ADR 0060) |
| OmacVM.app: the VM freezes for about 1 s, several times a minute, while its programs use the network; `omacvm check` "no stall seen" (3.8.1 and older) | a content filter on the Mac (Little Snitch) holds each `close()` of a socket for up to 1 s; libslirp closed the guest's sockets on QEMU's main loop, with the BQL | 3.9.0: `libslirp-deferred-close.patch` closes them on threads of their own, `libslirp-socket-reserve.patch` keeps QEMU 1024 descriptors a flooding guest cannot take; `omacvm check` "VM stalls" warns from 6 main loop stalls of 0.3 s or more in ten minutes (`logs/vm-stalls` `short_*`, `qemu-main-loop-short-stalls.patch`; docs/troubleshooting.md, 69) |
| OmacVM.app: Chrome's windows go blank or flicker after macOS ran short of memory (3.2.14 and older); the VM says "chrome stopped drawing" | QEMU's memory guard cut the app's GPU context off (`logs/qemu.log` "context N (chrome) ... the context is lost"); the VM's Mesa cannot tell Chrome, which keeps drawing into the lost context | 3.2.15: `omacvm-desktop-recover app NAME` ends that app's GPU process (its own processes named exactly NAME with the argument `--type=gpu-process`, or that word in a one-string process title; once per app in 6 minutes, 3 times an hour: Chrome's 3-crash limit) and Chrome starts a new one; by hand, once macOS is no longer critical (red: the new one is lost again at once), `pkill -f -- 'chrome --type=gpu-process'`. The app tells the VM once a minute per app at most; a loss inside that minute is told when it is over (3.2.16, `GPUMemoryNotice`; dropped before: Chrome blank, no note) (docs/troubleshooting.md, 48; ADR 0038) |
| OmacVM.app: a Ghostty on Zink (the Mac's GPU) freezes, Hyprland says "not responding", a new Ghostty window does not open; or another Vulkan app stops drawing | the app's Venus context ended on the Mac (`logs/qemu.log` "venus context N (NAME) is lost": a command refused, ADR 0065, or memory the budget refused); most Vulkan apps end by themselves, Ghostty on Zink hangs, and a new Ghostty (one instance, as Omarchy starts it) asks the frozen one over D-Bus and gives up. 3.2.17 and older counted no Venus loss (lost=0 in `logs/gpu-memory`, no note) | 3.2.18: `virgl-venus-lost-context-count.patch` counts it (why venus or guard, `lost_recent_kind` venus; a context the guest was closing says "ended while the guest closed it" and does not count); the app runs `omacvm-desktop-recover venus NAME WHY` (a note, nothing ended; ghostty: `/run/omacvm/gl-zink-off`, the next Ghostty on the CPU until the VM restarts, not one set to Zink by hand; an older VM answers exit 2: "Update VM puts it in" in qemu.log), never a desktop restart; Terminate the frozen Ghostty first (its programs end); `omacvm check` "GPU contexts" names it "(Vulkan)"; NAME is the comm the VM's kernel cut to 15 bytes, all the Mac has: 3.4.5's `full_name` shows the full name in the note and journal (the desktop user's processes of that comm: exe, else argv[0]; one agreeing name, else NAME), and NAME stays the key for what is ended (docs/troubleshooting.md, 53; ADR 0038's 3.2.18 amendment) |
| OmacVM.app: a video in Omarchy's Chromium stops on its last picture, a looped one never starts again, a stream stops where its size changes (3.2.15 and older) | Chromium holds every buffer of the V4L2 decoder at a stream's end; the module's poll answered EPOLLERR, and Chromium 153 drops such a wait and never sees the end | 3.2.16: Update VM, then restart Chromium (a video open during the update: the new module at the next VM start, `omacvm check` says so); `vdec-test --hold-all-at-eos` in the VM (docs/troubleshooting.md, 51) |
| OmacVM.app: video still decodes on the CPU | the app predates video decoding, or `vainfo` lists nothing; in Arch's Chromium: `omacvm-vdecd` not running, no module for the running kernel, the flags not in `~/.config/chromium-flags.conf`, or the codec is AV1/HEVC/10-bit; in "Chromium (WebGPU)" always (expected: its Vulkan compositor cannot show the decoder's buffers) | `omacvm check` (video decoding, video decoding in Chromium: says why the daemon is down); `journalctl -u omacvm-vdecd`; `OMACVM_VIDEO_DEBUG=1` logs each stream in the VM's `logs/qemu.log` (`docs/video-decode.md`) |
| OmacVM.app in full screen on two displays, one switched to macOS: the VM's pointer stands still on the other display until a click (3.2.10 and older) | a Mac app in front; QEMU dropped moves over its windows while it was not in front (only a click took the pointer, so a passing pointer did not take the keyboard) | 3.2.11: such a move gives the guest only the pointer's place (`omacvm-cocoa-pointer-hover*.patch`, `OMACVM_POINTER_HOVER=0` turns it off; `OMACVM_POINTER_DEBUG=1`: `omacvm-pointer: hover (output N)`); with Pause drawing while hidden, Update VM too (the agent holds Hyprland's wake on moves off while a display is paused) |
| OmacVM.app: the Mac's arrow over the VM beside Omarchy's pointer, until switching out and back (3.1.24 and older) | QEMU hid the cursor once; a background show (Gestures' own hider, also over app VMs then) or macOS showed it again | QEMU keeps the hidden cursor's image empty and sets it again on motion or, at rest, within 0.5 s (`omacvm-cocoa-cursor-stays-hidden.patch`, `src/tests/pointer-reveal-vm.sh`); Gestures leaves app VMs alone |
| The Mac's wallpaper changes only on one Space | `NSWorkspace.setDesktopImageURL` sets only the current Space | the Bridge rewrites `~/Library/Application Support/com.apple.wallpaper/Store/Index.plist` for every Space (the `imageFile` URL inside each image choice's `Configuration` plist, which can come from an older Space, #388; `Files` as macOS writes them: none on macOS 27, whose WallpaperAgent refuses a choice with one and shows its default picture, else the URL) and restarts `WallpaperAgent` |
| SSH output in a `while read` loop eats the loop's input | `ssh` reads stdin | `< /dev/null` on SSH calls inside loops (`vm_probe` has it) |
| ALARM downloads time out | geo-DNS mirror far away | `src/vm/base-install.sh` ranks mirrors |
| OmacVM.app, HDR on: screenshots, hyprpicker and screen shares of Chrome (PQ windows) far too bright, light greys white; SDR apps exact | Hyprland 0.56.2's and 0.57.x's SDR copy for captures puts PQ windows' SDR white at 80 nits, not 203 | Update VM (`src/app/guest/hypr-capture/`, a file per Hyprland release); `omacvm check` "HDR captures" says whether a fix fits this Hyprland and names the installed version when none does (docs/troubleshooting.md, 44) |
| OmacVM.app: Ghostty opens no window, "Ghostty requires OpenGL 4.3" (3.2.13 and older) | virgl gives OpenGL 4.1 (the Mac's OpenGL); Ghostty 1.2 and newer need 4.3; Zink on KosmicKrisp gives 2.1, and with the 3.2.13 app and older a forced 4.3 aborted QEMU (ADR 0065) | 3.2.14: the EGL vendor library starts Ghostty alone on Mesa's llvmpipe (`src/app/guest/omacvm_egl.c`, ADR 0064); Update VM, then log out and in; `omacvm check` "Ghostty"; Alacritty and Kitty draw on the GPU (docs/troubleshooting.md, 47) |
| Omarchy notifications, bar panels or the Omarchy menu black out the whole screen around their card (Hyprland 0.57); fine with `QT_QUICK_BACKEND=software` | Hyprland 0.57.0's default `quirks:skip_non_kms_dmabuf_formats` = true (hyprwm/Hyprland#15803) offers apps only the formats a display plane takes; virtio-gpu's takes XRGB8888 only, so Mesa has no EGL config with alpha and Qt Quick's transparent layers draw opaque | 3.2.15: Update VM, then log out and in (`src/guest/omacvm_vm.lua`); `omacvm check` "transparent panels"; before: the line in docs/troubleshooting.md, 50 |
| Omarchy 4.5, gestures and scroll momentum on: a right click (context menu) at the start of every pinch, a middle-click paste on a three-finger tap (3.4.0 and older) | Omarchy 4.5 leaves Hyprland's tap-to-click on (omarchy-mac 4.0: off); the virtual trackpad's short still touches (scroll momentum lifts the two still fingers when macOS calls a pinch) read as taps | 3.4.1: Update VM; `tap_to_click = false` for `apple-inc.-magic-trackpad-(omacvm)` (`src/gestures/guest/install.sh`); `omacvm check` "trackpad taps" (docs/troubleshooting.md, 57) |
| Omarchy 4.5: zram as big as the VM's memory (`zramctl`), `omacvm check` "zram swap" ok (3.4.1 and older) | Omarchy 4.5's `/usr/lib/systemd/zram-generator.conf.d/90-omarchy.conf` (`zram-size = ram`) sorts after OmacVM's old `90-omacvm.conf`; zram-generator takes the last file by name | 3.4.2: OmacVM's cap is `95-omacvm.conf` (`src/memory/guest/install.sh`, the old name removed); Update VM, then restart; the check line warns over the cap (docs/troubleshooting.md, 60) |
| Omarchy 4.5: 4k random reads and writes on the VM's disk at about half of 4.0 (`fio` QD32; 3.4.4 and older); setting `none` by hand "does not help" for a write test on a whole disk | Omarchy 4.5's `60-omarchy-io-scheduler.rules` sets kyber on every disk on `add` and `change`; udev's block watch sends a `change` each time a program closes the whole disk after opening it for writing (fio does at the start of every write job), so kyber came back 0.15 s into each job | 3.4.5: OmacVM's `61-omacvm-io-scheduler.rules` (after Omarchy's) sets `none` on QEMU's disks on the same events (`src/disk/`); Update VM; `omacvm check` "disk scheduler"; disk tests read the scheduler during the job, not only before it (troubleshooting 64) |
| Omarchy 4.5, x86 apps on: after a restart x86_64 programs fail with `qemu-x86_64-static: Could not open '/lib64/ld-linux-x86-64.so.2'` (3.4.1 and older) | qemu-user-static-binfmt's x86_64 rule is loaded after box64's at boot (name order); the kernel tries the newest first | while on, `src/x86/guest/install.sh` holds it back with an OmacVM file `/etc/binfmt.d/qemu-x86_64-static.conf`, removed when off; `omacvm check` "x86 apps" names any other x86_64 rule (troubleshooting 61) |
| x86 apps on fails in a 3 GB VM (4 GB with apps open): "the build failed", the log has `Killed signal terminated program cc1` (3.4.6 and older) | box64's gtkclass.c took GCC 4.1 GB with `-g` (RelWithDebInfo); zram is capped since 3.4.2 | 3.4.7: `src/x86/guest/PKGBUILD` builds with makepkg's flags (no -g) and GCC's collector params (1.24 GB); `install.sh on` refuses under 1.5 GB free and names memory when the compiler is killed (`OmacVM: ` lines, apply's reason; troubleshooting 65, ADR 0040) |

## 8. Hard-won rules (do NOT)

- Do not install packages in the VM with `pacman -S --needed` or refresh the
  package list with `pacman -Sy` (without `u`): use `src/guest/pkg-add`, which
  installs only missing packages and never updates one alone. A partial update
  (2026-10-06: Mesa 26.2.4 next to LLVM 22) leaves GBM unable to load and the
  VM on a black screen (docs/troubleshooting.md, 27).
- Do not use try-omarchy as the installed system (pinned demo runtime). It is
  only the temporary live installer.
- Do not update with bare `pacman -Syu`: omarchy-mac pins the Hyprland stack to
  Omarchy's ARM repo; use `omarchy update`.
- Do not hard-code scales (Omarchy's scale menu writes
  `omarchy_monitor_scale`).
- Omarchy 4's Hyprland config is **Lua**; `hyprland.conf` is ignored.
- Do not let the virtual trackpad tap to click (`tap_to_click = false` for
  `apple-inc.-magic-trackpad-(omacvm)`, gestures/guest/install.sh). Omarchy 4.5
  keeps Hyprland's default (on): scroll momentum lifts the two still fingers when
  macOS calls a pinch, a two-finger tap, so every pinch began with a right click.
- An `hl.device` setting for the virtual trackpad goes to its copies too
  (`…-(omacvm)-1`, `-2`): an app that takes every input device for itself
  makes them, and Hyprland matches the whole name (#902).
- Do not count on `/usr/local/bin` to replace an Omarchy command: Omarchy's
  `envs.lua` puts `$OMARCHY_PATH/bin` first on the session's PATH (`hl.env`,
  4.0 and 4.5), so the menu, the keys and the shell run Omarchy's. Link the
  replacement into `/usr/local/lib/omacvm/omarchy-overrides`, which
  `omacvm_vm.lua` puts ahead of it (#748), or call it by full path. Read the
  session's PATH from the shell's `/proc/<pid>/environ`, not Hyprland's: that
  is the environment before its config ran.
- Keep zram small and memory capped. OmacVM.app's QEMU gives what Linux frees back to the Mac
  (free page reporting, ADR 0059; from 3.2.12 it moves the old pages aside
  and advises them `MADV_FREE_REUSABLE`, ADR 0062; up to 3.2.11 macOS kept
  holding them until the VM stopped, as `qemu-hvf-free-page-reclaim.patch`
  only maps new memory over them). Do not count a smaller footprint
  (Activity Monitor) as memory back to the Mac: it never counted those
  pages; the reclaim's qemu.log lines say how much the VM reported and how
  much of what the worker released is still held (reusable pages count as
  given back: macOS takes them first, but on a Mac with room they stay
  resident until it needs them). Nor count the drop QEMU's own-view sweep
  makes (from 3.2.17, ADR 0066): macOS counts a guest page once per mapping
  that touched it, compressed or not, and the sweep drops QEMU's own
  mapping's count every 5 minutes; no page moves. Do not write that macOS
  counts pages twice only while it compresses: it is per mapping. The file
  cache stays on the Mac, which can only compress it, and macOS's pressure
  stays "normal" while it does; the app's give-back of the cold cache while
  macOS compresses the VM or the VM is idle (`src/memory/guest/giveback.sh`)
  runs only with a QEMU that carries the fix, and stops for the run when that
  QEMU says macOS keeps the pages anyway (`logs/memory-reclaim`). Free
  memory in blocks under 256 KiB (`page_reporting_order` 6) is never
  reported: after a browser closes or a cache drop that is often 1 GB or
  more, so the idle give-back and one call after the warning's drop end
  with a compaction (`compact_memory`, only when the VM does not wait for
  memory, KILL-capped, one at a time; never while macOS compresses the VM,
  which must decompress what moves). Do not
  inflate the balloon to give memory back: on macOS inflating frees nothing
  (`MADV_DONTNEED`, held -2 MB) and deflating adds a second count (+913 MB);
  the app sends no balloon command (`src/tests/memory-giveback.sh`).
  QEMU's own graphics for the window (ADR 0067): the console texture is made
  only when drawn (none while the guest shows a GL scanout:
  `qemu-cocoa-gl-console-texture-lazy.patch`, `OMACVM_CONSOLE_TEXTURE=eager`
  the old way), and 2 s after the window goes out of sight the spare present
  surfaces are volatile (`omacvm-cocoa-present-volatile*.patch`,
  `OMACVM_PRESENT_VOLATILE=0` keeps them). Hidden test starts
  (`OMACVM_COCOA_HIDDEN`) never go out of sight, so only a real window shows
  the second; a footprint that drops while the window is hidden is purgeable
  memory, still resident until macOS takes it.
- Keep OmacVM's zram file between Omarchy's and the user's: zram-generator reads `zram-generator.conf.d/*.conf`
  by file name across `/usr/lib`, `/usr/local/lib`, `/etc` and `/run` together, and the last
  one wins. Omarchy 4.5's `/usr/lib/.../90-omarchy.conf` (`zram-size = ram`) came after the old
  `/etc/.../90-omacvm.conf` (#746, 3.4.1 and older). The order is Omarchy's `90-` < OmacVM's
  `95-omacvm.conf` < the user's own `99-*.conf`. Do not rename it to win over the user's file;
  a later file of Omarchy's makes `omacvm check`'s "zram swap" line warn and name it.
- GRUB on Arch only boots kernels named `/boot/vmlinuz-*` with their initramfs
  (`/boot/Image` boots without one, and grub-btrfs ignores it).
- A Linux guest gets no trackpad gestures from a VM app; they come from
  MultitouchSupport on the Mac + uinput in the guest.
- The Mac's lock screen cannot be themed: only the wallpaper (shown behind it).
  An Omarchy-styled password field on the Mac would be fake.
- Never edit `/usr/share/omarchy` (updates replace it); extend through plugins,
  `~/.config`, and `/usr/local/bin` replacements (remember the shell's PATH).
- Do not read `bar.<property>` straight in a bar widget's bindings. Omarchy's
  bar sets a widget's `bar` from outside, and when the shell reloads a plugin
  in place (the bar copy or a widget written, `rescanPlugins`) the old bar
  goes before its widgets, so `bar` is null for a moment: up to 246 TypeError
  lines per reload from OmacVM's widgets (3.4.1). Read the bar's colours and
  font through one guarded property (`barFg`, `barFont`, `barUrgent`: Omarchy's
  `Commons.Color.bar.text`, `Style.font.family`, `Commons.Color.bar.active`
  while `bar` is null); OmacVM.app's display panel, a build of Omarchy's own,
  gets the same in `monitor-widget/build.py` (`guard_bar`);
  `src/tests/plugin-bar-null.sh` checks both. A shell started by
  `omarchy-restart-shell` logs only to its
  `$XDG_RUNTIME_DIR/quickshell/by-id/*/log.qslog` (`quickshell log FILE`), not
  the journal: count its errors there.
- Root never writes into the desktop user's home itself, not even with
  `chown` after it. The guest scripts run as root at every apply, and a link
  the user put in the home (`~/.config/hypr -> /etc`) would point root's
  write, `install -d -o`, `chown`, `sed -i`, `rm -rf` or mount at a system
  file: root for any program running as the user. Use
  `src/guest/home-files.sh` (`home_put`, `home_append`, `home_mkdir`,
  `home_run`, ... as the user, through `setpriv`; content read as the user
  too) and `src/tests/home-links.sh`, which fails on any `chown`/`install -o`
  left and, as root on Linux, plants links and runs the scripts. Root
  daemons read the user's files only as their own plain files (`O_NOFOLLOW`,
  owner checked) or through a child running as the user.
- Only one agent should edit the guest's Hyprland config at a time.
- Do not switch the user's macOS Spaces or Mission Control in tests.
- Do not start a VM from a command that only reads or lists (features,
  `--json`, check, vms, report): a stopped VM is answered from its folder on
  the Mac (2026-10-08: `omacvm features` without `--vm` booted the person's
  VM through an old bench copy of the app). Start one only through
  `resolve_vm start` / `app_start`, which check the name and the app's version
  (`src/tests/no-autostart.sh`).
- Do not give OmacVM.app a custom icon on its bundle (`NSWorkspace.setIcon`)
  for the icon's look: it writes `Icon\r` and a FinderInfo attribute into
  the signed bundle's root, `codesign --verify --deep --strict` then fails
  ("detritus not allowed"), and the Dock keeps showing the old icon of a
  pinned app until it restarts (macOS 27, 2026-10-13). The Dock tile plug-in
  draws the look instead.
- Do not ask `omarchy-shell lock isLocked` whether the session is locked: with
  Quickshell 0.3.2 and older it answers true after the first unlock until the
  shell restarts (omarchy-mac#738), and omarchy-mac's `lock lock` then does
  nothing. Read `omarchy-shell lock status` (`requested`, `sessionLocked`,
  `secure`, read at the call), as `guest/restart-shell.sh` and Omanotch's
  `copies.py` do. Root's `sudo -u` in an apply has no locale: there `qs ipc`
  prints Qt's locale warning on stdout before every answer (Omarchy's own
  scripts misread it too), so give Omarchy's commands `LC_ALL=C.UTF-8`
  (`guest/restart-shell.sh` and `lib/omacvm-plugins` export it: without it
  `omarchy plugin enable` fails on the warning though the shell enabled the
  plugin, and the id stayed queued, 3.2.13 and older).
- Do not write under `~/.config/omarchy/plugins` or call `omarchy-shell
  shell rescanPlugins` while the session is locked or the shell does not
  answer (`src/guest/session-lock.sh`: busy counts as locked). The shell of
  omarchy-mac 4.0.3 reloads every plugin on either (an inotify watch on that
  folder; hidden entries skipped), its lock screen too, and the new one has
  no password field until a VM restart (3.2.11, 3.2.12). Upstream Omarchy
  keeps such services over the reload (omacom/omarchy#9485); omarchy-mac
  4.0.3 lacks it. Stage the copy outside the folder and let
  `guest/restart-shell.sh`'s job put it in place after the unlock, before its
  one restart (`lib/install-plugin.sh`, `lib/omacvm-plugins`); `omarchy plugin
  validate`, `enable` and `disable` are safe (they read the folder or change
  shell.json only). Feature offs under the lock: the control centre goes out
  of the bar and its folder stays until the next apply; Omanotch's own
  uninstall waits for the unlock (`guest/off.sh`, `guest/restart-shell.sh`);
  Omanotch's `display-panel.py` asks Omarchy's lock status as `copies.py`
  does; both count a shell that runs and does not answer as locked, after
  up to 20 s where nobody asks again (`display-panel.py` in every mode,
  `copies.py --install`). `src/tests/lock-rules.sh` runs one table of the
  shell's answers through all three rules. Do not try to recover with a
  shell restart instead: `omarchy-restart-shell` refuses while the lock is
  requested, and a restart under the lock is what #612 removed.
  `src/tests/plugin-lock.sh` fails for a new `rescanPlugins` caller that
  does not ask first. Not Omarchy's #738 (no lock after an unlock): that one
  stays Omarchy's.
- Do not leave files in the desktop user's runtime folder (`/run/user/UID`,
  `XDG_RUNTIME_DIR`): it is a tmpfs of 10 % of the VM's memory, and when it is
  full, Hyprland and apps die of SIGBUS on their shared-memory buffers there
  (2026-10-19: OmacVM.app's hyprpicker left 3 buffer files per display per
  screenshot; fixed in `src/app/guest/hyprpicker/`, check line "runtime folder").
- Do not read other programs' text (`ps`, `pgrep -f`, `pkill -f`) with awk patterns,
  `tolower`, sed, tr, cut or sort in omacvm's UTF-8 locale: one line that is not UTF-8 stops
  macOS's awk and sed there and makes `pgrep -f` fail (#545: a running VM taken as stopped).
  Give the reader `LC_ALL=C` (never `ps` itself: it then prints UTF-8 as `M-C`);
  `src/tests/ps-not-utf8.sh`.
- Do not send H.264 coded interlaced (field pictures, MBAFF frames) to
  VideoToolbox: the Mac's hardware decoder refuses it (-12911 when the session
  asks for the hardware, also with the stream's own SPS and PPS; FFmpeg's own
  `-hwaccel videotoolbox` the same), and the software decoder VideoToolbox
  takes instead drops every picture after a format change and has the colours
  wrong at 1080 lines (M4, macOS 27). The VA shim refuses such pictures;
  `omacvm-vdecd` fails a video after 3 of them before its first picture, so
  Chromium decodes it on the CPU (it waits for a picture with no error
  otherwise).
- Do not look for a video's visible size in VA-API: decoding has no crop, and
  apps send only slice NAL units, never an SPS. Do not guess it (1088 -> 1080
  is wrong for real 1088-row videos), fix it on the Mac alone (the size never
  gets there), preload a wrapper (sandboxes, setuid) or patch the VM's Mesa.
  The size is only in the app's EGL import; OmacVM's glvnd vendor library
  hands it to the VA shim (ADR 0063).
- Do not hand guest Vulkan values to the Mac's driver unchecked. Metal checks
  texture descriptors in release builds too and ends the process (QEMU, the VM)
  on one it cannot make; KosmicKrisp and MoltenVK pass guest values on to it.
  vkr checks image descriptions, binds, layouts, views and samplers first (ADR
  0065); a vkr path that hands the driver a new guest description needs the
  same check and a case in `app/runtime/Tests/virgl/test-venus-image-limits.c`.
  vkr's proc table entries are never NULL: a command the app's device was not
  made with reaches a stub that ends its context (`vkr_missing_entries.h`), so
  test an entry with `VKR_MISSING`, never against NULL (the runtime build
  fails on one), and a new thread that dispatches guest commands sets
  `vkr_dispatching_context`. No guest value may reach an `assert()` in vkr
  (virgl keeps them in release); such cases go in `test-venus-robust.c`.
  KosmicKrisp is built with NDEBUG: a Mesa assert on an index is no check, and
  an enum value its switch lacks is undefined behaviour. Bound every guest
  index, count, offset, stride and enum before the driver gets it (the
  `vkr_limits.h` helpers, `vkr_context_check`: a refusal ends the app's
  context); read what a create info's handles name before
  `vn_replace_*_args_handle` replaces them. Each `vkr_dispatch_vkCmd*` needs a
  row in `Tests/virgl/venus-command-ledger.tsv` (the runtime build fails
  without one) and each new check a case in `test-venus-commands.c`, including
  the limit's legal maximum. Guest SPIR-V reaches a driver only through
  `vkr_spirv_scan` and then `vkr_spirv_validate` (SPIRV-Tools' spirv-val for
  the device's target; fuzz the scan with `Tests/virgl/fuzz-venus-spirv.sh`
  after a change); never take an entry point's interface as the descriptors
  it uses (glslang lists unused ones). When the SPIRV-Tools pin moves, run
  `Tests/virgl/test-venus-spirv-validate.sh` (the corpus, plain and under
  AddressSanitizer) and the fuzzer, check that
  `spirv-tools-val-function-private-layout.patch` still applies and is still
  needed, and add the current naga, Tint, glslang and Zink output to
  `spirv-corpus/pass` at every SPIR-V version each writes (a new spirv-val rule
  refused every naga app, #710; a rule is relaxed only by ADR 0065's bar); when the MoltenVK pin moves, ADR 0065's
  SPIRV-Cross check (`pinned-runtime-bottles.sh`; with its 3.3.1 cite:
  `mark_packable_structs` still lays out no Function or Private struct) and
  the corpus for `mvk` and `mvk11`; when the Mesa (KosmicKrisp) pin moves, the corpus for `kk`.
  On either driver's bump, check that it still reads a primary's secondaries
  inside `vkQueueSubmit` on the calling thread (MoltenVK's
  `MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS` default, KosmicKrisp's immediate
  submit): vkr's holds of executed secondaries rest on that (ADR 0065).
  A new `vkCmd*` that needs a pass, a pipeline or
  a recording buffer checks `vkr_cmd_state`; an object kept there is kept by id
  and serial, never as a pointer (an app may destroy it while recording).
  A descriptor update reaches the driver one binding at a time
  (`vkr_set_walk_*`: the drivers write a whole update with its first binding's
  stride). A thread made for a guest call takes from `virgl_thread_budget_take`
  and gives back at its join. Memory made for one image or buffer goes before
  it in the driver (`vkr_dedicated_*`). A check of a chained struct sees the
  first of a type and the drivers use the last: a chain vkr checks refuses
  repeats first (`vkr_chain_once`, `vkr_context_chain_ok`; a new check of a
  chain goes behind one, with a `-repeat-` case).
- Do not let a guest Venus call open Metal passes or make the Mac hold memory
  that vkr does not count. Metal ends the process at about 98304 passes in one
  Metal command buffer on an M1 Max, about 75000 on an M4 (KosmicKrisp while recording, MoltenVK when it encodes,
  a batch in one): a `vkCmd*` that opens a pass weighs it (`vkr_cmd_weigh`; 16384
  per command buffer, a MoltenVK batch 32768), and so does a draw or state
  change that splits a pass (`vkr_cmd_draw_weigh`: KosmicKrisp's unrolled and
  predicated draws, tessellation, sample-location and attachment-location
  changes). Count by a probe (footprint per call, the abort point), never by
  reading alone; what a probe did not settle (blits and resolves: no abort on
  KosmicKrisp at 65536) is counted to be safe and said so. A new object type or a recording
  that costs more than 512 B per command gets a charge in the context's host
  account (`vkr_object_host_cost`, `vkr_cmd_extra`) of at least what a probe
  measured (footprint per operation, both drivers, also after a submit), and an
  h- case in `test-venus-commands.c`; charges come back in `vkr_object_free`,
  never where the id leaves the table (ADR 0065, "Metal passes and host
  memory").
- Do not run guest apps on Zink as their OpenGL (`MESA_LOADER_DRIVER_OVERRIDE=zink`)
  in an OmacVM.app VM with Vulkan: on KosmicKrisp it gives OpenGL 2.1 only.
  Ghostty's OpenGL 4.3 comes from llvmpipe instead. With the 3.2.13 app and
  older not even in a test: a forced 4.3 (or `LIBGL_KOPPER_DISABLE=1 glxinfo
  -B`) aborted QEMU in Metal's linear-texture check, the VM gone at once (ADR
  0064); from 3.2.14 vkr reports that image as unsupported and the VM goes on
  (ADR 0065). Nor `LIBGL_KOPPER_DISABLE=1` as a test load (earlier lanes ran
  glxgears so): without kopper Zink does not hold the app to the GPU's pace
  and the queued work keeps growing (3.2.20: QEMU +5.0 GB in 7 s), and from
  3.2.22 the host memory account ends it in under a second (troubleshooting
  55). The one exception: Ghostty alone, with the app's experimental
  switch "Ghostty on the Mac's GPU" (off by default), gets Zink with a forced
  4.3 from the EGL vendor library, only on KosmicKrisp and only for its
  `eglInitialize` (ADR 0064's amendment). KosmicKrisp still lacks transform
  feedback and geometry shaders, which that 4.3 claims; a lost Venus context
  hangs that Ghostty (Hyprland's "not responding", only Terminate). Not for
  the desktop, browsers or other apps, and not on by default.
- Do not give `omacvm-vdec` the kernel's `v4l2_m2m_fop_poll` back: it
  answers EPOLLERR while neither queue has a buffer queued, which is the
  normal state at the end of a stream and at a size change (Chromium holds
  every CAPTURE buffer, the daemon owes the last pictures and the LAST one).
  Chromium 153 drops a wait that gets EPOLLERR and posts no new one, so
  playback stood still there (3.2.15 and older). `ovd_poll` clears it while
  a queue streams and the decoder is not failed; `vdec-test
  --hold-all-at-eos` fails without it.
- Do not name the GPU for Chromium's GPU process from OmacVM's EGL vendor
  library (`force_gl_renderer` set in a process with `--type=gpu-process`):
  Chromium's GL (ANGLE) draws on Chrome's own GBM device
  (`EGL_PLATFORM_GBM_KHR`), and Mesa sets up that screen at
  `gbm_create_device`, before Chrome loads EGL. Brave 1.98.63 kept "virgl"
  with the variable set around its `eglInitialize` and with it set when glvnd
  loaded the library. Chromium also writes its GPU process's command line
  back as one string with spaces (1 NUL in 960 bytes). The name comes from
  `50-omacvm-chrome.drirc` by program name (chrome, chromium, brave,
  vivaldi-bin, electron); `force_gl_renderer=` (empty) gives one app the
  real name.
- Do not give Chromium a Vulkan compositor (`--use-vulkan`, Graphite)
  without `--disable-accelerated-video-decode` while chromium-video is on:
  its V4L2 decoder stays on there, and its buffers
  cannot be drawn on Venus. Graphite restarted the GPU process at the first
  frame (Dawn in the VM has no dma-buf import), Ganesh on Vulkan lost its
  Venus context (vkr cannot import the virgl resource). "Chromium (WebGPU)"
  decodes on the CPU for that reason (ADR 0025).
- Do not count a hidden test start (`OMACVM_COCOA_HIDDEN`) as a test of
  what the window shows. Its window is never ordered in, so its view's
  display link never ticks: QEMU presents its first frames and then none,
  no frame goes in tiles and no tiles check runs (3.2.15's gate row said ok
  with 0 checks). The guest still draws at full rate (QEMU's own frame
  timer), so guest and benchmark rows from hidden starts stay valid. Tiles,
  pacing and the window's picture need a window ordered in on an awake
  display: `src/tests/e2e/present-locked.sh` puts the test app's window on
  a virtual display while the Mac is locked (`e2e_present_guard` refuses a
  hidden start there).
- Do not draw with an OpenGL viewport that starts more than 4096 pixels
  outside its target on the Mac (OpenGL 4.1 on Metal, M1 and M4): the
  picture comes out squeezed (the start becomes -4096, the far edge stays),
  although `GL_VIEWPORT_BOUNDS_RANGE` says -32768..32767; the software
  renderer draws it right. Keep the viewport inside the target and pick the
  part by texture coordinates. The tiled present did it in 3.2.14: tiles
  right of x 4096 squeezed on pictures wider than 4352 pixels (ADR 0055).
- Do not take `pcall(hl.config, ...)` for a guard against a Hyprland without
  the key: `hl.config` with an unknown key records a config error (a red
  banner on the screen) and raises nothing. Ask `hl.get_config(key)` first: it
  gives nil and a message for a key this Hyprland lacks (`omacvm_vm.lua`;
  `omacvm_app.lua` asks `hl.get_config` first too, from 3.2.15, #639).
- Do not take `hyprctl getoption` or a config reload for proof that a
  linux-dmabuf format setting took effect. Hyprland builds its format table at
  its start and when a monitor comes or goes; its reload listener keeps the
  last value in a function static that is first set at the first reload, so
  the first reload that changes `quirks:skip_non_kms_dmabuf_formats` never
  rebuilds it, and `hyprctl eval` never does (0.56.2 and 0.57.0,
  `LinuxDMABUF.cpp`). Only a Hyprland start applies it for sure: log out and
  in (#630).
- Do not feed a probe with `printf x | cmd` on the Mac side when `cmd` may exit
  before it reads (LibreSSL's `openssl passwd -6`, a missing binary): CI jobs
  run with SIGPIPE ignored, and bash 5's printf then writes "write error:
  Broken pipe" to stderr, which broke `omacvm build --plan --json` in a test
  that reads its output with `2>&1`. Use a here-string (`cmd <<<x`), but
  not for secrets: bash 3.2 writes a here-string to a temp file (the
  password hash in `src/cmd/build.sh` keeps its pipe).
- Do not read `/dev/urandom` through a pipe that only its reader ends
  (`tr -dc A-Za-z0-9 </dev/urandom | head -c 10`) in Mac-side scripts or
  tests. A run started from Python (a detached kit, `os.exec*`, `subprocess`
  with `restore_signals=False`) keeps SIGPIPE ignored, bash cannot reset it
  (`trap - PIPE` does nothing), and macOS's tr then never ends:
  `src/tests/wallpaper-video.sh` ran 14 221 s in the 3.4.4 suites. Read a
  fixed count (`od -An -N5 -tx1 /dev/urandom`), and start test runners with
  SIGPIPE at its default.
- Do not compare a screenshot of an HDR output with `misc:background_color`
  to find the bare background. With an SDR modifier on the output (OmacVM's
  HDR rule sets `sdr_max_luminance = 203`, Hyprland's default is 80) every
  capture (grim, Omarchy's screenshot, hyprpicker, portal shares) reads
  Hyprland's unmodified SDR copy, draw buffer 1 of the frame's framebuffer
  (`render:keep_unmodified_copy` 0 makes one too while a capture runs).
  Hyprland draws its background colour with a clear of draw buffer 0 only
  (`GLElementRenderer.cpp`, 0.56.2, 0.57.0), and once attached the copy is
  emptied to (0,0,0,0) with the frame's own clear every frame, so where
  only the background shows a capture is black with alpha 0 while the
  screen shows the grey: no old picture stays there. Look at the PNG's
  alpha (`omacvm-displays` from 3.2.16): PPM has none, and black is not
  "nothing drawn" (a black wallpaper has alpha 255).
- Do not put personal data in this repo.
- `NSApp.activate()` for a question: macOS 15 to 27 refuse it, and
  `activate(options: [])`, while another app is in front and no click reached
  this app (a plug-in, QEMU's menu, `omacvm start`). Use `AskKeys`
  (docs/adr/0068-ask-keys.md). `DispatchQueue.main.asyncAfter` does not run
  while `runModal` runs inside a main-queue block: use a run loop timer.

## 9. Conventions

- Identifiers: bundle IDs and LaunchAgent labels `org.omacvm.*`; Omarchy plugin
  IDs `omacvm.*` (one exception: `mac.missioncontrol`, a plugin OmacVM ships
  unchanged from its own repository, under its own id, so a copy the owner
  added with `omarchy plugin add` and OmacVM's are one plugin); guest
  commands `omacvm-*`.
- Every installer is idempotent and safe to re-run.
- Ports: 47811 Omanotch, 47830 Gestures, 47831 Bridge.
- One commit per change, message says what the user gets.
- A new feature: a line in `src/features.tsv`, its `feature_flag` case and
  question in `src/cmd/build.sh`, its on/off in `src/guest/install.sh`, its
  checks (with `FEATURE=` so the control centre maps them), a part in
  `src/release/parts.tsv` when it has its own files, the README's tables and
  `docs/guide.md`'s feature list. Off means
  off on every route: nothing of it runs in the VM or connects to the Mac
  (a `*_off` in `src/guest/off.sh` that runs whenever it is off, also with
  nobody logged in), the Mac side does not serve that VM, `omacvm check`
  says "off"; a line in `src/tests/features-off.sh`'s table says how. Experimental features are off by default
  and say so wherever they are offered.
- Tests wait for the thing they check, on a busy CI Mac too: a control centre
  Pilot test settles on the drawn screen (`#body`), not on the state a worker
  thread set before the app's loop redraws; a time the code logged is compared
  with the event's own time, never with the clock at the check (a minute on).
- Verify on real VMs before committing behaviour changes: `omacvm apply` against a
  test VM, `omacvm build --vm-name "OmacVM Test"` for the full path,
  then `omacvm check --vm <name>` must pass.
