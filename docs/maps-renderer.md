# Maps rendering on SweetMetal2: status, evidence and next steps

Last updated **2026-12-03**. This is the consolidated record of the Maps black-screen work:
what the rendering path is, what was tried, what the probes mean, what is still a guess, and
what to do when the work resumes. The chronological log is in [HANDOFF.md](../HANDOFF.md);
this file is the map-specific summary.

## Current state (2026-12-03)

- **Installed build.** `userland` artifact for `899974e`:
  `SweetMetal2` `e8275599dd8db43edf6ea0ea1c7488f9b056e320f5a4a0f8699485a3337ffd43`
  (21,704,560 bytes), `libvulkan_freedreno.dylib`
  `60146365d6fe3458d90a92347c2063e839a808c24d3db09fe9f93bea22baa59e`
  (17,294,896 bytes), `CodeResources`
  `791eade539f8146facc05419ad0f76454850c2ac40e7af6f072c0437f2ccea8d` (2,042 bytes);
  `Info.plist` unchanged `82f7230b...`. Every live path was pulled back and matched.
- **Source.** `899974e` (selective restore) on top of `a6ea06d` (transaction present for
  non-transactional drawables) and `9f85153` (restore on by default).
- **Phone.** Cold-booted on 2026-12-03 with the new build. A normal test env (no
  `PRESENT`, `MAPBLIT`, `MAPKEEP`, `MAPRESTORE`, `DUMP_*`, `MAPDIAG`, `MAPREADBACK`) is
  `/var/local/mtl2-env`, 193 bytes, md5 `4e7d3e56...`.
- **Result.** Maps launches with the map visible on the scanout. During a real pan the
  display probes stayed map-coloured and no black sample appeared (last 10 samples). The
  card pass (`0,1461 1125x975`) ran, and the restore never writes rows 0..131 or 1461+.
  The visual verdict on the card at y=487 and the status/search bars during panning was
  not recorded before the work was paused.
- **Battery.** The pack is real and the percentage falls under load. It is not charging
  fast enough: 462/3300 (14%) -> 429 (13%) in under a minute of map rendering, and
  1056 (32%) -> 990 (30%) during a pan, with external power connected and charger state 3.
  Charging is the top blocker (see HANDOFF "Device gaps").

## The rendering path

```
Maps app
  VKMapView CAMetalLayer 375x812 pt, 1125x2436 px, BGRA8888,
  presentsWithTransaction=1, drawableSize 1125x2436
    -> SweetMetal2 present (app process)
    -> IOSurface in the app's CAImageQueue
    -> backboardd (window server) compositor passes
       sample the app surface, draw into a display surface (1125x2436)
    -> display surface (IOSurface registered by backboardd)
    -> panel scanout
```

The compositor's own log is the authority for what the display gets:

- `compositor import N id X 1125x2436 row 4608 format 80 ... mean ...`: the app surface
  imported by backboardd. Row 4608 is the padded stride (1152 px).
- `compositor pass 1125x2436 ... target N load L store S`: a render pass into a display
  target. `target` is the display IOSurface ID.
- `compositor trace ... tex 0,0,0,168 ... scissor 0,0 1125x2436`: a draw sampling the
  map surface (texture 168) into the display target. A `tex 0,0,0,0` draw samples nothing
  and is a solid/background draw.
- `compositor trace ... scissor 0,1461 1125x975`: the card pass (the sheet that starts at
  487 pt).
- `compositor trace ... scissor 362,2397 402x15`: the home indicator.

Row ownership on the 2436-px-tall surface:

| Rows | Owner |
| --- | --- |
| 0..131 | status bar (44 pt) |
| 132..1460 | map area (the restore writes exactly these rows) |
| 1461..2435 | card / bottom sheet (starts at 487 pt) |

The app's map surface is 1125x2436 and covers the whole screen; the compositor draws it
full-screen, then draws the card and the status bar over it.

