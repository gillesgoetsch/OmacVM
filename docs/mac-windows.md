# iPhone Simulator in Omarchy

*Experimental, off by default. OmacVM.app only.*

Open a live iPhone, iPad or Apple Watch simulator in a normal Omarchy
window. The simulator runs on the Mac. No app opens on the Mac.

Use the Mac running the VM or another Mac you can reach over SSH.

## Switch it on

On the Mac running the VM, run `omacvm enable mac-windows`. The first
time, the VM builds a small program that draws the window.

On the Mac that will run the simulators, install Xcode. In **Xcode >
Settings > Components**, install the iOS simulator. Then turn on **Remote
Login** for your user in **System Settings > General > Sharing**.

## Connect from Omarchy

**SSH gives the VM a full login on the Mac.** `omacvm-mac` only starts
its helper, but any program in the VM that can use your key can do
anything you can do on the Mac. To revoke access, remove the key's line
from `~/.ssh/authorized_keys` on the Mac.

Replace `HOST` below with your Mac username and address. For the Mac
running the VM, the address depends on the VM's network.

- On the default network, use the Mac's local address, for example
  `you@192.168.1.20`. Find it in **System Settings > Wi-Fi > Details**.
  `10.0.2.2` only passes OmacVM's own ports, so SSH won't work there.
- On the [fast network](routes/app.md#fast-network-experimental-off-by-default),
  use `you@192.168.77.1`.

In Omarchy, run `ssh HOST true`. If it asks for a password, run
`ssh-keygen` if you don't have a key yet, then `ssh-copy-id HOST`.

Once `ssh HOST true` finishes without asking any questions, run
`omacvm-mac use HOST`.

## Open a simulator

Choose **iPhone Simulator** in Omarchy's app launcher. The device you
used last comes first. You can also use the terminal.

- `omacvm-mac open simulator` opens the last device you used.
- `omacvm-mac open simulator iPhone Air` opens the iPhone Air.
- `omacvm-mac simulators` lists the devices.

The first time, the Mac builds a small helper in
`~/Library/Caches/org.omacvm.mac-windows`. OmacVM changes nothing
else on that Mac. You can delete that folder any time.

## Use the window

The window floats in the shape of the device. Press `Super+T` to tile it.

- Click to tap. Scroll with the trackpad or mouse wheel.
- Hold `Alt` and drag to pinch.
- Drag up from the bottom bar to go to the Home Screen.

Use any keyboard layout. `Ctrl` acts as `Cmd` in the simulator.

- `Ctrl+C` and `Ctrl+V` copy and paste text between Omarchy and the
  simulator.
- `Ctrl+Shift+H` presses the Home button.
- `Ctrl+Shift+L` presses the side button.
- `Ctrl+Shift+Left` and `Ctrl+Shift+Right` rotate the device.

Closing the window shuts down the simulator unless it was already
running. If the connection drops, the window tells you and tries to
reconnect automatically. The simulator keeps your apps open for 10 minutes.

## What doesn't work yet

- There's no sound.
- Use `Ctrl+V` for emoji and other characters a US keyboard can't type.
- If Xcode's Device Hub opened the simulator first, iOS 27.3 ignores
  clicks and keystrokes from Omarchy. The window tells you when this
  happens. Shut down the simulator on the Mac and open it again from
  Omarchy. Copy and paste won't work while Device Hub is open.

`mac-windows` uses parts of Xcode that Apple doesn't document, so an
Xcode update can break it. Tested with Xcode 27.3 on macOS 27.3.1.

## When it doesn't work

If the device list is empty, install iOS in **Xcode > Settings >
Components** on the Mac.

In Omarchy, run `ssh HOST true` to check the connection. Run
`journalctl -t omacvm-mac` to see what the window and the Mac helper
said.
