# kobo-private-stack

**Set the Kobo up over USB once. After that it updates itself over Wi-Fi, opens SSH when you tap a
menu entry, and reaches your library from a café the same way it does at home.**

A self-hosted reading setup on a Kobo (KOReader, [Ink Away](https://github.com/EmirErtorer/ink-away.koplugin)
handwriting sync, a [Calibre-Web NG](https://github.com/avikalpa/calibre-web-ng) library at home) normally means
the cable comes out every time something changes, and a VPN that either drains the battery or is never on when you
need it. A reboot can also fill **My Books** with hundreds of interface icons labelled "Unread". (On the device this
was built on: 312 of them, none of them books.)

This kit is a handful of BusyBox shell scripts that turn that into a quiet appliance:

- **Nothing runs while the Wi-Fi is off.** No daemon, no polling, nothing resident. Work happens only when you
  have already turned the Wi-Fi on.
- **Signed updates when the Wi-Fi comes on.** A udev rule checks a curated channel at most once a day and
  installs only what an ECDSA-signed manifest lists, with SHA-256 and a serial that only rises. The Kobo's own
  https does not check certificates, so the signature is what you trust.
- **SSH from the menu, not the cable.** Tap **SSH** in NickelMenu to open a key-only window that closes itself
  after four hours or when the Wi-Fi drops. Then `build/push.sh kobo` deploys changes over it.
- **Tailscale away from home, off at home.** Home is recognised by the Wi-Fi network's name, because every café
  reuses `192.168.1.x`. Away, one tap (or, if you opt in, the Wi-Fi coming on) brings up Tailscale to reach
  your library; when the Wi-Fi goes, it stops.
- **The 312 fake books do not appear.** Install sets the Nickel option that keeps KOReader's hidden folder out of
  the library.

## What works, on a real device

Tested on one Kobo Libra Colour (N428, firmware 4.46.23852) and in a sandbox (166 checks under BusyBox `ash`, `dash` and `bash`,
with each safety guard mutation-checked):

- **Updates:** the Wi-Fi trigger fired; the updater downloaded over https with the Kobo's own `wget` (it has no
  `curl`), verified SHA-256, unpacked with BusyBox `tar` and installed. The device's OpenSSL 1.0.1 accepts a
  genuine signed manifest and refuses a copy with one byte changed.
- **SSH and deploys:** the window opens from the menu and closed itself when the Wi-Fi dropped; `build/push.sh`
  deploys over it. (An early deploy that overwrote files in place on the FAT partition left some empty; deploys
  now unpack into a staging folder, verify by SHA-256 and only then rename.)
- **Tailscale:** a by-hand start at home signed in within seconds. Away, on a phone hotspot, a by-hand start took
  the home route, wrote the hosts entry and loaded the library over the tunnel, while the access rules kept every
  other home address unreachable. Home detection by network name was checked on the device, including that a
  foreign name flips the decision.

Not yet observed: Tailscale starting **automatically** on a device (it is opt-in and was off during the tests),
the node's state surviving a reboot, a firmware update's effect on the udev rule, other models, and the battery
cost of any of it. Battery is unmeasured, so this README claims design ("nothing runs"), not numbers.

## The menu: four entries

Each of SSH, Tailscale and Updates is a switch, and every screen reads the same way, top to bottom: the new
state as a headline ("SSH is ON"), what to do with it (the command to connect, the address, what was updated),
what the next tap will do, and a two-line summary of everything (both switches, battery, Wi-Fi, home or away).
Problems are shown in words a reader can act on ("It needs Wi-Fi. Turn Wi-Fi on, then tap SSH again."), never as
raw log lines.

- **SSH**: on/off. Shows the exact `ssh` command, and when the window closes itself.
- **Tailscale**: on/off. While it is signing in, a tap shows progress instead of starting or cancelling anything;
  it gives up by itself after 90 seconds and the next screen says why.
- **Updates**: checks now. Says "Updated", "Update ready", "Up to date" or "Could not finish the check" with the
  reason, then lists what is installed. A tap during a running check shows its progress. Checks also run by
  themselves when Wi-Fi comes on.
- **KOReader**: starts it.

The screens are NickelMenu `cmd_output` dialogs (under ten seconds), so slow work runs detached and the screen
reports what it can see within about five seconds. The same text is printed by `stackctl.sh ssh|tailscale|
updates|status` over SSH.

`stage.sh` also adds the one Nickel setting KOReader needs on firmware 4.17 and later:
`ExcludeSyncFolders` in `.kobo/Kobo/Kobo eReader.conf`, backed up first and only when missing. Without
it, Nickel indexes KOReader's hidden folder after a reboot and fills **My Books** with interface
icons labelled "Unread" (seen on the device above: 312 such "books", none of them real). Pass
`--sideloaded` to also enable sideloaded mode, so a new device's setup does not insist on an account.

Requires NickelMenu. `device/preflight.sh` (run `sh preflight.sh` over SSH or from the file manager) writes a read-only report
of what the device offers (kernel, tunnel device, tools, https, space) to `state/preflight.txt`; read
it over USB. `device/remove.sh` removes the rule, the folder and the menu entry; the udev
rule's name lives in one place (`device/names.sh`) so install and removal cannot disagree.

## Install

On a computer, with the Kobo mounted over USB:

```sh
build/stage.sh /path/to/KOBOeReader --source https://example.org/channel/manifest.txt
```

This copies `device/` to `.adds/kobo-private-stack/`, never overwrites an existing `update.conf`,
stages the udev rule as `.kobo/KoboRoot.tgz` (unless one is already waiting, which is never replaced),
and writes the four NickelMenu entries above (SSH, Tailscale, Updates, KOReader). Eject; the Kobo installs the rules and restarts.
Everything after this first install can be deployed over Wi-Fi (see "Deploying over SSH").

## Deploying over SSH

```sh
build/push.sh kobo            # unpacks into a staging folder, verifies it by SHA-256, then renames over the old files
build/push.sh --verify kobo   # only compares
```

It never touches the device's own files (`update.conf`, `pubkey.pem`, `state/`, `ts/`, `selftest/`). Changing
the udev rules or the menu still goes through `stage.sh` (a `KoboRoot.tgz` install needs a restart).

## How it works, in four lines

- **Updates** are accepted only from a manifest signed with your key, over https, for listed components, with
  matching size and SHA-256, into `.adds/` only, and on a healthy battery. It never installs firmware.
- **Trust** comes from the signature, not the connection: the Kobo's BusyBox `wget` does not check certificates.
- **SSH** is a key-only window, never a service; it closes on a timer or when the Wi-Fi goes.
- **Tailscale** runs only away from home, never resident, with its secrets off the USB-readable partition.

Every rule, the configuration keys, building your own channel and the tests are in
[docs/reference.md](docs/reference.md).

## What the channel carries

| Component | What it is | Fetched on |
|---|---|---|
| `inkaway` | Ink Away with the Calibre-Web NG provider | any Wi-Fi |
| `tailscale` | the vendor's static ARM build, 37 MB | home Wi-Fi only |
| `indic-english` | the [Indic-English Dictionary](https://github.com/avikalpa/indic-english-dictionary) for KOReader, rebuilt up to twice a day while it is being drafted; 12 MB in December 2026 and growing | home Wi-Fi only |

A Kobo installs everything listed unless `update.conf` names the parts it wants, without quotes:
`COMPONENTS=inkaway tailscale`. The dictionary replaces its own folder in KOReader's `data/dict/` and leaves other
dictionaries alone. It has been delivered to a Libra Colour this way, over the home Wi-Fi, and KOReader's lookup engine reads it there.

## Limits

- One device so far (see "What works, on a real device").
- A Kobo firmware update may remove the udev rule (the rule lives in the system area). Run
  `build/stage.sh` again after a firmware update; the user-partition files stay.
- Written against Kobo firmware 4.x (tested design target: Libra Colour, 4.46.x). Firmware 5.x/6.0
  are not covered.

## Related

- [Calibre-Web NG](https://github.com/avikalpa/calibre-web-ng): the library and handwriting-sync server this kit reaches.
- [kobo-agent-skill](https://github.com/avikalpa/kobo-agent-skill): an agent skill that sets up a Kobo from scratch,
  this kit included if you want it.
- [indic-english-dictionary](https://github.com/avikalpa/indic-english-dictionary): an offline English dictionary
  for Bengali and Hindi readers, installable over the same SSH window.

## Licence

MIT. See `LICENSE`, and `NOTICE.md` for the Ink Away copy in `channel/`.