## The failure and the restore

Without a restore, the map draw reaches the **pass target** but not the **scanout**:

- `passdiag target N ... center 28 61 143 ...` reads the pass target at the end of the
  map pass and shows the blue map.
- `D display i id N mean ... center 0,0,0 upper 0,0,0` reads the display surface later
  and shows black/dark.
- Transaction present alone does not fix it; `SWEETMTL_PRESENT=deferred` never reaches the
  compositor; `wait` and `transaction` both work as present modes.

The working workaround is `issueCompositorMapRestore`: at the end of selected display
passes it copies the last map surface into the display target with two blits through a
shared buffer:

```
map surface (1125x2436) --texture_to_buffer--> shared buffer (1125x1329)
                        --buffer_to_texture--> display surface rows 132..1460
```

That is 5,980,500 bytes per copy. It never touches the status bar (0..131) or the card
(1461+), so those regions keep whatever the compositor drew.

Env controls:

| Env | Effect |
| --- | --- |
| `SWEETMTL_MAPBLIT=0` | disable the restore (A/B) |
| `SWEETMTL_MAPRESTORE=all` | restore at the end of every display pass (the first working behavior) |
| unset | selective: restore after the map pass, after any pass with a full-area scissor, or after a clearing pass; skip card-only/status-only passes |
| `SWEETMTL_PRESENT=immediate/deferred/transaction/main/wait` | present mode override |
| unset | `transaction` for non-transactional drawables, `wait` for `presentsWithTransaction` |

The restore is a **workaround, not a root-cause fix**. What is known:

- Hiding app-side covers (`SHEETFIX=10/12`) did not make the scanout show the map without
  the restore, so the wiping draw is not just an app-side cover. `SHEETFIX=12` also hid
  `MKAnnotationContainerView`/`MUPassthroughView`, which removes labels/pins; it is
  diagnostic only.
- The compositor log shows full-screen solid draws (`tex 0,0,0,0`, `scissor 0,0
  1125x2436`) after the map draw, then the card. Those are the candidates for the wipe.
- `COMPOSITOR_ONLYMAP=1` was confounded: it forces a clear and only encodes draws whose
  bound texture has mean red > 80; the pass target was blue but the display probes read
  zero. It does not prove where the map is lost.
- The map draw and the restore both target the same display surface. The restore is a
  blit at the end of the pass; the draw is a render earlier in the pass. Why the blit
  survives scanout while the draw does not is still unexplained. A later pass overwriting
  the draw, or the surface being sampled/presented before the draw is complete, are both
  consistent with the evidence; neither is proven.

## Pass selection (current default)

`gCompositorPassFull` is set by `setScissorRect` when a draw covers `0,0 >=1125x1461`,
and reset at pass begin and after the restore. At `endEncoding` the restore runs when:

- the pass held a map draw (`gCompositorPassMapDraw`), or
- the pass set a full-area scissor (`gCompositorPassFull`), or
- the pass clears the target (`gCompositorPassLoad==2`), or
- `SWEETMTL_MAPRESTORE=all`.

This was intended to skip card-only and status-bar-only passes. In practice the compositor
uses full-screen draws in most passes, so the selective rule may still restore on most
passes. The logs cannot tell: `compositor pass` is capped at 8 lines, `maps draw` at 96,
and `maprestore` at 24 lines per process. The `S` telemetry row's `R` is **render passes**,
not restores. Add a real restore counter before drawing conclusions.

## What the probes mean

