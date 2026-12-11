# iOS 16 on cepheus (Xiaomi Mi 9, SM8150) - working notes

Port of [ios-sweet](https://github.com/dipa-studio/ios-sweet) (XNU xnu-8796 + iPhone X iOS 16.7.16 userland on
a Xiaomi Mi 9, SM8150), adapted from the ios-flame port (Pixel 4, also SM8150). Read `docs/ios-sweet/NOTES.md`
for the history of ios-sweet's kernel patches (0001-0081); this file records what differs on cepheus.

## Compatibility (from https://hackiosx.dev/compatibility)

Snapdragon 855 (SM8150, the chip in both flame/Pixel 4 and cepheus/Mi 9) is in the "Snapdragon from 2018 on"
category — rated "Good" for porting. Same building blocks as the flame port: same interrupt controller type,
same RPMh power controller, same serial engines for I²C. A port means updating config values (memory map,
storage, screen) and pointing the touch and button drivers at cepheus hardware.

What works now is in [README.md](README.md). [HANDOFF.md](HANDOFF.md) is the engineering log, newest
first: every boot, what broke and why. Paths under `work/`, `logs/`, `backup/`, `dtb/`, `stock/`,
`downloads/`, `images/` and `research/` in either file are local and not in git (see the README).

## Platform tools

adb/fastboot live at `/Users/mattia/Documents/Projects/ios-cepheus/platform-tools/`.
Use the full path: `.../platform-tools/adb`, `.../platform-tools/fastboot`.


## Test loop (no buttons, no screen)

1. Phone in fastboot (`adb reboot bootloader` from TWRP).
2. `fastboot boot shim/out/shim-boot.img` (shim alone = probe; with a payload = XNU).
3. The shim sets the PMIC reboot reason to bootloader, so a reset lands in fastboot.
4. `fastboot boot downloads/twrp/twrp-...-cepheus.img`, then
   `tools/cepheus-log-pull.sh shim logs/X.txt` (and `xnu` for the XNU ring).
5. Never overwrite a running mapped binary in place (`cepheus-files.py put`
   writes in place): replacing `tccd` while it ran panicked twice. Kill the
   daemon, wait for it to exit, then replace; keep the original hash. For
   lockdownd, use the symlink swap (see Lockdown/FairPlay) instead.
6. Framebuffer capture with the GPU presenting: read `/dev/pmem` at 0x9c000000,
   1088x2340 BGRA, stride **4352** bytes (not 4320/4608); `cepheus-files.py read`
   is enough, then decode as BGRA.
7. `pstack PID` prints raw shared-cache frames plus the cache slide; subtract
   the slide and map the result through the SystemCryptex dyld cache imagesText
   table. The 2026-11-21 Notes/accountsd stacks are in
   `logs/runs/edge-forcep/pstack-*.txt`.

## Metal2 bridge (userland)

