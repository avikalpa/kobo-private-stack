# kobo-private-stack

A small set of shell scripts that keeps a self-hosted reading setup on a Kobo up to date **only
when the Wi-Fi is on**, and costs nothing when it is off.

It is the device side of a private stack: calibre, [Calibre-Web NG](https://github.com/avikalpa/calibre-web-ng),
[Ink Away](https://github.com/EmirErtorer/ink-away.koplugin) handwriting sync, and (planned) an on-demand
Tailscale connection for reaching your library away from home.

> **Status.** Tested in a sandbox (BusyBox `ash`, `dash`, `bash`; 45 checks, each safety guard
> mutation-checked) and **on one device**: a Kobo Libra Colour (N428) on firmware 4.46.23852. On that
> device the Wi-Fi trigger fired, the updater downloaded a component over https with the Kobo's own
> `wget` (the device has no `curl`), verified its SHA-256, unpacked it with BusyBox `tar` and installed it. Not yet established: **whether that `wget` checks the server's certificate** (`preflight` has a
> probe for it; until it says so, treat https here as hiding the traffic, not as proof of who the
> server is, and rely on the manifest checksum and a source you control). Not yet tested: the
> next update after a first install, a firmware update's effect on the trigger, other models and
> battery cost (unmeasured).

## What it does

When the Wi-Fi interface comes up, a udev rule runs `wifi-up.sh` in the background. It waits for an
address, lets the clock settle, then runs each script in `device/modules.d/`. The first module checks
a **channel manifest** (at most once every 24 hours, two hours after a failure), and for every
component it lists, downloads it, verifies it, and installs it. When the Wi-Fi goes off nothing runs
and nothing stays resident.

An update is accepted only if all of these hold:

- the source is `https://` (the only exception is `file://`, for tests);
- the manifest's first line is `format=1`;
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

The channel is **curated, not "latest"**: the manifest names the exact versions that were tested
together (for example Ink Away 4.7.0 with the Calibre-Web NG provider added). Trust is HTTPS to the
source you configure plus the SHA-256 in that manifest. That means whoever controls the source can
change what your Kobo installs. Point `SOURCE` at a place you control (your own repository fork or
web server) if that matters to you. Signed manifests are a possible later hardening; the Kobo has
no tool for ed25519 checks today.

## Install

On a computer, with the Kobo mounted over USB:

```sh
build/stage.sh /path/to/KOBOeReader --source https://example.org/channel/manifest.txt
```

This copies `device/` to `.adds/kobo-private-stack/`, never overwrites an existing `update.conf`,
stages the udev rule as `.kobo/KoboRoot.tgz` (unless one is already waiting, which is never replaced),
and writes three NickelMenu entries: KOReader (through the launcher), "Stack - check for updates",
and "Stack - status". Eject; the Kobo installs the rule and restarts.

`stage.sh` also adds the one Nickel setting KOReader needs on firmware 4.17 and later:
`ExcludeSyncFolders` in `.kobo/Kobo/Kobo eReader.conf`, backed up first and only when missing. Without
it, Nickel indexes KOReader's hidden folder after a reboot and fills **My Books** with interface
icons labelled "Unread" (seen on the device above: 312 such "books", none of them real). Pass
`--sideloaded` to also enable sideloaded mode, so a new device's setup does not insist on an account.

Requires NickelMenu. `device/preflight.sh` (menu entry "Stack - preflight report") writes a read-only report
of what the device offers (kernel, tunnel device, tools, https, space) to `state/preflight.txt`; read
it over USB. `device/remove.sh` removes the rule, the folder and the menu entry; the udev
rule's name lives in one place (`device/names.sh`) so install and removal cannot disagree.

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

- One device, one first run so far (see Status).
- No signatures yet (see Trust).
- A Kobo firmware update may remove the udev rule (the rule lives in the system area). Run
  `build/stage.sh` again after a firmware update; the user-partition files stay.
- Written against Kobo firmware 4.x (tested design target: Libra Colour, 4.46.x). Firmware 5.x/6.0
  are not covered.

## Licence

MIT. See `LICENSE`, and `NOTICE.md` for the Ink Away copy in `channel/`.