| Log line | Reads | Meaning |
| --- | --- | --- |
| `passdiag target N status S mean R G B ... center ... upper ...` | the pass target at the end of the map pass | the map draw reached the target |
| `passdiag1 target N ...` | attachment 1, 64x64 centre patch | output routing vs texture sampling |
| `mapreadback mean ...` | the app map texture | the source texture has the map |
| `D display i id N mean ... center ... upper ...` | a registered display surface | what the scanout surface contains (authoritative) |
| `G display i grid ...` | 4x4 grid of the display surface | coarse spatial check |
| `H display i id N hash ... chg 0/1` | display surface hash | changed since the last sample |
| `S cA/B dC pD xE RF DG FH MI CJ BK` | counters | commits/failures, completed, pipelines, problems, **passes**, draws, full-screen passes, biggest pass KB, dispatches, blits |

`SWEETMTL_DUMP_DISPLAY=1` writes display raws (the files must already exist and be
writable; on this image the file server cannot chmod an existing file, so a 0-byte
pre-created file stays 0). `SWEETMTL_DUMP_DRAWABLE=1` writes the app drawable
(`/var/local/drawable.raw` stayed 0 bytes in the tests). `/tmp/analyze-display.py` parses
the display raws.

## Test matrix

| Date | Build / env | Result |
| --- | --- | --- |
| 2026-11-30 | `e16008a1`, per-pass restore, `PRESENT=wait`, `MAPKEEP=0` | 24 logged restores `1125x1329 top 132`; display map colours; card rows non-black. Working baseline. |
| 2026-12-02 | transaction present, `MAPBLIT=0`, `MAPKEEP=0`, `PASSDIAG=1` | 3 imports, 8 passes, 0 restores, 70 map draws; `passdiag` blue, display black/dark. Restore required; transaction alone is not enough. |
| 2026-12-02 | `SHEETFIX=10`, `MAPBLIT=0`, `PRESENT=wait` | 5 app covers hidden; display still black; `passdiag` blue. App-side covers are not the fix. |
| 2026-12-02 | `SHEETFIX=12`, `MAPBLIT=0` | also hid map overlay leaves; display still black; `passdiag` blue. Diagnostic only (removes labels/pins). |
| 2026-12-02 | `COMPOSITOR_ONLYMAP=1`, `MAPBLIT=0` | forced clear + red>80 heuristic; `passdiag` blue, all four display probes zero; inconclusive. |
| 2026-12-03 | `899974e`, normal env, cold boot | launch: 5 imports, 60 map draws, 24 logged restores, card pass; scanout map colours. Pan: commits 1364 -> 2133, draws 148k, blits 401, no black sample in the last 10 probes, no `maprestore refused`. Visual verdict not recorded. |

## What works / what is unproven

**Works.**

- The map reaches the scanout with the restore on, at launch and during a pan.
- The card pass and status bar rows are outside the restored range; the card should not be
  overwritten by the restore.
- The new build installs and loads in `backboardd`; the normal env is clean.

**Unproven or open.**

- Visual confirmation that the Favorites card at y=487 is visible and correct, and that
  the status bar/search bar are normal while panning.
- Which pass/layer wipes the map. The full-screen solid compositor draws are the
  candidates; app-side covers are ruled out.
- Whether the selective rule actually reduces restores. The log caps hide the true count.
- The `surfaceLooksLikeMap` heuristic: `mean red > 80` separates the gray VKMapView
  backdrop (~47/45/43) from the map, but can miss gray/blue/night map frames and leave
  `gCompositorMapTexture` stale. A variance/distance-from-backdrop test would be safer.
- The cost of the restore: two 6 MB blits per triggering pass, thousands of passes per
  minute. This is likely a major contributor to heat, battery drain and the ~28 fps UI.
  One restore per display target per command buffer (or per frame) is the obvious next
  optimization.
- Why the draw does not survive but the blit does.

## Performance cost of the current path

Two costs are visible in the source and are likely a large part of the ~28 fps UI, the heat
and the battery drain. Neither has been measured in isolation yet.

**1. The per-draw map classification is a full-surface cache flush.** With the restore on
(the default), `logCompositorMapsDraw` (`NativeBridgeMetalFrontend.mm:1452`) runs for every
compositor draw. It walks the eight bound texture slots and calls `surfaceLooksLikeMap`
(`:1269`) on every 1125x2436 surface. `surfaceLooksLikeMap` calls `surfaceMean` (`:205`),
which:

- calls `sys_dcache_flush(base, IOSurfaceGetAllocSize(surface))` on the **whole ~10.7 MiB
  allocation** (4608-byte row x 2436), not just the sampled lines, and
- then samples every 32nd pixel (about 2,772 samples).

Within one pass the texture bindings persist across draws (they are cleared at pass begin,
`:1931`), so once the map is bound, every later draw in that pass pays the 10.7 MiB flush
again. The pan run logged 148,017 draws and 2,077 passes; even one map-sized flush per draw
is on the order of terabytes of cache traffic. This is a much larger cost than the restore
itself and is the first thing to fix.

The early-return condition at `:1453` is `!PASSDIAG && !MAPBLIT && (!COMPOSITOR ||
!mapsImported)`. The scan therefore runs when **either** `MAPBLIT` is on (the default)
**or** `COMPOSITOR=1` (the normal env). Turning off the restore with `MAPBLIT=0` does not
remove the scan while `COMPOSITOR=1`; a clean A/B needs both `MAPBLIT=0` and
`COMPOSITOR=0`. This also means the cost applies to any 1125x2436 surface the compositor
binds, not only the Maps drawable, so it can depress the whole UI, not just Maps.

Minimal fix: cache the classification per `IOSurfaceID` (the map/backdrop identity does not
change per frame) and re-check at most once per second or when a new surface is imported.
That preserves `gCompositorMapTexture`/`gCompositorPassMapDraw` while removing the per-draw
flush. A second option is to identify the app drawable at import time (1125x2436,
`BGRA8Unorm`, shader-read|render-target) and use that surface directly, with the mean check
only as a fallback.

**2. The restore is two ~6 MB blits per triggering pass.** `issueCompositorMapRestore`
(`:1052`) copies rows 132..1460 through a shared buffer: texture-to-buffer then
buffer-to-texture, 5,980,500 bytes each. The selective rule is supposed to skip card/status
passes, but full-screen solid draws set `gCompositorPassFull`, so it may still run on most
passes. The log caps hide the true count. Move the restore to one copy per display target per
command buffer (or per frame) and add a real counter before optimizing further.

The two costs interact: the per-draw `surfaceMean` is also what sets the restore trigger, so
replace it with a cached classifier first, then measure the restore count and cost.

**Status (2026-12-03).** The per-`IOSurfaceID` cache is implemented in
`surfaceLooksLikeMap` (16 entries, one-second TTL); a surface whose mean cannot be read is
not cached. The compositor dump's `K` rows now carry `mr`, the number of map restores issued
between consecutive commits. The code is committed but not yet built, installed or measured.
Deferring the restore to one copy per display target at command-buffer end is still open;
the current code still restores after every map/full/clear pass.

## Next experiments when Maps resumes

1. Cache the map classification per `IOSurfaceID` and remove the per-draw full-surface
   `sys_dcache_flush`. Measure fps/heat/battery with `COMPOSITOR=1` before and after, and
   compare with a `MAPBLIT=0` + `COMPOSITOR=0` run to isolate the diagnostic cost from the
   restore cost.
2. Add a telemetry counter for restores (and optionally a pass index) so the selective
   rule can be measured. Do not infer from the capped log lines.
3. Try one restore per display target at command-buffer end instead of per pass. The card
   and status bar are outside rows 132..1460, so a single end-of-frame copy should be
   enough if it targets the surface that will be scanned out. Measure fps, GPU busy,
   battery and correctness.
4. Replace the red>80 map heuristic with a variance/backdrop-distance test; check night
   mode and a zoomed-out gray map.
5. Capture a display raw with `DUMP_DISPLAY=1` during a pan and inspect rows 0..131 and
   1461+ for the card/status/search bar. The probe points are too coarse for text.
