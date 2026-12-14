# A USB security key in the VM

*Experimental, off by default. OmacVM.app only.*

Use a FIDO security key plugged into the Mac (YubiKey, SoloKey, Titan,
Nitrokey) in the VM: passkeys and two-factor sign-ins in the VM's browsers,
and anything else that talks to a FIDO key (`ssh` keys of type `-sk`,
`pam-u2f`). macOS keeps its own driver for the key; OmacVM passes the key's
FIDO messages through, so it needs no USB passthrough.

## Switch it on

1. Open the VM's settings in OmacVM.app: **Sharing & Devices > USB security
   key**. Or `omacvm enable security-key --vm NAME`, or the control centre.
2. Restart the VM once (shut it down, start it again).

`omacvm check` says what is missing in its "USB security key" line.

## How it works

- The VM has a "Mac FIDO key" all the time. The real key stays with macOS
  until an app in the VM uses that device. Then OmacVM.app takes the key from
  macOS and hands it back 1.5 s after the last app in the VM lets it go.
- With several keys plugged in, the VM gets the one plugged in first, the
  same one each time. A key plugged in while the VM runs works at its next
  use: no restart.
- The key goes back to macOS at once when the Mac goes to sleep, the VM
  stops, the key is unplugged, or the VM stops answering for 10 s. What the
  VM left open on the key is cancelled first, and channels it locked are
  unlocked, so macOS finds the key as it was.
- While the VM has the key, Mac apps cannot use it. If macOS does not hand
  it over (a Mac app holds it), the app in the VM gets no answer: try again.
- Only USB keys with FIDO's standard layout (64-byte HID reports). Keys on
  Bluetooth or NFC, and the Mac's Touch ID, stay with macOS. Any other USB
  device is never touched.
- Only FIDO's own messages reach the key. A maker's own commands (YubiKey
  Manager's or Nitrokey's settings, firmware updates) are refused in the VM:
  use those tools on the Mac. The key's other parts (OTP, smart card) stay
  with macOS too.

## When it does not work

- `omacvm check --vm NAME`: the "USB security key" line.
- The VM's `logs/qemu.log`: the `OmacVM: USB security key:` lines say when
  the key went to the VM and back, and why (none plugged in, macOS did not
  hand it over, unplugged).
- In the VM: `journalctl -u omacvm-fido`.

The relay comes from [try-omarchy](https://github.com/omacom/try-omarchy)
(MIT), with the key found again at every use and the channel kept between
uses.