`SweetMetal2`'s `-initLimits` must initialize `_MTLDevice`'s limits struct; it
lives at `device+8`. `maxTextureWidth2D`/`Height2D` are the uint32 fields at
`limits+0x84/+0x88` (the runtime's measured value is 16384). Leaving them zero
makes PhotosUICore redraw its 1x1 transparent image at 0x0 and assert in
`PXGCreateContext` (`PXGTextureUtilities.m:290`). Source:
`phone/metal2/NativeBridgeMetalFrontend.mm`.

The installed test image uses a binary cave at `0x12b2000` branched from the
`initLimits` thunk at `0xe724` (see HANDOFF). The bundle's main executable is a
symlink to `/var/local/bin/SweetMetal2.patched`; because the bridge resolves its
own path to `/var/local/bin`, `/var/local/bin/libvulkan_freedreno.dylib` must
also be a symlink to the bundle copy. Stage the binary first; a direct `put`
while backboardd is restarting races dyld and crash-loops SpringBoard.

## Lockdown/FairPlay (userland)

`lockdownd` blocks during boot in `create_cesm_context` because `fairplayd.H2`
exits 0 and never serves `com.apple.fairplayd.versioned`. The four synchronous
FairPlay MIG client stubs at file offsets `0x2b090`, `0x2b2f0`, `0x2b47c`,
`0x2b668` (request IDs `0x4b0`..`0x4b3`) wait forever. Patch each stub entry to
return `MACH_SEND_INVALID_DEST` (`60 00 80 52 00 00 a2 72 c0 03 5f d6`); the
first call then logs `FairPlayGetHWInfo failed: -42184` and lockdownd finishes
booting. Adhoc re-sign with the original identifier and entitlements:
`codesign -f -s - -i com.apple.lockdownd --entitlements <orig>.entitlements`.
The original binary is `/var/local/bin/lockdownd.orig`; the live patched copy is
`/var/local/bin/lockdownd`, symlinked from `/usr/libexec/lockdownd`. The patch
only prevents the hang; FairPlay/pairing remains unavailable. See HANDOFF
2026-11-22 03:10.

## Audio hardware (speaker/mic)

The speaker is a **Cirrus CS35L41** smart amplifier, not the WCD934x DAC and
not the TAS2557 node:

- I2C `cs35l41@40` on `i2c@890000` (QUPv3 SE4); pins GPIO 51/52, function
  `qup4`. Reset `cs,cdc-reset-gpio = <&tlmm 89 1>`, interrupt TLMM 10,
  boost 4 A / 1 uH / 15 uF. The machine driver names it
  `cs35l41.0-0040` (`HARDWARE_PLATFORM_CEPHEUS` in `sm8150.c`); the
  TAS2557 is selected only for `HARDWARE_PLATFORM_ANDROMEDA`.
- Digital input is `QUAT_MI2S_RX`, one channel, S24_LE in
  `mixer_paths_overlay_static.xml`. Pins: GPIO 136 MCLK, 137/138
  SCLK/LRCK, 139 SD0, 140 SD1 (all function `qua_mi2s`).
- CS35L41 firmware on the vendor partition:
  `cs35l41-dsp1-spk-prot.wmfw` + `.bin` (speaker protection), plus
  diag images. Vendor driver:
  `techpack/audio/asoc/codecs/cs35l41`.

The WCD934x (`tavil_codec`) still owns the headset/analog mics over
SLIMbus; the `hifi amp`/`LINEOUT1/2` route is not the cepheus speaker.
`qcom,wsa-max-devs = <0>` means no WSA881x.

ADSP: PAS id 1, carveout `0x8be00000`+`0x2200000`, SMEM `0x86000000`+
`0x200000`, SMP2P items 443 (in), 429 (out), 423 (crash), GLINK remote pid 2,
APCS IPC bits 8 (GLINK) / 10 (SMP2P) / 0 (AOP), GIC SPIs 156/158/389,
APR channel `apr_audio_svc` (AVS services AFE 4 / ASM 7 / ADM 8).
`tools/cepheus-audio-fw-extract.sh` pulls the phone's own firmware in TWRP;
it is gitignored under `work/audio/fw`.

Kernel side (patch 0160, ported from `not-exyy/ios-cepheus`): the five
`bsd/dev/hakios.*.c` drivers bring up the ADSP, the QUAT_MI2S port, the CS35L41
and `/dev/hakios-audio`; `hakios.audio.c` consumes S16_LE stereo frames at
48 kHz and hands them to the `sound=4` sink through `hakios.guard.c`.
Boot args: `adsp=1` (boot the DSP to step 11 and keep it), `sound=4` (Darwin
sink), `speaker_probe=2` (read-only CS35L41 ID probe), `sound_below=N`
(eighths of a dB under Android's level; cepheus default `24`),
`adsp_step=N` (staged bring-up, 1..11). The ADSP firmware is read from
`/fw/adsp/adsp.mdt` + `adsp.b00..b13` on the iOS root;
`/fw/cs35l41/` is present but unused by the ROM-mode init.

The first boot with `speaker_probe=2` panicked in ADSP step 7, inside
`ml_io_map(0x0c3f0000, 0x1000)` in `rail_position()`:
`kmem_alloc(..., 16384, 0x100021): failed with 3 @vm_kern.c:170`. The flags are
`KMA_PERMANENT|KMA_PAGEABLE|KMA_NOFAIL`, i.e. a plain `ml_io_map` allocation from
the 8 MB `io_submap`; with 16 KB pages the 16384 request is one page, so the
submap had no page left (the CS35L41 probe alone maps both 1 MB TLMM tiles, on
top of touch/USB/UFS/display). The port therefore maps the ADSP blocks, the
command-database pointer, the QUAT_MI2S/AFE/SMMU blocks and the TLMM tiles with
`ml_io_map_unmappable` (kernel_map), as `sweet_pmem.c` and `sweet_gpu.c` already
do. Do not use `ml_io_map` for new audio mappings in this tree.

## Boot image rules (confirmed from cepheus stock boot.img, 2026-11-05)

Extracted from `/dev/block/sde49` (boot partition) via adb and unpacked with
`tools/unpack_bootv2.py`. Stored in `downloads/cepheus/boot.img`.

| Field | Value | Notes |
|-------|-------|-------|
| Header version | 0 | Legacy Android boot image format |
| Kernel offset | 4096 (0x1000) | File offset where kernel data starts |
| Kernel load addr | 0x8000 | Physical address ABL loads kernel to |
| Compression | UNCOMPRESSED | Kernel starts with "UNCOMPRESSED_IMG" magic (NOT LZ4 like flame) |
| Kernel size | ~46 MB | 48572798 bytes |
| Ramdisk | none | ramdisk_size = 0 |
| DTB | not in boot.img | Separate dtbo partition at /dev/block/sde45 |
| AVB footer | Required | Magic "AVBf" found 64 bytes from end of partition |
| Partition size | 128 MB | 0x8000000 |
| Page size | 4096 | |
| Tags addr | 0x100 | Boot parameters location |
| Cmdline | `console=ttyMSM0,115200n8 earlycon=msm_geni_serial,0xa90000 ...` | From stock boot.img |

### Key differences from flame (Pixel 4)

| Item | Flame (Google ABL) | Cepheus (Xiaomi ABL) |
|------|-------------------|---------------------|
| Header version | v2 | v0 |
| Compression | LZ4 | UNCOMPRESSED |
| Kernel offset | 0x80000 | 0x1000 |
| Kernel load addr | 0x80080000 | 0x8000 |
| AVB footer | Required (64 MiB padded) | Present (64 bytes from partition end) |
| Ramdisk | In boot image | None in stock |
| DTB | In boot image | Separate dtbo partition |

### Build implications

- `mkbootimg` with header version 0, kernel offset 4096
- Kernel must be uncompressed (no LZ4)
- AVB footer must be appended (likely `--algorithm NONE` like flame, or Xiaomi may require signing)
- Boot image padded to partition size or appropriate size
- DTB loaded separately (dtbo partition) or embedded in kernel

## Hardware facts (confirmed from cepheus live FDT, 2026-11-05)

Read from the Xiaomi Mi 9 (cepheus) running Android 11 (RKQ1.200826.002):

```sh
PLAT=/Users/mattia/Documents/Projects/ios-cepheus/platform-tools
$PLAT/adb root
$PLAT/adb shell cat /proc/device-tree/memory/reg        # RAM banks
$PLAT/adb shell cat /proc/device-tree/reserved-memory/cont_splash_region/reg  # splash FB
$PLAT/adb shell dmesg | grep -i -E "panel|touch|watchdog|mdss|ufshc|dwc3|wdt"
```

| | cepheus (confirmed) | (flame reference) |
|---|---|---|
| SoC | Qualcomm SM8150 / Snapdragon 855 | same |
| CPU | 4x Cortex-A55 + 4x Cortex-A76 (8 cores) | 4x A55 + 3x A76 + 1x A76 prime |
| RAM | ~6 GB: banks 0x80000000(0x3cc00000) + 0xc0000000(0x80000000) + 0x1_4000_0000(0xc0000000) | <0x80000000 0x3cc00000>, <0xc0000000 0x140000000> |
| GIC | GICv3, GICD 0x17a00000, GICR 0x17a60000 | same |
| Timer | 19.2 MHz, vtimer INTID 19 | same |
| PSCI | 1.1 smc | same |
| UFS | ufshc@0x1d84000 | same |
| Display | Samsung EA8076 FHD CMD, 1080x2340 @60 Hz | NT37280 CMD 1080x2280 |
| Splash FB | cont_splash_region: 0x9c000000, size 0x2400000; FB at 0x9c000000 | 0x9c400000 (4 MB into the block) |
| MDP | 0x0ae00000 | same |
| Touch | ST FTS, I2C bus 0xc80000, I2C addr 0x49, x=1080 y=2340, IRQ=122 | ST FTS, SPI 0x890000, addr 0x5d |
| Keys | GPIO keys: vol_up (code 115), ai_key (code 689) | PMIC PON keys + GPIO6 |
| PMIC arb | spmi@0xc440000 | same |
| Watchdog | wdt@0x17c10000 | same |
| USB | DWC3 @0xa600000, PHY @0x88e2000 | same |
| GPU | Adreno 640, kgsl@0x2C00000, gmu@0x2C6A000, smmu@0x2CA0000 | same |

Boot: Android 11 RKQ1.200826.002, verified boot state orange (unlocked).

**Touch bus quirk (2026-11-09).** SE17's FIFO interface is disabled in hardware:
`GENI_IF_FIFO_DISABLE_RO` (0x64) reads 0x64 and TWRP's i2c-geni log says
`i2c in GSI ONLY mode`. Android drives the bus through GPI DMA, so XNU bit-bangs
GPIO 55/56 (qup17) as a software I2C master instead.

## Porting methodology (from https://hackiosx.dev/how-it-works and /porting)

The four problems every port solves: starting Apple's kernel, driving the hardware,
getting a picture on the screen, keeping iOS happy without the parts it expects.

### What changes vs. what carries over

Of the ~81 original ios-sweet kernel patches:
- **~66** don't care what phone they run on (generic XNU build, filesystems,
  security stand-ins, workarounds) — copy unchanged
- **~10** only need new addresses (memory map, display, UFS, USB, PMIC) — adapt
- **~5** are Qualcomm hardware drivers (keys, touch, GPU) — may need rework

### Porting steps, in order (complete each before moving on)

1. **Get your own code running** — bootloader accepts the image, watchdog stopped,
   compression/signature right. Verify: shim output visible (color on screen, reboot).
2. **A picture and a log** — draw into the bootloader's framebuffer, get kernel log off
   the phone (reserved RAM ring, storage tail, USB network, or QR codes).
3. **Describe hardware to XNU** — Apple Device Tree: memory range (avoid reserved),
   GICv3 addresses, timer frequency + interrupt, CPU core regs, UFS controller base.
   Verify: kernel logs scroll, stops at "waiting for root device".
4. **CPU cores** — start with one core, 16 KB pages (some small cores can't use them),
   start others via PSCI.
5. **Storage and iOS system** — UFS driver reads the HFS+ root in userdata,
   launchd starts, Apple logo appears.
6. **Lock screen** — device identity (iPhone10,3/D22AP), screen size fitted to panel,
   disable crashing daemons (modem, Bluetooth).
7. **Touch and buttons** — touch chip power rail (RPMh on Qualcomm), bus, irq/reset pins,
   edge touches for swipe-up-home; buttons become Apple-style key events.
8. **Everything else** — GPU, Wi-Fi, audio, battery, camera, etc.

### Common failure modes

| Symptom | Likely cause |
|---------|-------------|
| Bootloader refuses image | Wrong boot image version, compression or signature |
| Nothing changes on screen | Wrong framebuffer address, or command-mode panel needs refresh |
| Phone reboots within seconds | Watchdog still running, or memory overlaps reserved region |
| Kernel text appears, then stops | GIC or timer values wrong |
| Hangs when more cores start | 16 KB pages unsupported, or GIC not prepared for cores |
| Stuck waiting for root device | Storage driver can't reach controller |
| Lock screen, touch does nothing | Touch chip power rail, pins, or protocol wrong |

## Layout

- `shim/` cepheus shim (`build.sh`, Homebrew llvm + lld), `tools/` host tools, `phone/` code that runs in
  iOS on the phone (each directory has a `build.sh`; they use `work/userland/bin/ios-cc`)
- `xnu/patches/` ios-sweet 0001-0081 + cepheus patches from 0082
- `work/dxb/` blacktop darwin-xnu-build checkout; `work/dxb/xnu` is a git repo whose HEAD is
  "baseline + applied patches", new patches come from `git diff`
- Not for git: `backup/` (partition dumps, serials), `dtb/`, `stock/`, `downloads/` (TWRP,
  IPSW parts, AOSP tools), `work/`, `logs/`

## Cepheus patches

- 0082 IORPC.kernelContent: Xcode 16+ iig emits it (portable, no change)
- 0083 cepheus basics: early console on splash FB (0x9c000000, 1080x2340), watchdog (0x17c10000),
  keys (GPIO 6=vol_up, GPIO 97=ai_key - disabled by default via sweetkeys=0),
  touch (I2C 0xc80000 addr 0x49 - disabled by default via cepheustouch=0), display keys
- 0084 early FB device memory: same as flame (confirmed FB block 0x9c000000)
- 0085 FTS touch: bit-banged I2C on GPIO 55/56 (SE17 FIFO is hardware-disabled; GSI-only
  mode), ST FTS addr 0x49, cepheus `fts_521` protocol (`0x86` events, `0xa0/00/01`
  sense-on, `0xa6/00/00` system info), reset 12 active low, IRQ 122, AVDD ldoc1 at 1.8 V,
  panel 1080x2340; disabled by default via cepheustouch=0
- 0086 cpufreq: same GCC offsets as flame (SM8150)
- 0087 vsync/fps: same as flame
- 0088 USB: same DWC3 @0xa600000, PHY @0x88e2000 as flame
- 0089-0124: same as flame (same SoC subsystems)
- 0125 FTS touch: reset the chip again after the `0xa6` sysinfo read (Xiaomi's probe
  resets twice before `a0/00/01`), log AFE/config/TX/RX, and add
  `cepheustouchreset2=N` (default 1), `cepheustouchsysinfo=0`,
  `cepheustouchpoll=0` plus a 10 s alive heartbeat. Verified on hardware
  (`touch-on6`): AFE 03/03/03, one-finger tracking, no `43 05 30`/water
- 0126 FTS touch: enable by default (`cepheustouch` defaults to 1, delay stays 20 s);
  pass `cepheustouch=0` to disable
- 0127 backlight: publish a fake `AppleARMBacklight` (`IOClass=AppleARMBacklight`,
  `backlight-control=true`, iPhone X DBV/AAP properties) as a child of `AppleCLCD` and log
  `setProperties` writes (`IOMFBBrightnessLevel` / `brightness-nits`); phase 1 only logs,
  panel brightness is unchanged
- 0128 backlight: also override `IOMobileFramebuffer::setProperties` (the real
  `IOMFBBrightnessLevel`/`brightness-nits` write target, i.e. `AppleCLCD`) and log the raw
  inputs of IOMFB selectors 50/51/84; still logs only, panel brightness unchanged
- 0129 backlight: gate the fake `AppleARMBacklight` with `sweetbl` (`0` never, `1` at
  `AppleCLCD::start`, `2` on first display-on) and add `sweetfb_sel_log=1` to log every IOMFB
  `externalMethod` call with its first scalar inputs; logging only, panel unchanged
- 0130 backlight: `sweetbl=3` publishes a non-conforming `SweetBacklight` service
  (`backlight-control=true`, but not `AppleARMBacklight`) so CoreBrightness takes the non-ARM
  container path and keeps the registry brightness write; logging only, panel unchanged
- 0131 backlight: log `IOMobileFramebufferUserClient::registerNotificationPort` (type, port,
  refCon) and the first dropped `notify` calls per type, plus the client count in the 5 s
  stats; instrumentation only, panel unchanged
- 0132 backlight: complete MIG async calls from `IOMobileFramebufferUserClient::externalMethod`
  (`sendAsyncResult64` on `args->asyncReference`); `IOUserClient::callExternalMethod` calls the
  override directly, so XNU never sent the completion and CoreBrightness/backboardd waited on
  its own 5 s timeout. Logs the first async call/reply per selector, `sweetfb_async_log=1` logs
  all of them; no reply is sent when `asyncWakePort` is null
- 0133 backlight: log selector 55 (`_IOMobileFramebufferSetMatrix`, scalar + 72-byte 3x3
  matrix) as nine u64 words with `sweetfb_sel_log=1`; logging only, panel unchanged. Not the
  brightness call: selector 50 is `SetBrightnessCorrection`, and the real level reaches the
  kernel through `IOMobileFramebufferSwapSetBrightness` → `BCBrtControlSetNits` and the
  `SwapEnd` record (flag +0x2e7, nits double +0x2ec)
- 0134 backlight: with `sweetfb_sel_log=1`, dump the brightness fields of every `SwapEnd`
  record in `AppleCLCD::swap`: presence bytes +0x2e2 and +0x2e7..+0x2eb, doubles +0x2ec
  (nits, also printed as milli-nits), +0x2f4, +0x2fc, +0x304, +0x363, and floats +0x37f /
  +0x387; logging only, panel unchanged
- 0135 backlight: publish the four `IODisplayParameters` sub-dictionaries (`brightness`
  0..0x10000 value 0x8000, `rawBrightness` 0..0x7ff, `BrightnessMicroAmps` 0..25000,
  `BrightnessMilliNits` 0..600000 with `uncalMilliNits`) and
  `force-brightness-control=true` on the fake `AppleARMBacklight`, matching the value set
  the iPhone X AppleARMBacklight driver builds; `BCAppleBacklightBrtControl
  initWithService:` returns nil without `IODisplayParameters`, so the IOMFB match never
  sets the brightness flag (`+0xb39`) and `SwapSetBrightness` stays inert. ARM mode only
  (`sweetbl=1`); `sweetbl=3` is unchanged, panel brightness still untouched
- 0136 backlight: the `brightness` / `backlight-level` writes that reach the fake
  `AppleARMBacklight` now drive the panel. Map the 16.16 value (0..0x10000) to the EA8076
  DCS level (0, or 2..0x7ff from DTB `bl-min`/`bl-max`) and send DCS `0x51` as a MIPI long
  write (`03 00 39 c0 51 msb lsb ff`, the panel's `qcom,mdss-dsi-bl-dcs-type-ss` byte
  order) through the DSI0 command FIFO at `0xae94000`; no IOVA/SMMU setup, no other DSI
  state changed. Reads `DSI_HW_VERSION`/`DSI_CTRL`/`DSI_STATUS`/`DSI_FIFO_STATUS` on first
  use, logs the first eight sends and defers/reuses the FIFO until `DSI_CMD_MODE_DMA_DONE`.
  `sweetbl_dcs=1` by default, `sweetbl_dcs=0` disables the DCS writes; ARM mode only
  (`sweetbl=3` is unchanged)
- 0137 touch: power-cycle both dedicated touch rails before the first reset (VDDIO
  `touch_vddio_vreg` on GPIO 84, AVDD PM8150L L1/ldoc1 at 1.8 V) so a TWRP ->
  fastboot warm boot starts from the same analog state as a cold boot. Also recover
  from an early `43 05 30/31` force-cal failure or water-mode enter within 5 s of
  sense-on by repeating the power cycle and sense-on (at most twice).
  `cepheustouchpwr=0` and `cepheustouchrecover=0` disable the two parts
- 0138 touch: the 0137 warm test still failed, so the rail-off is now diagnosable:
  `cepheustouchpwrms=N` (default 200) busy-waits with reset asserted, then releases reset
  at 2 mA and reads the 0xa6 sysinfo frame (`controller unpowered` proves a real power
  loss; `alive` means the rail did not drop). Power-up order restored to VDDIO then AVDD.
- 0139 touch: replay TWRP fts_521's remaining probe steps after the sysinfo read: read the
  lockdown record (`0xa6/00/00` header, `0xa4/06/70` request, echo poll, 28-byte read with
  sequence-counter check) and read the CRC status register (`0xfb` + `0x20000078`, mask
  `0x03`), then system-reset and scan 500 ms for config/Cx checksum-error events. No dummy
  byte (fts_521's I2C branch sets the `DUMMY_*` flags to 0). `cepheustouchprobe=0` skips both.
- 0140 touch: at init and after a recovery power cycle, send sense-on (`a0 00 01`),
  sense-off (`a0 00 00`), wait 50 ms (`WAIT_AFTER_SENSEOFF`) and sense-on again, matching
  TWRP's `fts_init_sensing` FOD branch; the first calibration is aborted before it
  completes. `cepheustouchsensecycle=0` keeps the single sense-on.
- 0141 touch: `SweetFramebuffer.cpp` increments `sweet_fb_display_on_count` in
  `kSweetFBRequestPowerChange` when the display turns on; the FTS thread polls it and,
  on a change, resets the controller, waits for ready and sends sense-on (`a0 00 01`, no
  rail cycle), matching TWRP's `fts_drm_state_chg_callback` after `DSI_CMD_SET_ON`.
  `cepheustouchdisplay=0` disables it.
- 0142 touch: `fts_sense_cycle()` runs the first scan for `cepheustouchsensems` ms
  (default 350), senses off, waits 50 ms, then resets the controller, waits for ready and
  senses on, matching the point where TWRP cuts its first scan and system-resets FTS
  before the second calibration. `cepheustouchcyclereset=0` skips the reset (control);
  the sense-on line reports `ms=N cr=1`.
- 0143 touch: replay the live DTB's 34-command EA8076 SET_ON sequence through the DSI0
  command FIFO at display-on (and at FTS start when the display is already up), before
  the 0141 reset/sense-on. This is the panel re-init the warm path lacks: the shim cannot
  replay it because the DSI link is off at shim entry, while XNU's FIFO is live. Skips
  the sequence's `51 00 00`, waits 200 ms after display-on so CoreBrightness's first
  `0x51` is not overlapped, and 50 ms after `0x29` like TWRP. `cepheustouchpanel=0`
  disables the replay; `cepheustouchpanelhs=1` sends it in HS instead of LP.
- 0144 touch: the boot rail cycle also sends TWRP's `DSI_CMD_SET_OFF` (`28 00`, then
  `10 00` with the DTB's 120 ms sleep), drops panel VCI (east TLMM GPIO 21) and reset
  (south TLMM GPIO 6) with the DTB's pre-off sleep, and re-applies the rail order
  VDDIO -> AVDD -> 20 ms -> VCI -> 10 ms -> reset -> 10 ms, so the DDIC gets a real
  POR. The SET_ON replay then runs at boot, first display-on and recovery, sets
  `panel_ready`, and is skipped on power-key wakes; `SweetFramebuffer.cpp` exports
  `sweet_bl_reassert()` to resend the last DCS `0x51` level and clear the stale
  FIFO-pending flag after the replay. `cepheustouchpanelpor=0` keeps VCI/reset powered.
- 0145 touch: `cepheustouchvddio=0` leaves north TLMM GPIO 84 (shared VDDIO) untouched
  and cycles only the touch AVDD (PM8150L L1) plus reset. The earlier "ghost follows
  VDDIO" reading was wrong: `touch-0145-noreplay` used `vddio=0`, so GPIO 84 stayed low
  from boot and the chip was never powered (no ghost, but zero touches). With `vddio=1`
  the warm ghost/`43 05 30` returns with or without the rail cycle (0146 runs).
- 0146 touch: `cepheustouchvideo=1` (default 0) stops the DSI video engine around the
  SET_ON replay (`DSI_CTRL` 0xae94004 saved, `ctrl & ~7u`, 20 ms, replay, 50 ms, restore,
  20 ms, then the brightness reassert). Warm test showed `ctrl & ~7u` also disables the
  command DMA: all 33 replay commands fail and the engine never resumes (frozen logo, 0
  fps), so the option is diagnostic only. With `cepheustouchpanel=0` (no replay) the
  display, brightness and wake survive a full FTS rail cycle, but the FTS still fails its
  auto-calibration ~3 s after sense-on and reports `43 05 30`. A minimal init (single
  reset, sysinfo, one `a0 00 01`, every optional step off) reproduces the same ghost, so
  the warm failure is in the chip's first calibration, not in the probe or rail cycle.
- 2026-11-17 hardware re-check (TWRP source + live DT): panel supplies are `vddio`
  (PM8150 L14) and `vcie` (`disp_vci_vreg`, east TLMM GPIO 21); the DT's `vci-supply`
  (PM8150L L13) is not used by the ea8076 panel entries. `touch_vddio_vreg` (north
  GPIO 84) is the FTS VDDIO load switch. TWRP power-on is vddio -> 10 ms -> vcie ->
  reset low 1 ms/high 10 ms; power-off is the exact reverse. PM8150L L1 SPMI readback
  proves the RPMh vote enables AVDD (`46=0 41=7 45=2` -> `46=80 41=7 45=2`).
- 2026-11-17 TWRP FTS probe/blank sequence (source + dmesg): probe reset, sense-on,
  sense-off, 50 ms `WAIT_AFTER_SENSEOFF`, sense-on; DRM blank senses off; panel SET_ON
  system-resets and senses on again. Only `43 05 01`, never `43 05 30`. TWRP's AFE
  readback (CFG/CX/PANEL `03/03/03`, config `0037`, fw `0060`) matches the shim exactly,
  so config/firmware mismatch is ruled out.
- 2026-11-17 shim panel-POR controls (all warm, logs under `logs/runs/`): a true
  L14+VCIE POR with full 34-command SET_ON before a quiet drain still ghosts
  (`fts-panelpor`); continuous polling is stochastic, the clean `fts-panelpor-poll` run
  did not repeat (`fts-panelpor-poll2` ghosted twice); 25 s panel-on age + fast polling
  ghosts (`fts-age25`); 6 ms per logged event ghosts (`fts-evdelay6`); and a **second
  full POR immediately before FTS power-up** still ghosts (`fts-age25-repor`). Every POR
  reports 34 cmds/0 errors/pos 458/458, backlight `0x7ff`, TE 6 edges. So a panel POR
  does not clear the warm ghost, panel freshness at sense-on is not the differentiator,
  and the failure is stochastic.
- 2026-11-17 shim flags: `SHIM_FTS_PREDELAY_MS` (panel-on age), `SHIM_FTS_EVDELAY_MS`
  (per-event delay), `SHIM_FTS_REPOR` (second POR after the age delay),
  `SHIM_FTS_SOFT_RECOVER` (after the first `43 05 30`, wait 600 ms, sense-off/50 ms/
  sense-on), `SHIM_FTS_BLDIM_MS` + `SHIM_FTS_BLLEVEL` (DCS `0x51` level around the scan),
  `SHIM_FTS_PREPROBE` (I2C address probe before the rails; expect a NACK if ABL really
  left the chip unpowered). `ft_power_off()` now logs PM8150L L1 after the off vote.
- 2026-11-17 DSI-off and APID map: `SHIM_FTS_DSIOFF` runs `dsi_phy_hw_v4_0_disable()` after
  the panel POR and leaves the PHY off during the scan; the ghost is unchanged
  (`fts-dsioff`, `3db96611...`), so DSI lane activity is not the trigger.
  `spmi_dump_map()` prints every mapped APID with owner EE; warm has 345 entries
  (owners 0:99, 1:14, 2:12, 4:220) and PM8150B SID 3 exposes only APIDs 304-308, so SID 3
  LDO reads say `no apid` even though the charger blocks exist. `log_ldo_bank()` dumps the
  full SID 3/5 LDO bank at entry; `ft_l1_log()` now prints the full PM8150L L1 register
  set at entry/powered/off. A warm reset with the cable unplugged (no VBUS at SBL1) still
  ghosts (`fts-pmic2-warm-novbus`, 3965/4122 ms), so USB/charger detection is not it.
- 2026-11-17 soft re-arm works: with `SHIM_FTS_SOFT_RECOVER` the chip re-armed after the
  force-cal (`43 05 30` -> water mode -> sense off/on -> `43 05 01`) and stayed sensing
  for 7.6 s with no second burst (`fts-softrec`, `fts-softrec12`). A panel/rail cycle is
  not needed. `FT_POLL_MS` is now overridable at compile time for longer windows.
- 2026-11-18 shim warm-order flags: `SHIM_FTS_RESET2=N` (a second hardware reset straight
  after the `0xa6` sysinfo read, XNU 0125's known-good order; `fts-reset2` still ghosts),
  `SHIM_FTS_BLANKCMD` (TWRP's DRM-blank commands `A2 03 20 00 00 01`, `A0 01` low-power
  scan mode, `C0 02 00 00` before the final reset, then `SHIM_FTS_BLANKCMD_MS` = 250),
  `SHIM_FTS_RETRY_MS` (second full power-cycle bring-up + quiet scan in the same boot),
  `SHIM_FTS_DUMMYSCAN_MS/_OFF_MS` (one throwaway `a0 00 01` for N ms, then rails off for
  `_OFF_MS` = 300 and a fresh power-up before the real init). N>=2000 removes the ghost
  (2000/2500/3000 quiet; 1500 leaves one `43 05 30`; 500 ghosts), but the chip then
  **reports no real touch at all** (`fts-dummy3-touch`, `fts-latetouch`, `fts-latetouch2`:
  a 60 s human swipe gives 0 frames and 1 IRQ). Same image on a cold boot reports touch
  fine, so this is a silent warm chip, not a fix. `SHIM_FTS_LATE_TOUCH_MS=N` is the
  visible post-display touch window used for those tests. `tools/cepheus-shim-run.sh NAME
  IMAGE` runs the whole warm loop and prints the event summary. `fts-quiet-dwell90` keeps
  the rails off for 90 s before power-up and still ghosts, so warm residue on the touch
  rails is not a time-decay effect.
- 0147 touch: re-arm the scan instead of power-cycling when the controller reports
  `43 05 30/31` or water-mode enter within 10 s of sense-on (at most 4 times), waiting
  `cepheustouchrearmms` (default 600) first. `cepheustouchrearm=0` disables it; the 0137
  power-cycle recovery remains the fallback. Each re-arm is plain sense-off (`A0 00 00`)
  immediately followed by sense-on. Warm XNU test (`touch-0147-noreplay`):
  the re-arm returns the chip to `43 05 01` and suppresses the second force cal, but the
  AFE reports no contacts at all, so `43 05 01` is a normal post-sense-on status, not
  proof that the chip is scanning for fingers.
- 0148 wifi: give the status bar a real signal level. The Apple80211 link event now
  fills `snr`/`noise` from the joined BSS RSSI (`rssi + 95` and a `-95` dBm noise floor,
  the same assumption as `phone/wifi/radio.c`), and `GET NOISE` (type 17) answers with
  the same 52-byte `apple80211_noise_data` layout as `GET RSSI` instead of
  `EOPNOTSUPP`. `wifid` asks for both on link-up; with `noise=0` its SNR was negative
  and SpringBoard drew one arc. `sta_state()` also refreshes the joined BSS RSSI from
  `cepheus_wlan_link_bss()` now, so `GET RSSI` and later link events report the signal
  as heard rather than the join-time copy. Patch written; not yet built or tested.
- 0149 battery: cepheus PM8150B FG-gen4 backend. `SweetBattery` probes SPMI USID 2
  (FG subtypes 0x10/0x11) and, when found, publishes the fuel gauge's own monotonic
  SOC (0x4009/copy 0x400a, 0/255 scaled to 0/100), VBATT (0x41a0, LE, x122070/1000 uV)
  and IBATT (0x41a2, LE signed, x488281/1000 uA, sign flipped for IOPMPowerSource),
  plus SMB5 charger state (0x1006), power path (0x110b), USB plugin (0x1310) and the
  error/JEITA gates (0x1007/0x100d). All reads stay on the existing observer; the SPMI
  filter now accepts USID 2 peripherals 0x10-0x13 and 0x40/0x41. Read-only, no PMIC
  writes; `cepheusbattery=0` disables it and keeps the static fallback. `sweetbattery=1`
  still selects the PM6150 path on sweet. The cepheus design capacity is 3300 mAh
  (`batterydata-F1-*-3300mah`), not sweet's 5020. Temperature is read from `BATT_INFO`
  0x4150/0x4151 and decoded as either the gen3 0.25 K/LSB or the gen4 0.25 C/LSB
  encoding, whichever lands in -20..80 C; otherwise 25.0 C stays marked estimated.
  Raw values are published as `SweetBatteryRaw{MSOC,VBATT,IBATT,Temp}`,
  `SweetBatterySocReady` and `SweetBatteryChargerState`. Patch written; not yet
  built or tested.
- 0151 cpumask: SWEET's `ml_parse_cpu_topology` clamp no longer forces one CPU when
  only `cpumask=` is present (it still does with no boot arg, and `cpus=` and
  `cpumask=` cannot be combined). Makes `cpumask=0xF1` usable: boot A55 plus all four
  A76/prime, no `cpus=8`. Diagnostic only; patch written, not yet built or tested.
- 0152 sampler: every `sweetsample` `SMP` line gains `cpu`, `pset` and `ptype` from
  `thread->last_processor` and its processor set, so a placement run can show where
  each sampled thread runs. `sweetsamplestart`, `sweetsampleperiod` and
  `sweetsamplecount` (default 90/120/40) tune the schedule for a short test.
  Patch written; not yet built or tested.
- 0153 AMP: `__ARM_AMP__=1` and `MAX_CPU_CLUSTERS=2` for SWEET, plus an early panic
  when the ADT has no E or no P cluster. Needs `tools/mkadt.py --amp` (cluster-type
  `'E'` on CPUs 0-3, `'P'` on 4-7). Moved into `xnu/patches/` after the cpumask run
  (2026-11-21); `work/boot/cepheus-amp.adt` is generated. Built and booted
  2026-11-21: 8/8 CPUs online (P CPUs 4-7 alive), but all 1,796 sampled
  placements were pset 0 (E); no thread used P. AMP's default recommendation
  sends backboardd to E, so this is a loss versus `cpumask=0xF1`. See
  HANDOFF.md for the force-P follow-up.
- 0154 AMP force P: `sweetampforcep=1` makes `recommended_pset_type()` return P for
  `TASK_APPTYPE_DAEMON_INTERACTIVE` and `TASK_APPTYPE_APP_DEFAULT` threads after the
  utility/background checks, so backboardd/SpringBoard can use the A76s while
  background/utility work stays on E. The boot arg defaults off; the 0154 series is
  otherwise identical to 0153. Patch written; not yet built or tested.
- 0155 battery: the PM8150B `pollCepheus()` and legacy `poll()` fallbacks no longer
  publish 100%/full when the gauge is missing or not ready; they publish a neutral
  50% estimated state, and a transient SPMI probe failure keeps the last sample
  instead of clearing `fHaveSample`. Built in the 2026-11-21 13:44 kernel
  (`work/boot/kernel-wifi-battery`, verified in the disassembly: `publish(50,
  3800, ...)` guarded by `fHaveSample`, no clear on `!hardware`).
- 0156 AMP force P standard: `sweetampforcep=1` also covers
  `TASK_APPTYPE_DAEMON_STANDARD` (2). `backboardd` has no `ProcessType` in its
  launchd plist, so launchd gives it the standard-daemon type, not
  `DAEMON_INTERACTIVE`; the 0154 check (types 1 and 5) therefore missed it.
  Patch written; not yet built or tested.
- 0157 sandbox extensions: implement the iOS 16 sandbox-extension ABI in
  `sweet_amfi.c`, recovered from the 16.7.16 `libsystem_sandbox.dylib` in the
  SystemCryptex dyld shared cache. Op 5 issue takes 56 bytes
  {class,type,resource,flags,token buffer,target pid,target version} and writes
  a NUL-terminated token into the caller's 0x800-byte buffer; op 6 consume
  takes 24 bytes {token,length incl NUL,handle out}; op 7 release is a no-op;
  op 0x43 container-expected takes two 64-bit out pointers and reports false.
  Op 4 (container path) still returns ENOENT. The token is `sweet-<pid>`, the
  handle is 1, and no sandbox is enforced. Written for Photos: tccd granted
  `kTCCServicePhotos`, then the stub's ENOENT on op 5 aborted the TCC flow
  (`PHPhotoLibrary` Code=45002). Built in the 2026-11-21 23:00 kernel; the
  sandbox-extension failure is gone (op 4 is still ENOENT).
- 0158 edge force P: `sweetampforcep=1` now forces
  `TASK_APPTYPE_DAEMON_INTERACTIVE` (1), `TASK_APPTYPE_DAEMON_STANDARD` (2) and
  `TASK_APPTYPE_APP_DEFAULT` (5) threads with `base_pri > BASEPRI_UTILITY` to
  the P cluster from `sched_edge_thread_preferred_cluster()`. The kernel runs
  the edge scheduler (`CONFIG_SCHED_EDGE`, `sched_string="edge"`), so the
  0154/0156 block in `recommended_pset_type()` never runs and `pcore_set` stays
  NULL. The patch finds the P pset by scanning `pset_array[]` for
  `PSET_AMP_P`, so it works without `sched_amp_pset_init()`. Utility and
  background priorities stay on E. Built in the 2026-11-21 23:00 kernel;
  verified: SpringBoard all `pset 1 ptype 2`, backboardd's `pri 20` utility
  thread still on E.
- 0159 sampler apptype/pri: `SMP` sampler lines now include `pri <base_pri>`
  and `app <trp_apptype>` so a boot can show whether backboardd/SpringBoard
  threads actually moved to `pset 1 ptype 2`. Built in the 2026-11-21 23:00
  kernel; the `pri`/`app` fields were observed in the 48 samples.
- 0160 audio: the five `hakios.*` drivers bring up the ADSP (PAS, SMP2P, GLINK,
  QRTR, APR), QUAT_MI2S + AFE/ASM/ADM, the CS35L41, the speaker guard and
  `/dev/hakios-audio`; ported from `not-exyy/ios-cepheus` (HakiOS). All MMIO is
  mapped with `ml_io_map_unmappable` (kernel_map) after the 2026-11-22
  `io_submap` panic. The microphone half (`hakios.slim.c`, `hakios.mic.c`,
  2026-11-23) brings up SLIMbus/NGD/WCD9340 and `/dev/hakios-mic`; it follows
  `ngd_allocbw()` (REQ_BW, DEF_ACT_CHAN, RECONFIG_NOW, each generic ACK waited
  for) and TX5 channel 133.
- 0161 touch: the FTS thread's 1.2 MB of TLMM tiles move to
  `ml_io_map_unmappable` (kernel_map); the north tile's 528 KB `kmem_alloc`
  failed in the 8 MB `io_submap` once the audio stack had mapped its registers
  (2026-11-22 panic at 28.5 s).
- 0162 charger: reads APSD status/result, ICL, ICL options/override, charging
  enable, `CHGR_CFG2`, FCC, FV, AICL status, TYPEC sink and USBIN suspend, and
  publishes them as `SweetBatteryRaw*`. `cepheuscharger=1|2|3|9` (default off)
  programs the EE0 SPMI write channel: 1.5 A, 3 A, 500 mA, or APSD-selected
  ICL; it also clears USBIN suspend and charger inhibit and sets
  `CHARGING_ENABLE_CMD`. `sweet_spmi_write()` refuses APIDs not owned by EE0.
- 0163 SLPI: `hakios.adsp.c` takes its PAS id, SMEM host, SMP2P items, crash
  reason, firmware prefix, AOP image name, APCS doorbell bits, rails and step
  count from a board entry. A third entry is the sensor core (`slpi=1`): PAS
  12, SMEM host 3, items 430/481/424, `/fw/slpi.mdt` + `/fw/slpi.b*`, APCS
  bits 24/26, `lcx.lvl`/`lmx.lvl`, memory `0x97b00000` + 20 MB, 10 steps at first
  (QRTR, no APR; 0166 adds the SSC QMI as step 11). Sensors-only runs skip the audio, mic, SLIMbus and battery
  bring-up/teardown. Built and staged; the stock firmware is extracted from the
  phone's modem partition (`tools/cepheus-audio-fw-extract.sh`).
- 0164 SLPI relocation: the stock image's lowest paddr is `0x97300000`, below
  the `0x97b00000` PAS base. The loader subtracts `lowest` from each segment and
  sizes the region by `highest - lowest`, as the stock loader does. A shifted
  header (paddr + `0x800000`) is not a workaround: MDT hash entry 0 is the
  SHA-384 of the stock ELF header + program headers, so the signed table rejects
  any header edit. Confirmed in `slpi4`: TrustZone returns 0, the DSP says "up"
  after 47 ms, GLINK links, and QRTR advertises 9 services including `0x190`
  (node 9 port 12).
- 0165 SLPI keep-proxy: the phone's dt for `qcom,ssc@5c00000` has both vdd_cx
  and vdd_mx proxy votes at the 384 level and `qcom,keep-proxy-regs-on`; the
  ADSP (`qcom,lpass`) has only vdd_cx and no keep. In `slpi4` the sensor
  process's timer client (`TMR_CLNT_1`) starved and the virtual dog bit 40 s
  after the DSP came up. The slpi board entry now keeps its
  `lcx.lvl`/`lmx.lvl` level-384 votes after the handover instead of giving them
  back. `slpi5` confirms the handover line says "ours is kept" but the DSP still
  gives up exactly 40.0 s after "up" with the same message, so the rails are not
  the cause.
- 0166 SLPI SSC QMI: step 11 of the sensor-core board opens a QRTR client to
  service `0x190` and sends libssc's Control request (QMI message `0x20`, Data
  TLV `0x01` = 16-bit length + `SscClientRequest`, Report Type TLV `0x10` =
  large). The first request is SUID discovery for `ambient_light` (UID
  `0xabab...` both halves, message 512). The firmware's `dog_virtual_user.c`
  has "USER-PD DOG detects stalled initialization"; the sensor process reads
  `/persist/sensors/registry/config` and `/vendor/etc/sensors/config`, which
  stock Android serves through `sscrpcd`/`hexagonrpcd` (libssc's warning is
  "registry sensor unavailable, is hexagonrpcd running?") and the DSP's
  `fastrpcglink-apps-dsp` channel; the files themselves are JSON (the pulled
  `registry` tree has 171 of them, e.g. `shtw2_0_platform.ambient_temperature`).
  Over QRTR the QMI header's length field counts only the TLVs (libqmi sends
  `qmi_message_get_data`: 7-byte service header + TLVs). The client test decides
  whether a connected AP client unblocks init or whether the registry/FastRPC
  path is required.
- 0166 tested (slpi6): the Control request to service `0x190` was answered in
  1 ms (result 0, error 0), but no `0x21`/`0x22` indication followed, and the DSP
  still gave up at 101.399 s -- 40.0 s after its "up" bit at 61.363 -- with the
  same `TMR_CLNT_1`/`dog_virtual_user.c` watchdog. A connected QMI client is
  therefore not what unblocks the sensor process; the registry read through
  FastRPC is the remaining path.
- 0167 SLPI FastRPC listener: the sensor core's `sensor_process` reads its
  registry through `apps_std`, an AP-side service reached by reverse FastRPC.
  `hakios.adsp.c` now starts a listener thread for the sensor board after GLINK
  is up: it waits for the DSP to open `fastrpcglink-apps-dsp`, attaches
  (handle 1, sc `0x10000`, one 4-byte process id), opens
  `adsp_default_listener` through `apps_remotectl` (`remotectl_open` on
  handle 0, sc `0x20200`), registers it (method 0), calls `init2` (handle 3,
  sc `0x03000000`), and loops `next2` (handle 3, sc `0x04020200`) with the
  previous call's result and output buffers. All arguments live in one
  physically contiguous 1 MB buffer; the Apps SMMU stream `0x5a1` is matched
  to a free context with our own 3-level tables at `0x180000000` (or the
  physical addresses if the stream is already bypass), and the buffers are
  cleaned/invalidated around each invoke (`dc cvac`/`dc ivac`, as the audio
  path does). Every reverse call is logged (handle, method, in/out counts,
  buffer hex) and answered `AEE_EUNSUPPORTED` for now; the log identifies the
  `apps_std` handle and the call sequence before the registry files are served.
- 0167 tested (slpi7): the DSP opened `fastrpcglink-apps-dsp` at 35.099 s, the
  SMMU translated stream `0x5a1`, and the attach (process 1), the
  `adsp_default_listener` open (handle `0xb06cc050`), the registration and
  `init2` all answered 0. The first `next2` failed at once with `0x80000433`
  (`AEE_EINVALIDTHREAD`), four times; the listener gave up at 35.114 s and the
  DSP watchdog still fired 40.0 s after its "up" bit (at 72.129 s), with the
  same `TMR_CLNT_1`/`dog_virtual_user.c` last words. The attach and listener
  calls were sent with `pid = 0` (a kernel invoke), but AOSP's listener calls
  `next2` through the userspace ioctl, so the DSP sees `msg.pid = fl->tgid`.
  A kernel invoke stays on the FTQ's thread 0, whose requeue path is what
  returns `AEE_EINVALIDTHREAD` for the blocking listener call. 0167 now sets
  `fastrpc.pid` to the attach's tgid after the attach, so register/init2/next2
  carry that process id (the attach itself stays `pid = 0`); it logs each
  `handle`/`sc` with its pid and tid and, if `next2` still returns
  `AEE_EINVALIDTHREAD`, retries once with `tid = 0` and then with the kernel's
  `pid = 0`, `tid = 0`, to tell the two routing rules apart.
- 0167 tested (slpi8): the cold run (kernel SHA-256
  `9e0542893e56d3a6bf019116a2f935200d2068e4a6214541f4ff0ad55f105695`) brought
  the DSP up at 69.000 s and `fastrpcglink-apps-dsp` at 72.003 s. The attach
  (handle 1, process 1) went out as `pid 0 tid 422`; the
  `adsp_default_listener` open (handle `0xb06cf370`), `init2` (handle 3, sc
  `0x3000000`) and `next2` (handle 3, sc `0x4020200`) all went out as
  `pid 1 tid 422`, and `next2` blocked. The first reverse call (74.009 s) was
  handle 0, method 0, sc `0x20200` (2 in, 2 out): `09 00 00 00 ff 00 00 00`
  plus `"apps_std\0"` (`remotectl_open("apps_std")`); the second (74.011 s)
  was handle `0xffffffff`, method 19, sc `0x13050100` (5 in, 1 out):
  `"ADSP_LIBRARY_PATH"`, `";"`, `"./lowi//lowi_lp.conf"`, `"r"` (the
  `apps_std_fopen_with_env` that followed the failed open). Both were answered
  `AEE_EUNSUPPORTED`; `next2` re-blocked at 74.012 s. The QMI SSC service
  `0x190` answered in 2 ms at 77.692 s, but the DSP still watchdogged at
  109.036 s (40 s after up) with `slave-kernel = 0x7` and the same
  `TMR_CLNT_1`/`dog_virtual_user.c` last words. The pid/tid routing is solved;
  the missing service is `apps_std`.
- 0167 apps_std file server: `hakios_files.h` embeds the phone's sensor files
  (the 171 files of `/persist/sensors/registry/registry`, the 43 files of
  `/vendor/etc/sensors/config`, `/persist/sensors/registry`'s
  `sns_reg_version`, `sns_reg_ctrl`, `file1` and `file2`, the six
  `/sys/devices/soc0` values the parser reads, `hals.conf`, `lowi.conf`, and a
  `lowi_lp.conf` alias; 228 entries, 150,180 bytes, a 930,464-byte generated
  header). The registry's `sns_reg_config` JSON and the vendor's version=5
  `sns_reg_config` share a basename; `fr_find` serves the vendor copy for
  `/vendor/etc/sensors/` paths and the registry copy otherwise; `lowi_lp.conf`,
  which the DSP asks for, is served the stock `lowi.conf`
  (`LOWI_USE_LOWI_LP = 0`). The reply path serves
  `remotectl_open("apps_std")` (handle `0x100`), `fopen`/`fopen_with_env`,
  `fread`, `fclose`, `fseek`, `stat`, `fileExists`, `opendir`, `readdir` and
  `closedir`, matching by basename; unknown names return `AEE_EFOPEN`; only
  the vendor config dir (43 files) and the registry dir (171, under either
  `/persist` or `/mnt/vendor`) are enumerable (`/persist/sensors/registry/config`
  is rejected so the parser falls back to the vendor dir); the DSP's
  `print_string` goes to the kernel log. Output blobs go to the previous-answer
  buffer at `FR_PREV` (0x70000 bytes), not the input buffer, and a nonzero
  answer sends `prev_len = 0` (as AOSP's listener does). A host-side test
  round-trips a registry file, the `lowi_lp.conf` alias, `stat`, `fseek`, both
  `sns_reg_config` paths, the version/control metadata, the `hw_platform`
  sysfs value, and all 171 registry and 43 config directory entries (including
  the `/mnt/vendor` registry path).
- 0168 SLPI diagnostics (logging only): after a give-up, dump the full
  256-byte crash-reason item 424 in hex and the items the DSP creates besides
  SMP2P/GLINK (`608`, `611`, `613`; `611` is the 4 KB one), at step 7 and at
  the give-up; log the last reverse call each listener answered (handle, `sc`,
  in/out sizes, result) and any nonzero invoke reply with its raw tail. The
  zero-argument answer semantics are unchanged.
- 0168 tested (slpi22, kernel `4a65ec95...`): the root pd 0 attached at
  239.775 s and the sensor pd 2 at 239.778 s; both listeners opened, registered
  and ran `init2` by 239.783 s. The root `next2` (ctx `0x90`) went out at
  239.784 s and the sensor PD read its ADUX1050/AK0991x registry files until
  240.010 s (`ak0991x_0.mag.config`, 233 bytes). At 240.011 s the root `next2`
  returned a call `handle 0, method 0, sc 0` with ctx `0xb06cf3f0` (the root
  listener handle) and `req 0`; the AP answered `AEE_EBADPARM` (`0xe`) and
  re-armed at once (ctx `0xa0`). The DSP gave up at 240.028 s, 4.227 s after
  kernel start. The 4 KB SMEM item 611 shows the DSP's own QuRT exception
  `EX:kernel:0x0:irq150:0xb9:PC=0xb0041c28`; its FP chain returns through
  `ERR_FATAL` at b04 `0x10792c` in `ftq_enqueue_on_group_thread_locked`, and
  the stack holds `fastrpc_thread_queue.c:98 !th->lmsg.pending` and the
  function name. The interrupt/thread-exit path is the termination path, not
  the initiating fault: a FastRPC listener message was enqueued while one was
  still pending. The 175-name blob at b04 `0x1300a8` is grouped by block, not
  in vector order; the b05 `{name, tag}` table at `0xdb74` maps
  `sensors_pdc_irq_out[N]` to vector `125+N`, so vector 150 is `[25]`, not
  `[51]`. Suspicion to test: `0xb06cf3f0` is also exactly what slot 2 held
  from the earlier root `remotectl_open` (`{handle=0xb06cf3f0, error=0}`), so
  the "call" may be the slot's stale bytes after a reply that carried no
  output buffer.
- 0169 SLPI next2 probe (diagnostic, on top of 0168): before each `next2`
  invoke it fills the 16-byte output slot with `0xa5` and cleans it to memory;
  after a retval-0 reply it logs the reply length, retval and raw output
  bytes, and whether the slot is untouched. `fr169=0` keeps 0168's behaviour
  (no poison). `fr169=1` stops the listener without answering or re-arming
  when the reply carried no call (or is the empty handle-0/sc-0 call);
  `fr169=2` answers the empty call 0 and re-arms; `fr169=3` answers it as
  before and delays the re-arm by 200 ms. Untouched replies re-arm without an
  answer in modes 2 and 3. The first run is `slpi23` with `fr169=1`.
- 2026-12-10 slpi23 (0169, kernel `a8e2b9a4…`, cold boot, `fr169=1`): the
  root `next2` (ctx `0x90`) returned retval 0 after 289 ms with the 16-byte
  output still `a5`, i.e. the DSP wrote nothing. **The slpi22 zero-arg call
  was the stale slot-2 `remotectl_open` reply (`{0xb06cf3f0, 0}`), not a
  call.** With `fr169=1` the root listener stopped without answering or
  re-arming and the DSP did not hit the `!th->lmsg.pending` assertion. pd 2
  carried on, then opened
  `/sys/class/backlight/panel0-backlight/max_brightness` (method 19, 5 in /
  1 out) and got `FR_EFOPEN` four times; after the fourth answer the next
  `next2` (ctx `0x652`, 89.523 s) was never completed — the sensor PD stopped
  polling but the DSP did not abort. TWRP's copy of that file is `2047\n`.
- 0170 (on top of 0168+0169): serves `max_brightness` = `2047\n` and
  `brightness` = `200\n` for `/sys/class/backlight/` from the apps_std file
  server (the TCS3701 reads both to pick its high/low brightness sampling
  algorithm; 200 is the DCS level for backboardd's boot 16.16
  `backlight-level` 6369). `kind 3` keeps them out of the registry/config
  directory listings. Patch SHA-256
  `7269921fe7aaf88b8043386c2fa3d0af39a1208866ca92c56f4f6013f1e8969e`.
- 2026-12-10 slpi24 (0170, kernel `7a0475bf…`, cold boot, `fr169=1`): the
  root `next2` was untouched and its listener stopped, as in slpi23; no item
  611/`irq150`. pd 2 opened `max_brightness`, read `2047\n` (5 bytes), got
  EOF, closed it, and parked in `next2` at 177.936 s (normal idle wait).
  Step 11's SSC query was answered by service `0x190` in 1 ms; report 34
  names `ambient_light`, and the board logged "THE SENSOR DSP IS UP AND
  LINKED" (node 9, 9 services) at 174.838 s. No abort through 229.271 s,
  ~59.6 s after attach. The phone was rebooted to fastboot by hand. Next:
  longer stability run; the TCS3701 `brightness` file is read only when a
  client starts ALS.
- 2026-12-10 slpi25 (same kernel, `fr169=1`, cold boot, 600 s planned): the
  xnu ring starts at 34.443 s (fastboot time before `fastboot boot`), so
  only within-run deltas are comparable. Root `next2` untouched at 38.928 s
  and listener stopped; pd 2 read `max_brightness` at 47.396 s and parked
  in idle `next2` (ctx `0x662`) at 47.401 s; SSC report 34 named
  `ambient_light`; board logged the DSP linked at 44.346 s. No `irq150`,
  `EX:kernel` or item-611 dump, and no adsp lines through the manual reboot
  at ~369 s (330 s after attach). A userspace `com.apple.VoiceM` crash at
  367.47 s is unrelated. The run script had been killed at its 120 s shell
  timeout, so the probe/TWRP pull was done by hand. Next: test `fr169=2`.
- 2026-12-10 slpi26 (`fr169=2`, warm boot from TWRP): the root `next2`
  returned `ctx 0 result 0xffffffff` and re-armed without answering at
  43.755 and 44.045 s; the listener stayed alive, no FTQ assertion. The
  `irq150` text at step 10 is the old crash's SMEM item 424 last words.
  The sensor core linked late (54.457 s, 14.5 s after the kernel began on
  it), so step 11's query at 49.456 s timed out; no `ambient_light` report.
  The phone was rebooted by hand at ~90 s. `fr169=2` is the candidate
  permanent policy; query SSC after the link or retry in the ALS run.
- 2026-12-10 slpi26 correction: the same log has
  `adsp: link: THE AUDIO DSP SAYS IT HAS GIVEN UP ("slave-kernel" = 0x7)`
  at 44.062 s, 17 ms after the second `fr169=2` re-arm. `0x7` has
  `DSP_FATAL` (bit 0), so the re-arm did not keep the DSP alive: it passed
  `prev_result` = `0xffffffff` (the listener's initial -1) back to the DSP
  and the DSP aborted (no new item-611 dump). `fr169=1` stays the policy
  (slpi24/25): stop the root listener on an untouched reply; the sensor
  PD's own listener keeps serving files and the SSC service stays up.
- 0171 (on top of 0170): step 11 polls instead of one shot. It sends
  libssc's readiness SUID request for `registry` (512, placeholder UID
  `0xabababababababab`) once a second for up to 15 s, then asks for
  `ambient_light` once a second for up to 30 s; the first non-empty
  `SscSuidResponse` (msg 768, data type + `SscUid`) gives the sensor's UID.
  It then requests the attributes (1), decodes `SscAttrResponse` (128:
  name 0, available 3, sample rate 6, stream type 16). Each attribute is an
  `SscAttr` entry (field 1 of the response) with id 1 and values 2, the
  values an `SscAttrArrayValue` (repeated `SscAttrValue` in field 1), and a
  value carries string 2, float 3, fixed64 4 (a varint 4 is accepted too)
  or bool 5. The first positive sample rate is kept. It enables with 514 (on change) or 513 (continuous,
  that rate or 5 Hz). `SscLightResponse` reports (1025: repeated float
  intensity, accuracy) are logged in milli-lux. The outer
  `SscClientResponse`/`SscClientResponseBody` (uid 1, msg_id 1, timestamp
  2, msg 3) is parsed too. Host-tested against synthetic libssc-layout
  messages (`registry`/`ambient_light` SUID, attributes, measurement,
  enable). Patch SHA-256
  `e516e1e1866a9d27b7355f5751af3053fb4b0fa56766153556226d514a977132`.
- 2026-12-10 slpi27 (0171, cold boot): the registry poll answered on the
  fifth try at 123.121, the `ambient_light` UID at 123.124, attributes
  `tcs3701`, stream 1, rate 0.000 Hz, available 1 at 123.126, 514 enable
  QMI result 0 at 123.128. The sensor PD then read
  `/sys/class/backlight/panel0-backlight/brightness` (4 bytes `200\n`); no
  768 indication, step 11 done at 126.127, DSP stayed linked. The user
  rebooted by hand (not a crash).
- 2026-12-10 slpi28 (same 0171 kernel, planned 600 s, manual reboot at
  ~128 s): registry UID 24.368, attributes and 514 enable 24.372-24.374,
  `no enable answer after 3 s` 27.374, step 11 done, no crash. The sensor
  PD read `brightness` 17 ms after the enable (24.390, 4 bytes). The user
  covered/uncovered the top sensor several times; zero ALS measurements
  and no other `QMI type` indication arrived. libssc (Codeberg) confirms
  the on-change open sends 514 with a NULL body and completes on a 768
  config response *or* a 1025 measurement; the light handler accepts only
  1025 with intensity >= 0. `sensorbox-ssc` confirms 512/768/1/128/513/
  514/10/1025 and attributes DRI 13, stream type 16, physical sensor 21.
  Firmware strings (slpi.b14) show the TCS3701 driver's
  `polling_timer_is_active`, `reporting_timer_is_active`,
  `backlight_is_on`, `enter first_als!`, `report latest_lux!`,
  `reset latest_lux!`, `reporting timer start send config event to
  resamper!`, `register interrupt`, per-client `ALS`/`ALS_STRM`/`PROX`
  counters and backlight/HBM/DC transition levels.
- 0172 (on top of 0171): step 11 discovers and enables the `proximity`
  stream first (`tcs3701.prox.config` has `is_dri=1, hw_id=1`;
  `tcs3701.als.config` has `is_dri=0`), decodes DRI attribute 13, reports
  proximity 769 (`near`/`distance`/`accuracy`), and logs each SSC report
  under `cepheussensorsdebug=1`. `cepheusalsrearm=<ms>` re-arms the ALS
  every interval (15 rounds) with 10 (disable report) then 514 (enable on
  change), the TCS3530 non-DRI workaround. The enable-response matcher
  checks the proximity UID before the discovery scratch UID, so the prox
  768 is not credited to the ALS. Host test (including that regression)
  and kernel `-fsyntax-only` pass. Patch SHA-256
  `0b3676a9dd5429acda11220c25e1f261012d4740f433a0d7704487454128b77e`.
- 2026-12-10 slpi29 (0172, cold boot): the test never reached step 11.
  SSC at 60.001 s; registry polls answered empty through 75.009 s. The
  registry's FastRPC file calls were served on pd 0 (pid 1) at
  56.295-56.305 s and then stopped; at 91.322 s the DSP wrote
  `slave-kernel = 0x7` and item 424's
  `err_qdi.c:964:E:sensor_process:0x1:TMR_CLNT_1:0x83:dog_virtualuser.c:240:USERPD DOG detects stalled initialization, triage with IMAGE OWNER`.
  No `fr169=1` stop fired; step 11 gave up at 115.032 s; user rebooted by
  hand. This is an intermittent sensor-PD init stall, below our code.
- 2026-12-10 slpi29b (same 0172 kernel, warm boot from TWRP): registry UID
  24.408, no `proximity` type in the 10 s discovery, ALS UID 34.415,
  attributes `tcs3701, stream 1, rate 0.000 Hz, available 1, DRI 1`, 514
  no answer 37.418, 15 re-arms 39.418-67.432, 0 parsed reports. Then 331
  QMI 0x22 reports 101.332-175.982 while the user covered/uncovered the
  top edge: 315 of 54 bytes, 10 of 49, 4 of 48, one each of 68/73/387.
  The 54-byte shape is 20-byte UID + `12 20` + 5-byte msg_id 1025 +
  9-byte timestamp + `1a 10` + a 16-byte light message `0a 0c` + three
  packed floats + `10` accuracy, so the ALS is reporting; the parser only
  accepted wire-5 floats and hit the silent `n == 0` path. User rebooted
  by hand at ~181 s (no crash).
- 0173 (on top of 0172): the light parser also accepts field 1 as packed
  floats (wire 2) and takes the first intensity as lux; under
  `cepheussensorsdebug=1` each response body's msg_id, UID, length and
  bytes are logged, and a 769 body with no prox UID is parsed as proximity
  under debug. Host test includes a 54-byte packed fixture
  (1.0/2.0/3.0 -> 1000 m-lux, 3 intensities) and passes; kernel
  `-fsyntax-only` exits 0. Patch SHA-256
  `bbc3770410798a464e65399dbb173e70549124c6f7d2102922f15e637c05480d`.
- 2026-12-10 slpi30 (0173, cold boot into fastboot): step 11 started at
  79.966 s. `proximity` never appeared -- the registry answered with the
  placeholder UID for the whole 10 s discovery -- so the ALS alone was
  enabled at 93.983 s right after its UID/attributes (93.980:
  `tcs3701, stream 1, rate 0.000 Hz, available 1, DRI 1`). The first 1025
  report arrived 177 ms later (94.160: 125.100 lux, accuracy 3, 3
  intensities), and 285 reports followed through 168.667 s, tracking the
  user's cover/uncover over 8.8-1543.9 lux. All 285 decoded bodies were
  16 bytes as predicted (`0a 0c` + three packed floats + `10 03`). The 15
  re-arms (98.985-126.998 s) were harmless. The user rebooted to fastboot
  by hand at ~169 s; no crash, no watchdog, no fastboot "rescue" data.
  Kernel SHA-256
  `8cad90564596fb59da7621c1f3e8c8e281f273d8222bae3250ffbfb7dbb3baed`
  (built by the `xnu` workflow). The ALS is now proven end to end; iOS
  still has no consumers for it, so userspace exposure is the next sensor
  task, then accelerometer/rotation.
- 0174 (on top of 0173): the ALS and the accelerometer get dedicated UIDs
  (`ssc_als_*`/`ssc_accel_*`) because discovering a second sensor reuses
  the scratch `ssc_suid_*` that the ALS dispatch had relied on. Step 11
  discovers `"accelerometer"` under `cepheusaccel=1`, requests its
  attributes, and enables it: continuous (513) with
  `SscEnableConfigRequest.sample_rate` from attribute 6, capped to 50 Hz
  (50 Hz fallback), or on-change (514) if its stream type says so. The
  1025 `SscAccelerometerResponse` (field 1 packed or unpacked X/Y/Z
  floats, field 2 accuracy) is decoded and printed in milli-m/s2. The
  host test covers discovery, attributes (`lsm6ds3c`, 50 Hz, stream 0,
  available 1, DRI 1) and two packed measurements; the file passes kernel
  `-fsyntax-only`. Patch SHA-256
  `666e88f404456abb011a4b5d8c7c7e81bae7868b258f702d3a13b0cbfafdd2d1`.
  Next: the `xnu` workflow, then slpi31 with `cepheusalsprox=0
  cepheusalsrearm=0 cepheusaccel=1 cepheussensorsdebug=1`, tilting the
  phone after the accelerometer is enabled.
- 2026-12-11 slpi31 (0174, cold boot): the ALS came up faster than slpi30
  (registry 55.286 s, enable 55.290, first report 55.516 = 24.700 lux).
  The accelerometer SUID request was answered with a bare echo,
  `0a 0d "accelerometer"` (15-byte body, no UID submessage), on all 10
  tries, so step 11 gave up at 68.297 (ALS 2 reports, prox 0, accel 0).
  libssc shows the SSC data type is `"accel"`, not the Android sensor
  name. The run was ended with `tools/cepheus-cmd.py reboot` after the
  failure; back in fastboot after 74 s, no crash.
- 0175 (on top of 0174): sends `"accel"` in the SUID request and as the
  wait type. The host test's SUID fixture is now `accel` and still passes
  (discovery, attributes, two packed measurements); `-fsyntax-only`
  exits 0. Patch SHA-256
  `210d04dee7853cb1ed90c66578a616678b3d869aa52aabab62f8ddbcec28243c`.
  Next: slpi32 with `cepheusalsprox=0 cepheusalsrearm=0 cepheusaccel=1
  cepheussensorsdebug=1`, tilting the phone after the enable.
- 2026-12-11 slpi32 (0175, kernel SHA-256
  `fbd32433cea4c21484efa758937e150ef37eaf4e0212ece929d64bff4d8d1676`,
  cold boot): the ALS first reported at 35.944 s (47.600 lux); the
  accelerometer attributes arrived at 38.738 (`lsm6ds3c`, stream 0, rate
  26.000 Hz, available 1, DRI 1), and the continuous enable was answered
  at 38.745. The stream sent 2319 reports by 128.0 s (26 Hz); the user
  tilted the phone through flat/portrait/landscape/face-down and x/y/z
  followed the gravity vector (x -21.756..20.365, y -4.070..11.376, z
  -17.631..27.211 mm/s2), settling back to z~9800. The ALS sent 138
  reports in parallel. The run was ended with `tools/cepheus-cmd.py
  reboot`; back in fastboot, no crash.
- 0176 (on top of 0175): publishes the proven SSC sensors to userspace as
  two `IOHIDEventService`s. `SweetHIDAmbientLight` (primary `0xff00/0x4`, the
  pair CoreBrightness's `-[BLControl startHIDSystemClient]` matches) sends
  `ambientLightSensorEvent` with the level in lux; `SweetHIDAccelerometer`
  (`0xff00/0x3`, backboardd's `BKOrientationManager` pair) sends
  `accelerometerEvent` in IOFixed g, converting the SSC's Android-style
  mm/s2 with `/9806.65` and, by default, negating all three axes
  (`cepheusaccelmap=0x654`; `0x210` is the raw mapping, one nibble per
  output axis: low 2 bits pick the input axis, bit 2 negates). The parsers
  call `sweet_hid_ambient_light()`/`sweet_hid_accelerometer()`, and the
  accelerometer's console line is throttled to once a second unless
  `cepheussensorsdebug=1`. Both personalities are in
  `KernelConfigTables.cpp`. The host test prints `ALL TESTS PASSED`;
  `SweetHID.cpp` and `KernelConfigTables.cpp` pass the SWEET
  `clang++ -fsyntax-only` flags, and `hakios.adsp.c` compiles. Patch
  SHA-256 `a1b065c92bb1ecaa05be98a31ccb5ee041c86263360eeef8065c28b0367126e9`.
  Next: the `xnu` workflow, then slpi33 with `slpi=1 cepheuscharger=9
  sweetusb=2 cepheustouchpanelpor=0 cepheustouchpanel=0 sweetmtl=2
  battmgr=0 fr169=1 cepheusalsprox=0 cepheusalsrearm=0 cepheusaccel=1
  cepheussensorsdebug=1`, tilting and covering the phone to check rotation
  and auto-brightness.
- 0177 (on top of 0176): adds `SweetHIDOrientation`, primary
  `kHIDPage_Sensor/kHIDUsage_Snsr_Orientation_DeviceOrientation` = `0x20/0x8a`,
  the pair SpringBoard's CoreMotion `CMDeviceOrientationManager`
  (`CLIoHidInterface`) and locationd both wait for ("Service for device with
  usage pair {32, 138} is not ready"). The phone's AOP owns that collection;
  this service derives it in the kernel from the accelerometer's IOFixed g
  vector: face up `z<=-0.75`, face down `z>=0.75`, portrait `y<=-0.75`,
  portrait upside down `y>=0.75`, landscape left (home button right)
  `x>=0.75`, landscape right `x<=-0.75`, else ambiguous `0x64`. Six
  consecutive samples (~230 ms at 26 Hz) must agree, and an event is
  dispatched only on change, as the AOP does: `orientationEvent` with
  `kIOHIDOrientationTypeCMUsage` and the orientation usage in
  `kIOHIDEventFieldOrientationDeviceOrientationUsage`. `copyEvent` returns
  the cached usage, so a client that queries gets the current orientation.
  The `SweetHIDOrientation` personality is in `KernelConfigTables.cpp`.
  Patch SHA-256
  `5fc2cb26b5e3b2249a86c07ad0902f7168754c54eac94d7852425d6794abfb0d`.
  Ran as slpi36/37: the service matched and the classifier emitted the
  expected changes (`0x69`, `0x64`, `0x65`, `0x68`, ...), but CoreMotion
  rejected every event as stale (`Skipping stale orientation (N @ 0)`);
  0178 adds the missing sensor-time child. Local incremental builds of the
  CI buildtree compile `SweetHID.cpp` but cannot link (`ld: library
  'firehose_kernel' not found`; that archive is built by blacktop's
  `build.sh` with `xcodebuild`, absent here).
- 0178 (on top of 0177): appends the sensor-time child event that
  CoreLocation's `sensorTimeFromHidChildEvent()` and locationd's
  `CLOrientationNotifier` require: a `kIOHIDEventTypeVendorDefined` child
  with usage page `0xff15` (`kHIDPage_AppleVendorSensor`), usage 2
  (`kHIDUsage_AppleVendorSensor_TimeSyncTimestamp`), and 8 bytes of mach
  absolute time. Without it the helper returned 0, so every orientation
  sample was rejected as stale (`0 >= 0`); the parent event's timestamp was
  never the problem. Both `update()` and `copyEvent()` build the child from
  the same `mach_absolute_time()` used for the parent. Patch SHA-256
  `b16c12d04917be2e71401ee4d9514c0a7f57416eb366e5e67d36bddc7a3082d4`.
- 0179 (on top of 0178): slpi38 proved 0178 fixed the stale rejection; the UI
  rotates. A 300 s `oslog -l` capture during rotation has 28 `AOO update`
  samples, zero `Skipping stale orientation` and SpringBoard `Active
  interface orientation changing ...`. The landscape cases were crossed,
  though: the classifier mapped Apple gravity `x=+1` (home button left,
  clockwise) to landscape left and `x=-1` (home button right,
  counterclockwise) to landscape right, so a landscape image was 180 degrees
  from the device. 0179 swaps the two x cones: `fx<=-0.75` ->
  `kSweetOrientLandscapeLeft` (home button right), `fx>=0.75` ->
  `kSweetOrientLandscapeRight` (home button left). Patch SHA-256
  `947978aa98362e623074861305226aeab233d99ec28bb7cefc70bbce6ca025a1`.
- 2026-11-17 status decode: `43 05 01` = `EVT_TYPE_STATUS_FORCE_CAL` subtype `0x01`
  ("Mutual negative detect Force cal"), emitted right after every sense-on; TWRP reports
  the same and works. The old note about a distinct TWRP `43 05 02` was a misread: the
  last byte is `event[7]`, the FIFO counter. `43 05 30` remains "MS invalid Mutual
  Strength soft Force cal".
- 2026-11-17 panel emission is not the trigger: `fts-bldim60` (DCS `0x51 = 0` before the
  FTS rails and through sense-on + 15 s) still produced the same right/top-edge burst at
  3.26-3.47 s and no touch after brightness restore. `fts-quiet-paneloff30` (panel VCI +
  reset low for 30 s, scan with the panel off) also ghosts, so DDIC drive/emission is out.
- 2026-11-17 LineageOS check: `drivers/input/touchscreen/xiaomi/fts_521` is the same ST
  5.2.4 as TWRP (whitespace + Android plumbing only), but cepheus' vendor config selects
  `CONFIG_TOUCHSCREEN_ST_FTS_V521=y`, i.e. `drivers/input/touchscreen/st/fts.c` 4.2.14
  with DT `fts@49 compatible = "st,fts"`. Its probe path has no warm-boot-specific init.
  4.2.14 does define `USE_NOISE_PARAM` and has a chip-info/full-init (`0xA5`) path, but
  firmware 0060 implements none of the commands they need: `C8 01`, `C7 01`, `B8 FF FF`
  all time out (2 s, scan on/off) and `D0 8000` reads zeros (2026-11-18). Nothing to port.
  The old claim "5.2.4 has no noise-parameter write" was correct but incomplete.
- TWRP `/proc/fts/driver_test` (fts_proc.c): text mode is space-separated hex bytes.
  `01 A0 00 01` = raw write (sense on), `12` = system reset, `14` = `fts_chip_powercycle`,
  `15 00` = read sysinfo, `17 01` = enable the AP IRQ (`14` masks it and never restores it;
  TWRP's ESD path enables it after sense-on), `23 <type>` = get MS frame (0 raw, 1 filter,
  2 strength, 3 baseline; `GETMSFRAME` senses on, waits, senses *off*, flushes the FIFO and
  reads the frame, so send `01 A0 00 01` afterwards).
  `tools/cepheus-fts-driver-test.sh baseline|cycle OUTDIR` runs these from TWRP over adb
  and saves dmesg, frames and an 8 s `/dev/input/event4` capture. Result: the driver's own
  power cycle (20 ms), system reset and sense-on produced `43 05 01` with no `43 05 30`
  and real touch afterwards, and the frames read normally. `adb wait-for-device` hangs on
  TWRP's `recovery` transport; use `adb get-state`.
- 2026-11-17 shim flag: `SHIM_FTS_TWRPSEQ_PANEL` (with `SHIM_FTS_TWRPSEQ` and
  `SHIM_PANEL_INIT/SHIM_PANEL_CYCLE`) inserts TWRP's DRM blank/unblank between the
  twrpseq off2 and the controller reset: 250 ms, then `panel_reinit()` (VCI/L14 drop,
  SET_ON), then reset and sense-on. Every earlier shim test did the panel power change
  before the FTS bring-up instead. Result (`fts-midpanel`): still ghosts, 20 contacts at
  3.70 s, `43 05 30` at 4.07 s, water mode 4.18/4.44 s.
- 2026-11-17 pre-probe (`SHIM_FTS_PREPROBE`, `fts-preprobe`): before VDDIO/AVDD are
  enabled the I2C bus cannot even be raised (`recover=0 ack=-1 sda=0 scl=0`), and entry
  GPIO 84 is `io=0` with PM8150L L1 `46=0`; after `ft_power_off()` L1 reads `46=0` again,
  so the RPMh off vote lands. The chip is unpowered at a warm entry and the same run still
  ghosts (44 events, `43 05 30` at 4.90 s), so nothing is retained in the controller.

- 2026-11-18 PMIC GPIOs (new dump, `log_pmic_gpios()`): the blocks at SID 0/2/4
  `0xc000+0x100*(n-1)` are the last retained state never compared cold vs warm. The live
  DT's only always-on GPIO output is `vdd_boost_vreg` on PM8150B GPIO5 (`0xc400`,
  `regulator-always-on`, no consumer); `pm8150b_gpios 12` (`ext_5v_boost`) is disabled,
  the rest are inputs. `SHIM_FTS_GPIO5OFF` releases GPIO5 (mode `0x40=0`, enable `0x46`
  bit 7 cleared, i.e. digital input and master enable off) before the FTS rails;
  `fts-gpio5.img` (`2300496f...`) also dumps the GPIO blocks at entry. Cold run of
  `a856c75a...`: the entry diff vs warm is only four FTS-SMPS set points (`1:2f00`,
  `1:3000`, `5:1d00`, `5:1e00`; raw 0x40), all DVFS leftovers. GPIO register map:
  `0x04` type (0x10), `0x05` subtype, `0x10` RT input, `0x40` mode, `0x41` vin,
  `0x42` pull, `0x43` dig-in, `0x45` out ctl, `0x46` enable (bit 7 master).
- 2026-11-18 result: PM8150B GPIO5 entry `5=11 10=0 40=0 41=0 42=4 43=0 45=1 46=80`
  (mode already input, master enable set); clearing enable still ghosts 27 events with
  `43 05 31` + two `43 05 30` at 5213/5451 ms (`fts-gpio5-warm`). Not the trigger.
- 2026-11-18 panel-drain control: VCI off + DDIC reset low + RPMh L14 off for 30 s before
  FTS power-up still ghosts (events at 877-897 and 3755-4002 ms, two `43 05 30` at
  4272/4423 ms; `fts-drain-warm`). DDIC/POR residue is not the trigger.
- 2026-11-18 `SHIM_FTS_LATE_RESET_MS=N` resets while the chip is scanning (TWRP's
  fw-update `fts_system_reset` 1 s after sense-on); at N=1000 the warm chip emits only
  `43 05 01` + the sense-on echo and 2 IRQs in 60 s, i.e. silent exactly like the dummy
  scan (`fts-rescan-warm`, first session). A reset before the burst is not a fix.
- 2026-11-18 TWRP control re-read: the warm TWRP boot that produced
  `twrp-now-touch2` also has `43 05 30` at 5.108 s (after a 4.95/5.02 s press/release
  pair) and still reports real touch at 148-184 s. `43 05 30` therefore does not by itself
  mean the chip is dead; the shim's chip goes silent after it. The old "TWRP never emits
  `43 05 30`" note was a grep artifact (`30 00` in dmesg vs `43 05 30` in shim logs).
- 2026-11-18 TLMM tile map (from `work/fts/pinctrl-sm8150.c` `PINGROUP` entries; bases
  west 0x03100000, east 0x03500000, north 0x03900000, south 0x03d00000): touch pins
  55/56/122 south, 12/84 north, 21 east; fingerprint `goodix` reset 37 north, IRQ 120
  south, `fp-gpio-pwr` 125 west; IDT wireless-charger interrupt 90 / enable 104 north;
  NFC 41/42 north, 47 east, 113 west. A full 176-pad entry dump is the next warm-vs-cold
  comparison.
- 2026-11-18 TLMM pads **0-3 and 126-129 have no usable GPIO register**: reading pad 0 at
  `0x03d00000` stalls the shim (save at 7706 ms, phone resets ~10 s later, no exception).
  TWRP's `/sys/kernel/debug/gpio` on the same hardware lists only 4..125 and 130..174.
  The full dump skips those eight. TWRP's live pin snapshot: `logs/runs/twrp-pinctrl-warm/`
  (`gpio` has direction/drive/pull/level; `pinconf-pins` is empty because the downstream
  pinctrl driver does not implement pinconf_get; `pinmux-pins` names the owning devices).
- 2026-11-18 **TLMM warm vs cold: 0 of 167 pads differ** (`fts-tlmm5-warm` vs
  `fts-tlmm5-cold`, `tools/cepheus-tlmm-diff.py`). Touch 12/55/56/84/122, fingerprint
  37/120/125, IDT 90/104 and NFC 41/42/47/113 are all `cfg 1` / pull-down / input / `io 0`
  at both entries; only VCI GPIO 21 is driven high. Pad state is not retained warm.
- 2026-11-18 **the early scan is not a clean control**: the `fts-latetouch2` early window is
  **quiet** (no FIFO reads), so its `43 05 01` + `43 01 a0` and 1 IRQ mean the chip was
  silent. The early **polling** scan (`fts-early60`, `166095b2…`) produces the edge burst +
  `43 05 30` at ~4.3 s and then silence, before any display init. The failure is not specific
  to the post-display bring-up.
- 2026-11-18 **`43 05 30` is not fatal**: TWRP warm emits `01` at 1.28-1.87 s, `21` at 2.50 s
  and `30` at 5.11 s after real taps, then reports coherent touch for 1340 samples
  (148.5-184.0 s). The shim's failure is the silence after the force-cal, not the status.
- 2026-11-18 TWRP's full probe → DRM blank → unblank order replayed in the late window
  (`fts-twrpfull`, `8ef4cadc…`) still gives 0 touch events in 60 s; the blank-command order
  is not the difference. A 6 s quiet late calibration (`fts-calquiet`, `da6f9d61…`) also
  gives 0 touch events.
- 2026-11-18 TWRP's event handler reads the FIFO **only when the IRQ asserts**; the shim
  reads an empty FIFO every 5 ms. `SHIM_FTS_IRQDRIVEN=1` tests that difference.
- 2026-11-18 Nov 9 recheck: the saved `touch-on6` kernel (`logs/runs/touch-on6-recheck`)
  boots SpringBoard warm with zero touch despite swipes and display off/on, so `touch-on6`/
  `on7` were almost certainly cold-boot successes.
- 2026-11-18 (uncommitted when this was written) `SHIM_FTS_LATE_RESET_MS` in
  `shim/ftstest.c`; committed with these notes.

- ... (one line per patch, filled in as they are created)

## Step 1 resolved (2026-11-05)

Keys and touch TBD items from the initial port plan are now resolved:

**Keys** (patch 0083):
- Confirmed from live FDT: GPIO keys node with vol_up (GPIO 6, linux code 115) and ai_key (GPIO 97, linux code 689)
- Power/vol-down may still be on PMIC PON (not confirmed yet)
- Keys disabled by default via `sweetkeys=0` boot arg (added to sweet_keys_init)
- Needs a GPIO keys driver before enabling

**Touch** (patch 0083 + 0085):
- Confirmed from live FDT: ST FTS on I2C bus 0xc80000, I2C addr 0x49, IRQ 122, reset fts_rst
- Panel resolution 1080x2340 matches fts,x-max=1080, fts,y-max=2340
- Touch disabled by default via `cepheustouch=0` (patch 0085)
- Patch 0085 now bit-bangs SDA/SCL as GPIO (2026-11-09): SE17's FIFO is hardware-disabled,
  so the GENI driver was replaced; enable with `cepheustouch=1`. The command/event layer
  follows Xiaomi's `fts_521` driver, not mainline `stmfts`.

**Remaining TBD items:**
- GPIO register addresses for reading keys (need TLMM/GPIO controller layout)
- Xiaomi ABL boot image rules (compression, text_offset, AVB footer)
