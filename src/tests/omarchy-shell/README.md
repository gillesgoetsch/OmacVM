Omarchy's own shell files, unchanged, for the offline tests of what OmacVM
patches in them (Omanotch's bar and background, the notifications, the display
panels, the night light indicator, the shell colours), finds by their shape
(the tray, for Omanotch's strip) or uses (`shell/Ui`: the
switch and tooltip of OmacVM.app's Extra brightness row; 4.5's, 4.6's and the branch's
`qmldir` and `PluginBarApi.qml`, what Omanotch's copies may name, #877):

- `omarchy-mac-ba546a61/`: https://github.com/omacom/omarchy-mac branch
  `quattro` at ba546a61 (2026-09-25), what OmacVM's VMs have.
- `omarchy-a06ec133/`: https://github.com/omacom/omarchy branch `quattro` at
  a06ec133 (2026-10-13), upstream's newer shell: a notch floor from
  display-cutouts.json, a bar thickness per screen, the wallpaper decoded at the
  display's size, `Commons.Color` (omacom/omarchy#14553).
- `omarchy-ac2690cd/`: https://github.com/omacom/omarchy tag `v4.5.0`
  (ac2690cd, 2026-11-05), Omarchy 4.5.0: each bar surface spans its screen,
  a widget pool per surface, the centre in three sections (centerBegin,
  center, centerEnd); the notifications ask the bar for its room through
  `Delivery.js` (here too); each bar's workspaces widget shows its own output's
  workspaces (`widgets/Workspaces.qml`).
- `omarchy-1b37ae97/`: https://github.com/omacom/omarchy tag `v4.6.0`
  (1b37ae97), Omarchy 4.6.0: each bar surface is only its strip (no screen
  move remap; hidden indicators reveal in place), the wallpaper joins a late
  output to its reveal itself, and a display panel that sets each display by
  name (`panels/monitor/Model.js` here too); PasswordlessLogin among the
  indicators; the tray's drawer runs its own animation, and a left click on
  its chevron opens the tray's list. Also its Hyprland gestures and what loads
  them (`default/hypr`, `config/hypr`; the same in 4.6.1 to 4.6.3) and the
  migration that switches them off for who had gestures before
  (`migrations/1793179949.sh`), for `src/gestures/guest/test-swipe-out.py`,
  `src/gestures/guest/test-omarchy-swipes.py` and
  `src/tests/workspace-swipes.sh`.
- `omarchy-cce27cc9/`: https://github.com/omacom/omarchy branch `quattro` at
  cce27cc9 (2026-12-30), what comes after 4.6: the bar unmaps while its edge
  changes, a solid bar has the theme's border and texture, the centre goes
  around a display notch that `display-cutouts.json` knows, the wallpaper
  decodes at the output's size before its window has one, and Dictation is
  among the indicators. Only the shell files, not its Hyprland gestures.

Same paths as in Omarchy (`shell/plugins/...`, `default/hypr/...`). Omarchy's MIT licence: `LICENSE`.