6. Trace the full-screen solid draws after the map draw (pipeline, layer, source) and
   identify the wiper. If the wiper is removed, drop the restore.
7. Re-test `PRESENT=transaction` with the restore off only after (6), to separate "wiper"
   from "present/scanout loss".

## Environment file

`/var/local/mtl2-env` is read by the SweetMetal2 dylib at process start, one `KEY=VALUE`
per line. Both the app and `backboardd` read it; changing it does nothing until the
process is restarted. The normal test env used for the `899974e` launch/pan is **193
bytes**, md5 starts `4e7d3e56`:

```sh
SWEETMTL_LAYERS=1
SWEETMTL_SNAP=1
SWEETMTL_COMPOSITOR=1
SWEETMTL_KILLANIM=0
SWEETMTL_KILLGEOM=1
SWEETMTL_SNAPEVERY=0
SWEETMTL_HOLD=0
SWEETMTL_INTROSPECT=1
SWEETMTL_CLEARBG=2
SWEETMTL_DESTFIX=1
```

| Flag | Effect in this env |
| --- | --- |
| `LAYERS=1` | log the drawable's layer/window geometry and animation keys |
| `SNAP=1` | one-shot two-phase geometry nudge at launch, so the render server takes the app's 375x812 bounds instead of the 44 pt launch frame |
| `COMPOSITOR=1` | log `backboardd`'s passes, scissors, sampled textures and map draws |
| `KILLANIM=0` | leave the drawable's animations alone |
| `KILLGEOM=1` | remove only bounds/position/frame/transform animations from the layer chain; keeps contents animations |
| `SNAPEVERY=0` | no repeat of the launch snap |
| `HOLD=0` | do not hold the app thread after present |
| `INTROSPECT=1` | dump the private drawable accessors once |
| `CLEARBG=2` | clear the map backdrop and drop its contents, so the MetalLayer is not hidden behind its superlayer |
| `DESTFIX=1` | enable the QuartzCore compositor specialization for the map draw (`fc_dest_count=0` case) |

The normal env deliberately contains **no** `PRESENT`, `MAPBLIT`, `MAPKEEP`,
`MAPRESTORE`, `DUMP_*`, `MAPDIAG` or `MAPREADBACK`. Those are A/B switches; adding them
overrides the source defaults (restore on, transaction present) and confounds a normal
run. Add them only for a targeted test:

| Flag | Use |
| --- | --- |
| `SWEETMTL_MAPBLIT=0` | disable the map restore (A/B) |
| `SWEETMTL_MAPRESTORE=all` | restore after every display pass, not just the selective set |
| `SWEETMTL_MAPKEEP=1` | keep the app surface alive across present (old workaround; not needed) |
| `SWEETMTL_PRESENT=transaction\|wait\|immediate\|deferred\|main` | override the present mode |
| `SWEETMTL_PASSDIAG=1` | read back the pass target at the end of the map pass |
| `SWEETMTL_MAPDIAG=1` | dump the map draw's pipeline/buffers/samplers/textures |
| `SWEETMTL_MAPREADBACK=1` | read back the app map texture |
| `SWEETMTL_DUMP_DISPLAY=1` | write the display surfaces to the pre-created raws |
| `SWEETMTL_DUMP_DRAWABLE=1` | write the app drawable |
| `SWEETMTL_COMPDUMP=1` | dump the compositor's sampled surface and geometry |
| `SWEETMTL_MAPVERT=1` | dump the map draw's vertex floats |
| `SWEETMTL_COMPOSITOR_ONLYMAP=1` | encode only compositor draws binding a map-like texture (diagnostic, not for normal runs) |
| `SWEETMTL_SHEETFIX=10\|12` | hide the bottom-sheet covers (`12` also hides map overlays; diagnostic only) |
| `SWEETMTL_TREE=12` | tree depth for the sheet fix |
| `SWEETMTL_TX=0` | old transaction switch |

