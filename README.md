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

## How an update runs

When the Wi-Fi interface comes up, a udev rule runs `wifi-up.sh` in the background. It waits for an
address, lets the clock settle, then runs each script in `device/modules.d/`. The first module checks
a **channel manifest** (at most once every 24 hours, two hours after a failure), and for every
component it lists, downloads it, verifies it, and installs it. When the Wi-Fi goes off nothing runs
and nothing stays resident.

An update is accepted only if all of these hold:

- the source is `https://` (the only exception is `file://`, for tests);
- the manifest's first line is `format=1`, and its **signature verifies** against the pinned public
  key, with a serial no lower than any accepted before;
- the component is listed in the manifest (and in `COMPONENTS`, if you set that in `update.conf`);
- the file's size and SHA-256 match the manifest;
- the archive holds **only** the one folder the manifest names (no absolute path, no `..`);
- the destination is inside `.adds/`;
- the battery is at least `MIN_BATTERY` percent (default 40) or the device is charging.

KOReader open when an update arrives? It is downloaded and verified, and installed the next time
KOReader is started through the launcher (`launch-koreader.sh`, which NickelMenu is set to use). The
previous version is kept for one rollback.

**It never installs firmware, and never installs anything the manifest does not list.**
KOReader updates itself with its own updater; use that.

## Trust

The transport is **not** trusted. A Kobo's `wget` is BusyBox's, whose https does not check the
server's certificate, and the device carries no certificate store, so https here hides the traffic
from onlookers but does not prove who the server is. Authenticity comes from a **signature**:

- You make a key pair on your computer (`build/keygen.sh`): ECDSA P-256, SHA-256, which the Kobo's
  old OpenSSL (1.0.1) can verify. The private key stays on your computer, never in a repository and
  never on the Kobo.
- `build/make-channel.sh --key ...` signs `manifest.txt` into `manifest.txt.sig` and gives the manifest
  a `serial` (the build time) that only rises.
- `build/stage.sh` copies the **public** key to the Kobo (`pubkey.pem`). The updater downloads the
  manifest and its signature and refuses the run unless the signature verifies, the serial is not
  lower than one already accepted (so an old signed manifest cannot be replayed), and the archive's
  size and SHA-256 match the manifest. With no `pubkey.pem` it refuses everything, unless you set
  `ALLOW_UNSIGNED=1` in `update.conf`.

So an attacker who controls the network, or the host serving the files, cannot make the Kobo install
anything: they would need your private key. Whoever holds that key controls what the device installs;
losing it means re-staging a new public key over USB. This channel's public key is
`channel/pubkey.pem`; to publish your own channel, generate your own key and stage with `--pubkey`.

The channel is also **curated, not "latest"**: the manifest names the exact versions tested together
(for example Ink Away 4.7.0 with the Calibre-Web NG provider added).

## Remote access window (SSH)

So that the device can be maintained without a cable, `sshctl.sh` starts KOReader's own `dropbear` for a limited
time. It is a **window, not a service**: it never opens by itself, it closes after `SSH_MINUTES` (240; 0 means until you close it)
or as soon as the Wi-Fi goes away (the `70-ssh` module), and it costs nothing while closed.

- **Key login only** (`-s`): it refuses to start unless `settings/SSH/authorized_keys` holds a key, and a password
  login is never offered. Host keys are created on first use.
- It needs a Wi-Fi address, and runs from KOReader's folder because that is where its patched dropbear looks for
  the key file.
- While Tailscale is up, opening the window lifts Tailscale's incoming-connection block so the device can be
  reached over the tailnet, and closing it restores the block. Who may then connect is decided by your access
  rules. A start of Tailscale while the window is open comes up the same way.
- Typical aliases on the computer: `kobo` (the home address, port 2222) and `kobo-tailnet` (the tailnet name).

### Deploying over SSH

```sh
build/push.sh kobo            # unpacks into a staging folder, verifies it by SHA-256, then renames over the old files
build/push.sh --verify kobo   # only compares
```

It never touches the device's own files (`update.conf`, `pubkey.pem`, `state/`, `ts/`, `selftest/`). Changing
the udev rules or the menu still goes through `stage.sh` (a `KoboRoot.tgz` install needs a restart).

## Tailscale on demand (module `60-tailscale`)

> **Status:** a by-hand start works on a Libra Colour, at home and away (see above). Automatic start is opt-in
> (`TAILSCALE=1`) and has not yet been observed on a device. Some Kobo models have hung when a tunnel device is
> created, so do the first start by hand, while charging.