To change it, write the file on the host, push it to a temporary name, then rename it into
place (the same atomic-swap rule as the binaries). `$SSH` is the
`ssh -i work/userland/ssh/id_ed25519 ... root@<phone>` helper defined in the install
section below:

```sh
python3 /tmp/scp_push.py /tmp/mtl2-env.normal /var/local mtl2-env.new 644
$SSH '/var/local/bin/rename /var/local/mtl2-env.new /var/local/mtl2-env'
$SSH '/var/local/bin/psx -k backboardd 9'
```

After the restart, the log should contain one `MTL2[<pid> <name>]: env SWEETMTL_...` line
per entry. That is how the normal env was verified on the `899974e` launch.

## Installing a build without the file server

The kernel file server on port 2223 is not always reachable, and the host `scp` on current
macOS speaks SFTP by default while this image only has dropbear's legacy `scp`. The method
that worked for the `899974e` install is:

1. **SSH over Wi-Fi.** Join the phone's Wi-Fi manually in Settings after each boot, then use
   the project key:

   ```sh
   KEY=work/userland/ssh/id_ed25519
   PHONE=root@192.168.1.100
   SSH="ssh -i $KEY -o BatchMode=yes -o ConnectTimeout=10 \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null $PHONE"
   ```

   The host key changes across reinstalls/boots, hence the relaxed host-key options.

2. **Push to a fresh staging name.** `/tmp/scp_push.py` drives the phone's own
   `/var/local/bin/scp -t` sink by hand. It opens
   `ssh $PHONE '/var/local/bin/scp -t DIR'`, waits for the initial NUL, sends a
   `C<mode> <size> <name>\n` header, the file bytes, a NUL and the final NUL. Use a
   name that includes the build revision so a running process's inode is never touched:

   ```sh
   python3 /tmp/scp_push.py phone/metal2/out/SweetMetal2.bundle/SweetMetal2 \
       /var/local/bin SweetMetal2.stage-899974e 755
   python3 /tmp/scp_push.py phone/metal2/out/SweetMetal2.bundle/libvulkan_freedreno.dylib \
       /var/local/bin libvulkan_freedreno.stage-899974e.dylib 755
   python3 /tmp/scp_push.py phone/metal2/out/SweetMetal2.bundle/_CodeSignature/CodeResources \
       /var/local CodeResources.stage-899974e 644
   python3 /tmp/scp_push.py phone/metal2/out/SweetMetal2.bundle/Info.plist \
       /var/local Info.plist.stage-899974e 644
   ```

   The target directory must already exist. `scp -t` creates or truncates the staging
   file; it does not rename it. The helper is a host temp file, not part of the repo; the
   protocol above is enough to recreate it (or use `scp -O` for the legacy protocol).

3. **Pull the staged files back and hash them.** `/tmp/scp_phone.py` is the reverse
   (`scp -f`) helper and prints the SHA-256:

   ```sh
   python3 /tmp/scp_phone.py /var/local/bin/SweetMetal2.stage-899974e /tmp/SweetMetal2.check
   shasum -a 256 phone/metal2/out/SweetMetal2.bundle/SweetMetal2 /tmp/SweetMetal2.check
   ```

   Repeat for the dylib, `CodeResources` and `Info.plist`. Do not swap a file whose
   pull-back hash differs from the host copy.

4. **Check what the live path is.** On this image the bundle executable and
   `/var/local/bin/libvulkan_freedreno.dylib` are **regular files**, not symlinks (the
   older `tools/cepheus-metal2-install.sh` path created symlinks; do not assume either).
   `lsdir`/`stat` the live path before replacing it.