Reaching a library that is not on the public internet from outside the home network. Design rules,
in order of importance:

1. **Battery first.** The daemon is not resident. It runs only while the Wi-Fi is up **and** the Kobo
   is away from home, and `wifi-down.sh` (a second udev rule) stops it when the interface goes away.
2. **Home-aware.** Home is recognised by the Wi-Fi network name (`HOME_SSIDS`, read with `wpa_cli` as
   KOReader does), because an address range proves nothing: cafes and hotels reuse 192.168.0.x and 192.168.1.x.
   When the name cannot be read, an address in `HOME_SUBNETS` decides. At home nothing starts; with neither
   setting the module does nothing at all.
3. **Certificates.** The Kobo has no system certificate store and the vendor program carries no root
   certificates of its own, so the daemon is pointed at a bundle with `SSL_CERT_FILE`: by default KOReader's
   `data/ca-bundle.crt`, or `CA_BUNDLE=` in `update.conf`. Without one it refuses to start and says so.
   (Both KOReader's and Debian's bundles were checked against the vendor's login and relay servers.)
4. **Kernel tunnel only.** Ink Away refuses to run behind an HTTP proxy, so userspace mode is
   unusable. The client runs with `--accept-dns=false --netfilter-mode=off --shields-up --reset`, plus
   `--accept-routes` only when known to be away; routes are never accepted at home (that would pull
   the home network's own traffic into the tunnel). Vendor logging is off (`TS_NO_LOGS_NO_SUPPORT`).
5. **Secrets stay off the USB-readable partition.** State and the sign-in key live on the system
   partition (mode 0700). A one-time key dropped as `tailscale-authkey.txt` is moved there and passed
   as `--auth-key=file:...`, never on a command line. Overwriting the dropped file is best effort on
   flash, so use a **single-use key that expires** and, on the tailnet, a tag whose access rule allows
   only the library's address and port.
6. **A guard against a restart loop.** A start writes `state/ts-starting` and removes it on success. If
   a later run finds it, the device hung or rebooted mid-start: automatic start is disabled until
   `tsctl.sh reset`.
7. **A hosts entry.** While up, `/etc/hosts` maps the library's name to its home address
   (marker-delimited; removed on stop), so the same HTTPS name works at home and away.

The program files are the vendor's own static ARM build: the signed manifest pins the SHA-256 of
Tailscale's published download (nothing is re-hosted), `needs_home=1` defers the 37 MB download until
the Kobo is on the home network, and `alias=ts` keeps one folder instead of a pile of old versions.

Configure in `update.conf` (private to you; none of it belongs in a repository):

```
TAILSCALE=1                       # opt in to automatic start (default 0)
HOME_SSIDS=My Home,My Home 5G     # the home Wi-Fi names (comma separated; spaces allowed)
HOME_SUBNETS=192.168.1.0/24       # fallback when the name cannot be read (comma or space separated CIDRs)
LIBRARY_HOST=library.example.org read.example.org   # every name served by the home proxy at LIBRARY_IP
LIBRARY_IP=192.168.1.20
TS_HOSTNAME=kobo
MIN_BATTERY_TS=30
```

By hand: the "Tailscale" menu entry, or `tsctl.sh on [--force] | off | status | reset`. A by-hand start
is refused only when the device is neither charging nor above `MIN_BATTERY_MANUAL` percent (50), and at home it
starts without accepting routes.

**State folder.** The node's private state is kept off the USB partition, in the first folder that survives a
reboot (not memory-backed) and **accepts a real 2 MB write**, tried in this order: `TS_STATE=` from `update.conf`,
`/var/lib/tailscale`, `/usr/local/lib/tailscale`, `/etc/tailscale`; a folder that already holds a node's state
wins. (On the first device `/var/lib` took a few bytes and then refused the state file with "no space left on
device" although the root filesystem had hundreds of MB free, so the folder is tested, not assumed.)

## Make your own channel

```sh
build/make-channel.sh --name inkaway --version 4.7.0-cwng.1 \
    --src /path/to/ink-away.koplugin --dest .adds/koreader/plugins \
    --url-base https://example.org/channel --out channel --needs-koreader-stopped
```

The archive is reproducible (sorted, fixed times and owners), so the same input gives the same
checksum. Publish `channel/manifest.txt` and the archives somewhere over HTTPS.

## Tests

```sh
busybox ash tests/run.sh      # the shell the Kobo has
dash tests/run.sh
```

No device and no network: manifests and archives are `file://` URLs.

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