5. **Swap atomically with `rename`.** `/var/local/bin/rename OLD NEW` is the small
   `phone/tools/rename.c` wrapper around `rename(2)`:

   ```sh
   $SSH '/var/local/bin/rename /var/local/bin/SweetMetal2.stage-899974e \
       /System/Library/Extensions/SweetMetal2.bundle/SweetMetal2'
   $SSH '/var/local/bin/rename /var/local/bin/libvulkan_freedreno.stage-899974e.dylib \
       /var/local/bin/libvulkan_freedreno.dylib'
   $SSH '/var/local/bin/rename /var/local/CodeResources.stage-899974e \
       /System/Library/Extensions/SweetMetal2.bundle/_CodeSignature/CodeResources'
   $SSH '/var/local/bin/rename /var/local/Info.plist.stage-899974e \
       /System/Library/Extensions/SweetMetal2.bundle/Info.plist'
   ```

   `rename(2)` replaces the directory entry in one step. A process that already mapped the
   old inode keeps it until it exits, which is why this is safe where copying into the live
   path or `open(O_TRUNC)` is not: overwriting a mapped executable can crash or corrupt the
   running process. Both paths must be on the same filesystem; stage in `/var/local` or
   `/var/local/bin`, **not** in `/tmp` or another mount, or `rename` fails with `EXDEV`.

6. **Restart `backboardd`** so it maps the new executable/dylib:

   ```sh
   $SSH '/var/local/bin/psx -k backboardd 9'
   ```

   launchd starts a new `backboardd`. This also drops touch input until the next cold
   power-on, so do it after any touch test.

7. **Verify the installed copies.** Pull the live paths back again (step 3) and compare
   hashes with the artifact. The `899974e` install matched every path after the swap.

When the port-2223 file server *is* up, `tools/cepheus-metal2-install.sh` does the same
job with content-addressed staging names and symlinks; it is the older path and is not
required.

## Test loop and pitfalls

- Builds come from the GitHub `userland` workflow; the development Mac has no iOS SDK.
  Copy the artifact's `phone/metal2/out/` into the checkout.
- Install: see "Installing a build without the file server" above. Never overwrite a
  running mapped binary in place.
- Env: `/var/local/mtl2-env`, one `KEY=VALUE` per line; restart `backboardd` to load.
  The normal test env is the 193-byte `4e7d3e56...` file.
- Run: kill Maps, truncate `/var/local/mtl2.log` and raws, `openapp com.apple.Maps`,
  wait, pull the log with `scp_phone.py`, kill Maps. Touch needs a full power-off cold
  boot; a warm reset is only good for launch checks.
- Battery: read `SweetBatteryPercent`/`AppleRawCurrentCapacity` from
  `/usr/sbin/ioreg -l` (`SweetBattery` node). The charger does not keep up with GPU load;
  check before a long run.
- Disk: the root filesystem is ~99% full; check `df` and keep logs/raws small.
- Log caps: `compositor pass` 8, `maps draw` 96, `maprestore` 24. The telemetry `S` row
  is the only place with real counters.
- Do not use `killloop`; at most one controlled `psx -k locationd 9` per boot; do not
  leave a shim heating the phone. Do not run `lsreg -r`/`-u`.

## Key source locations

| Symbol | File: line |
| --- | --- |
| `compositorMapBlit` (restore enabled) | `phone/metal2/NativeBridgeMetalFrontend.mm:944` |
| `compositorMapRestoreAll` (`MAPRESTORE=all`) | `:950` |
| `issueCompositorPassProbe` (`passdiag`) | `:961` |
| `issueCompositorMapRestore` (the copy) | `:1052` |
| `surfaceLooksLikeMap` (red>80 heuristic) | `:1269` |
| `logCompositorMapsDraw` (map texture tracking) | `:1452` |
| `presentModeForDrawable` (present default) | `:3952` |
| `mapKeepEnabled` / `mapKeepSkipPresent` | `:3989` / `:4000` |
| env loading from `/var/local/mtl2-env` | `phone/metal2/SweetMetal2.mm:191` |
