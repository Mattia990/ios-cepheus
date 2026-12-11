# Handoff: iOS on Xiaomi Mi 9 (cepheus)

Last updated **2026-12-11** (newest work first under "Start here"). Read this first, then [NOTES.md](NOTES.md)
(hardware facts, test loop, bootloader rules).

## Start here (next session)

### Next work: device gaps after Maps (2026-12-03)

Maps is paused with the map visible on the scanout (details below). The remaining
user-visible gaps, in the order to attack them. Each item separates what was observed from
the cause candidate and the next experiment.

**1. Charging (fixed 2026-12-03; wall charger at 1.5 A).**
- **Status: fixed.** The cause and both verification runs are below; long runs should use the
  daily image now in `boot`.
- **Observation (before the fix).** `SweetBatteryChargerState=3`,
  `AppleRawExternalConnected=Yes`, but the pack falls (1056 -> 990 raw, 32% -> 30%) during
  a pan. `SweetBatteryRawIBATT=385`
  converts to about **-188 mA** (negative = out of the pack). The source is weaker than
  the load, so the phone is not charging even though the charger reports a CC state.
- **Latest baseline (2026-12-03).** 891/3300 (27%), charger state 3,
  `AppleRawExternalConnected=Yes`, `IsCharging=No`, raw VBATT 31158 (~3.804 V, matches
  TWRP's 3.79 V), raw IBATT 203 (~-99 mA), `SweetBatteryRawTemp=0` (invalid). The earlier
  3.1 V reading was not the cell voltage; the pack is near 3.8 V and only the net
  current is wrong.
- **Cause candidate.** The cepheus backend is read-only. `sweet_spmi.c` and
  `SweetBattery::pollCepheus` never program the SMB5: no input-current limit, no
  charging-enable, no fast-charge current. The PMIC keeps whatever the bootloader left
  (typically USB SDP 500 mA or less), so a wall charger is treated like a PC port. Patch
  0149's header says this explicitly: "No interrupt clear, peripheral enable, charger
  config, or PMIC writes."
- **Patch 0162 built and proved (2026-12-03).** Readback of APSD status/result, ICL,
  ICL options/override, charging enable, `CHGR_CFG2`, FCC, FV, AICL status, TYPEC sink
  and USBIN suspend, published as `SweetBatteryRaw*`. `cepheuscharger=1|2|3|9` (default
  off) programs ICL 1.5 A / 3 A / 500 mA / APSD-selected, clears USBIN suspend and
  charger inhibit, and sets `CHARGING_ENABLE_CMD`. The write path uses the EE0 SPMI
  channel and refuses APIDs not owned by EE0.
- **Cause confirmed.** On the Mac's USB-C port the read-only boot reported
  `RawICL=10`, `RawICLMax=10`, `RawAICLICL=10` (**500 mA**) while APSD said CDP
  (`RawAPSDResult=4`) and charging was enabled/not inhibited (`RawChgEnable=1`,
  `RawChgrCfg2=0x2c`, `RawUSBINSuspend=0`). Net pack current was negative
  (`RawIBATT=196`, about -96 mA). `cepheuscharger=1` programmed `ICL=30` (1.5 A);
  AICL settled at `RawAICLICL=29`, `RawIBATT=63946` (**+776 mA**), `IsCharging=Yes`,
  charger state 4 (taper). The bootloader's 500 mA limit was the only defect.
- **Wall charger verified (2026-12-03).** Cold boot with
  `work/boot/runs/smb5-wall-cold.img` flashed to `boot` (SHA-256
  `9e512183461157c167e5379b955f7559b7f3564c4df236358f38eb5c8f98c3c7`,
  `cepheuscharger=1`, 1800 s). The phone booted on battery; plugging the wall charger
  afterwards triggered the external-power transition: APSD detected **DCP**
  (`RawAPSDResult=8`), ICL went 10 -> **30** (1.5 A), AICL settled at 30, and
  `RawIBATT` went from 445 (about -217 mA) to 64485 (**+513 mA**); `IsCharging=Yes`,
  charger state 4, 4405 mV, 3135/3300. `cepheuscharger=1` forces 1.5 A even on an SDP
  port; use `cepheuscharger=9` (APSD-selected: DCP/CDP 1.5 A, FLOAT 1 A, SDP 500 mA)
  in a daily image. Test `=2` (3 A) only if the charger/cable support it.
- **Boot partition.** The daily image
  `work/boot/runs/smb5-daily.img` (SHA-256
  `7966ca950bd8a45db930be3474cc6f40ad1b7ce7fcd13dec9aab3421b62cd633`,
  `cepheuscharger=9`, 86400 s) is flashed in `boot`; the stock restore is
  `downloads/cepheus/boot.img`.
- **Also check.** The percentage is the FG MSOC, which may be calibrated for a different
  pack; compare with Android/TWRP at the same time. If the pack is genuinely worn, a
  known-good battery is the reference.

**2. Performance (userland-only, cheap).**
- **Observation.** UI baseline ~28 fps, `backboardd` 115% CPU, 3 submits per presented
  frame, commit-to-complete 10-11 ms, GPU 31-37% busy. A Maps pan adds thousands of
  draws (148,017 in the last run).
- **Cause candidate.** With `MAPBLIT` on (the default) **or** `COMPOSITOR=1`, the
  compositor's `logCompositorMapsDraw` runs for every draw and calls
  `surfaceLooksLikeMap` on every 1125x2436 bound texture. `surfaceMean` flushes the whole
  ~10.7 MiB allocation and samples it; within a pass the binding persists, so the flush
  repeats per draw. The restore adds two ~6 MB blits per triggering pass.
- **Change staged (2026-12-03, userland, not built).** `surfaceLooksLikeMap` now caches
  its answer per `IOSurfaceID` for one second, so the ~10.7 MiB dcache flush runs once
  per surface per second instead of per draw. The commit telemetry's `K` rows now carry
  `mr`, the number of map restores issued between consecutive commits, so the restore
  cost is measurable per frame. Next: build via the `userland` workflow, install
  `SweetMetal2`, and measure with `COMPOSITOR=1` and with `MAPBLIT=0` + `COMPOSITOR=0`
  to separate the diagnostic cost from the restore cost. Then decide whether to defer
  the restore to one per display target per commit (the current code restores after
  every map/full/clear pass). No kernel flash is needed.

**3. Auto-brightness and rotation (shared sensor prerequisite).**
- **Newest state (2026-12-11, 0179 in the tree).** slpi38 (0178) fixed the
  stale rejection: a 300 s `oslog -l -t 300 backboardd SpringBoard locationd`
  capture during rotation shows 28 `AOO update` samples, zero `Skipping stale
  orientation`/`Event has no children`, and SpringBoard's `Active interface
  orientation changing from ... to ...`; the UI rotates. The remaining defect
  is a 180-degree landscape inversion: the classifier mapped Apple gravity
  `x=+1` (home button left, clockwise rotation) to `landscapeLeft` and `x=-1`
  (home button right, counterclockwise) to `landscapeRight`. Because
  `UIDeviceOrientationLandscapeLeft` is home button **right** (`x=-1`) and
  landscape-right is home button **left** (`x=+1`), both landscape images
  were upside down. 0179 swaps the x cones (`fx<=-0.75` -> landscape left,
  `fx>=0.75` -> landscape right) and fixes the comment. Patch SHA-256
  `947978aa98362e623074861305226aeab233d99ec28bb7cefc70bbce6ca025a1`.
  Next: build via the `xnu` workflow, cold boot, rotate both ways; with the
  charging port on the right the UI must settle upright (interface
  landscapeRight/home-button-right), not upside down. Auto-brightness still
  needs the end-to-end cover/uncover test; `mgquery-ent` reports
  `AutoBrightnessAvailable=1` and `BrightnessLevelControlAvailable=1` but
  `AmbientLightSensorExists=0`.
- **0178 (2026-12-11).** slpi36/slpi37 proved 0177's
  service reaches CoreMotion: `hidwatch` lists `page=0x20 usage=0x8a
  product=SweetHIDOrientation`, backboardd opens it, and the kernel logs each
  classifier change (`0x69`, `0x64`, `0x65`, `0x68`, ...). backboardd's
  CoreMotion then logs the same sequence as CM values (`4, 2, 0, 5, 3, ...`)
  but rejects every one as `Skipping stale orientation (N @ 0)`. The time is
  not taken from the orientation event: CoreLocation's
  `sensorTimeFromHidChildEvent()` (called by locationd's
  `CLOrientationNotifier::onIohidEvent`) reads a **child** vendor-defined
  event whose usage page is `0xff15` (`kHIDPage_AppleVendorSensor`), usage 2
  (`kHIDUsage_AppleVendorSensor_TimeSyncTimestamp`), data 8 bytes of mach
  absolute time; `notifyAOO` drops the sample when that value is not newer
  than the last, and with no child it is 0, so `0 >= 0` rejects everything.
  0178 appends the child to both the live and cached orientation events.
  Patch SHA-256
  `b16c12d04917be2e71401ee4d9514c0a7f57416eb366e5e67d36bddc7a3082d4`.
  Next: build via the `xnu` workflow, cold boot, wake/unlock, keep Safari
  foregrounded and rotate. `oslog -l -t 60 backboardd SpringBoard` must stop
  logging `Skipping stale orientation`; SpringBoard must log the interface
  orientation change and the UI must rotate. Auto-brightness still needs the
  end-to-end cover/uncover test; `mgquery-ent` reports
  `AutoBrightnessAvailable=1` and `BrightnessLevelControlAvailable=1` but
  `AmbientLightSensorExists=0`.
- **0177 (2026-12-11, in the tree).** 0177 adds the third HID
  service rotation needs. slpi35's respring log proved the blocker:
  SpringBoard's CoreMotion `CLIoHidInterface` reports `Service for device with
  usage pair {32, 138} is not ready` (twice) and then `Could not set all
  properties... Giving up`; `{32, 138}` is `{0x20, 0x8a}`, Sensor page
  DeviceOrientation. The AOP binary (`work/kcache/aop.bin`, descriptor at
  `0x7b919`) defines that collection as report ID 2, a one-byte array field
  over AppleVendorMotion usages `0x64..0x6a`, plus a 64-bit timestamp;
  `IOHIDEventDriver` forwards the selected usage in
  `kIOHIDEventFieldOrientationDeviceOrientationUsage` on an orientation event.
  `SweetHIDOrientation` publishes `0x20/0x8a` and classifies the
  accelerometer's IOFixed g vector: face up `z<=-0.75`, face down `z>=0.75`,
  portrait `y<=-0.75`, portrait upside down `y>=0.75`, landscape left (home
  button right) `x>=0.75`, landscape right `x<=-0.75`, else ambiguous `0x64`.
  Six consecutive samples (~230 ms at 26 Hz) must agree; it dispatches an
  orientation event only on change and `copyEvent` returns the cached usage.
  The personality is in `KernelConfigTables.cpp`. The local incremental build
  of the CI buildtree compiles `SweetHID.cpp` (the `SweetHIDOrientation`
  symbols are in the object) but cannot link: `ld: library 'firehose_kernel'
  not found`; that archive is built by blacktop's `build.sh` with
  `xcodebuild`, which this machine does not have. The kernel therefore comes
  from the `xnu` workflow. Patch SHA-256
  `5fc2cb26b5e3b2249a86c07ad0902f7168754c54eac94d7852425d6794abfb0d`.
  Next: slpi36 with `slpi=1 cepheuscharger=9 sweetusb=2
  cepheustouchpanelpor=0 cepheustouchpanel=0 sweetmtl=2 battmgr=0 fr169=1
  cepheusalsprox=0 cepheusalsrearm=0 cepheusaccel=1 cepheussensorsdebug=1`:
  `hidwatch` must list a third service (`page=0x20 usage=0x8a`) and print
  ORIENT events when the phone is tilted, then a respring with `oslog -l -t 30
  SpringBoard` must show no `{32, 138}` not-ready message and the UI must
  rotate. Auto-brightness is still to verify end to end (cover/uncover the
  ALS and watch backlight/CoreBrightness); `mgquery-ent` reports
  `AutoBrightnessAvailable=1` and `BrightnessLevelControlAvailable=1` but
  `AmbientLightSensorExists=0`.
- **Newest state (2026-12-11, 0176 in the tree).** 0176 publishes both
  sensors to userspace as HID services in `SweetHID.cpp`:
  `SweetHIDAmbientLight` at vendor page `0xff00` usage `0x4` (the pair
  CoreBrightness's `-[BLControl startHIDSystemClient]` matches; the event's
  level is lux) and `SweetHIDAccelerometer` at `0xff00` usage `0x3` (the pair
  backboardd's `BKOrientationManager` matches; IOFixed g, with the default
  `cepheusaccelmap=0x654` negating every Android axis and
  `cepheusaccelmap=0x210` the raw mapping). The SSC parsers call
  `sweet_hid_ambient_light()`/`sweet_hid_accelerometer()`; the accelerometer's
  console line is throttled to once a second unless `cepheussensorsdebug=1`.
  Both personalities are in `KernelConfigTables.cpp`. The host test prints
  `ALL TESTS PASSED`; `SweetHID.cpp` and `KernelConfigTables.cpp` pass the
  SWEET `clang++ -fsyntax-only` flags, and `hakios.adsp.c` compiles. Not yet
  run: slpi33 with `slpi=1 cepheuscharger=9 sweetusb=2 cepheustouchpanelpor=0
  cepheustouchpanel=0 sweetmtl=2 battmgr=0 fr169=1 cepheusalsprox=0
  cepheusalsrearm=0 cepheusaccel=1 cepheussensorsdebug=1`, then tilt and
  cover the phone to check rotation and auto-brightness. Patch SHA-256
  `a1b065c92bb1ecaa05be98a31ccb5ee041c86263360eeef8065c28b0367126e9`.
- **Newest state (2026-12-10, 0173 in the tree).** 0170 holds with `fr169=1`.
  0171 got the registry, attributes and enable but no measurement. 0172's
  first run (slpi29) never reached step 11: the SLPI's root sensor process
  stalled during init, its FastRPC registry calls stopped at 56.3 s, and at
  91.322 s the DSP wrote `slave-kernel = 0x7` with `USERPD DOG detects
  stalled initialization` (no `fr169=1` stop involved). slpi29b, the same
  kernel, loaded the registry at 24.408 s, found no `proximity` type in the
  10 s discovery, enabled the ALS alone (`tcs3701`, stream 1, rate 0.000 Hz,
  available 1, DRI 1), ran all 15 re-arms, and then received 331 reports at
  101-176 s while the user covered the top edge -- but logged 0 ALS/0 prox.
  The 315 54-byte reports are a 20-byte UID + a 32-byte response with msg
  1025 and a 16-byte packed light message (`0a 0c` + three floats +
  accuracy), which the wire-5-only parser silently dropped. 0173 decodes
  packed intensities and dumps each body under `cepheussensorsdebug=1`.
  0173 was built (kernel SHA-256
  `8cad90564596fb59da7621c1f3e8c8e281f273d8222bae3250ffbfb7dbb3baed`)
  and run as slpi30 (cold boot): `proximity` was still absent from the
  registry after the 10 s discovery, so the ALS was enabled alone at
  93.983 s; the first 1025 report came 177 ms later (125.100 lux, accuracy
  3) and 285 reports followed through 168.667 s, tracking the user's
  cover/uncover over 8.8-1543.9 lux. Every body was the expected 16 bytes
  `0a 0c` + three packed floats + `10 03`; the 15 re-arms were harmless.
  The user rebooted to fastboot by hand at ~169 s (no crash). The ALS is
  now proven end to end in the kernel. 0174 was built (kernel SHA-256
  `e5074f54288f8725aae857a3dbeab8d1e9d8cdaf30af01ce9fb3ea1694eb0912`);
  slpi31 showed the registry echoes `"accelerometer"` with no UID, so 0175
  (kernel SHA-256
  `fbd32433cea4c21484efa758937e150ef37eaf4e0212ece929d64bff4d8d1676`)
  sends `"accel"` and was run as slpi32: the ALS streamed (first report
  35.944 s, 47.600 lux) and the accelerometer discovered as `lsm6ds3c`,
  continuous, 26.000 Hz, DRI 1, enabled at 38.745 s and sent 2319 reports
  at 26 Hz through 128.0 s while the user tilted it through flat,
  portrait, landscape and face-down: x/y/z followed the gravity vector
  (x -21.8..20.4, y -4.1..11.4, z -17.6..27.2 m/s2) and returned to
  z~9.8. Both sensors are now proven in the kernel. Next: publish the lux
  and axes to userspace (auto-brightness/auto-rotate) and revisit
  `proximity` (not blocking). `fr169=2` is not the policy: slpi26's
  re-arm fatal'd the DSP 17 ms later.
- **Observation.** The kernel publishes the fake `AppleARMBacklight` and drives the panel
  DCS `0x51`; the panel brightness path exists. There was **no** ambient-light or
  accelerometer driver in the tree, and the live DTB exposes no AP-side
  ALS/accelerometer nodes: the sensors hang off the SLPI, so the client lives in
  `hakios.adsp.c` (patches 0170-0174; see below).
- **Consequence (before 0176).** iOS had no lux input for auto-brightness: the
  SSC ALS delivered real measurements inside the kernel (slpi30), but nothing
  published them to userspace, and corebrightnessd/backboardd had no
  HID/IOKit events to consume. Auto-rotate was absent too (no accelerometer
  events). 0176 now publishes both; slpi33 checks whether
  CoreBrightness/backboardd consume them. The UI can still change brightness
  through CoreBrightness/manual slider.
- **Current state (2026-12-10, slpi22).** Patch 0167 takes the sensor PD through its
  registry reads: both FastRPC listener sessions attach, the file server answers the
  ADUX1050 and AK0991x config reads, and the DSP then dies in `irq150` — the handler
  for `sensors_pdc_irq_out[25]` (the b05 descriptor table at `0xdb74` maps `[N]` to
  vector `125+N`; the earlier `[51]` came from indexing the b04 name blob, which is
  grouped by block, not in vector order). A true power-off cold boot (slpi21)
  reproduced it at the same offset after kernel start (+4.397 s vs +4.388/+4.288 s),
  so it is not stale sensor state. The 4 KB SMEM item 611 (0168/slpi22) shows it is
  the DSP's own abort: a QuRT `EX:kernel:0x0:irq150` exception reached through
  `ERR_FATAL` and the assert `fastrpc_thread_queue.c:98 !th->lmsg.pending` in
  `ftq_enqueue_on_group_thread_locked`, i.e. a FastRPC listener message enqueued
  while one was still pending; the interrupt thread is the termination path, not the
  initiating fault. In slpi22 the give-up was 17 ms after the root `next2` returned
  the zero-arg `handle 0, method 0, sc 0` call (ctx `0xb06cf3f0`, the root listener
  handle); 0169 logs the raw `next2` reply and, under a `fr169=` switch, stops the
  listener or answers 0 instead of `FR_EBADPARM` to tell a real teardown open from a
  no-call completion. Details, the slpi18-slpi22 records and the PDC-25 source
  question are under this section.
- **SLPI bring-up (2026-12-03).** Patch 0163 parameterizes the working ADSP
  transport (`hakios.adsp.c`) per board and adds a `slpi` entry selected by `slpi=1`:
  PAS 12, SMEM host 3, SMP2P items 430/481, crash reason 424, `/fw/slpi.mdt` +
  `/fw/slpi.b*`, APCS bits 24/26, `lcx.lvl`/`lmx.lvl`, memory `0x97b00000` + 20 MB, and
  10 steps at first (QRTR, no APR; 0166 adds the SSC QMI as step 11). Sensors-only runs skip the audio, mic, SLIMbus and
  battery paths. The SSC protocol is QMI over QRTR, service `0x190`, with protobuf
  payloads; libssc is the reference for message IDs and schemas.
- **Firmware extracted and staged.** `tools/cepheus-audio-fw-extract.sh` pulls the
  read-only modem image in TWRP; cepheus ships `slpi_cp.mdt` + `slpi_cp.b00`..`b20`
  (there is no `slpi.mdt`). All 22 files are in `/fw` and SHA-256 verified. The stock
  ELF's lowest paddr is `0x97300000`, 8 MB below the PAS region base `0x97b00000`; the
  stock loader relocates segments by the image's own base.
- **Patch 0164 (relocation).** `hakios.adsp.c` now loads the stock image by subtracting
  the image's lowest paddr from each segment and sizing the PAS region by the span, so
  no firmware edit is needed. A shifted header (paddr + `0x800000`) cannot pass
  authentication: MDT hash entry 0 is the SHA-384 of the stock ELF header and program
  headers, so changing the paddr fields breaks the signed hash table. The `slpi3` run
  confirmed it: step 2 accepts the shifted image, but TrustZone rejects the header at
  step 4 (`SCM 0x42000201` returns `-3145797`).
- **Patch 0164 confirmed (slpi4, 2026-12-03).** With the stock `/fw/slpi.mdt` + b
  files, step 4 now returns 0; TrustZone takes the place (`0x1400000` at `0x97b00000`),
  the 20 segments are written, the DSP is out of reset and says "up" 47 ms later, GLINK
  links, and QRTR advertises 9 services, including service 400 (`0x190`) version 1,
  instance 0, at node 9 port 12.
- **SLPI watchdog (slpi4).** 40 s after the DSP came up (31 s after the link), the
  sensor core's SMP2P `slave-kernel` went to `0x7`, and crash reason 424 said
  `err_qdi.c:964:EF:sensor_process:0x1:TMR_CLNT_1:0x83:dog_virtual_user.c:240:USER-`:
  the sensor process's timer client starved and the root PD's virtual dog bit. The
  phone's dt gives `qcom,ssc@5c00000` both CX and MX proxy regulators at level 384 and
  `qcom,keep-proxy-regs-on`; the ADSP has only CX and no keep.
- **Patch 0165 (keep the SSC's proxy votes).** The board entry gains `keep_proxy`; for
  `slpi=1` the `lcx.lvl`/`lmx.lvl` request at level 384 is kept after the DSP asks for
  its own power, as the stock PIL driver does on this phone, instead of given back.
- **0165 tested (slpi5, 2026-12-03).** The handover line says "ours is kept", so the
  change took effect, but the DSP still gave up at 80.914 s -- exactly 40.0 s after its
  "up" bit at 40.878 -- with the identical `TMR_CLNT_1`/`dog_virtual_user.c` message.
  The proxy rails are therefore not the cause. The firmware's strings name the real
  path: `dog_virtual_user.c` has "USER-PD DOG detects stalled initialization, triage
  with IMAGE OWNER", and the sensor process's registry parser reads
  `/persist/sensors/registry/config` and `/vendor/etc/sensors/config`; on Android the
  AP-side `sscrpcd` is what answers those reads and the SSC's registry questions. With
  no AP client, initialization stalls until the 40 s grace timer expires.
- **Patch 0166 (SSC QMI client).** Step 11 for the sensor core now opens a QRTR client
  to service `0x190` (node 9 port 12) and sends a QMI Control request (message `0x20`,
  Data TLV `0x01` with a 16-bit length and a protobuf `SscClientRequest`, Report Type
  TLV `0x10` = large). The first request is libssc's SUID discovery: UID
  `0xabababababababab` in both halves, message 512, data type `ambient_light`,
  `enable_updates=false`, `only_default_values=true`. The client stays open; Control
  responses and Report Small/Large indications (`0x21`/`0x22`) are decoded and logged.
  The QMI header's length field is the TLV length only, not the whole message: over
  QRTR libqmi sends `qmi_message_get_data` (7-byte service header + TLVs), and
  `qmi_message_new_from_data` reads it the same way. The 54-byte protobuf makes a
  70-byte request whose header says 63. (Checked against libqmi before the run.)
- **0166 tested (slpi6, 2026-12-04).** The Control request was answered by service
  `0x190` in 1 ms (result 0, error 0), but no Report Small/Large indication
  (`0x21`/`0x22`) followed, and the DSP still gave up at 101.399 s -- 40.0 s after
  its "up" bit at 61.363 -- with the identical `TMR_CLNT_1`/`dog_virtual_user.c`
  watchdog. A connected AP QMI client is therefore not what unblocks init.
- **Patch 0167 (FastRPC listener).** The sensor core's registry reads are reverse
  FastRPC calls to the AP's `apps_std`. `hakios.adsp.c` now starts a listener
  thread for the sensor board once GLINK is up: it waits for the DSP's
  `fastrpcglink-apps-dsp` channel, attaches (handle 1, sc `0x10000`, one 4-byte
  process id), opens `adsp_default_listener` through `apps_remotectl`
  (`remotectl_open` on handle 0, sc `0x20200`), registers it (method 0), calls
  `init2` (handle 3, sc `0x03000000`), then loops `next2` (handle 3, sc
  `0x04020200`) with the previous call's result and output buffers. The arguments
  live in one contiguous 1 MB buffer; the Apps SMMU stream `0x5a1` is matched to
  a free context with 3-level tables at `0x180000000` (or the physical addresses
  if the stream is already bypass), and cache maintenance follows the audio path
  (`dc cvac`/`dc ivac`). Reverse calls are logged and answered
  `AEE_EUNSUPPORTED`; the first run's log will show the `apps_std` handle and the
  call sequence, which is what the file-serving reply is written against.
- **0167 tested (slpi7, 2026-12-04).** The DSP opened the channel (ours 4,
  DSP 3), the SMMU translated stream `0x5a1`, and the attach (process 1), the
  `adsp_default_listener` open (handle `0xb06cc050`), the registration and
  `init2` all succeeded. The first `next2` came back immediately with
  `0x80000433` (`AEE_EINVALIDTHREAD`), four times, and the listener gave up at
  35.114 s; the DSP watchdog still fired at 72.129 s, 40.0 s after its "up" bit.
  The calls had been sent with `pid = 0`, i.e. as kernel invokes. AOSP's
  listener calls `next2` through the userspace ioctl, so the DSP sees the
  process's tgid; the kernel's thread-0 requeue path is what returns
  `AEE_EINVALIDTHREAD` for the blocking listener call. The patch now sets the
  invoke pid to the attach's tgid for register/init2/next2 (the attach itself
  stays `pid = 0`), logs each `handle`/`sc` with its pid and tid, and retries
  `next2` once with `tid = 0` and then with the kernel's `pid = 0`, `tid = 0`
  if the DSP still refuses the thread.
- **0167 tested (slpi8, 2026-12-04).** The cold run (kernel SHA-256
  `9e0542893e56d3a6bf019116a2f935200d2068e4a6214541f4ff0ad55f105695`) brought
  the DSP up at 69.000 s and the GLINK channel at 72.003 s. The attach (handle
  1, process 1) went out as `pid 0 tid 422`; the `adsp_default_listener` open
  (handle `0xb06cf370`), `init2` (handle 3, sc `0x3000000`) and `next2`
  (handle 3, sc `0x4020200`) all went out as `pid 1 tid 422`, and `next2`
  blocked. The first reverse call (74.009 s) was handle 0, method 0, sc
  `0x20200` (2 in, 2 out): `09 00 00 00 ff 00 00 00` plus `"apps_std\0"`,
  i.e. `remotectl_open("apps_std")`; the second (74.011 s) was handle
  `0xffffffff`, method 19, sc `0x13050100` (5 in, 1 out), i.e.
  `fopen_with_env("ADSP_LIBRARY_PATH", ";", "./lowi//lowi_lp.conf", "r")`.
  Both were answered `AEE_EUNSUPPORTED`, and `next2` re-blocked at 74.012 s.
  The QMI SSC service `0x190` answered in 2 ms at 77.692 s, but the DSP still
  watchdogged at 109.036 s (40 s after up) with `slave-kernel = 0x7` and the
  same `TMR_CLNT_1`/`dog_virtual_user.c` last words. The pid/tid routing is
  solved; the missing service is `apps_std`.
- **Patch 0167 (apps_std file server).** `hakios_files.h` embeds the phone's
  sensor files: the 171 files of `/persist/sensors/registry/registry`, the 43
  files of `/vendor/etc/sensors/config`, `/persist/sensors/registry`'s
  `sns_reg_version`, `sns_reg_ctrl`, `file1` and `file2`, the six
  `/sys/devices/soc0` values the parser reads (`hw_platform`,
  `platform_subtype`, `platform_subtype_id`, `platform_version`, `soc_id`,
  `revision`), `hals.conf`, `lowi.conf`, and the `lowi_lp.conf` alias (228
  entries, 150,180 bytes; the generated header is 930,464 bytes). The
  registry's `sns_reg_config` JSON and the vendor's version=5 `sns_reg_config`
  share a basename; `fr_find` serves the vendor copy for
  `/vendor/etc/sensors/` paths and the registry copy otherwise.
  `lowi_lp.conf`, which the DSP asks for, is served the stock `lowi.conf`
  (`LOWI_USE_LOWI_LP = 0`). The reply path
  serves `remotectl_open("apps_std")` (handle `0x100`), `fopen`/
  `fopen_with_env`, `fread`, `fclose`, `fseek`, `stat`, `fileExists`,
  `opendir`, `readdir` and `closedir`, matching files by basename; unknown
  names return `AEE_EFOPEN`, only the vendor config dir (43 files) and the
  registry dir (171, under either `/persist` or `/mnt/vendor`) are enumerable
  (`/persist/sensors/registry/config` is rejected so the parser falls back to
  the vendor dir), and the DSP's `print_string` goes to the kernel log. Output
  blobs are built in the previous-answer buffer at `FR_PREV` (0x70000 bytes),
  not in the input buffer; a nonzero answer sends `prev_len = 0`, as AOSP's
  listener does. A host-side test round-trips a registry file, the
  `lowi_lp.conf` alias, `stat`, `fseek`, both `sns_reg_config` paths, the
  version/control metadata, the `hw_platform` sysfs value, and all 171
  registry and 43 config directory entries (including the `/mnt/vendor`
  registry path).
- **0167 tested (slpi9, 2026-12-04).** The cold run (kernel SHA-256
  `a8cc95d24a437ad15a581dbc2380d17fa23558bda0debef68f24d61d3c7023df`)
  brought the DSP up at 207.524 s; GLINK and FastRPC were up at 210.6 s. The
  reverse calls came at 212.5 s: `remotectl_open("apps_std")` was answered
  handle `0x100`, `fopen_with_env("./lowi//lowi_lp.conf")` fd 1, and then
  `fread` (handle `0x100`, method 4, sc `0x4010200`, 1 in/2 out, 24 bytes;
  input fd 1, length 512). `next2` was invoked at 212.538 s and never
  returned; the DSP watchdogged at 247.561 s, 40.0 s after "up", with the
  same `TMR_CLNT_1`/`dog_virtual_user.c` message and `slave-kernel = 0x7`.
  Cause: the reply wrote the 8-byte scalar block (`bytesRead`, `bEOF`) to
  outbuf 1 and the file data to outbuf 0. AOSP's `apps_std_skel.c`
  (`_skel_method_20`) reads outbuf 0 as the 8-byte scalar block and outbuf 1
  as the data buffer; the DSP blocked in `fread` and never called `next2`
  again.
- **0167 fread fix (committed `fb374a0`).** The reply now writes `bytesRead`
  and `bEOF` to outbuf 0 and the data to outbuf 1, caps the read to
  `sizes[1]`, and logs `adsp: fastrpc: fread <handle>: <bytes> of <len> bytes,
  eof <n>`. The host test passes (`fread` 130 bytes, eof 1; the
  `lowi_lp.conf` split; `stat`, `fseek`, both `sns_reg_config` paths, and the
  171/43 directory entries). Patch SHA-256
  `2b5b7d099b3150e47d342e6c5ae94b3b4741186e8b5ce6a3f958446061e75c09`.
- **0167 tested (slpi10, 2026-12-04).** The cold run (kernel SHA-256
  `297e166cc185c2925090a58c200fe2172e222c9a8b7b0b6baf53fc20e23aa72d`)
  brought the DSP up at 70.729 s. The fread fix works: `fread 0x1: 512 of
  512 bytes, eof 0`, then `370 of 512 bytes, eof 1`, then `0 of 512 bytes,
  eof 1`; `next2` re-blocked after each. But the DSP made no further FastRPC
  calls, never opened the registry, and watchdogged at 110.765 s (40.0 s
  after up) with the same `TMR_CLNT_1`/`dog_virtual_user.c` message and
  `slave-kernel = 0x7`. The last file it read was `./lowi//lowi_lp.conf`.
  The firmware's Lowi strings (`lowi_thread.cpp`) show a file thread, then a
  `LOWIController` that looks for the AP's WLS service (`WLS Service is
  found` / `Failed to get the WLS Service object`); our AP has no WLS
  service, so the controller waits and the sensor process's grace timer
  expires.
- **Lowi config skipped (committed `7ee2b8b`).** The gts6l mainline port
  serves only the registry/config/socinfo tree (no `lowi_lp.conf`) and its
  accelerometer works, so the config is not needed by the registry.
  `fr_find` now returns NULL for `lowi.conf`/`lowi_lp.conf`; `fopen` answers
  `EFOPEN`, so the Lowi file thread/controller is not started. The host test
  passes (the lowi path returns `EFOPEN`, `hals.conf` still opens, and the
  registry/stat/readdir cases are unchanged). Patch SHA-256
  `5e12a058cd4a6d9e66158f9925a766b9d256552735c4232589e3ce99aee7e540`.
- **0167 tested (slpi11, 2026-12-05).** The cold run (kernel SHA-256
  `50b3ef9e3efbbc7c1ff21415ae7377aa71527d9895898739280964ecf1a39cae`)
  brought the DSP up at 38.473 s. The listener answered
  `fopen_with_env("./lowi//lowi_lp.conf")` with `EFOPEN` at 43.484 s, and the
  DSP made no further FastRPC or QRTR calls: no registry read, no watchdog
  message beyond the same one. It gave up at 78.509 s, 40.0 s after "up",
  with `slave-kernel = 0x7` and `TMR_CLNT_1:0x83:dog_virtual_user.c:240:
  USER-`. Skipping the Lowi config therefore does not unblock init; the
  Lowi file thread's error path stalls the same way the successful read did.
- **Lowi simulation (committed `6cd7e7e`).** The firmware's `LOWIConfig`
  parser (`lowi_config.cpp`) reads `LOWI_SIMULATION_ENABLED` and stores it in
  the config object; the stock `lowi_lp.conf` does not set it, so Lowi uses
  the WLS-backed driver and waits for the AP's WLAN service. The firmware
  also carries `LOWIFakeWifiDriver` (`LOWI_FAKE`), selected by that flag.
  `fr_find` serves `lowi.conf`/`lowi_lp.conf` again, and the embedded config
  replaces its `# LOWI Config file - default` comment line with
  `LOWI_SIMULATION_ENABLED = 1` (29 bytes for 29, so the file stays 882
  bytes). The host test opens and reads all 882 bytes and finds the key;
  the registry/stat/readdir cases are unchanged. Patch SHA-256
  `716c3175bc1b1a1df6f5e9a6e98ca3c194a23ce23ba1c0f5668c64d56a32814b`.
- **0167 tested (slpi12, 2026-12-05).** The cold run (kernel SHA-256
  `16a756ab71f208385bfa28c4d849fa59e3e44750d664d2550c889737b37ae9da`)
  read the served `lowi_lp.conf` (`fread` 512/512, 370/512, 0/512 at
  32.411-32.416 s) and Lowi registered QRTR service `0x38` (likely `LOWI_SVC`)
  at node 9 port 14; the SSC SUID request was answered at 36.100 s. No registry
  file was read, and the DSP watchdogged at 67.434 s, 40.0 s after "up", with
  the same `TMR_CLNT_1`/`dog_virtual_user.c` message. All FastRPC traffic was on
  pd 0 (the root PD, which runs Lowi); the sensor PD (`sensor_process`, b13/b19)
  never asked, because the AP has no listener session for pd 2.
- **Two listener sessions (0167).** Linux's `FASTRPC_INIT_ATTACH_SENSORS` path
  sets `fl->pd = 2`, sends the attach with ctx pd 2, and runs the listener's
  register/init2/next2 on that same pd (`msg->ctx = ctxid | fl->pd`); Android's
  `sscrpcd` does the same after `remote_handle_open(":;createstaticpd:sensorspd")`.
  `hakios.adsp.c` now keeps two `struct fr_session`s (pd 0 root, pd 2 sensors),
  each with its own metadata, four argument slots, previous-answer and
  next-call buffers and its own next2 thread. The sequence number is shared so
  the DSP's bits 4-11 response lookup cannot collide across sessions. The
  `apps_std` file table stays shared and is locked; every `fread` and DSP
  `print_string` log names its pd. Each session attaches on its own kernel
  thread (so the two attaches carry different tids, as the two Android daemons
  do) and retries the attach once a second, up to 20 times, while the DSP's PD
  comes up; an `attached` flag prevents a double attach. Megabyte layout: root
  meta 0x0, root slots 0x400-0x800, sensor meta 0x81000 (moved from
  0x800 by slpi18 so the DSP receives a page-aligned metadata address),
  sensor slots 0x81400-0x81800, root prev 0x1000, root bufs 0x21000,
  sensor prev 0x41000, sensor bufs 0x61000, each buffer 0x20000. Patch SHA-256
  `d95940392e6c5b0e83ba2d00137a59f955770beb6b3f3085354a0ce19251458f`;
  it applies to the post-0166 blob `9a051db` and reproduces the edited
  `hakios.adsp.c` (SHA-256 `4c02f7cfa3f432be53e15f2fc9391be71bfc3679daf6020f0e0d26e684b5d36d`)
  exactly.
- **0167 tested (slpi13, 2026-12-07).** The cold run (kernel SHA-256
  `dcbf0298ef9d3333d4435b7ef5cb310d33cb985e16b322496a008a028f46125b`)
  brought the DSP up at 116.028 s and opened the FastRPC channel at 119.035 s.
  Both attaches were sent, one per kernel thread: root `pid 0 tid 473 ctx
  0x10`, sensors `pid 0 tid 474 ctx 0x22`. The root listener opened
  (`0xb06cf3e0`), registered and ran `init2`; the sensor listener's
  `remotectl_open("adsp_default_listener")` returned `0x80000434`
  (`AEE_EINVALIDPROCESS`, `AEEStdErr.h`), and `init2` the same. The sensor
  session retried once a second through 138.196 s, then the DSP watchdogged
  at 156.063 s, 40.0 s after "up". The sensor PD itself was alive: its SSC
  service `0x190` answered the SUID request at 124.742 s. So the blocker is
  the sensor listener's process, not the sensor PD's QDI/timer path; the
  `TMR_CLNT_1` message is the dog reporting the stalled init.
- **Sensor listener process id (0167, after slpi13; corrected after slpi14).**
  slpi13 read `msg->pid = fl->tgid` in the vendor driver and concluded that
  the sensor attach should carry its own process id. The sensor domain's
  process 2 is the sensor PD itself, so attaching as `pid 2` and then calling
  `adsp_default_listener` routed to the sensor PD and was refused. slpi14
  moved the sensor session to `tgid 0x1000` and also used `pid = tgid` for
  the attach (the root session kept the proven kernel `pid 0`). The attach's
  input buffer carried the same tgid. Patch SHA-256
  `828bdeee10044d20be3740d986d4441accc3cee9a244c304a1388b2b338c304a`
  (superseded by the kernel-invoke fix below);
  it applies to the post-0166 blob `9a051db` and reproduces the edited
  source (SHA-256 `9eca50bd18d55c6d4758ce8bd35ed2de7c6a374c94fcc29a04febbaa9f2072a6`)
  and `hakios_files.h` (`86709fa1…`) exactly.
- **0167 tested (slpi14, 2026-12-07).** The cold run (kernel SHA-256
  `d54c8e68ab993fcde189237d9d4002c90ae6f67d098aa1664b1ac00b48c091ba`)
  brought the DSP up at 95.308 s and opened the FastRPC channel at 98.317 s.
  The root session attached as `pid 0 tid 447` with payload tgid 1, then
  opened the listener (`0xb06cf3f0`), registered, ran `init2`, and served the
  registry `fread`s (512/512 eof 0, 370/512 eof 1, 0/512 eof 1). The sensor
  session attached as `pid 4096 tid 448 ctx 0x22` (payload 4096) and the
  attach answered 0, but `remotectl_open("adsp_default_listener")` (`pid
  4096`, `ctx 0x32`) still returned `0x80000434`, and `init2` the same; the
  retries ran once a second through 117.377 s. The sensor PD itself was
  alive (SSC QRTR service `0x190` announced at 98.320 s; the SUID request
  completed at 104.017 s). The DSP gave up at 135.344 s, 40.0 s after "up",
  with the same `TMR_CLNT_1` watchdog. So the process-id change did not
  create a usable listener process.
- **Sensor attach must be a kernel invoke (after slpi14).** The vendor
  driver's `fastrpc_init_process` sends the attach through
  `fastrpc_internal_invoke(..., kernel = 1)`; `fastrpc_invoke_send` then
  sets `msg->pid = 0` and puts the new process group id only in the input
  buffer. The root session has always done exactly that (attach `pid 0`
  payload 1, open `pid 1`) and works. slpi13's sensor attach had `pid 0`
  but payload 2, which is the sensor PD's own process (hence the open as
  pid 2 was refused); slpi14 fixed the payload to 4096 but changed the
  message pid to 4096 as well, so the DSP treated the attach as a user
  invoke in the sensor PD: it answered 0 without creating the process
  group, and the open stayed `AEE_EINVALIDPROCESS`. The sensor session now
  keeps the attach at `pid 0` (payload `tgid = 0x1000`) and uses `pid
  0x1000` only after the attach, as Linux does. Patch SHA-256
  `18154d5930c662d29f5e96ee9d67d8c1bf4f7aa8cff6bc004e77f32b5c303e25`;
  it applies to the post-0166 blob `9a051db` and reproduces the edited
  source (SHA-256 `86be25ade21764cdc345ee5f6028ca51457bc468b401b2dec0503bcb3604fcc7`)
  and `hakios_files.h` (`86709fa1…`) exactly.
- **0167 tested (slpi15, 2026-12-09).** The cold run (kernel SHA-256
  `6fd03d207bf40dd62fd17143e7d7179e8a7ebe725f56e008b02ae425b0d8158d`)
  brought the SLPI up at 269.471 s and opened the FastRPC channel at
  272.579 s. The attach now went out as a kernel invoke (`[pd 2] handle 0x1
  sc 0x10000 as pid 0`, payload 4096) and answered 0. The root session
  again worked end to end (listener opened, registered, `init2` done,
  registry `fread`s at 274.48 s). The sensor listener open at 272.581 s
  (`pid 4096`, `ctx 0x32`) still returned `0x80000434`, and `init2` the
  same; the retry loop only reopened the listener once a second (the
  attach was not sent again). Its first successful query of the SSC QRTR
  service `0x190` was at 278.157 s, 5.58 s after the attach; slpi16 later
  showed the service is advertised from channel open, so that delay was
  not the sensor PD appearing. The DSP gave up at 309.508 s, 40.0 s after
  the SLPI came up, with
  the same `TMR_CLNT_1` watchdog.
- **0167 tested (slpi16, 2026-12-09).** The cold run (kernel SHA-256
  `bd7ddd8b13d014652a3031d7f3b7ed5867f4ce6b33295367bf29f1a2ded22676`)
  opened the FastRPC channel at 35.470 s. The root session
  attached at 35.471 s and its listener was open, registered and through
  `init2` by 35.479 s; its `next2` went out at 35.479 s. The sensor
  session waited 100 ms for the SSC service, then attached at
  35.571–35.572 s (`handle 0x1 sc 0x10000 as pid 0`, payload 4096). The
  DSP gave up at 35.589 s, 17 ms later. The sensor image's skel is in
  b12: at `0xb2138b04` it loads `lpra[0].pv`, and at `0xb2138b08` the
  `memub(r2+#0x3)` faults — the mapped-argument pointer itself is bad,
  not a field the AP decodes differently. b12 spans `0xb2100000`–
  `0xb2239ec1`, so the fault is 0x70 bytes into its skel. No attach
  answer ever came. This is the sensor PD's own b12 image, not the public
  `SENSOR_reloc.elf` (that one is a different build; compare structure
  only).
- **The SSC-service wait was based on a false premise (after slpi16).**
  Service `0x190` is advertised as soon as the FastRPC channel opens in
  both slpi15 and slpi16. slpi15's successful query at 278.157 s was just
  its first QRTR attempt, 5.58 s after the channel, not the sensor PD
  appearing. Waiting for `0x190` therefore attaches no later than slpi15
  did. The difference is ordering: slpi15 sent both attaches back to back
  before root `init2`/`next2`, and the DSP survived; slpi16 sent the
  sensor attach after root `next2` was already in flight, and the sensor
  process faulted in its skel. slpi17 creates both process groups in
  `fastrpc_thread` before starting either listener thread, so the sensor
  attach is ordered as in slpi15 regardless of scheduling; the SSC wait is
  removed and the root session is unchanged.
- **`createstaticpd` is AP userspace only (2026-12-09).** Disassembling
  the phone's vendor listener library shows
  `remote_handle_open(":;./\\createstaticpd:sensorspd")` is handled
  entirely in AP userspace (`dsppd = ATTACH_SENSORS_PD`, no DSP call); the
  kernel then invokes `FASTRPC_INIT_ATTACH_SENSORS` (pd 2). The phone runs
  `sscrpcd` as `/vendor/bin/sscrpcd sensorspd`, and its listener library
  uses exactly `":;./\\createstaticpd:"` and `"adsp_default_listener"`.
  The AP-side string is therefore not the missing piece; the DSP-side
  attach payload is still the vendor's process-group create.
- **SLPI FastRPC SMMU map (live DTS, 2026-12-09).** cb13/14/15 use
  streams `0x5a1`→CB1 (ours), `0x5a2`→CB2, `0x5a3`→CB3, with
  `shared-cb = <4>`. Addresses encode the CB in bits 32–35, so CB3 would
  be `0x380000000`. The vendor's `fastrpc_cb_probe` takes
  `sess->smmu.cb = iommuspec.args[0] & 0xf` and adds `cb << 32` to
  `buf->phys`; on stream `0x5a1` our `FR_IOVA 0x180000000` is numerically
  the vendor's `0x1_80000000`. Session allocation is first-free; with
  `sscrpcd sensorspd` the only SLPI client, its first session is CB1, so
  CB1 remains the likely context for the sensor PD — to be tested only if
  the ordered attach still leaves the group invalid.
- **0167 tested (slpi17, 2026-12-09).** The cold run (kernel SHA-256
  `ac4abfd383c46557f98135b318fc8b845b75c5f40cd1ef4aa2cdc451b3918904`)
  opened the channel at 67.433 s. Both creates went out back to back at
  67.433–67.436 s, before the root register/`init2` (67.437–67.440 s);
  the sensor create answered 0 and did not crash. The sensor listener
  open (pid 4096, ctx 0x42) still returned `0x80000434`, and `init2` the
  same. The one logged re-attach at 68.440 s was followed 17 ms later by
  the same b12 give-up (`PC=0xb2138b08`), reproducing slpi16's fault.
- **The sensor create was reading the root session's arguments (after
  slpi17).** The DSP reads the rpra array from the message's `page.addr`,
  and the vendor sends the *metadata buffer's* page there. Our sessions
  share one megabyte, but only the root's metadata is at offset 0; the
  sensor's was at 0x800 while `page.addr` was always the region's base.
  Every sensor create therefore read the root's current argument array:
  it created the root's process group (tgid 1) in pd 2, and the open as
  pid 4096 was `AEE_EINVALIDPROCESS`. That explains slpi13–slpi17
  consistently — the payload was never read. The slpi16/slpi17 fault is
  the same aliasing when the root's `next2` arguments occupy that page.
- **0167 (slpi18) rebuilt.** Patch SHA-256
  `33ac15551c2c835a99f123a6f6e4c533eaf25e050ca9fe9f530f10d6b9cf8f1e`;
  it applies to the post-0166 blob `9a051db` and reproduces the edited
  source (SHA-256 `7b12a4405a2faddc426c3c817d2c07ed2b412439ed8c462cccf7e09c0715c4f9`)
  and `hakios_files.h` (`86709fa1…`) exactly. `page.addr` is now
  `fastrpc.dsp + s->meta` and `page.size` is `PAGE_SIZE` (the vendor's
  metadata size). The sensor metadata and slots moved to page-aligned
  offsets 0x81000/0x81400 so the DSP cannot mask the offset back to the
  root's page; the root's layout is unchanged.
- **0167 tested (slpi18, 2026-12-09).** The cold run (kernel SHA-256
  `88450fd4f847786691d4694c9851698978e3e622d2aa7b2a604da664e888d66a`)
  opened the FastRPC channel at 33.106 s. Both groups attached on separate
  threads (root 33.112 s, sensor 33.115 s), and the metadata-page fix worked:
  the sensor create read its own payload 4096 (`[pd 2] attached`), the sensor
  listener `"adsp_default_listener"` opened at 33.117 s, and `init2` finished
  at 33.120 s. The sensor PD then made the registry calls (`fopen`, `stat`,
  `opendir`, `readdir`, `fread`, `fclose`) from 33.120 s to 33.336 s; no
  `AEE_EINVALIDPROCESS` and no b12 skel fault.
- **The DSP dies in a kernel interrupt thread (slpi18).** At 33.337 s the
  root session received a reverse call `handle 0, method 0, sc 0` (0 in, 0
  out, 0 bytes, ctx `0xb06cf400` = the root listener's remote handle).
  `handle 0` is `apps_remotectl` and method 0 is `apps_remotectl_open`, which
  needs 2 in/2 out (the name buffer), so a zero-argument open is malformed;
  the AP answered `FR_EBADPARM`. The DSP gave up 17 ms later, at 33.354 s,
  with `EX:kernel:0x0:irq150:0xb9:PC=0xb0041c28`: process `kernel`, pid 0,
  thread `irq150`, thread id `0xb9`, PC `0xb0041c28` = b07 offset `0x15c28`
  (`jumpr r31`), the return slot of the `trap0(#0x27)` QuRT syscall gate at
  `0x15c24`; b07 maps at `0xb002c000`. The PC is the return slot of the
  QuRT `trap0`; item 611 (0168/slpi22) shows the trap is the DSP's own
  abort after the FastRPC FTQ assert, so the interrupt thread is the
  termination path, not an AP-side fault (next but one bullet).
- **Vector 150 is `sensors_pdc_irq_out[25]` (corrected 2026-12-10).** The
  `{name, tag}` table at b05 `0xdb74` maps `sensors_pdc_irq_out[N]` to tag
  (vector) `125+N`, skipping the absent vector 129-131 and 163 and with no
  `[39]`: `[0]` is 125, `[25]` is 150, `[51]` is 176. The 175 names at
  b13 `0x31b8` / b04 `0x1300a8` are grouped by block, not in vector order
  — `[75..82]` come first (names 45-52), then `[0..38]`, then `[40..74]` —
  so indexing the blob at 150 gives `[51]`, the earlier misreading. The
  crashing thread is the handler for sensor PDC output 25. Its source
  (GPIO/PDC line) is still unresolved; it may be the AP-SLPI GLINK
  doorbell rather than a sensor GPIO.
- **slpi19 reproduced it exactly (2026-12-09, `cepheus-amp.adt`).** The
  first launch had used the wrong ADT (`cepheus-hi.adt`); the rerun used
  `-A work/boot/cepheus-amp.adt` and a cmdline identical to slpi18. The
  channel/attach came later (root 57.227 s, sensor 57.230 s; opens 57.231 s,
  registration 57.232-57.233 s, `init2` 57.234 s), but the sequence was the
  same. The sensor PD read the ADUX1050 configs (130/90/550/93/241/938/624
  bytes), then `ak0991x_0` (78), `ak0991x_0.mag` (131) and
  `ak0991x_0.mag.config` (233); the last `fread` was at 57.453 s. It had not
  yet read the accelerometer/gyro configs. The root `next2` had been blocked
  since 57.235 s with nothing to deliver; at 57.453 s it was answered with
  the same `handle 0, method 0, sc 0` sentinel (ctx `0xb06cf400`), 17 ms
  before the same `EX:kernel:0x0:irq150:0xb9:PC=0xb0041c28` at 57.470 s.
  The DSP restarted and was back at 62.837 s (9 services); the SSC UID
  request still got no answer.
- **slpi20 repeated it on a warm reset (2026-12-09).** Same kernel, ADT and
  args as slpi19. The user confirmed this entry to fastboot was a warm cold,
  not a true power-off, so it counts as another warm reset. The live capture
  only starts when the USB network is up, at 34.260 s, already inside the
  registry reads; from there the tail is the same: last `fread` 233 bytes
  (`ak0991x_0.mag.config`) 34.286 s, zero-arg `handle 0, method 0, sc 0`
  (ctx `0xb06cf400`) 34.288 s, DSP give-up 34.305 s with
  `EX:kernel:0x0:irq150:0xb9:PC=0xb0041c28` — the same 17 ms gap. The log
  then went silent at 79.029 s and the phone never returned to fastboot; the
  runner was stopped, so slpi20 has no xnu ring. The true power-off result is
  slpi21.
- **slpi21 repeated it from a true cold boot (2026-12-09).** The user
  power-cycled the phone and entered fastboot; same kernel, ADT and args.
  The kernel `[ time]` base is an always-on counter that does not reset on
  reboot (260.732 s at kernel start here, 28.966 s in slpi18, 53.182 s in
  slpi19), so compare offsets: the channel/attach sequence ran 4.16-4.38 s
  after kernel start and the DSP gave up at +4.397 s (slpi18 +4.388 s,
  slpi19 +4.288 s). Root pd 0 attached 264.891, sensor pd 2 264.892;
  listeners opened/registered/init2 264.894-264.897; the normal `apps_std`
  reverse opens (method 0, 2 in/2 out, name `apps_std`) 264.898-264.900;
  registry reads to 265.111 (last `fread` 233 bytes,
  `ak0991x_0.mag.config`); zero-arg `handle 0, method 0, sc 0` (ctx
  `0xb06cf3e0`, the root listener's registered handle) 265.112; give-up
  265.129 with the same `EX:kernel:0x0:irq150:0xb9:PC=0xb0041c28`. The DSP
  came back at 270.580 with 9 services; no second give-up through the end
  of the log at 322.493. **Conclusion: the fault is deterministic in the
  bring-up, not sensor state left across warm resets. At the time this
  pointed at the sensor PDC output handler (then read as line 51); slpi22's
  item 611 below shows the abort is in FastRPC instead.**
- **slpi22 and item 611: the DSP aborts in FastRPC, not in the PDC handler
  (2026-12-10).** Kernel 0168 (`4a65ec95…`), same ADT and args, cold boot.
  Root pd 0 attached 239.775, sensor pd 2 239.778; opens/registration/init2
  239.780-239.783; root `next2` (ctx `0x90`) 239.784; sensor registry reads
  to 240.010 (last `fread` 233 bytes, `ak0991x_0.mag.config`); the root
  `next2` returned at 240.011; give-up 240.028, i.e. +4.227 s after kernel
  start. The 4 KB SMEM item 611 (parsed into `$TMP/slpi22-611.bin`) is the
  DSP's own QuRT exception:
  `Failure:EX:kernel:0x0:irq150:0xb9:PC=0xb0041c28:Registers:SP=0xb0619b00:
  FP=0xb0619b20:PC=0xb0041c28:SSR=0x00000000:BADVA=0x00000001:
  LR=0xb01a9ab8:StackDump from:0xb0619b00 to:0xb0619d30:` plus 140 words.
  Each frame is `[FP]` = old FP and `[FP+4]` = return address (the earlier
  `[FP+8]` reading was wrong); the chain is
  `b0619b20→b0619b30→b0619b60→b0619b88→b0619c08→b0619c40→b0619c78→
  b0619cb8→b0619d28`. The return addresses are b04 `+0x11bc20` (the signal
  logger `0x7c9e0`, r0=6), b04 `+0x107930` (return from `ERR_FATAL` at
  `0x10792c` inside `ftq_enqueue_on_group_thread_locked`), then `+0x107f88`,
  `+0x102f74`, `+0xa503c`, `+0xa7044`, `+0xae180`, `+0xadee0`, and b07
  `+0x16888` (thread exit). Stack words b0619b18/b0619b1c are
  `b031dc10`/`b031dcb7`: the assert string
  `fastrpc_thread_queue.c:98 !th->lmsg.pending` and the function name
  `ftq_enqueue_on_group_thread_locked`. The disassembly (b04 `0x107838`)
  confirms `th+0x58 != 0` branches to that `ERR_FATAL`; `BADVA=1` and the
  invalid storage access are the termination path, not the initiating fault.
  So a FastRPC listener message was enqueued while `th->lmsg.pending` was
  still set; vector 150 is where the DSP delivered its own abort.
- **The zero-arg call was a stale next2 slot (slpi23, 2026-12-10).** Kernel
  0169 (`a8e2b9a4…`), same ADT and args, `fr169=1`, cold boot. The root
  `next2` (ctx `0x90`, `nin.ctx = 0`) returned retval 0 after 289 ms with the
  whole 16-byte output still `a5 a5…` — the DSP wrote nothing. So the
  `handle 0, method 0, sc 0, ctx 0xb06cf3f0` seen in slpi22/slpi21 was the
  stale slot-2 content from the root `remotectl_open` reply
  (`{0xb06cf3f0, 0}`), not a call. With `fr169=1` the root listener stopped
  instead of answering/re-arming, and the DSP did **not** assert
  `ftq_enqueue_on_group_thread_locked`: stopping the empty answer avoids the
  item 611 abort. The DSP stayed up; the sensor PD (2) kept polling.
- **Next missing files: the ALS driver's panel brightness (slpi23).** After
  the root listener stopped, pd 2 opened
  `/sys/class/backlight/panel0-backlight/max_brightness` (method 19, mode
  `r`) four times and got `FR_EFOPEN` (`0x57`); the fourth `next2` invoke
  (ctx `0x652`, 89.523 s) was then never answered — the sensor PD stopped
  consuming calls, but the DSP did not abort. The TCS3701 also reads
  `/sys/class/backlight/panel0-backlight/brightness` to pick its high/low
  brightness sampling algorithm ("backlight is not on, return" is a nearby
  string in b13). TWRP reports `max_brightness` as `2047\n`; `brightness`
  is served as `200\n`, the DCS level for backboardd's boot
  `backlight-level` 6369 (`2 + 6369 * 2045 / 65536`). `0170` adds both files
  to the apps_std server under `/sys/class/backlight/` and leaves directory
  listings alone (`kind 3`).
  `xnu/patches/0170-cepheus-slpi-als-backlight.patch` (SHA-256
  `7269921fe7aaf88b8043386c2fa3d0af39a1208866ca92c56f4f6013f1e8969e`, on
  top of 0168+0169).
- **0170 works: the DSP stays on and the sensor core advertises ALS
  (slpi24, 2026-12-10).** Kernel `7a0475bf…`, cold boot, `fr169=1`. The root
  `next2` was untouched again and the root listener stopped; no item 611 or
  `irq150`. pd 2 opened `max_brightness`, read `2047\n` (5 bytes), hit EOF,
  closed it, and parked in `next2` (ctx `0x662`, 177.936 s) — the normal idle
  wait, not a stall. Step 11's SSC QMI query was answered by service `0x190`
  in 1 ms and report 34 names `ambient_light`; the adsp board logged "THE
  SENSOR DSP IS UP AND LINKED", node 9, 9 services at 174.838 s. No abort
  through the end of the log at 229.271 s, ~59.6 s after the pd attach
  (previous give-ups were 4.2 s after attach). The phone was then rebooted
  to fastboot by hand, not by a crash. The TCS3701 `brightness` file will
  only be read once a client enables ALS.
- **0170 holds for 330 s (slpi25, 2026-12-10).** Same kernel (`7a0475bf…`),
  cold boot, `fr169=1`, 600 s planned. The xnu ring's first line is at
  34.443 s (time spent in fastboot before `fastboot boot`), so compare
  offsets within a run, not across runs. Root `next2` untouched at 38.928 s
  and the root listener stopped; pd 2 attached at 38.634 s, read
  `max_brightness` (`fread 5 of 512`, EOF), closed it, and parked in the
  normal idle `next2` (ctx `0x662`) at 47.401 s. Step 11's SSC report 34
  again named `ambient_light`; the board logged "THE SENSOR DSP IS UP AND
  LINKED" at 44.346 s. No `irq150`, no `EX:kernel`, no item 611 dump, and
  no adsp line at all through the manual reboot at ~369 s — 330 s after
  attach (slpi24: 59.6 s). A userspace `com.apple.VoiceM` crash at
  367.47 s is the only crash in the log and is not the DSP. The run script
  itself had been killed at its 120 s shell timeout, so the probe/TWRP log
  pull was done by hand. Next: `fr169=2` keeps the root listener alive by
  re-arming untouched replies; adopt it permanently only if it also avoids
  the FTQ assertion.
- **`fr169=2` keeps the root listener alive (slpi26, 2026-12-10).** Same
  kernel, warm boot from TWRP (`adb reboot bootloader`), 600 s planned; you
  rebooted by hand at ~90 s. At 43.755 s and 44.045 s the root `next2` came
  back empty (`ctx 0 result 0xffffffff`) and re-armed without answering; the
  listener stayed alive, with no FTQ assertion. The `EX:kernel:...irq150`
  text printed at step 10 is the previous crash's stored SMEM item 424 last
  words, not a new event. The sensor core linked late this boot (54.457 s,
  14.5 s after the kernel began on it), so step 11's SSC query at 49.456 s
  missed it and timed out after 5 s; no `ambient_light` report this run (the
  link itself reported node 9, 9 services). **Correction (the same log):**
  `adsp: link: THE AUDIO DSP SAYS IT HAS GIVEN UP ("slave-kernel" = 0x7)` at
  44.062 s, 17 ms after the second re-arm; `0x7` has `DSP_FATAL` (bit 0), so
  `fr169=2` killed the DSP (it passed the initial `prev_result` =
  `0xffffffff` back to it). Do not adopt `fr169=2`; `fr169=1` stays. The
  "UP AND LINKED at 54.457 s" is step 11's timeout, not a link event.
- **0171 polls the SSC and enables the ALS (in the tree, 2026-12-10).**
  `xnu/patches/0171-cepheus-slpi-ssc-als-enable.patch` (SHA-256
  `e516e1e1…`) replaces step 11's single SUID request with libssc's flow:
  poll the `registry` SUID (512, placeholder UID) for up to 15 s, then poll
  `ambient_light` for up to 30 s and take the first non-empty
  `SscSuidResponse` (768); request attributes (1, answer 128) and decode
  name 0, available 3, sample rate 6, stream type 16 through the response's
  `entries` field (1) -> `SscAttr` -> `SscAttrArrayValue` -> `SscAttrValue`;
  keep the first advertised sample rate; enable on change (514) or
  continuously (513, that rate or 5 Hz); decode the 1025 `SscLightResponse`
  reports (repeated float intensity, accuracy) and log milli-lux. The
  message shapes were checked against libssc's protobuf schema and the
  parser passes a host test with synthetic messages. Keep `fr169=1`. The
  slpi25 timeline is why: step 11 began at 44.343 s, the registry reads ran
  until 47.401 s, so the old one-shot query was ~3 s early. Built by the
  `xnu` workflow (kernel SHA-256
  `13f3b904035256e7c8c386974401c46a2d156cae35bbc29890cb4c8ea1d05993`).
- **slpi27/slpi28 (0171 boots, 2026-12-10).** slpi27 (cold boot) saw the
  registry answer on the fifth poll (`123.121`), the `ambient_light` UID at
  `123.124`, attributes `name "tcs3701", stream 1, rate 0.000 Hz,
  available 1` at `123.126` and a 514 enable QMI result 0 at `123.128`; the
  sensor PD then read `panel0-backlight/brightness` (`200\n`), no 768, step
  11 done at `126.127`, DSP stayed linked, user rebooted by hand (not a
  crash). slpi28 (same kernel) had the UID/attributes/enable at
  `24.368`-`24.374`, the PD read `brightness` 17 ms later (`24.390`),
  `no enable answer after 3 s` at `27.374`, no crash; the user
  covered/uncovered the top edge several times and **no 1025 report or other
  QMI indication arrived** before the manual reboot at ~128 s. libssc
  confirms the 514-on-change body is empty and the enable completes on a
  768 config response *or* a 1025 measurement; the light handler accepts
  only 1025 with intensity ≥ 0, so the empty body and the parser are not
  the defect.
- **slpi29/slpi29b (0172 boots, 2026-12-10).** slpi29 stalled before step
  11: SSC at 60.001 s, registry polls answered empty through 75.009 s, the
  registry's FastRPC calls (pd 0, pid 1, five calls) stopped at 56.305 s,
  and at 91.322 s the DSP wrote `slave-kernel = 0x7` with item 424's
  `...dog_virtualuser.c:240:USERPD DOG detects stalled initialization,
  triage with IMAGE OWNER`; `fr169=1` never fired and the failure is below
  our code. slpi29b (same kernel, warm boot from TWRP) was normal: registry
  at 24.408 s, `proximity` absent for 10 s (ALS alone at 34.415 s),
  attributes `tcs3701, stream 1, rate 0.000 Hz, available 1, DRI 1`, 514 no
  answer at 37.418 s, 15 re-arms through 67.432 s, 0 parsed reports; 331 QMI
  0x22 reports arrived 101.332-175.982 s while the user covered the top edge
  (315 54-byte, 10 49-byte, 4 48-byte, one each 68/73/387). The 54-byte
  shape is exactly the 20-byte UID + `12 20` + 5-byte msg_id 1025 + 9-byte
  timestamp + `1a 10` + packed `0a 0c` floats + `10` accuracy; the old
  parser took only wire-5 floats, so every light report hit the silent
  `n == 0` path. The user rebooted by hand at ~181 s (no crash).
- **0172 tests the DRI hypothesis (built and run as slpi29/slpi29b).**
  `xnu/patches/0172-cepheus-slpi-ssc-prox-dri.patch` (SHA-256
  `0b3676a9…`) discovers the `proximity` UID, enables its 514 stream first
  (`tcs3701.prox.config` has `is_dri=1, hw_id=1`; `tcs3701.als.config` has
  `is_dri=0`), logs attribute 13 (DRI) with the other attributes, enables
  the ALS afterwards, and with `cepheusalsrearm=<ms>` re-arms the ALS (`10`
  disable + `514` enable) that many ms later for 15 rounds.
  `cepheussensorsdebug=1` logs every SSC report's QMI ordinal and protobuf
  length. The proximity/ALS parsers pass the host test (including the
  prox-768-before-ALS regression) and the file passes the kernel
  `-fsyntax-only` check. Kernel SHA-256
  `a85fb4a82e524b0350bb56d9653ab284f16cf90f8dd392cb86e57b36789897dc`
  (built by the `xnu` workflow); prox discovery failed in slpi29b, but the
  ALS stream itself advertises DRI 1 and reported.
- **0173 decodes the packed light response (built and run as slpi30).**
  `xnu/patches/0173-cepheus-slpi-ssc-als-packed.patch` (SHA-256
  `bbc3770410798a464e65399dbb173e70549124c6f7d2102922f15e637c05480d`)
  accepts field 1 as packed floats (wire 2) as well as unpacked (wire 5),
  takes the first intensity as lux, and under `cepheussensorsdebug=1` logs
  each response body's msg_id/UID/length and bytes; a 769 body with no
  discovered prox UID is parsed as proximity under debug. The host test
  includes a 54-byte packed fixture (1.0/2.0/3.0 -> 1000 m-lux, 3
  intensities) and passes; the file passes kernel `-fsyntax-only`. slpi30
  then decoded 285 real reports (see the state above).
- **0174 adds the accelerometer (built and run as slpi31).**
  `xnu/patches/0174-cepheus-slpi-ssc-accelerometer.patch` (SHA-256
  `666e88f404456abb011a4b5d8c7c7e81bae7868b258f702d3a13b0cbfafdd2d1`)
  gives the ALS and the accelerometer dedicated UIDs so the second
  discovery cannot steal the first sensor's dispatch, discovers the
  accelerometer under `cepheusaccel=1`, reads its attributes, and
  enables it: continuous (513) with `SscEnableConfigRequest.sample_rate`
  taken from attribute 6, capped to 50 Hz (50 Hz fallback), or on-change
  (514) if its stream type says so. Measurements (1025) are decoded as
  `SscAccelerometerResponse` (packed or unpacked X/Y/Z floats plus
  accuracy) and printed in milli-m/s2. The host test covers discovery,
  attributes (`lsm6ds3c`, 50 Hz, stream 0) and two packed measurements;
  the file passes kernel `-fsyntax-only`. slpi31 showed the firmware
  echoes `"accelerometer"` with no UID, so 0175 corrects the data type.
- **0175 fixes the accelerometer's data type (built and run as slpi32).**
  `xnu/patches/0175-cepheus-slpi-ssc-accel-type.patch` (SHA-256
  `210d04dee7853cb1ed90c66578a616678b3d869aa52aabab62f8ddbcec28243c`)
  sends `"accel"` (libssc's `SSC_SENSOR_DATA_TYPE`) instead of
  `"accelerometer"` in both the SUID request and the wait-type match. The
  host test fixture and wait type are updated accordingly and it passes;
  the file passes kernel `-fsyntax-only`. slpi32 then discovered
  `lsm6ds3c` (continuous, 26 Hz, DRI 1), enabled it at 38.745 s and
  decoded 2319 reports whose axes followed the user's tilts.
- **Also worth checking without a build.** Map sensor PDC output 25 to its
  source GPIO/IRQ: the give-up follows the `ak0991x_0.mag.config` read by
  17 ms, so a DRDY/INT line enabled by the sensor PD is the first suspect.
  The vendor configs give the DRI pins (read from
  `/vendor/etc/sensors/config` in TWRP): AK0991x 119, ADUX1050 120,
  LSM6DS3C 9, TCS3701 120, VL53L1 26. IRQ 119 is the first line to match
  against `sensors_pdc_irq_out[25]`. The SLPI DTB is not in the split
  firmware (`slpi_cp.b00..b20` contain no FDT magic), so the PDC line map
  has to come from the firmware's PDC config or a diagnostic run. The AP's
  live DTB has the `qcom,pdc-sm8150` node and the `glink_slpi` mailbox
  (`mboxes = <0xb1 0x18>`, `interrupts = <0 0xaa 1>`), which is the other
  candidate for the vector-150 source.

**4. GPS.**
- **Observation.** `locationd` runs and the dyld-cache authorization patch makes Maps
  reach rendering; there is no GNSS data source. The modem (MPSS) is up for Wi-Fi and
  exposes QMI services, but iOS locationd's GPS provider path is not ported.
- **Next.** Enumerate QRTR/QMI services for `loc`/`gnss`; if the modem exposes a location
  service, prototype a QMI LOC client and feed positions to iOS. If that path is closed,
  a locationd shim/fixed coordinate is the short-term way to make Maps usable; document
  it as fake, not GPS. Lower priority than sensors because Maps renders without the blue
  dot.

**5. Camera and flash (largest; keep deferred).**
- **Observation.** `AVCaptureDevice` registers no cameras; `FigStartCaptureServers`
  cannot find `com.apple.CMCapture`; the launchd-plist workaround only prevents the
  SpringBoard capture-source wedge. The kernel has no camera sensor/CCI/CSIPHY/ISP
  driver. The DTB has the camera nodes and pinctrl, so the hardware is mapped but unused.
- **Flash/torch.** The WLED display-backlight driver is a starting point; the DTB has
  `flash*`/`torch*`/`wled_flash` nodes. iOS torch UI goes through the camera stack, so a
  kernel register test is the only near-term step; Control Center torch needs the
  camera/AVCapture stack.
- **Next.** Do not start the full camera bring-up until charging, performance and sensors
  are done. A cheap experiment is to add a WLED flash/torch test ioctl and confirm the
  LED and current; that also proves the PMIC/WLED path for a future camera flash.

**Priority rationale.** Charging first because every GPU/sensor test is limited by the
pack; performance second because it is userland-only and affects the whole UI; sensors
third because auto-brightness and rotation share the SSC bring-up; GPS fourth; camera and
flash last.

### Charging: wall charger now charges at 1.5 A (2026-12-03)

- **Cause.** The read-only SMB5 backend never raised the bootloader's input-current
  limit. Read-only boot on the Mac's USB-C CDP port: APSD 4, `RawICL=10` (500 mA),
  `RawIBATT` about -96 mA, `IsCharging=No`, while `RawChgEnable=1` and
  `RawChgrCfg2=0x2c` (not inhibited). `cepheuscharger=1` set ICL to 30 (1.5 A); AICL
  settled at 29 and `RawIBATT` became +776 mA, `IsCharging=Yes`.
- **Wall charger.** Flashed `work/boot/runs/smb5-wall-cold.img` (SHA-256
  `9e512183461157c167e5379b955f7559b7f3564c4df236358f38eb5c8f98c3c7`,
  `cepheuscharger=1`, 1800 s) to `boot`, cold-booted on battery, joined Wi-Fi
  manually, then plugged the wall charger. The plug-in transition ran the program on
  the next poll: APSD 8 (**DCP**), ICL 10 -> **30**, AICL 30, `RawIBATT` 445 -> 64485
  (**-217 -> +513 mA**), `IsCharging=Yes`, charger state 4. Wall charging is fixed at
  1.5 A; `cepheuscharger=9` is the APSD-selected variant for a daily image.
- **Daily image verified (2026-12-03).** Cold boot of
  `work/boot/runs/smb5-daily.img` (`cepheuscharger=9`, 86400 s), then the wall charger:
  APSD 8 (**DCP**), `RawICL=RawICLMax=AICLICL=30` (1.5 A), `IsCharging=Yes`,
  **+385 mA** at 4405 mV, 3036/3300. The APSD-selected mode works for daily use.
- **State.** The daily image is now flashed in `boot`:
  `work/boot/runs/smb5-daily.img` (SHA-256
  `7966ca950bd8a45db930be3474cc6f40ad1b7ce7fcd13dec9aab3421b62cd633`,
  `cepheuscharger=9`, 86400 s). The stock restore is
  `downloads/cepheus/boot.img`. The 1800 s test image was replaced, so the phone no
  longer reboots to fastboot after 30 minutes.

### Maps: selective-restore build installed; cold-boot pan passed (2026-12-03)

- **Build installed.** Artifact from `userland` for `899974e`: `SweetMetal2`
  `e8275599dd8db43edf6ea0ea1c7488f9b056e320f5a4a0f8699485a3337ffd43`
  (21,704,560 bytes), `libvulkan_freedreno.dylib`
  `60146365d6fe3458d90a92347c2063e839a808c24d3db09fe9f93bea22baa59e`
  (17,294,896 bytes), `CodeResources`
  `791eade539f8146facc05419ad0f76454850c2ac40e7af6f072c0437f2ccea8d`
  (2,042 bytes); `Info.plist` unchanged `82f7230b...`.
- **Install method.** The file server on 2223 was not reachable, so the files
  were pushed with the phone's dropbear `scp -t` to
  `/var/local/bin/SweetMetal2.stage-899974e`,
  `/var/local/bin/libvulkan_freedreno.stage-899974e.dylib` and
  `/var/local/CodeResources.stage-899974e`, pulled back and hashed, then swapped
  with `/var/local/bin/rename` over the live regular-file paths (the bundle
  executable and the dylib are regular files on this image, not symlinks).
  `backboardd` was restarted (old pid 1304, new pid 1745); the new process
  logged its `SWEETMTL_*` env lines. Every live path was pulled back and matches
  the artifact. The exact push/pull/rename commands are in
  `docs/maps-renderer.md` ("Installing a build without the file server").
- **Battery is draining.** `SweetBatteryPercent=14`, raw 462/3300, charger
  state 3, `AppleRawExternalConnected=Yes`, `FullyCharged=No`; it fell from
  495 to 462 while the phone was idle. The source is weaker than the load, so
  the phone is not charging. The later cold boot and pan ran at 32%; see the
  pan result below.
- **Normal env.** `/var/local/mtl2-env` is the 193-byte `4e7d3e56...` file
  (LAYERS/SNAP/COMPOSITOR/KILLGEOM/INTROSPECT/CLEARBG/DESTFIX only). The exact
  contents and the A/B switches are in `docs/maps-renderer.md`.
- **Launch check passed (warm, no touch).** Maps launched as pid 1872 on
  `backboardd` 1745 with the normal env: 5 compositor imports, 8 logged passes,
  60 `maps draw`, 24 `maprestore copied ... 1125x1329 top 132`, and the card
  pass (`scissor 0,1461 1125x975`). The `maprestore` log is capped at the first
  24 lines and the `S` telemetry row's `R` is render passes (2077), not restores,
  so the true restore count is not in the log. The display probes of the scanout moved from
  `mean 45.0 43.0 41.1 center 47,45,43` at launch to `mean 84.0 42.6 27.8 center
  143,61,28 upper 130,57,33`, i.e. the map, not black. Maps was killed after the
  log pull; this was a launch check only (touch needs a cold power-on). The card
  at y=487 and the status/search bars still need a visual check during pan/zoom.
- **Battery during the launch.** Fell from 462 to 429 (14% to 13%) in under a
  minute of map rendering; charger state 3, external connected, not charging.
- **Cold boot and real pan passed.** The phone was powered off and cold-booted
  with the normal env (`backboardd` 59, `SpringBoard` 26, Maps 318). The scanout
  showed the map after settling, with no black samples. A real pan produced
  commits 1364 -> 2133, 148,017 draws and 401 blits; the last 10 display probes
  were all map colours (`center 103,107,0`, `upper 99,111,19`), with no black
  sample after boot and no `maprestore refused`. The card pass
  `0,1461 1125x975` ran; the restore still copies only rows 132..1460, so the
  status bar and card are outside it. The visual verdict on the card at y=487
  and the status/search bars is still not recorded.
- **Battery during the pan.** Fell from 1056 to 990 (32% to 30%) with charger
  state 3 and external power connected: the source is weaker than the load.
  This is the top blocker for longer GPU runs (see "Next work" above).
- **What remains on Maps.** The map now survives launch and a real pan. The open
  items are (a) the visual check of the card at y=487 and the status/search
  bars, (b) a real restore counter (the log is capped at 24 lines; the `S` row's
  `R` is render passes), and (c) the performance cost of the per-draw map
  classification and the restore (see `docs/maps-renderer.md`). If the map ever
  goes black again, re-run with `SWEETMTL_MAPRESTORE=all`; if that restores it,
  the selective rule missed the wiping pass. If the bars are black with `=all`,
  the cause is not the restore.

### Maps: the restore is still required; SHEETFIX and ONLYMAP do not fix scanout (2026-12-03)

- **A/B without the restore.** Env `SWEETMTL_PRESENT=transaction`, `MAPBLIT=0`,
  `MAPKEEP=0`, `PASSDIAG=1`: 3 compositor imports, 8 passes, 0 `maprestore`, 70
  `maps draw`. `passdiag target 31 status 4 mean 31.8 60.7 127.1 ... center 28 61 143`
  is the blue map, but the display probe of the same surface read `D display 1 id 31
  mean 0.4 0.4 0.4 center 0,0,0 upper 2,2,2` first and `mean 29.9 23.7 21.3 center
  56,43,37 upper 0,0,0` later. The same IOSurface is blue at passdiag and dark at
  display time, so the map draw reaches the pass target but not the scanout.
  Transaction present alone does not fix it; the restore is still required.
- **SHEETFIX=10 did not fix scanout.** With `MAPBLIT=0`, `SHEETFIX=10`, `TREE=12`:
  the timer hid 5 cover leaves (`375x734` at y=44 and the `1125x2436` covers), but
  the display probes of `id 59/60` never showed the map (first `mean 38.1/38.6`,
  later `mean 31.9 24.3 21.5 center 0,0,0 upper 0,0,0`). `passdiag target 60` was
  blue. Hiding app-side covers is not enough.
- **SHEETFIX=12 did not fix scanout either.** `=12` also hid the map overlay leaves
  (`MKAnnotationContainerView`, `MUPassthroughView`; tick 0 `hidden 1 overlay 2`),
  but the display probes of `id 88/89` never showed the map (first `mean 0.0`, later
  `mean 31.9 24.3 21.5 center 0,0,0 upper 0,0,0`) with `passdiag target 89` blue.
  It also removes map labels/pins, so it is diagnostic only; do not ship it as a
  normal env.
- **ONLYMAP was confounded.** With `COMPOSITOR_ONLYMAP=1`, `MAPBLIT=0`, the pass is
  forced to clear and only draws binding a red-mean>80 texture are encoded.
  `passdiag target 116` was blue, but all four registered display surfaces
  (`116/117/124/127`) read `mean 0.0` at telemetry (`hash 2b4c142d`). A forced-clear
  pass whose map draw is skipped produces the same zeroes, so this run does not
  prove where the map is lost. Do not use ONLYMAP in a normal run.
- **Restore pass selection changed (untested on device).** `issueCompositorMapRestore`
  now runs at the end of the map pass, or of any pass that set a full-area scissor
  (`0,0 >=1125x1461`), or that clears the target; card-only and status-bar-only
  passes are skipped. It still copies rows 132..1460 only, so the status bar
  (0..131) and the card (1461+) are never touched. `SWEETMTL_MAPRESTORE=all` restores
  after every display pass (the per-pass behavior of `e16008a1`); the default is the
  selective behavior. `SWEETMTL_MAPBLIT=0` still disables the restore.
- **Why.** The tested log (`/tmp/mtl2-wait-nomapkeep.log`) shows a full-screen solid
  draw (`tex 0,0,0,0`, `scissor 0,0 1125x2436`) after the map pass, then the card
  draw; the old code restored after every pass, so the last restore covered that
  wipe. The selective rule keeps a restore after the full-area pass but not after
  the status bar or card pass, so their content is no longer replaced by the map
  texture. This is a guess about the wipe; the build tests it.
- **Next build.** `userland` now includes `9f85153` (restore default-on), `a6ea06d`
  (transaction present default) and the pass-selection change on top. Install,
  restart `backboardd`, and run a normal env (no `PRESENT`, `MAPBLIT`, `MAPKEEP` or
  `MAPRESTORE`). Check the `D`/`G` probes, the card at y=487, and a pan/zoom. If the
  map is black, re-run with `SWEETMTL_MAPRESTORE=all`; if that restores it, the
  selective rule missed the wiping pass. If the bars are still black with `=all`,
  the cause is not the restore.
- **Phone.** Maps killed, no Maps process; `/var/local/mtl2-env` is now the 193-byte
  normal env `4e7d3e56...` (LAYERS/SNAP/COMPOSITOR/KILLGEOM/INTROSPECT/CLEARBG/DESTFIX
  only; no `PRESENT`, `MAPKEEP`, `DUMP_*`, `MAPDIAG` or `MAPREADBACK`); `backboardd`
  restarted; `/var/local/mtl2.log` has only the startup lines and all display raws are
  0 bytes. Battery was not checked this boot; external power was connected at 25%
  (825/3300) on 2026-11-30.

### Maps: per-pass map restore survives the card pass (2026-11-30)

- **Build tested.** Installed over Wi-Fi with staged `rename` and pull-back verification:
  `SweetMetal2` `e16008a1...` (21,688,048 bytes), bundle and `/var/local/bin`
  `libvulkan_freedreno.dylib` `ee200cd0...` (17,294,896 bytes), `CodeResources`
  `ff365550...` (2,042 bytes), `Info.plist` unchanged `82f7230b...`. Every live copy was
  pulled back and matched the artifact. No kernel or boot-args change; this was a
  userland-only install, and the phone was not rebooted.
- **Per-pass restore works.** With `SWEETMTL_MAPBLIT=1`, `issueCompositorMapRestore` ran at
  the end of every compositor pass into a 1125x2436 display surface. Two runs logged 24
  `maprestore copied texture N -> target T 1125x1329 load 1 store 1 clear 0.000 0.000
  0.000 0.000` lines each. The copy is rows 132..1460; the card pass is
  `scissor 0,1461 1125x975` and is followed by another restore, so the map is re-applied
  after the card pass and rows 1461+ are never covered.
- **Run 1 (display 125/126).** `passdiag target 125 status 4 mean 33.8 57.5 114.3 ...
  center 28 61 143 255 upper 33 57 130 255`; `mapreadback ... mean 32.7 57.3 130.9`;
  `D display 0/1 mean 79.0 52.9 22.5 center 130,57,33 upper 130,57,33`; `G display 0/1
  grid 4a48484b 494a4b4c 1e1e1d1e 181c1b16` (bright map rows, dark nonblack card rows).
- **Run 2 (display 158/159).** Same 24 restores; `passdiag target 159 ... center 28 61 143
  255 upper 33 57 130 255`; `mapreadback ... mean 32.7 57.3 130.9`; `D display 0/1 mean
  76.2 56.9 22.5 center 102,106,0 upper 97,101,1` (map at a different pan/zoom); `G display
  0/1 grid 4a48484b 4a4a4c4e 201d1e1e 181c1b16`.
- **Conclusion.** The map survives the card pass; the earlier single map-pass blit was
  overwritten. The card pass still runs at 1461+ and the restore leaves it untouched. The
  display raws pulled after Maps was killed show the home screen with a stale map strip, so
  they are not the test frame; the live `D`/`G` probes and the log are the evidence.
- **MAPKEEP is not needed.** Re-ran the same wait env with `SWEETMTL_MAPKEEP=0`: still 24
  `maprestore copied` lines; display 242/243 read `D display mean 76.7 55.2 22.1 center
  131,177,59 upper 130,57,33` and `G display grid 4a48474b 494b4c4c 201d1e20 181c1b16`.
  The per-pass restore alone keeps the map; the earlier run's `MAPKEEP=1` was not doing the
  work.
- **Transaction present works without wait.** With `SWEETMTL_PRESENT=transaction` (no
  `TX=0`, `MAPKEEP=0`) the compositor imported 3 frames and logged 8 `compositor pass`
  and 24 `maprestore copied` lines. Display 272/273 read `D display mean 76.9 55.8 22.6
  center 102,106,0 upper 130,57,33` and `G display grid 4a48474a 494b4b4e 1f1d1c1f
  181c1b16`; `passdiag target 273 ... center 28 61 143 255`; `mapreadback mean 32.7 57.3
  130.9`. The first presents logged `mode transaction (immediate)`, later ones
  `transaction (deferred to completion)`: wrapping the completion-thread present in a
  CATransaction is what makes the window server consume the frame.
- **Deferred present still misses the compositor (A/B only).** A minimal env with
  `PRESENT=deferred` presented eight frames but logged no `compositor import`,
  `compositor pass`, or `maprestore`; display 189/190 stayed black. It is no longer the
  default.
- **Next.** Source defaults the restore on (`9f85153`) and non-transactional drawables to
  transaction present (this commit); `SWEETMTL_MAPBLIT=0` and `SWEETMTL_PRESENT=deferred`
  restore the old paths. The installed artifact still has both old defaults, so rebuild
  via `userland`, then test a normal env (no `PRESENT`, `MAPBLIT` or `MAPKEEP`) plus a
  pan/zoom.
- **Phone.** Maps killed, `/var/local/mtl2-env` restored to `1a1e065c...` (no MAPBLIT),
  `backboardd` restarted, `/var/local/mtl2.log` and raws truncated; ~376 MiB free; battery
  25% (825/3300), external power connected but not charging. Charge before the next run.

### Maps: read the map pass target back after the draw (2026-11-30)

- **MAPBLEND never applied.** The installed artifact (`SweetMetal2` `8ad16872...`,
  `libvulkan_freedreno.dylib` `cc3ec0c6...`) compares `fc_blend_function` with
  `mov w8,#0x24` / `ccmp w22,w8` (36 decimal), but the journal prints the constant as
  `49:36`, i.e. 0x36 = 54. The `mapblend` line never fired and the map stayed black. The
  source now compares 54, but MAPBLEND is no longer a fix candidate.
- **Corrected fragment mapping.** `%2416` is the sampled image colour (after the gamma LUT),
  not the framebuffer-fetch destination; it is zero only when `fc_image_count==0`. `%77` is
  `fc_texture_function`; `%85` is `fc_dest_index`. Blend 54 is the shader's "no blend"
  sentinel (`%6816 = icmp ne i8 %79, 54`): when false, `%8456` takes `%8457 = %6886`, the
  source sample, and bypasses the blend math. For the map `%6886 = %6815 = %2416`, so the
  IR says the map draw writes the sampled map; the fault is the sample at runtime or the
  destination/attachment path.
- **Output routing.** With the map's `fc_dest_index=0`, color0 is
  `%8486 = %8468 = %8457 = %6886` (source); color1/color2 are `%279`/`%278`
  (dest_1/dest_2). The pipeline says `fc_attachment_count=2`, but pass logging only tracked
  color attachment 0, so attachment 1 is unverified.
- **Pass evidence.** The map draws go to `pass target 125/124`, which are also the display
  surfaces (`display surface 124/125`); the compositor passes logged so far are
  `load 1 store 1`, and the card is drawn after the map into the same target at
  `scissor 0,1461 1125x975`. The display probe at command-buffer completion still reads
  `mean 0.1 0.1 0.1 center 0,0,0`, so either the map pass writes black or a later operation
  wipes it.
- **New probes (source, host `clang -fsyntax-only` passes).**
  - `SWEETMTL_PASSDIAG=1`: at the end of the map pass, blit color attachment 0
    (1125x2436) to a shared buffer and log
    `passdiag target N status S mean R G B alpha A nonzero P% center ... upper ...`;
    writes `/var/local/pass-target.raw` (tight rows, 1125*4 = 4500 bytes, 10,962,000
    bytes total). If the pass has a second format-80 attachment of the same size, it reads a
    64x64 centre patch too, logs `passdiag1 target N ...`, and writes
    `/var/local/pass-target1.raw`; the map-draw line prints its `attach1` surface ID.
  - `SWEETMTL_MAPBLIT=1`: copy the bound map texture over rows 132..1460 of every display
    target after each compositor pass, bypassing the fragment shader, and log
    `maprestore copied/refused texture N -> target T WxH load L store S clear ...`;
    the status bar (0..131) and the card (1461+) are preserved.
  - The `compositor maps draw` line now includes the map pass's `load`, `store` and
    `clear` values.
- **PASSDIAG result (2026-11-30).** The probe fired once:
  `passdiag target 52 status 4 mean 31.8 60.7 127.1 alpha 255.0 nonzero 100.0% center 28 61 143 255 upper 33 57 130 255`.
  Status 4 is completed, so the map pass really writes the blue map into the display
  target. The raw files are 0 bytes, but the computed stats come from the same buffer.
- **MAPBLIT result (2026-11-30).** Eight `mapblit copied texture 99/100/101 -> target
  86/87 1125x1461` lines, then the display still reads `center 0,0,0 upper 0,0,0` and the
  same 4x4 grid. The blit is encoded at the end of the map pass, but the card pass
  (`scissor 0,1461 1125x975`) is encoded after it on the same display surface, so a later
  pass overwrites the map before scanout. A single map-pass blit cannot survive.
- **Fix tested (source).** `SWEETMTL_MAPBLIT=1` now runs `issueCompositorMapRestore` at
  the end of *every* compositor pass whose target is a registered 1125x2436 display
  surface, not just the map pass. It re-blits the last map texture into rows 132..1460 after
  the card pass (and any later pass), so the status bar (0..131) and the card's rows are
  never covered. It logs
  `maprestore copied/refused texture N -> target T WxH load L store S clear ...` for the
  first 24 restores. Host `clang -fsyntax-only` passes.
- **Test (completed 2026-11-30).** Built via `userland`, installed over Wi-Fi with
  pull-back verification, set `SWEETMTL_MAPBLIT=1` (kept `DESTFIX=1`, `MAPDIAG=1`,
  `MAPREADBACK=1`, `PASSDIAG=1`), truncated `/var/local/mtl2.log` and the old raws,
  restarted `backboardd`, launched Maps, pulled the log. Success = the `D display` rows
  show map `center`/`upper` and the `G display` grid is bright in the map rows, with the
  card still at rows 1461+. The `maprestore` lines also reveal the card pass's
  `load`/`store`/`clear`. Result: 24 `maprestore copied` lines per run, the card pass is
  followed by a restore, and both runs read map colour in the display probes; see the
  section above. The card pass is not a resolve pass.

### Maps: the map frame is presented, then a grey clear replaces it (2026-11-29)

> **Superseded (2026-11-29):** the MAPKEEP artifact ran; the present order was all map-like
> and the display stayed black. See the section above.

- **Build tested.** `8d5aadc` installed over Wi-Fi after pull-back verification: `SweetMetal2`
  `0ffe3ea7...` (21,688,000 bytes) and `libvulkan_freedreno.dylib` `8251bf22...`
  (17,294,896 bytes). The pipeline caches (`/var/local/m2v-cache/backboardd/v1`,
  `/var/local/m2v-cache/Maps/v1`) were renamed aside before `backboardd` restarted, so the
  `destfix` line fired on a fresh map specialization.
- **DESTFIX works.** `backboardd` logged
  `destfix fixed_frag_lph_cph fc_dest_count 0 -> 1`; `mapreadback status 4` read
  `mean 33.0 57.0 130.0` (map), and the user saw the map at launch with `PRESENT=wait`.
  The NaN theory was right.
- **The remaining black is a present-order problem, not the shader.** With
  `PRESENT=wait` the app presents eight frames and then goes idle (Maps CPU stops at
  4.07 s, `backboardd` keeps redrawing). The present order is
  `119(grey) 120(grey) 119(grey) 121(map) 120(grey) 119(grey) 121(map) 120(grey)`.
  The compositor imports `121` with mean `124.2 63.5 32.4` (map) and `119/120` with
  mean `47.0 45.0 43.0` (the `VKMapView` backing colour, linear `0.024 0.026 0.028`).
  The last present is grey, so the layer's image queue ends on the clear and the display
  is black. `VKMapView` owns a `CABackingStore` at 1125x2436 with that same grey, so the
  grey frames are the app clearing the map layer to the view background, not the compositor.
- **Fix under test: `SWEETMTL_MAPKEEP=1`.** In `presentDrawableDirect` (wait mode only,
  after the command buffer completes) the frontend probes the 1125x2436 drawable with
  `surfaceMean`; a frame with mean blue > 80 is retained as `gLastMapDrawable` and presented
  normally. A later frame without map colour is not presented at all, so the layer keeps the
  last map image. Logs `mapkeep map surface N mean ...` and
  `mapkeep skip grey surface N mean ...` (first 12 each). Host `clang -fsyntax-only`
  passes. This is a test knob, not a general compositor fix: the retained drawable can still
  be recycled during a long pan, and UI-only frames on the map layer are skipped.
- **Next test.** Install the new artifact, set `SWEETMTL_MAPKEEP=1` and
  `SWEETMTL_PRESENT=wait`, truncate `/var/local/mtl2.log` and the display/drawable raws,
  restart `backboardd`, launch Maps. Success = the map stays filled after the location
  alert, with the card at row 1461. Then pan and check whether the map tracks the gesture
  or the kept frame goes stale.

### Maps: the map draw's `fc_dest_count=0` turns its output into NaN (2026-11-29)

- **New observation.** With `ONLYMAP` (and, per the user, with every other configuration) the
  panel shows a horizontal band of map that moves down while touching. The compositor imports
  the map drawable with mean `124.8 62.9 32.4` and draws it full-screen into display targets
  264/265, yet the display dumps are black. The sampled image is therefore correct and the
  fragment output is what is wrong.
- **The shader's own predicate.** The map specialization
  (`PBGRAXm_TimgA2Xhf_Ixrg`, `fixed_frag_lph_cph`) carries `fc_dest_count=0`,
  `fc_dest_index=0`, `fc_memoryless_index0=0`, `fc_memoryless_index1=0` and
  `fc_framebuffer_fetch=1`. In `_GLOBAL__sub_I_ogl_metal_uber.metal`, that exact combination
  makes `has_dest_0` false: the `dest_index==0` branch tests
  `dest_count != 0 || memoryless_index0 == 1`, falls through to
  `memoryless_index1 == 1`, and all three are false. The fragment function then selects
  `splat (half +qnan)` for output 0 (`%220`), and the framebuffer-fetch path returns it
  (`%280 = %220`, `%278 = %226`). The visible card pipeline uses the same fragment function
  with `fc_dest_count=1`, so its `has_dest_0` is true and its output is real colour.
- **The app really sets 0.** The journal's `S` lines show 8,160 `fixed_frag_lph_cph`
  specializations with `fc_dest_count:49:00` and 2,705 with `:49:01`; the map's exact
  constant set (image_function0=1, has_image_0A=1, texture_function=1, dest_count=0) is the
  one above, not a runtime default.
- **Fix under test.** `NativeBridgeMetalFrontend.mm` now rewrites `fc_dest_count` 0 -> 1
  only for `fixed_frag_lph_cph` specializations with `fc_image_function0=1`,
  `fc_has_image_0A=1`, `fc_texture_function=1` and `fc_dest_count=0` (the map's exact
  combination), gated by `SWEETMTL_DESTFIX=1`. Every other specialization keeps its
  constants. Host `clang -fsyntax-only` against the macOS SDK passes.
- **Next test.** Build/install this frontend, set `/var/local/mtl2-env` to the block below
  (`ONLYMAP=0` so the other layers composite normally), truncate `/var/local/mtl2.log` and
  the old display/drawable raws, restart `backboardd`, launch Maps, then pan. Success = the
  map fills rows 132-1460 with the Favorites card at 1461+. If the area is still black, the
  next build adds a `MAPTARGET` readback of the pass target immediately after the map draw
  to separate "draw wrote black" from "a later pass erased it".
- **Env for the run.**
  ```
  SWEETMTL_DUMP_DISPLAY=1
  SWEETMTL_DUMP_DRAWABLE=1
  SWEETMTL_PRESENT=immediate
  SWEETMTL_TX=0
  SWEETMTL_LAYERS=1
  SWEETMTL_SNAP=1
  SWEETMTL_COMPOSITOR=1
  SWEETMTL_KILLANIM=0
  SWEETMTL_KILLGEOM=1
  SWEETMTL_SNAPEVERY=0
  SWEETMTL_HOLD=0
  SWEETMTL_INTROSPECT=1
  SWEETMTL_CLEARBG=2
  SWEETMTL_COMPDUMP=0
  SWEETMTL_MAPVERT=0
  SWEETMTL_MAPDIAG=0
  SWEETMTL_MAPREADBACK=0
  SWEETMTL_COMPOSITOR_ONLYMAP=0
  SWEETMTL_DESTFIX=1
  SWEETMTL_CONTEXTFIX=0
  SWEETMTL_SHEETFIX=0
  SWEETMTL_TREE=0
  SWEETMTL_VIEWS=0
  ```
- **Phone state before this run.** Maps 5832, `backboardd` 5705, `SpringBoard` 5707; the
  ONLYMAP env is still installed and `/var/local/mtl2.log` and the display raws were not
  truncated after that run; battery last seen 29%, `IsCharging=No`. Kill Maps and truncate
  the log and old raws before installing.

### Maps: the map quad is at 2544, and the next build measures the draw's real state (2026-11-29)

- **The "map quad at 1392" finding was a misread; the map quad is at shared-buffer offset
  2544.** The trace dumps 128 bytes from the *last* vertex binding, which at the map draw was
  index 3 (the texture matrix) at 1376, so the floats after the 16-byte matrix at 1392 looked
  like a map quad. They are not: positions `(-112.5,-243.6)-(1237.5,2679.6)` are the map
  layer's 10% overscan background, and its texcoords are uninitialised (`v0 (0,0.5)`,
  `v1 (0,0.5)`, `v2 (0.333,0.5)`, `v3 (nan,nan)`). Scanning the same `compositor-vb3.raw` for
  a quad with a real 2D UV rect found the map image quad at **absolute 2544** (file offset
  1168): positions `(0,0) (1125,0) (1125,2436) (0,2436)`, texcoords
  `(0,0) (1,0) (1,1) (0,1)`, colour `(1,1,1,1)`. The MVP at index 2 offset 176 is the
  orthographic matrix for that quad (`2/1125`, `-2/2436`), so the map draw is geometrically
  the full screen.
- **The map pipeline and vertex layout are now pinned.** The map draw uses
  `com.apple.coreanimation.draw.PBGRABsovXm_TimgA2Xhf_Isrc` with
  `fc_texture_function=1`, `fc_has_image_0A=1`, `fc_image_count=1`,
  `fc_texcoord_count0=1`, `fc_texcoord_count1=0`, `fc_has_lod_bias=1`,
  `fc_plane_count0=1`, `fc_vertex_layout=0`. The vertex descriptor is
  `a0=31:0:1:48:1:1 a1=29:16:1:48:1:1 a2=29:24:1:48:1:1 a3=27:32:1:48:1:1`:
  position `float4` at 0, texcoord0 `float2` at 16, texcoord1 `float2` at 24, colour
  `half4` at 32, stride 48, all from **buffer index 1**. The texture matrix is a `float4`
  scale+offset, not a 2x2 matrix: the AIR does `uv' = uv * (m0,m1) + (m2,m3)`, and the
  bound `(1,1,0,0)` is the identity.
- **`fc_generic=0` means the fragment config buffer is not read.** `fixed_frag_lph_cph` starts
  with `has_config = fc_generic`; when it is 0 the shader selects the static
  `fc_fragment_shader_config` built from the function constants, not the 52-byte buffer 0.
  The per-draw config buffer (and any inline bytes at index 0) therefore cannot explain the
  black; the specialized constants (now logged) and the 176-byte uniforms buffer 1 are the
  state that matters. The config dump is a cross-check, not the suspect.
- **The shader slot matches the binding.** `fixed_frag_lph_cph` puts `img_tex_0A` at
  texture location index 3 and `img_samp_0` at sampler 0; the map draw binds the map
  surface at slot 3. The fragment config is buffer 0 (52 bytes), the uniforms buffer 1
  (176 bytes), `lod_bias` buffer 2; with `fc_generic=0` the config bytes are not read.
  The old `frag 0 0 0 0` trace line was only the last inline `setFragmentBytes`, not the
  config.
- **Uncommitted diagnostic build.** `phone/metal2/NativeBridgeMetalFrontend.mm` (+286/-6)
  adds, all gated and off by default:
  - `SWEETMTL_MAPDIAG=1`: at the map draw, logs the pipeline's vertex/fragment names,
    specialized constants, vertex descriptor and colour attachments; every fragment
    buffer 0..7 with its tracked offset and 192 bytes of floats; every inline fragment
    byte table; every fragment sampler's filter/address/compare/LOD fields; every texture
    slot (IOSurface id, size, format, Metal usage); every vertex buffer with its **tracked**
    offset (index 1 gets 192 bytes = four vertices); and the index buffer's values.
  - `SWEETMTL_MAPREADBACK=1`: after the map pass ends, encodes a 64x64 centre copy of the
    sampled map texture on the same command buffer and, on completion, logs the GPU mean
    next to the CPU surface mean for the same patch. A black GPU readback against a
    blue/green CPU patch says the imported VkImage (or its shadow) is black; a matching
    readback says the fault is in the fragment state.
  - `setVertexBufferOffset:`/`setFragmentBufferOffset:` are now tracked per index, and the
    old `rebindCompositorMapVertices` experiment (which would have bound the wrong data)
    is removed. `SWEETMTL_MAPREBIND` is gone.
- **Next test.** Commit/push this file, dispatch the GitHub `userland` workflow, install
  the artifact, and set `/var/local/mtl2-env` to the block below (a new `mapdiag.env`);
  `SWEETMTL_COMPDUMP=0` because the diag logs the floats and `/var/local` is tight. Before
  restarting `backboardd`, truncate `/var/local/mtl2.log` (the last run left it un-truncated,
  and the disk is ~97% full) and truncate the old `display-*.raw` files so the new dumps
  have room. Restart `backboardd`, launch Maps, wait ~90 s, pull `/var/local/mtl2.log` and
  the display raws. Success is not required for this run: the log alone decides the next fix.
  - `mapdiag vert buffer 1 ... off 2544` and four vertices `0,0 / 1125,0 / 1125,2436 /
    0,2436` mean the binding is right. `off 240` (card) or `off 1392` (overscan) means the
    app's offset never reached the draw, and the next fix is in the offset path.
  - `mapreadback cpu ... mean` blue/green vs `mapreadback status 2 mean 0 0 0` means the
    GPU image is black; fix the IOSurface import/shadow copy. Both blue/green means the
    image is fine and the fragment config/uniforms/sampler are the remaining suspects.
    CPU black with a blue/green GPU line means the CPU read ran before the app's write (or
    read a stale mapping); the GPU value is the one the shader sampled.
  - `mapdiag frag buffer 0`/`1` zeros, a missing `mapdiag frag sampler 0`, or a config
    buffer whose floats are not the layer's colour/opacity point at the runtime's
    fragment binding rather than the geometry.
  - If `mapreadback refused: ...` appears, the copy path cannot read the imported image;
    the refusal text is still evidence about the image's usage/layout. The `usage` field on
    `mapdiag frag texture 3` says whether CA even asked for transfer-source; the runtime may
    add it at import, so a low `usage` alone does not explain a refusal.
- **Env for the run.**
  ```
  SWEETMTL_DUMP_DISPLAY=1
  SWEETMTL_DUMP_DRAWABLE=1
  SWEETMTL_PRESENT=immediate
  SWEETMTL_TX=0
  SWEETMTL_LAYERS=1
  SWEETMTL_SNAP=1
  SWEETMTL_COMPOSITOR=1
  SWEETMTL_KILLANIM=0
  SWEETMTL_KILLGEOM=1
  SWEETMTL_SNAPEVERY=0
  SWEETMTL_HOLD=0
  SWEETMTL_INTROSPECT=1
  SWEETMTL_CLEARBG=2
  SWEETMTL_COMPDUMP=0
  SWEETMTL_MAPVERT=1
  SWEETMTL_MAPDIAG=1
  SWEETMTL_MAPREADBACK=1
  SWEETMTL_COMPOSITOR_ONLYMAP=0
  SWEETMTL_CONTEXTFIX=0
  SWEETMTL_SHEETFIX=0
  SWEETMTL_TREE=0
  SWEETMTL_VIEWS=0
  ```
- **Phone state before this run.** From the last `dumpmap` run: `backboardd` 1161,
  `SpringBoard` 1163, Maps 1205; display surfaces 68/69/76/79; `/var/local/mtl2-env` is
  `dumpmap.env`; `/var/local/mtl2.log` was **not** truncated after the run. Touch input still
  needs a full power-off cold boot; a warm restart is only for the launch check. Kill Maps
  and truncate the log after the test. `/var/local` is ~97% full; the new env drops the
  11 MB COMPDUMP raws.

### Maps: the cover is the map container's third full-screen leaf (2026-11-29)

- **`ea4e0429` (frame-only `=8`) installed and ran.** Artifact hashes: `SweetMetal2`
  `ea4e0429...` (21,671,424 bytes), dylib `f86f6fff...` (17,294,896), `CodeResources`
  `4617f489...` (2,042); pulled back and matched. Old `4d3b4463` bundle saved as
  `SweetMetal2.before-4d3b4463` / `libvulkan_freedreno.before-86435919.dylib` /
  `CodeResources.before-e978b96d`. `backboardd` 2965, `SpringBoard` 2967, Maps 3008; display
  surfaces 113/114/121/124.
- **The timer hid the leaves but the map stayed black.** Ticks: `hide-only tick 0 ... hidden 1`
  (the `375x734` leaf), then `tick 40 ... hidden 3` (the `321x734` leaf and both `375x443`
  leaves). The tree at 10 s/24 s shows all three `hidden 1`, the card `{{0,487},{375,325}}`
  `hidden 0`, and the MetalLayer `contents CAImageQueue(95)`.
- **The display dump is not a 132-px map strip: the top 132 px is the status bar.** Converted
  `display-113/114-clear.raw` to PNG: rows 0-131 are the blue status bar (time/signal/battery),
  rows 132-1460 are pure black, rows 1461+ are the Favorites card. The map controls (2D/3D,
  location) are visible inside the black area. The "map rows 0-131" in earlier analyses were
  the status bar, not map.
- **The huge 1125x2436 layers are transparent shadows, not the cover.** The 24 s tree shows
  both huge layers and the two `375x443` leaves carry the monochrome color `( 0 0 )` (gray 0,
  alpha 0). Hiding them cannot change the display. The black region is exactly y=44..487
  (rows 132-1460), and the card starts at y=487.
- **The real cover is the third sublayer of the map content container.** The map content
  container (`CALayer {{0,0},{375,812}}`, `masks 1`, `subs 3`) has, back-to-front: the map
  hosting layer (`_MKMapLayerHostingLayer` → `VKMapView` → `MetalLayer`), the huge tile layer
  (`178068x178068`), and a third full-screen `CALayer {{0,0},{375,812}}` with `subs 0`,
  `bg none`, `contents none`, `opaque 1`. The third leaf draws over the map. It is not at
  y=44 and not huge, so `=8`/`=9` never touched it. The map controls (a sibling of the map
  content container) and the card (a separate branch at y=487) are above it and survive.
- **New modes.** `=10` makes the sheet's presentation container and its private `dimmingView`
  transparent and logs `sheet pc ... container ... dimming ... presented ...`; `=12` hides the
  map container's third full-screen leaf (and the y=44 leaves) and logs `sheet timer hid map
  overlay ...`; `=11` does both. `=8`/`=9` remain as controls. `SWEETMTL_VIEWS=8` dumps the
  UIView tree, the VC chain and detents, and the map view's insets at 10 s and 24 s.
- **Next test.** `sheetfix10.env` (`SHEETFIX=10`, `TREE=12`, `VIEWS=8`). Install, restart
  `backboardd`, launch Maps, freeze display 0/1 at ~50 s and ~90 s. Success = both buffers
  show the map in rows 132-1460 and the card at 1461+. The log's `sheet pc ... container ...
  dimming ... presented ...` line names the presentation container; the view dump names the
  cover view. If the area is still black, switch `/var/local/mtl2-env` to `sheetfix11.env`
  (both fixes) and rerun; then `sheetfix12.env` (overlay leaf only). The env switch needs only
  a `backboardd` restart, no rebuild.
- **Phone state after this run.** Maps 3008 killed, `/var/local/mtl2.log` truncated, all
  `/var/local/display-*.raw` and the old maps/oslog dumps truncated; 777 MiB free.
  `/var/local/mtl2-env` is `sheetfix8.env`; the next install replaces it with
  `sheetfix10.env`.

### Maps: hiding the black sheet leaves reveals the full map; keep them hidden (2026-11-29)

- **`e5293c16` (timer build) installed and `SHEETFIX=7` ran.** Artifact hashes: `SweetMetal2`
  `e5293c16...` (21,654,912 bytes), dylib `8c2fffa3...` (17,294,896 bytes), `CodeResources`
  `737b41bf...` (2,042 bytes); all pulled back and matched. Old bundle saved as
  `SweetMetal2.before-27819503` / `libvulkan_freedreno.before-6162ca6d.dylib` /
  `CodeResources.before-5cb8a00f`. `backboardd` 1549, `SpringBoard` 1551; display surfaces
  69/70/77/80.
- **Timed run.** `backboardd` restarted at t0; Maps launched with `openapp com.apple.Maps`
  at t0+40 s (PID 1592). The 40 s display-dump gate put one dump at t0+50 s (hide phase) and
  one at t0+90 s (clear phase); the files were frozen at t0+62 s and t0+102 s. The timer
  logged `sheet timer hide depth 5 index 1 CALayer frame {{0, 44}, {375, 734}}` at tick 0 and
  `sheet timer clear depth 5 index 1 CALayer frame {{0, 44}, {321, 734}} cleared 0` at tick 48.
- **Hide phase: one scanout buffer is a full-screen map.** `display-70-hide` is map-like from
  row 0 to ~2000 (overall mean `51.7 35.5 27.0`, no near-black row); `display-69-hide` is the
  old strip (map rows 0-131, black below). The two buffers disagree because only one got the
  post-hide composite. This is the first direct proof that the map layer is full-screen and
  that the sheet container is the cover.
- **Clear phase: the strip is back on both buffers.** `display-69-clear` and
  `display-70-clear` are identical: map rows 0-131 (mean `130.1 57.0 33.0`), black rows
  132-1400, card rows 1400+ (mean ~`53 47 47`). The clear branch unhid the `321x734` leaf and
  cleared 0 descendants, so the black returned.
- **The cover is three black leaf layers sharing one `CGColor`.** With `SWEETMTL_TREE=12`
  (env-only rerun, Maps 1746) the tree at 24 s shows:
  - depth 7 `CALayer` `{{0, 44}, {321, 734}}` `subs 0`, `bg <CGColor 0x28300a940>` (the leaf
    the timer matched; `hidden 1` during the hide phase),
  - depth 9 and depth 8 `CALayer` `{{0, 44}, {375, 443}}` `subs 0`, same `CGColor`,
  - depth 5 `CALayer` `{{0, 487}, {375, 325}}` `bg none` `subs 4` (the card),
  - depth 8 `CALayer` `{{10, 54}, {355, 423}}` `subs 1` (sheet content, not a leaf).
  The shared color is `<CGColor 0x28300a940>` (monochrome, components `( 0 0 )`). The card
  is a separate branch at `y=487`, so hiding the `y=44` leaves does not touch it.
- **`4d3b4463` (color-filtered `=8`) installed and ran; it captured nothing.** Artifact
  hashes: `SweetMetal2` `4d3b4463...` (21,671,424 bytes), dylib `86435919...` (17,294,896),
  `CodeResources` `e978b96d...` (2,042); pulled back and matched. Old `e5293c16` bundle saved
  as `SweetMetal2.before-e5293c16` / `libvulkan_freedreno.before-8c2fffa3.dylib` /
  `CodeResources.before-737b41bf`. `backboardd` 2390, `SpringBoard` 2392, Maps 2435; display
  surfaces 94/95/102/105. The timer logged `sheet timer hide-only tick 0 color nil hidden 0`
  and `tick 40/96` the same; the display stayed the strip
  (`grid 1210101b 00000000 ...`). With the old present-driven clear skipped for `=8`, the
  `321x734` container's own `backgroundColor` is `none` (the black is the backdrop, not the
  container color), so there was no color to match. The tree at 24 s confirms it: container
  `bg none`, the two `375x443` leaves still carry the black `CGColor`. The frame is the
  discriminator, not the color.
- **`=8` (frame-only) ran; superseded by `=9` above.** Every 250 ms the timer walked the
  window tree from the root and set `hidden=YES` on every leaf at `y` 40-100, width >= 300,
  height >= 200, regardless of color. That was the `321x734` container plus both `375x443`
  leaves; the `y=487` card was excluded and the `355x423` sheet-content layer is not a leaf
  (`subs 1`). It never unhid. `gSheetTimerMapLayer` is refreshed on every present, so the walk
  follows the map layer. Logs `sheet timer hid leaf ...` (first 16) and `sheet timer hide-only
  tick ... hidden N` at ticks 0/40/96. `SWEETMTL_TREE=12` still dumps the tree at 10 s and
  24 s. The old present-driven clear is skipped for `=7`/`=8`/`=9`.
- **Test `sheetfix8.env`.** Install, restart `backboardd`, pre-create the display dumps 0666,
  launch Maps, freeze display 0/1 at ~50 s and ~90 s (both after the hide; the gate is 40 s).
  Both scanout buffers should show the map, with the card at `y=487` intact. Pull the log and
  check `hidden 3` and the tree; the `375x443` leaves should be `hidden 1` at 24 s.
- **Phone state after the `=8` run.** Maps 2435 killed, `/var/local/mtl2.log` truncated, the
  six hide/clear display raws truncated (and the 105 placeholder created); 750 MiB free.
  `/var/local/mtl2-env` was `sheetfix8.env` (`SHEETFIX=8`, `TREE=12`).

### Maps: the cover lands after the last present; the fix must run on a timer (2026-11-29)

- **`dd6fcdb` installed and `SHEETFIX=2` ran.** Artifact hashes: `SweetMetal2`
  `27819503...` (21,654,416 bytes), dylib `6162ca6d...` (17,294,896 bytes), `CodeResources`
  `5cb8a00f...` (2,042 bytes); all three pulled back and matched. `backboardd` 495,
  `SpringBoard` 497, Maps 562; display surfaces 30/31/38/41.
- **The present-driven hide did not fix the strip.** The log has one
  `sheet cover hidden depth 5 index 1 CALayer frame {{0, 44}, {375, 734}}` at the first
  present, and the sibling dump then shows `hidden 1`. Display 30/31 still have the map only
  in rows 0-119 (`68.0 30.0 17.8`) and black below; the sheet and controls are normal.
- **The map appears, then the cover arrives later.** The display probes show the launch
  alert first (`52.3 51.6 51.5`, upper `227`), then the map (`display 1` upper `68,30,17`),
  then black (`upper 0,0,0`) a few seconds later. The app presents 0-7 and then stops
  (`present 7` is the last; only `nextDrawable` lines follow). The sheet presentation's
  commit lands after the last Metal present, so a fix that runs only from the present hook
  never sees the final container. This also explains why hiding at present 0 looked like a
  no-op: the layer that covers the map is committed after the fix's last chance to run.
- **The map does reach the window server.** The compositor imports a full-size app drawable
  with a map mean (`compositor import 2 id 45 ... mean 50.3 25.6 13.1`); the visible strip is
  the top of that frame, not a separate 44-pt render. The map-likeness filter (`mean[0] > 80`)
  misses this dim map, which is why the `maps draw` lines are the bright launch snapshot.
- **`SHEETFIX=7` + timer ran; superseded by `=8` above.** `startSheetFixTimer` captures the
  map layer at the first present and runs `sheetTimerTick` every 250 ms for 150 s. Ticks 0-47
  (12 s) hide the matched `375x734` sibling; tick 48+ unhides it and clears the
  background/contents/opaque of every full-container-size (`>=300x600`) descendant. The hide
  phase showed the full map in one scanout buffer; the clear phase brought the strip back.
  `SWEETMTL_TREE=8` dumps the layer tree from the window root at 10 s and 24 s. Test env
  `sheettimer.env`; freeze display 0/1 at ~10 s (hide phase) and again at ~25 s (clear phase).
- **Phone cleanup after the run.** Maps killed (562), `/var/local/mtl2.log` truncated, the
  frozen display raws truncated; 876 MiB free. `/var/local/mtl2-env` was `sheetfix2.env`;
  the next install replaces it with `sheettimer.env`.

### Maps: the cover is the sheet container above the map, not the map clip (2026-11-28)

- **`CONTEXTFIX=2` ran; there is no remote map context to fix.** Installed `1d19f3ad85fd...`
  (source `ed10e91`) and ran `contextfix2.env`. `context fix` never fired. The 54
  `context small` lines are all 375x44 / 375x36 status-bar and backdrop layers with no
  contents. The context tree is the app's own window: root `UIWindowLayer` 375x812, and the
  map branch ends at a depth-10 `_MKMapLayerHostingLayer` 375x812 with one sublayer. The
  walk stops at depth 10, so VKMapView/MetalLayer (depths 11-12) were never logged, but the
  window root and the hosting layer are full-screen. Drop the remote-root theory.
- **The screen is the map only in the 44-pt status bar area.** `display-138-frozen.raw`
  rows 0-131 are a map (`mean 130.6 57.0 33.8`); rows 132+ are black; the bottom sheet is
  normal. The PNG `display-138-bgra.png` shows the blue map behind the status bar, black
  below it, and the map controls and bottom sheet drawn on top of the black. Display 146 is
  an unrelated grayscale vertical gradient (119 -> 0), a stale/other display target.
- **The black cover starts at y=44, not y=0.** The app-side sibling dump at chain depth 5
  has, above the map branch (index 0), a `CALayer frame {{0, 44}, {375, 734}}` (index 1) --
  exactly the covered region. It is the bottom-sheet container; on this stack its backing
  store is opaque black, so it hides the live map while the sheet and controls (its
  sublayers) draw normally. This is the strongest cover candidate so far. The earlier
  full-screen map draw at vertex offset 1376 still targets the display; the 1125x132 quad
  at offset 928 is the 44-pt status-bar backdrop, not the map layer.
- **Next build `dd6fcdb`: `SWEETMTL_SHEETFIX`.** `=2` hides the 375x734 sibling above the
  map branch (diagnostic: the map should fill the screen, the sheet disappears); `=1`
  clears its background, contents and `opaque` instead (keeps the sheet). The build also
  flushes the `CATransaction` after the snap (`+[CATransaction flush]`) so a nested
  transaction cannot leave the render server at the launch geometry, and the compositor
  `maps draw` line now includes the pass target and vertex offset.
- **Test order.** Install, set `sheetfix.env` with `SHEETFIX=2`, restart `backboardd`,
  pre-create the new display dumps, open Maps, wait, freeze/pull display 0/1. If the map
  fills the screen, the sheet container is the cover; then test `SHEETFIX=1` to keep the
  sheet. If `SHEETFIX=2` changes nothing, the cover is server-side and the next step is the
  render server's layer tree, not the app's.
- **Phone state after the `CONTEXTFIX=2` run.** `backboardd` 2733, `SpringBoard` 2735,
  Maps 2767; display surfaces 138/139/146/149; 1.0 GiB free; `/var/local/mtl2-env` is
  `contextfix2.env`; `run1.log` is 151,525 bytes. The local frozen raws and PNGs are in
  `/private/var/folders/.../cepheus-install-1d19f3ad/`. Kill Maps and truncate the log
  before the next install.

### Maps: the remote context root is full-screen; `MAINSNAP` does not fix the strip (2026-11-28)

- **`0a267fb` installed and the context diagnostic ran.** `_MKMapLayerHostingLayer` (depth 2)
  has `context <CAContext: ...>`; its `layer`/root is a `UIWindowLayer` at 375x812, and the
  context tree is 375x812 down to depth 6. The remote-root hypothesis is dead: the remote
  window root is not 44 pt. The context's depth-6 layer has five sublayers; the map layer
  inside that remote tree is the remaining suspect. `logHostingContextLayer` stopped at
  depth 6, exactly before those sublayers.
- **`MAINSNAP=1` does not fix the strip.** On the `mainsnap.env` run (display surfaces
  91/92/99), the display 91/92 probe is `mean 32.0 24.1 21.6 center 0,0,0 upper 0,0,0`;
  the 4x4 grid is `1110101b 00000000 1d1c1c1c 353a332a` (top row map, second row black).
  The main snap logged phase 0 `359x796` and phase 1 `367x804`: it captured the map view
  after the completion-thread snap had already shrunk it, so it restored 367x804 instead
  of 375x812. It also briefly changed the MetalLayer drawable to 1101x2412. Do not use
  `MAINSNAP=1` as a fix.
- **Freeze a display dump before pulling it.** `backboardd` rewrites `display-*.raw` every
  40 s; `scp-get.py` stalls if it reads during a rewrite. `rename` the file to
  `display-<id>-frozen.raw` first, then pull the frozen copy. This worked for
  `display-72-frozen.raw` (11,225,088 bytes).
- **Next build: `CONTEXTFIX=2`.** `logHostingContextLayer` now walks to depth 10 and logs
  `bg`/`opaque`. `fixHostingContextLayer` walks the context tree on the first eight
  presents and, with `SWEETMTL_CONTEXTFIX=2`, resizes any small (<100 pt) map-like layer
  (`CAImageQueue` contents or `CAMetalLayer` class) to the host bounds; it logs every
  small layer it sees (`context small`) and every resize (`context fix`). `CONTEXTFIX=1`
  is unchanged. Test: install, `contextfix2.env`, truncate the log, restart
  `backboardd`, pre-create the new display IDs, open Maps, wait for the map, freeze/pull
  the display dumps, and check the grid. If the log shows the 36-pt layer but `context
  fix` does not appear, the layer is not map-like by the current test; use the `context
  small` line to target it in the next build.
- **Phone state after the `MAINSNAP` run.** `backboardd` 2211, `SpringBoard` 2213, Maps
  2241; display surfaces 91/92/99; 961 MiB free. `/var/local/mtl2-env` is `mainsnap.env`;
  the `mainsnap-run.log` is 129,788 bytes. Maps is still running; kill it and truncate
  the log before the next install.

### Maps: a cold boot still clips the map to 44 pt; the app drawable is full-screen (2026-11-28)

- **The phone was not offline.** The earlier "phone went offline / low-battery shutdown"
  note was wrong: it had only dropped Wi-Fi and returned at the same boot (`backboardd`
  3259, `SpringBoard` 3261, 876 MiB free). The user then rebooted it; the current boot is
  `backboardd` 58, `SpringBoard` 25, Maps 329, display targets 2/3/10/13.
- **Cold boot reproduces the strip.** After the reboot, `compositor-2.raw` (display target
  2) has map/status-bar content only in rows 0-132 and black below; the Maps bottom sheet
  and status bar are normal. The PNG (`coldboot-compositor-2.png`) shows the map area
  black except the top 44 pt. The app drawable is a full-screen map (`mean 124.7 62.8
  32.4`), the app-side chain is 375x812 at every depth, and snap phase 0/1 ran
  (`367x804 -> 375x812`). A cold boot does not clear the render server's 44-pt copy.
- **The map draw still has two geometries.** `COMPDUMP`/`MAPVERT` on the cold boot show
  the first map draw at vertex-buffer offset 928 with a 1125x132 quad (the launch/first
  frame), then the live draws at offset 1376 with the full-screen overscan quad
  `(-112.5,-243.6)..(1237.5,2679.6)`. Both bind the app drawable at slot 3 and target the
  display surface; the scissor is full-screen `0,0 1125x2436`. The display target still
  ends up with only 132 rows of map, so a later draw or the per-layer transform, not the
  scissor, is the clip.
- **`ONLYMAP` result (warm boot before the reboot).** With `COMPOSITOR_ONLYMAP=1` the
  screen was full black; a fast pan produced only a flashing stripe that disappeared.
  Display dumps were black, so the map draw's output is the strip, not a separate cover
  that `ONLYMAP` removed. The map-likeness filter (`mean red > 80`) is flaky on the dim
  launch map, so the stripe was intermittent.
- **Current hypothesis.** `_MKMapLayerHostingLayer` (depth 2) is the remaining outlier:
  the app-side layer is 375x812, but the render server may be compositing a remote
  context/root layer that is still 44 pt (the status-bar height). The app-side snap walks
  only the local superlayer chain, so it cannot resize the remote context.
- **Next diagnostic/fix build.** Log the hosting layer's class hierarchy, `contextId`,
  `context`, and the `CAContext` root layer bounds; add `SWEETMTL_CONTEXTFIX=1` to resize
  a 44-pt remote root layer to the host bounds, and `SWEETMTL_MAINSNAP=1` to repeat the
  two-phase geometry nudge on the main queue with `layoutIfNeeded` (the completion thread
  may not trigger the app's layout). Test `CONTEXTFIX` and `MAINSNAP` separately.
- **Build `70a8759`.** Adds `logHostingContext` (under `INTROSPECT=1`) plus the
  `SWEETMTL_CONTEXTFIX=1` and `SWEETMTL_MAINSNAP=1` knobs. Run diagnostic-only first: the
  log should name the hosting layer's class chain, `contextId`, and the `CAContext` root
  bounds. If the root is 44 pt, test `CONTEXTFIX=1`; if the context is absent or already
  375x812, test `MAINSNAP=1`. Install with the Wi-Fi `scp-put.py`/`rename` sequence, kill
  Maps, truncate `mtl2.log`, restart `backboardd`, open Maps, then pull the log and
  `compositor-*.raw`.
- **`70a8759` installed; the hosting layer has a `context`, not a `contextId`.** The build
  loaded (`Turnip Adreno 640`, `backboardd` 971). At the first Maps present the log shows
  `_MKMapLayerHostingLayer` at depth 2, a plain `CALayer` (not a `CALayerHost`), with
  `context <CAContext: 0x281d9d2d0>` and no `contextId`. The installed diagnostic returned
  early at the missing `contextId`, so the root layer was not dumped. The app-side chain is
  still 375x812 at every depth; snap phase 0/1 ran and the drawable is 1125x2436.
- **Build `b9f619f`.** Uses the `context` object directly instead of `contextWithId:`, logs
  the `CAContext` description, `contextId`/`slotId`/`valid`, the `layer`/`rootLayer`/`root`
  candidates and their bounds, and the hosting class's ivars plus context/geometry method
  names. `SWEETMTL_CONTEXTFIX=1` still resizes a <100 pt root to the host bounds;
  `SWEETMTL_MAINSNAP=1` remains for the main-queue nudge. Run diagnostic-only first.
- **`0a267fb` fixes the build failure.** `CGRectZero` is not visible through this file's
  includes on the runner (`NativeBridgeMetalFrontend.mm:2646: use of undeclared identifier`);
  the candidate-bounds code now uses a literal `CGRect` zero. The Turnip build succeeded;
  the frontend compile stopped at this one error, so the next run will show whether the
  rest of the new diagnostic compiles.
- **Phone state after the `70a8759` run.** `backboardd` 971, `SpringBoard` 973, Maps 1001;
  `/var/local/mtl2.log` 125,906 bytes; 795 MiB free. Maps is still running; kill it and
  truncate the log before installing `b9f619f`.

### Maps: the filesystem was full; the new diagnostics load and the app tree is clean (2026-11-28)

- **`d4b840d` installed (2026-11-28).** `SweetMetal2` `9e5e8b39...` (21,637,440 bytes),
  dylib `9383a286...` (17,294,896 bytes), `CodeResources` `ab18381a...` (2,042 bytes),
  Info.plist unchanged `82f7230b...`; all four pulled back and matched. The build adds the
  every-depth sibling dump, `logAppWindows`, `SWEETMTL_MAPVERT=1` and
  `SWEETMTL_COMPOSITOR_ONLYMAP=1`.
- **The 16 GiB data partition was 100% full.** After the install, `mtl2.log` stayed 0 bytes,
  `m2v-cache/*/pipelines.log` stopped at pre-install mtimes, SpringBoard crash-looped (PIDs
  2852/2861/2866/2872/2879/2885), `openapp` returned XPC errors, and Maps logged
  `Failed to write`/`NSPOSIXErrorDomain Code=28` (ENOSPC). `/bin/df -h` showed
  `/dev/ufsroot0 16Gi 16Gi 0Bi 100%`. The accumulated install backups were the cause:
  `/var/local/bin` 754 MiB (old `SweetMetal2.*` and `libvulkan_freedreno.*`), the bundle
  354.5 MiB, and `/var/local` display dumps 419.9 MiB.
- **Fix: truncate backups in place with `scp0`.** Kept `SweetMetal2.before-414a82ea` and
  `libvulkan_freedreno.before-36ccfec2` (the `e315cdc` pair) and the active files; truncated
  36 old files in `/var/local/bin` and 17 in the bundle. Free space went 0 -> 662 MiB ->
  939 MiB. Old `display-*.raw` dumps and `drawable.raw` were then truncated to 0 bytes (the
  files stay, so the dumper can still write them).
- **The new build is healthy once there is space.** After `backboardd` 3259 / `SpringBoard`
  3261 came up, `mtl2.log` logged the env, `device Turnip Adreno (TM) 640`, and display
  surfaces 161/162/169. The empty log was disk-full, not a bad artifact.
- **The app tree has no cover.** Maps 3322 (launch, no touch): key window
  `EventSourceWindow` 375x812; `UIWindowLayer` 375x812; the whole chain is 375x812 at every
  depth. Siblings: depth 3 index 1 is an empty 268435456x268435456 `CALayer`; depth 5 index
  3 is the 375x44 black status-bar layer; no sibling with map contents sits above the map.
- **The compositor has the app's map.** It imports surface 177 with mean `68.2 48.5 40.4`
  (map-like, dim) and traces a full-screen `tex 177` draw, scissor `0,0 1125x2436`. A
  separate 1125x132 no-texture quad is the status bar, not the map. At launch (alert still
  up, no touch) display 161/162 are top-132 blue `36.6 60.2 132.1`, rows 132+ dark/black;
  the app drawable 177 is a dim map. The `surfaceLooksLikeMap` threshold is red > 80, so
  `MAPVERT`/`ONLYMAP` will not catch this dim launch map; after Allow/pan the live map is
  ~126 red and will be caught.
- **Next: interactive `ONLYMAP` run.** Charge the phone (14%, `IsCharging=No`) and cold boot
  it (touch needs a full power-off). Then set `COMPOSITOR_ONLYMAP=1`, truncate the log,
  launch Maps twice, tap `Allow While Using App`, pan, and pull the log plus the display
  dumps. A full-screen map means a later non-map draw covers the map; a 132-px strip means
  the map quad itself is clipped.
- **Phone went offline after the MAPVERT pull (2026-11-28).** The cleanup command (kill
  Maps, truncate the old display dumps, truncate `drawable.raw` and `mtl2.log`, read `df`
  and the battery) was interrupted, then `ssh` reported `Host is down`. Battery was 14%
  with `ExternalConnected=Yes`, `IsCharging=No`, so a low-battery shutdown is the likely
  cause. The last confirmed state: Maps 3322, `backboardd` 3259, `SpringBoard` 3261,
  display surfaces 161/162/169, `/var/local/mtl2.log` 119,605 bytes, 939 MiB free. The
  cleanup may have truncated some display dumps before the shutdown; on the next boot run
  `/bin/df -h` first and re-check the dumps.
- **Next boot checklist.** Charge with a wall charger (the PC port reports
  `IsCharging=No`), cold boot, join Wi-Fi manually in Settings, then run `/bin/df -h`,
  `psx`, and `lsdir /var/local` before the ONLYMAP run. Do not reinstall the build.
- **Live-pan run on the same warm boot (2026-11-28).** The phone reconnected without a
  reboot; Maps 3646, `backboardd` 3259, `SpringBoard` 3261. After Allow + pan, the app
  drawable is a full-screen map (mean ~`130 57 33` at the water edge) and the app-side
  chain is 375x812 with `animations none`. Display 161/162 show the map only in rows 0-131;
  rows 132+ are black, the bottom sheet and status bar are normal. The strip is a **crop**
  of the live map's top rows, not a vertical squash: over rows 0-131 the crop error is
  6374 vs 20648 for a full-map squash. Display 169 is a stale gray surface (`hash chg 0`).
  This agrees with the `8b45e0a` result that the map draw itself is full-screen; a later
  full-screen layer (the stale launch snapshot, map strip on top and black below) is the
  remaining cover.
- **Next: interactive `ONLYMAP`.** Battery is 11% but `isExtChg=1` (oslog
  `chargeLevel 11`); keep it on the charger. Set `COMPOSITOR_ONLYMAP=1`, restart
  `backboardd`/`SpringBoard`, truncate the log, launch Maps twice, pan, then pull the
  display dumps. A full-screen map means the cover is a later non-map draw; a 132-px
  strip means the map draw itself is clipped.

### Maps: app-side snaps cannot move the render server's 44-pt layer (2026-11-28)

- **`e315cdc` installed (2026-11-28).** `SweetMetal2` `414a82ea...` (21,637,504 bytes),
  dylib `36ccfec2...` (17,294,896 bytes), `CodeResources` `90cf4700...` (2,042 bytes),
  Info.plist unchanged `82f7230b...`; pull-back matched. `backboardd` 1672, `SpringBoard`
  1674; display surfaces 88/89/96.
- **Whole-chain snap does not fix the strip.** `snapLayerGeometry` now walks all 8 layers
  (0-7), including the `masksToBounds` layers 3-5. Maps 1747: after the user tapped Allow
  and panned, `layer presentation` was 375x812 for layers 0-5, `animations none`; the app
  drawable was a full map; display 88/89 still showed rows 0-131 map, rows 132+ black,
  bottom sheet.
- **`SNAPEVERY=60` does not fix the strip.** Maps 1880, env `PRESENT=immediate`, `SNAP=1`,
  `KILLGEOM=1`, `SNAPEVERY=60`, `KILLANIM=0`, `CLEARBG=2`. 29 snap cycles ran (presents
  0/1, 60/61, ... 1680/1681) during the pan; 22 presentation blocks up to present 1799;
  all 132 presentation-layer logs are 375x812, `animations none`. After the pan display
  88/89 are still rows 0-131 map (`mean 103.8 48.6 30.6`), rows 132+ black, bottom sheet
  dark; the drawable is a full map (`mean 126.2 61.2 32.7`). The user confirmed the map
  never filled the screen during the pan.
- **Conclusion.** App-side model/presentation geometry and periodic CA commits cannot move
  the render server's 44-pt copy. The clip is either in the render server's layer tree (a
  stale or remote layer) or in the compositor's per-layer quad. The compositor's map draw
  scissor is full-screen, so the quad or a later draw is the remaining suspect.
- **Next diagnostic build (local).** (a) `logLayerChain` logs siblings at every depth and
  `logAppWindows` dumps the app's UIWindow frames/scene; (b) `SWEETMTL_MAPVERT=1` dumps the
  map draw's own vertex data; (c) `SWEETMTL_COMPOSITOR_ONLYMAP=1` forces the compositor pass
  to clear and encodes only draws that bind a map-like texture — full-screen output means
  the map quad is full-screen and something else covers it, the 132-px strip means the
  layer geometry is the clip.
- **Phone.** `192.168.1.100`; Maps 1880, `backboardd` 1672, `SpringBoard` 1674; display
  surfaces 88/89/96; env currently `PRESENT=immediate`, `SNAPEVERY=60`.

### Maps: the drawable has the map; the compositor's map draw still yields a top strip (2026-11-27)

- **Build tested.** `fd52ae9` installed over Wi-Fi with pull-back verification: `SweetMetal2`
  `95168a5d...` (21,637,296 bytes), dylib `712a565a...` (17,294,896 bytes), `CodeResources`
  `ffa34f9f...` (2,042 bytes), Info.plist `82f7230b...`. `backboardd` 1451, `SpringBoard` 1458.
  Diagnostics enabled with `SWEETMTL_COMPDUMP=1`, `CLEARBG=2`, `SNAP=1`, `COMPOSITOR=1`,
  `HOLD=0`, `KILLANIM=0`, `PRESENT=wait`, `LAYERS=1`, `INTROSPECT=1`, `DUMP_DRAWABLE=1`,
  `DUMP_DISPLAY=1`.
- **The app drawable is the full map.** App surfaces 51/52 are `1125x2436`, mean
  `118.9 66.5 32.4` / `119.6 69.5 32.0`, nonblack `43005/43005`, centre `130,57,33`.
  The compositor imports 51/52 (`compositor import ... mean 130.0 57.0 33.0` /
  `119.1 69.6 31.7`) and traces the map draw sampling texture 52:
  `compositor trace indexed 6 base 0 ... tex 0,0,0,52 pipe 0x102553c60 ... scissor 0,0 1125x2436`.
  The trace's `v0..v3` are the buffer at index 3 (a transform/uniform), not the map quad.
- **The display target has map content only briefly.** At one commit display 0/1 were
  `mean 56.6 37.0 30.1 center 59,46,40 upper 71,33,20` (map present); later both were
  `mean 31.5 25.8 21.7 center 0,0,0 upper 0,0,0`. `display-35.raw` shows the status bar, a
  thin map strip at the top, a black map area and the bottom sheet. `display-35.raw` and
  `compositor-35.raw` were byte-identical in one dump, so the target content is the
  compositor's output, not a scanout copy.
- **HOLD=120 does not remove the moving band.** App map surfaces 78/79 (mean `118.6 69.9 31.2`)
  are imported; the display still shows the band. The surface handoff is not the whole bug.
- **KILLANIM=1 changed the failure.** The user saw the map stable until tapping “Allow While
  Using App”, then the middle went black. The app drawables in that run (83-87) were grey
  (`mean 47.2 45.2 43.1`), so the “stable” map was not coming from those drawables; it was
  likely the launch snapshot, and after the alert dismissed the live view was black. Display
  35/36 went from `mean 56.9 55.0 53.0` (alert) to
  `mean 29.7 25.2 21.6 center 56,44,37 upper 0,0,0` to `mean 31.6 25.8 21.6 center 0,0,0`.
  Do not use KILLANIM for the map-strip test.
- **Geometry diagnostic build `8b45e0a` installed.** Artifact hashes: `SweetMetal2`
  `404d6b5b...` (21,637,440 bytes), dylib `23e5288e...` (17,294,896 bytes), `CodeResources`
  `d522bffc...` (2,042 bytes), Info.plist `82f7230b...`. All four pulled back and matched.
  It keeps every vertex-buffer binding (indices 0-7) and the index buffer current at a draw,
  dumps `/var/local/compositor-map.raw`, `compositor-ib.raw`, `compositor-vb0..7.raw` on the
  first four map-like full-size draws (`mean red > 80`), logs `compositor map geometry/index/
  indices/vertex buffer`, and dumps the first eight presented app drawables.
- **The map draw is full-screen, not the 44 pt strip.** The map draw samples texture 125 at
  slot 3 with `scissor 0,0 1125x2436`; its vertex buffer at offset 1376 contains the 1.2x
  overscan quad `(-112.5,-243.6)` .. `(1237.5,2679.6)`, indices `0,1,2,2,3,0`. The separate
  `1125x132` quad in the trace has no map texture in slots 0-3; it is the launch snapshot layer.
  The display's map content is exactly rows 0-131 of the map surface, then black, which matches
  that snapshot strip rather than the full-screen map draw.
- **The live map dies because Maps stops presenting.** With `PRESENT=wait`, the map is fully
  visible at first; after Allow + pan the strip flashes and then the map area goes black. Maps
  presents 0-7 (surfaces 152/153/154/155/156), then blocks at the next present
  (`drawable direct present surface 154`, no `present 8`). Maps CPU time is static (blocked);
  the display settles at `mean 15.5 10.3 8.5` (status bar + snapshot strip + bottom sheet).
- **`SWEETMTL_TX=0` does not fix the hang.** It clears `presentsWithTransaction` on the
  MetalLayer (logged `cleared presentsWithTransaction on MetalLayer`, layer flag 0), but Maps
  still stops after present 7 and blocks in the same place. The CA transaction handoff is not
  the cause. `backboardd`'s GPU timing stays healthy (`commit-to-complete max 116 ms`), so the
  app's own command buffer wait is the stall.
- **Next.** Test `PRESENT=immediate` (env-only, no build) to see whether the app continues past
  the wait; if it still stops, add a command-buffer watchdog that logs the hung buffer's
  `encodedWork` (render passes, draws, pixels) and waits with a timeout.
- **Phone.** `192.168.1.100`; display surfaces 140/141/148; env currently `PRESENT=wait`,
  `TX=0`, `COMPOSITOR=0`, `COMPDUMP=0`, `CLEARBG=2`, `SNAP=1`, `DUMP_DISPLAY=1`,
  `DUMP_DRAWABLE=1`; `/var/local/mtl2.log` truncated before the test.

### Maps: CLEARBG=2 puts the map in the drawable; the compositor still shows black except a flashing patch (2026-11-27)

- **Build tested.** `b3b144b` installed over Wi-Fi with pull-back verification: `SweetMetal2`
  `1d5f41dd...` (21,637,360 bytes), dylib `72f8a234...` (17,294,896 bytes), `CodeResources`
  `44232b97...` (2,042 bytes), Info.plist `82f7230b...`. `backboardd` 59, `SpringBoard` 26.
  Both dylib paths and bundle hashes verified; rollback copies kept.
- **The two-phase snap now restores the geometry.** `snap phase 0` shrank `MetalLayer`,
  `VKMapView` and `_MKMapLayerHostingLayer` to `367x804` (position `+4`); `snap phase 1` logged
  `367x804 -> 375x812` for all three. The app's drawable sizes follow (`1125x2436`, `1101x2412`,
  then `1125x2436`).
- **Base run: the drawable is the VKMapView background, not the map.** `/var/local/drawable.raw`
  id 227 is uniform `43/45/47` (BGRA first pixel `47 45 43 255`), matching `VKMapView`'s
  background `0.0241576 0.0262412 0.028426 1`. The compositor imports it and draws it
  full-screen (`compositor maps draw indexed 6 texture 227 scissor 0,0 1125x2436`), but the
  display map area is near-black (`2-4`). `SWEETMTL_CLEARBG=1` (clear the background colour)
  changed nothing; four `cleared map backdrop VKMapView mode 1` lines logged.
- **`SWEETMTL_CLEARBG=2` (drop `VKMapView.contents`) puts real map content in the drawable.**
  `/var/local/drawable.raw` then shows the Norwegian Sea, Svalbard, `Nordkappbanken`,
  `Sentralbanken` and land/sea colours, rotated ~90°. The app presents later drawables (29/30/31)
  with means `105-130 / 57-87 / 29-60`; the compositor imports texture 30 and draws it
  full-screen. The display dump still shows black over the map area; the screen shows the sheet
  and status bar correctly and, while panning, a **flashing map patch** just above the sheet
  (photo IMG_0136). The patch is the map frame; the steady state is black.
- **First launch after a boot still dies before its first drawable.** Maps 354 crashed after
  device creation, before any drawable; no Maps crash report. The second launch (492) survived.
  This happens every boot; use the second launch for tests.
- **New diagnostic build (local, not pushed).** `NativeBridgeMetalFrontend.mm` now logs, after the
  first full-size app import:
  - per-draw `compositor trace` with the actual `setVertexBytes` quad (`v0..v3`), the bound
    fragment textures 0-3 (surface IDs), the pipeline handle, fragment bytes and scissor; the
    first 64 draws are logged, then one draw every 50 ms (cap 320) so later frames are sampled;
  - `compositor sampled` + `/var/local/compositor-sampled.raw`: the full-size texture the shader
    samples at the draw (up to 8 samples, one per second);
  - `compositor pass ... target <id> clear r g b a load <n> store <n>`: the pass clear colour and
    load/store actions;
  - `compositor display probe` + `/var/local/compositor-<id>.raw`: the display targets read after
    the command buffer's GPU completion (one round per 5 s), separating the compositor's draw from
    the scanout/present.
  Enable with `SWEETMTL_COMPDUMP=1` (files must be pre-created 0666).
- **Test plan.** Install the new artifact, restart `backboardd`/`SpringBoard`, pre-create
  `/var/local/compositor-sampled.raw` and `/var/local/compositor-<id>.raw` for the new display
  surface IDs, launch Maps (second launch), dismiss the location alert, pan for a few seconds.
  Then pull the log and the dumps: if `compositor display probe` has the map but the screen is
  black, the present/scanout is the bug; if the display target is black, read the trace for the
  map draw's quad and the draws after it (texture 0 / full-screen solid = the cover).
- **Phone state.** Maps 492 running; `backboardd` 59, `SpringBoard` 26; display surfaces
  2/3/10/12; `/var/local/mtl2-env` has `SWEETMTL_CLEARBG=2` (remove it after the test);
  `/var/local/mtl2.log` and `mtl2-bo.log` still hold the CLEARBG=2 run.

### Maps: the two-phase snap ran, but the drawable is gray and the superlayer may be the cover (2026-11-27)

- **Build tested.** `e9a47f9` installed over Wi-Fi with pull-back verification: `SweetMetal2`
  `eb0cbbfe...` (21,620,832 bytes), dylib `21455593...` (17,294,896 bytes), `CodeResources`
  `26ce522f...` (2,042 bytes). `backboardd` 3750, `SpringBoard` 3752. The `snap phase` and
  `compositor maps draw` strings were present in the installed binary.
- **The two-phase snap ran, but phase 1 was a no-op for the map layer.** `snap phase 0 0/1/2`
  shrank `MetalLayer`, `VKMapView` and `_MKMapLayerHostingLayer` from `375x812` to `374x811`;
  `snap phase 1 0/1` logged `374x811 -> 374x811` because the restore read each *superlayer's*
  bounds, which phase 0 had already shrunk. Only `_MKMapLayerHostingLayer` returned to
  `375x812`. The drawable size changed to `1122x2433` at present 1, so the app did commit a new
  geometry; the display still showed the strip.
- **The compositor's map draw is full-screen.** `compositor maps draw indexed 6 texture 198
  scissor 0,0 1125x2436 viewport 0.0,0.0 1125.0x2436.0` repeated 10 times. The scissor is not
  the 44 pt clip.
- **The app drawable is a uniform gray frame, not the map.** `/var/local/drawable.raw` id 198
  is 1125x2436, mean `47.1 45.1 43.0`; every sampled row is `43/45/47` with a faint grid. The
  compositor imports the same mean. The app is presenting a gray frame, not the blue strip.
- **The screen dump is the Maps UI over black, not a map strip.** `display-185.raw` shows the
  status bar (blue scrim, rows 0-131), the location permission alert, the search bar and the
  Favorites/My Guides sheet, with the map area near-black (rows 132-768 are 0-3; rows 816+ are
  the sheet). The blue band is the status-bar scrim, not map content. `display-193.raw` is the
  stale gray gradient. The permission alert ("Allow Maps to use your location?") was up in
  every launch and is a confounder; dismiss it before judging the map.
- **The likely cover is `VKMapView`.** Its background is near-black
  `0.0241576 0.0262412 0.028426 1` and its contents is a full-screen `CABackingStore`
  1125x2436 BGRA8888; the screen's black map area matches the background. The map layer is a
  sublayer of `VKMapView`; if the compositor draws the superlayer's background/contents after
  the sublayer, the map is hidden. `SWEETMTL_INTROSPECT=1` logged the class/desc but the
  private accessors (`buffer`, `iosurface`, ...) did not respond, so the backing store's mean
  is still unknown.
- **New build (local, not pushed).** `NativeBridgeMetalFrontend.mm` changes:
  - `snapLayerGeometry` saves each layer's own bounds/position at phase 0 and restores them at
    phase 1; the nudge is 8 pt (`367x804`, position `+4`) so the commit is unambiguous. Phase 1
    should now log `367x804 -> 375x812` for all three layers.
  - `SWEETMTL_COMPOSITOR=1` also logs up to 48 per-draw `compositor trace` lines after the
    first full-size app import: vertex buffer, offset, first 32 floats (`v0..v3`), last
    fragment bytes and scissor. This shows the map quad and the draw order, including any later
    full-screen solid draw.
  - `SWEETMTL_CLEARBG=1` sets `VKMapView.backgroundColor` to clear (via
    `UIColor.clearColor.CGColor`); `=2` also sets its `contents` to nil. `SWEETMTL_Z=1` sets
    the map layer's `zPosition` to 100. These are env knobs; no rebuild between runs.
- **Test plan.** Build and install the new artifact, restart `backboardd`/`SpringBoard`,
  pre-create the dumps for the new display surface IDs, dismiss the location alert, and launch
  Maps. Run in this order:
  1. Base + trace: check `snap phase 1` restores `375x812`, then read the trace: the map draw's
     `v0..v3` quad (full-screen vs 132 rows) and the draws after it (texture 0 / full-screen
     solid = the cover).
  2. `SWEETMTL_CLEARBG=1`: if the map fills, the superlayer background is the cover; `=2`
     tests the backing store.
  3. `SWEETMTL_Z=1`: if the map fills, the draw order/depth is the cover.
- **Decision.** If the trace shows the map quad at 132 rows, the render server still has the
  44 pt geometry; hook the render-server layer update instead of repeating app-side sets. If
  the quad is full-screen and a later full-screen solid draw covers it, fix the compositor/
  layer ordering (or clear the superlayer backdrop in the app as a workaround). If the drawable
  is gray because the map has not rendered, check the map tiles/network and the permission
  alert before treating the strip as a geometry bug.
- **Phone state.** Maps killed; `backboardd` 3750, `SpringBoard` 3752; display surfaces
  185/186/193/196; `/var/local/mtl2.log` and `mtl2-bo.log` truncated; `/var/local/mtl2-env`
  now includes `SWEETMTL_INTROSPECT=1`; the rest is the wait+snap+compositor config.

### Maps: the single-transaction snap did nothing; force two commits and log the map draw (2026-11-27)

- **Build tested.** `5210fcf` (the `CGRectMake` fix) installed over Wi-Fi with pull-back
  verification: `SweetMetal2` `5d4cafbc...` (21,620,832 bytes), dylib `633ab9f2...`
  (17,294,896 bytes), `CodeResources` `247e1e3b...` (2,042 bytes). `backboardd` 2311,
  `SpringBoard` 2313. The env was live: `env SWEETMTL_SNAP=1`, `env SWEETMTL_COMPOSITOR=1`,
  `images: SweetMetal2 0x108ca0000`.
- **App-side geometry is still correct.** `snap 0/1/2` logged `MetalLayer`, `VKMapView` and
  `_MKMapLayerHostingLayer` all at bounds `375x812`, position `187.5,406`, and
  `layer presentation` showed model and presentation `375x812`, `animations none`.
- **The single-transaction snap did nothing.** Display surfaces 139/140 still show the Maps UI
  with map content only in rows 0-131 and black from row 132 down (`display-139 mean
  20.9 23.5 30.7`, row 131 `33,57,130`, row 132 `0,0,0`); 147/150 remain the stale gradient
  (`mean 38.0 37.8 37.9`). Setting bounds to 374x811 and back to 375x812 in one
  `CATransaction` is coalesced to the final value, which equals the model value, so CA had
  nothing to commit.
- **Background/foreground does not rebuild it.** Launching Preferences and then reopening Maps
  kept PID 2375 and the strip; the live pair read a transient row 132-200 band in 139 but 140
  was still black at 132.
- **The compositor log budget was spent too early.** The 16 texture/scissor and 8 pass caps
  were exhausted by SpringBoard's startup frames. The Maps imports were logged (152/153 grey
  `mean 47.0 45.0 43.0`, 154 map `mean 130.0 57.0 33.0`) but not the scissor of the pass that
  samples them.
- **New build (local, not pushed).** `NativeBridgeMetalFrontend.mm` changes:
  - `SWEETMTL_SNAP=1` now spans two presents: present 0 commits `374x811` at position
    `+0.5,+0.5`, present 1 commits `375x812` at the exact superlayer position, each in its
    own actions-disabled `CATransaction`. `killLayerAnimations` also calls
    `removeAllAnimations` even when the app sees no keys.
  - `SWEETMTL_COMPOSITOR=1` now arms only when `backboardd` imports the first full-size
    (1125x2436) non-display surface, i.e. the app's drawable. From then on it logs 8 passes,
    16 viewport/scissor/texture calls and 16 draws, plus up to 32
    `compositor maps draw <kind> ... texture <id> scissor X,Y WxH viewport ...` lines that
    name the scissor in effect at a draw sampling the map drawable. That is the direct 44 pt
    test.
- **Test.** Install the new artifact, restart `backboardd`/`SpringBoard`, read the new display
  surface IDs, pre-create the dumps 0666, launch Maps, wait ~60 s (the dump gate is 40 s per
  surface), pull the log and dumps. Check `snap phase 0/1`, `compositor maps draw ...
  scissor`, and whether the map fills.
- **Decision.** If the two-phase snap fills the map, make it permanent (commit the
  nudge/restore pair on the first two frames, or disable the launch animation before the first
  commit). If the scissor at the map draw is `0,0 1125x132`, the render-server layer is
  confirmed at 44 pt even though the app is 375x812; then hook the render-server layer update
  (window/layer rehost or a render-server-side geometry setter) rather than repeating
  app-side sets.
- **Phone state.** Maps and Preferences were killed after the test; `backboardd` 2311,
  `SpringBoard` 2313; display surfaces 139/140/147/150; `/var/local/mtl2.log` and
  `mtl2-bo.log` are truncated; battery 88% and charging at the last check.
  `/var/local/mtl2-env` still holds the wait+snap+compositor test config.

### Maps: the visible strip is the centre of the map, so the render server has the layer at 44 pt (2026-11-27)

- **Observation.** In `immediate-88.raw` (immediate present, launch with the location alert)
  and `zoom-88.raw` (TX=0 deferred), the map appears only in the top 132 rows. The strip is
  not the top of the map: the city/country label ("Nuremberg", "SWEDEN") sits in the middle
  of the strip, i.e. it is the *centre* 132 rows of the 1125x2436 drawable. 132 rows = 44 pt
  at 3x.
- **What that means.** A `CAMetalLayer` with `contentsGravity: center` and a 1125x2436
  drawable draws the image 1:1 centred in the layer and clips to the layer bounds. A 44 pt
  layer therefore shows exactly the centre 132 rows. The app-side model layer is 375x812
  (`MetalLayer` and `VKMapView`, logged at present 0), so the render server's copy of the
  geometry is 44 pt while the app's is 812 pt.
- **Candidates.** (a) A launch layout animation (map view expanding from the 44 pt status-bar
  height to full screen) that never advances in the render server, leaving the presentation
  layer at its start value; (b) a layer-tree commit that never reached the render server, so
  its copy stayed at the initial 44 pt geometry. The app's drawable is full map in both cases.
- **Build prepared (local, not pushed).** `NativeBridgeMetalFrontend.mm` adds:
  - `SWEETMTL_LAYERS=1`: at present 0 and every 600th present, log the window frame/bounds and,
    for the drawable's layer chain, the model bounds/position vs the `presentationLayer`
    bounds/position and the `animationKeys`.
  - `SWEETMTL_KILLANIM=1`: for the first 300 presents, `removeAllAnimations` on every layer in
    the chain, snapping the render server to the model geometry. Logs what it removed.
  - `SWEETMTL_DUMP_DRAWABLE=1`: write the latest presented drawable to `/var/local/drawable.raw`
    (one fixed path; the file must be pre-created 0666) so the display strip can be compared
    with the drawable's top vs centre rows.
  - `SWEETMTL_HOLD=<ms>`, `SWEETMTL_INTROSPECT=1`, after-present `CAImageQueue` state and the
    wait-mode command-buffer log from the previous build (kept; off unless set).
- **Test.** Install the artifact, set `/var/local/mtl2-env` to `SWEETMTL_DUMP_DISPLAY=1`,
  `SWEETMTL_DUMP_DRAWABLE=1`, `SWEETMTL_PRESENT=deferred`, `SWEETMTL_TX=0`,
  `SWEETMTL_LAYERS=1`, `SWEETMTL_KILLANIM=1`, restart `backboardd`/`SpringBoard`,
  launch Maps. The deferred
  present runs after GPU completion, so the geometry test is not confounded by a mid-render
  sample. If the map fills, the frozen animation is the cause; the `layer presentation`
  lines show which layer/animation. If the strip stays, the after-present queue state
  (`displayed`/`unconsumed`) says whether the compositor consumes the drawable; if it does,
  the compositor's draw of the layer is next (log its scissor/viewport for the map draw).
- **Cold boot (same `ff53254` build, `PRESENT=immediate`).** After a power-off boot the map
  never appeared: home screen (`mean 87.4`), then the Maps UI with a black map area
  (`mean 32.6`, grid `1110101b 00000000 1d1d1c1c 3537332a`). The app presented only 8
  frames, then stopped. The 44 pt strip is therefore a transient of the map-to-black
  transition, not a stable layout; the render-server geometry log still tells the two apart.
- **Phone state.** Maps 3727, `backboardd` 3283, `SpringBoard` 3285; `/var/local/mtl2.log`
  is the live log. Maps and the test logs should be cleared before the next install.

### Maps: wait mode still leaves a black display surface; the drawable is full (2026-11-27)

- **Build tested.** `bac5d7c` (default `wait` present mode) installed over Wi-Fi with
  pull-back verification: `SweetMetal2` `39511256...` (21,603,888 bytes), dylib
  `52fa493f...` (17,294,896 bytes), `CodeResources` `00bac33f...` (2,042 bytes).
  `backboardd` 1497, `SpringBoard` 1503.
- **Wait result.** Maps logged `mode wait (waited on the app's thread)` for every
  present. The drawable probes still read the full map: `mean 106.5 109.0 105.6`,
  `nonblack 43005/43005`. The user saw no difference from `transaction`: black with a
  small map fragment.
- **Display probe.** Surfaces 54/55 briefly read `mean 28.6` after launch, then stayed
  black (`mean 15.0/15.1`, center and upper `0,0,0`). Surfaces 62/65 read `mean
  38.6/37.9`, center `26,26,25`, upper `79,78,79`; they are map-like but may be the
  stale pair. Which pair the compositor is writing is still not established.
- **Wait may not have waited.** `J completed wait` stayed 0 while the presents logged
  `wait`: `surfaceCommand(surface)` is unregistered when its command buffer completes,
  so the wait is skipped after the fact. The wait test therefore did not truly hold the
  drawable; do not treat it as a clean test of drawable reuse.
- **No texture import.** `backboardd` never logged `compositor drawable surface`; only
  the app imported its own drawables. The window server consumes the `CAImageQueue`
  directly, so the Metal import probe cannot see the handoff.
- **Diagnostics.** `d96416e` (pushed) adds `SWEETMTL_DUMP_DISPLAY=1` (the bright display
  surface to `/var/local/display-<id>-<w>x<h>-<pitch>.raw` every 10 s), the `G display`
  4x4 luminance grid, the layer's `frame`, `anchorPoint`, `contentsScale`,
  `contentsRect`, `contentsGravity`, `transform` and `masksToBounds`, the
  `CAImageQueue` size/displayed surface, a log of every other 1125x2436 surface
  `backboardd` imports, and `SWEETMTL_TX=0`. A local follow-up (not pushed) adds the
  `H display` change-hash and dumps all four surfaces in a 40 s cycle, so the black
  live pair is captured too. `NativeBridgeMetalFrontend.mm` passes a local
  `clang -fsyntax-only` against the macOS SDK.
- **Next.** If the `d96416e` artifact is already built, start with its bright-surface
  dump and `G` grids. Otherwise push the follow-up (fast-forward), run the GitHub
  `userland` workflow, install the artifact, create `/var/local/mtl2-env` with
  `SWEETMTL_DUMP_DISPLAY=1`, restart `backboardd`/`SpringBoard`, launch Maps, then pull
  `/var/local/display-*.raw` and `/var/local/mtl2.log`. Compare the `H display` hashes
  (live vs stale) and the `G` grids; if the live surface has a 1/3-size top-left map,
  fix the compositor's queue geometry/scale. If the live surface is black and the map is
  only in a stale pair, the map is a separate IOMFB/direct-display layer and the
  panel/scanout path is next.
- **Phone state.** Maps and debugserver are off; `/var/local/mtl2.log`,
  `mtl2-bo.log` and `ds.log` are truncated; `backboardd` 1497, `SpringBoard` 1503;
  battery ~50% and charging.

### Maps: the transaction unfreezes the queue, but the drawable is reused before the present (2026-11-27)

- **Build tested.** `6dbd66d` (default `transaction` present mode) installed
  over Wi-Fi with pull-back verification: `SweetMetal2` `63396132...`
  (21,603,888 bytes), dylib `a2e2039f...` (17,294,896 bytes),
  `CodeResources` `f25a8683...` (2,042 bytes). `backboardd` 885,
  `SpringBoard` 894. A 180 s debugserver capture
  (`/tmp/maps-console-txn.log`, 10,282 bytes; app log
  `/tmp/mtl2-txn-final.log`, 470,129 bytes) with the user panning and
  zooming.
- **Not grey any more, but partial.** The user saw black with a small piece
  of map above; panning flashed a piece of map in the center, never a stable
  frame. The live display surfaces 16/17 confirm it: the first sample after
  launch is `mean 49.3 41.3 29.8`, `center 51,50,47`, `upper 54,56,0` (the
  grey clear plus a map band), then every later sample is
  `mean ~15.4`, `center 0,0,0`, `upper 0,0,0` (black plus a small fragment).
  Surfaces 24/26 are the old stale pair (`38.6`).
- **The drawables are complete.** Probes at commits 620, 809, 1133 and 1781
  read the full map: `mean 104.3 108.9 45.8` through `107.2 102.0 41.7`,
  `nonblack 43005/43005`, `center 96,120,64` or `103,107,0`. The first two
  frames are the grey clear (`47.4 45.3 43.2`). The layer's `contents` is now
  `CAImageQueue(97) <CAImageQueue 0x104e52ac0>` and stays that object across
  presents; all presents are `mode transaction (deferred to completion)` from
  `callerMain 1`.
- **The compositor path is the queue, not a texture import.** No
  `compositor drawable surface` line appears in `backboardd`; the app's own
  drawable imports are the only ones (and were logged from `Maps`). The
  window server consumes the `CAImageQueue` directly, so that diagnostic
  cannot see the handoff. The `D display` probe remains the compositor-side
  truth.
- **Interpretation.** The transaction fixed the frozen handoff — the queue
  now updates and the screen changes. But our shim queues the real `present`
  to GPU completion and returns to Maps immediately; Maps then calls
  `nextDrawable` and can get the same drawable back before the window server
  has sampled it, clearing it for the next frame. The display then shows the
  cleared surface with whatever fragment had already been drawn. Waiting on
  the app's thread keeps the drawable out of the pool until the real present
  has run.
- **Fix prepared (local, not pushed).** A fifth mode, `wait`: if the
  resolving command buffer exists, `waitUntilCompleted`, then call the real
  present on the app's thread (no completion deferral, no extra
  transaction). It is the default for `presentsWithTransaction` layers;
  `SWEETMTL_PRESENT=transaction|main|immediate|deferred` still selects the
  others. The `compositor drawable surface` log is now emitted only by
  `backboardd` so the app's pre-render imports do not look like compositor
  samples.
- **Next.** Build, install, and launch Maps in the default `wait` mode. If
  the map is stable, the present lifecycle is fixed. If it is still partial,
  compare `transaction` and `main`; if `wait` stalls the UI, the GPU wait is
  too long and the next step is a bounded wait or a drawable-retain scheme.
  The display should change from the `~15.4` black fragment to the map mean
  (`~105`) in the `D display` rows.
- **Phone state.** Maps and debugserver are off; `/var/local/mtl2.log` and
  `mtl2-bo.log` are truncated. `backboardd` 885, `SpringBoard` 894. The
  phone was rebooted before this install (surface IDs restarted at 2).

### Maps: the drawable holds the map; backboardd's output freezes on the first grey frame (2026-11-27)

- **Build tested.** `4a486b9` + `6c4f00f` (the presented-drawable, layer-chain and
  display-surface probes) over `7519952`. Installed over Wi-Fi with pull-back
  verification: `SweetMetal2` `c8e257aa...` (21,586,832 bytes), dylib
  `39641ef7...` (17,294,896 bytes), `CodeResources` `5517eced...` (2,042
  bytes). `backboardd` 2922, `SpringBoard` 2925. Maps launched under
  debugserver (`rsp-launch-capture.py`, 180 s); the user panned and zoomed and
  the screen stayed grey.
- **App side: the map is in the presented drawable.** Drawable probes at
  commits 2 and 5 read the grey clear (`mean 47.4 45.3 43.2`); commits 488,
  776, 1016, 1277, 1796 read map content (`mean 106.1 99.9 60.4` through
  `122.8 78.7 45.4`, `nonblack 43005/43005`, `center 130,57,33`). At every
  logged direct present the drawable surface equals the last resolve surface;
  there are no `presented surface ... differs`, no `has no presentation`, and
  no late-handler lines.
- **The layer is visible and full-screen.** `MetalLayer` bounds
  `{{0,0},{375,812}}`, position `{187.5,406}`, `hidden 0`, `opacity 1`,
  superlayer `VKMapView`, `presentsWithTransaction 1`, `displaySyncEnabled 0`,
  `maximumDrawableCount 3`, drawableSize `1125x2436`, pixelFormat 81,
  `framebufferOnly 0`, opaque 1. Chain: MetalLayer -> VKMapView ->
  _MKMapLayerHosting. All 10 logged direct presents were `callerMain 1`,
  `(deferred to completion)`; the four `presenting` lines say
  `on the completion thread`.
- **Compositor side: one grey frame, then frozen.** In `backboardd`'s
  telemetry (`MTL2[2922 backboardd]`), the live display surfaces 859/860
  change once when Maps launches (mean `52.2 51.5 51.4` -> `60.9 58.8 57.1`)
  and then stay byte-identical for the rest of the capture: `center 60,58,56`,
  `upper 60,58,56`, a uniform grey that matches neither the map drawable nor
  a status bar. Surfaces 867/870 hold older, unchanged content (`mean 38.6`,
  `center 26,26,25`, `upper 79,78,79`) from before Maps launched; do not read
  those as the current frame.
- **Interpretation.** The app renders and presents the map into the drawable,
  but backboardd composites the layer from the first grey clear and never
  updates it. The prime suspect is `presentsWithTransaction 1` plus the
  deferred present: the drawable is presented on a completion thread with no
  Core Animation transaction, so the layer's contents change may never commit
  to the render server. The previous reason for deferring (the window server
  sampling the cleared surface) still holds for a present issued before the
  GPU finishes, so the fix must keep the completion ordering *and* give the
  present a transaction.
- **Fix prepared (local, not pushed).** `NativeBridgeMetalFrontend.mm` now
  selects a present mode per drawable: `transaction` (default when the layer
  has `presentsWithTransaction`), `deferred`, `immediate` or `main`.
  `SWEETMTL_PRESENT` in `/var/local/mtl2-env` overrides it for one build; the
  file is read once per process, so relaunch Maps after changing it.
  `transaction` wraps the deferred present in
  `CATransaction begin`/`setDisableActions:YES`/`commit`; `main` dispatches it
  to the main queue; `immediate` presents on the app's thread. The build also
  logs the layer's `contents` after the first eight presents, logs
  `compositor drawable surface ... mean ...` in `backboardd` when it imports a
  1125x2436 sRGB surface (first 8 and every 60th), and invalidates the dcache
  before the `D display` probe so a stale CPU read cannot fake a grey
  compositor.
- **Next.** Build and install this frontend, then launch Maps and watch the
  default `transaction` mode. If it is still grey, relaunch Maps with
  `SWEETMTL_PRESENT=main`, then `immediate`, then `deferred`, and compare.
  Read `compositor drawable surface` in backboardd: absent means the present
  never reaches the compositor; present with a map mean but a grey
  `D display` means the compositor samples the right surface but writes the
  wrong output; present with a grey mean means the compositor receives the
  wrong surface or the wrong moment. Also read `present N layer contents
  after ...` in Maps to see whether the layer's contents changes at all.
- **Phone state.** Maps, debugserver and the local forward are off;
  `/var/local/mtl2.log`, `mtl2-bo.log` and `ds.log` were truncated.
  Battery was 50% and charging; keep it cool.

### Maps: `0103` removes the 45.3 MB BOs; the map is still grey (2026-11-26)

- **Build tested.** The `7084089` build (`0103` after `0102`, plus the BO
  telemetry) was installed over Wi-Fi and `backboardd` restarted. New hashes:
  `SweetMetal2` `c0835caae1e4...` (21,586,400 bytes), dylib
  `75ba3cb03009...` (17,294,896 bytes), `CodeResources`
  `e84b5ed68114...` (2,042 bytes). The old `249213913505...` files remain
  backed up under `/private/var/folders/.../cepheus-before-249213913505/`.
- **The pool fix works.** A 150 s debugserver zoom-out capture
  (`/tmp/maps-ds-zoom-0103.log`, 10,572 bytes) has **no 45,334,528-byte lazy
  BOs**: only 2 x 4,505,600 and 25 x 8,388,608 (20 fresh, 5 reused). The app
  log (`/tmp/mtl2-0103-final.log`, 52,384 bytes) has no `OutOfMemory` and no
  `command buffer refused`; the 12 memoryless 1125x2436 4x MSAA textures are
  still created.
- **But the map is grey.** The user saw the same grey start and then a
  uniform grey map, with no black patches. The surface probes still show map
  content: commit 11 `mean 93.9 92.6 9.2`, commit 905 `125.7 75.5 44.7`,
  commit 1805 `100.4 113.5 105.5`. The resolve pass logs `color 0 load 0
  store 2 usage 4 samples 4 storage 3; resolve usage 23 storage 0`; the
  in-pass resolve writes the resolve texture and the probe reads it, so the
  GPU work is right. The failure is presentation or composition.
- **Frontend fix prepared (local, not pushed).**
  `phone/metal2/NativeBridgeMetalFrontend.mm` now runs a scheduled/completed
  handler added after the command buffer already scheduled/finished, as Metal
  does; the old code stored it and never ran it. This matters because the
  in-pass resolve makes the command buffer finish sooner than the exact
  resolve did, so an app callback added late can be lost. This is commit
  `7519952` (local, not pushed).
- **Presentation diagnostics added (local, not pushed).** The same file now
  probes the **presented drawable's** IOSurface (not only the last resolve,
  which can be an offscreen tile), so a grey drawable is distinguishable from
  a grey compositor. It also logs the layer's contents and background, the
  full superlayer chain and the MetalLayer's siblings, whether the app calls
  `nextDrawable` and when it returns nil, whether the direct present came from
  the main thread, and the thread that runs the deferred present. Drawables
  passed to `[commandBuffer presentDrawable:]` are tracked too, not only
  direct `[drawable present]`. Probes run on the first four completed command
  buffers and then at most once every five seconds (time-based, because Maps
  commits slowly). In `backboardd` it records a `D display` telemetry row for
  each of the first four 1125x2436 format-80 display surfaces it imports
  (double/triple buffering): map content there with a grey screen points at
  scanout, not at the app or the compositor's input.
- **Next.** Build and install this frontend, repeat the debugserver zoom-out
  capture, and read `drawable probe`, `surface probe`, `D display 0..3`,
  `drawable layer ...`, `layer chain`, `layer sibling`, `nextDrawable`, `presenting ...
  on the ... thread`, `presented surface ... differs ...`, and `resolving
  command buffer ... has no presentation`. If the drawable probe is grey while
  the resolve probe is map, the app presents a surface it did not render into.
  If the drawable probe is map but `D display` is grey, the compositor is not
  sampling the layer. If both are map, the remaining suspect is scanout.
- **Phone state.** Maps and debugserver are off; `/var/local/mtl2.log` and
  `mtl2-bo.log` were truncated. `backboardd` 1796, `SpringBoard` 1798.
  Battery 50% (1650/3300), `ExternalConnected=Yes`; keep it charging and cool.

### Maps: the exact resolve, not the store op, backs the 45.3 MB MSAA BOs (2026-11-26)

- **Build tested.** The `e275bc7` build (the `0102` patch and the BO
  telemetry) was installed over Wi-Fi and `backboardd` restarted. New hashes:
  `SweetMetal2` `249213913505...` (21,586,400 bytes), dylib
  `5c228ad0ea79...` (17,294,896 bytes), `CodeResources` `edcaaead6621...`.
  The old `c7e0cf9e`/`02fc875e` files are backed up locally under
  `/private/var/folders/.../cepheus-before-249213913505/`.
- **Result: unchanged.** With the phone cold-booted and Maps launched under
  debugserver, the user saw the same grey start, then a black screen with a
  piece of map after zooming out. The 150 s capture
  (`/tmp/maps-ds-zoom-0102.log`, 26,562 bytes) has **175 x 45,334,528-byte
  lazy BOs** (up from 61 in the earlier run), 24 x 8,388,608, 2 x 4,505,600;
  no `OutOfMemory`. The app log (`/tmp/mtl2-0102.log`, 49,158 bytes) has the
  same 12 `multisample texture 1125x2436 ... samples 4 storage 3` lines and
  `BO cache: lookups=2365 hits=207 inserts=242 evictions=35 cached=0
  peak=36 MiB holes=11-13`; the lazy BOs bypass that cache.
- **Why `0102` did not help.** `render_target.rs::color_ops` forces
  `STORE` whenever the runtime draws the exact shader resolve
  (`color.resolve.shader.is_some()`). Turnip has no
  `DriverFact::ColorResolveAverageIsMetals`, so `resolve.rs::color` sets
  `shader` from `color_resolve::of_attachment`; the pass must store the
  samples for the drawn resolve after it, and Turnip backs the lazy
  attachment. The `0102` `store_op` change only affects attachments whose
  samples the runtime does not need after the pass.
- **Fix built and tested.**
  `phone/metal2/bridge/patches/0103-memoryless-in-pass-resolve.patch` clears
  `resolve.shader` for a **memoryless** color attachment, so the pass resolves
  in-pass by the device's `AVERAGE` instead of drawing the exact resolve after
  it. A memoryless attachment's samples live only in tile memory, so this is
  the only way to keep it unbacked; the memoryless flag also makes the store
  `DONT_CARE` (`dont_care.unless(unheld)`), so no lazy BO. It announces
  `Degradation::DeviceRoundedResolve`: a texel can differ by one unit at a
  rounding tie. Non-memoryless attachments keep the exact resolve. `0103`
  applies after `0102` (`git apply` checked in order). The 150 s capture has no
  45,334,528-byte BOs; the grey-screen result is in the section above.
- **Result.** The BOs are gone and the OOM/black patches are gone, but the map
  is still grey. The frontend fix and diagnostics in the section above are the
  next test.
- **Phone state.** Maps and debugserver were killed after the test;
  `/var/local/mtl2.log` and `mtl2-bo.log` were truncated. `backboardd` 1257,
  `SpringBoard` 1259. Battery 54% (1782/3300), `ExternalConnected=Yes`; keep it
  charging and cool.

### Maps: zoom-out reproduces the black screen; 45.3 MB lazy MSAA BOs are the likely pool load (2026-11-26)

- **Kernel/boot args unchanged.** `safari4-cold.img` (kernel `bd6aa2bd...`,
  `sweetmtl=2`, `sweetgpu=1`, `cepheusreboot=1800`); this test changed only the
  userland dylib.
- **Reproduced with touch on the cold boot.** After the user zoomed out, Maps
  (PID 585, launched under debugserver) created the 900x900 surface, then the
  screen went black. `mtl2.log` ended with the 900x900 `drawable surface` and
  backboardd telemetry; this run did not log `OutOfMemory(Device)`.
- **BO stream.** The debugserver capture (`/tmp/maps-ds-zoom.log`, 14,926 bytes)
  has 73 `NativeAdreno BO:` lines: **61 x 45,334,528 bytes**, all
  `lazy ... props=0 name=lazy vkAllocateMemory()`; 10 x 8,388,608 (`props=0x7`,
  one `reused`); 2 x 4,505,600 (lazy). The 45.3 MB size is the 1125x2436 4x MSAA
  colour attachment (the app logs `multisample texture 1125x2436 ... samples 4
  storage 3`). Lazy BOs bypass the BO cache, so the `BO cache:` lines
  (lookups 34->55, inserts 13->18, `cached=0`, `peak=0`, holes 1) do not count
  them.
- **Why they are backed.** `metal2vulkan`'s `render_target.rs::store_op` maps
  Metal's `MultisampleResolve` to `dont_care.op()`. `DontCare::of` returns
  `Stored` unless the driver has `DriverFact::DontCareStoreIsMetals` (or
  `OneOfMetals`); Turnip/Adreno does not, so the Vulkan store op is `STORE`.
  Turnip's `tu_allocate_transient_attachments` then calls
  `tu_allocate_lazy_memory` for the attachment, creating the 45.3 MB BO. The BO
  is freed only after its last submission, so a burst of passes holds many at
  once. The old OOM log had 12 `multisample texture` lines; if those colour
  attachments were backed, they alone are 540 MB, and the other BOs plus the
  next frame would reach the 944 MB pool. The next build's BO capture will
  confirm the count drops.
- **Fix prepared (local, not pushed).**
  `phone/metal2/bridge/patches/0102-resolve-source-dont-care.patch` changes
  `store_op` so `MultisampleResolve` always maps to `DONT_CARE`; `DontCare`
  keeps the measured answer, and `Store`/`StoreAndMultisampleResolve` stay
  `STORE`. Metal leaves a `MultisampleResolve` attachment's samples undefined,
  so `DONT_CARE` is exact; the exact-resolve-after-pass path
  (`color_resolve.rs`) already forces `STORE` when it reads the samples.
  `git apply --check` passes against the pinned `metal2vulkan` checkout.
- **Next.** Dispatch the `userland` workflow, install the resulting bundle, and
  repeat the debugserver zoom-out capture. Expect the 45,334,528-byte BO lines to
  disappear or drop sharply and the 900x900 transition to stop blacking out. If
  they persist, log the Vulkan store op/attachment identity at
  `tu_allocate_lazy_memory` and check the main pass's store action.
- **Phone state.** Maps and debugserver are off; `/var/local/mtl2.log` and
  `mtl2-bo.log` were truncated after the test. Last known `backboardd` 58,
  `SpringBoard` 25; battery 56% (1848/3300), `ExternalConnected=Yes`,
  `IsCharging=No`; keep it charging and cool. The Wi-Fi address stopped
  responding after the test (`No route to host`), probably the 30-minute
  `cepheusreboot` reset; rejoin Wi-Fi after it boots. The debugserver capture is
  in `/tmp/maps-ds-zoom.log`; the final device log was pulled to the temp dir.

### Maps: BO-cache telemetry build installed; clean launch (2026-11-26)

- **Installed build.** The user built the bundle in `phone/metal2/out/`; it
  contains the `6178cb2` telemetry. Installed over Wi-Fi: `SweetMetal2`
  `c7e0cf9e872a54786ee0e6add44234e15e0cf4eabf351c88d179d95d5c7ab57b`
  (21,586,400 bytes), `libvulkan_freedreno.dylib`
  `02fc875eeda7fc786c46d8cc93fb7e002087683a49605776478cb52506d63bc1`
  (17,294,896 bytes, `tu_darwin_bo_cache_stats` at `0x10a4c4`), and the matching
  `_CodeSignature/CodeResources` (2,042 bytes). `Info.plist` is unchanged
  (`82f7230b...`). Both the bundle dylib and
  `/var/local/bin/libvulkan_freedreno.dylib` are `02fc875e...`; the old
  `abd5e650...` is saved as
  `/var/local/bin/libvulkan_freedreno.abd5e650f9f1.dylib`, the old executable as
  `/var/local/bin/SweetMetal2.before-c7e0cf9e`, and the old resource seal as
  `/var/local/bin/CodeResources.before-c7e0cf9e`.
- **Wi-Fi install path.** The kernel file server is not available over Wi-Fi, so
  the files were uploaded with the phone's own `scp` in sink mode (`scp-put.py` in
  the debugserver skill) to content-addressed names under `/var/local/bin`,
  hash-checked by pulling them back, then swapped with the phone's atomic
  `rename`. No running mapped file was overwritten. `backboardd` was restarted
  (new PIDs 4738, `SpringBoard` 4740).
- **New telemetry works.** backboardd's first 10 s line:
  `BO cache: lookups=67 hits=8 inserts=14 evictions=6 flushes=0 cached=0 MiB
  peak=0 MiB holes=1`. A Maps launch (PID 4779, Croatia URL) logged the same line
  after each probe: lookups 34→44→45→51, hits 9→11→12→14, inserts 13→15→17→18,
  evictions 0→0→0→3, `cached=0 MiB`, `peak=0 MiB`, holes 1→1→1→4.
- **backboardd baseline after the Maps kill.** The same build's 10 s telemetry
  reached `lookups=663 hits=50 inserts=97 evictions=47 flushes=0 cached=0 MiB
  peak=13 MiB holes=25-26` after a few minutes idle. So the peak field works in
  backboardd; the Maps process's `peak=0` is a per-process/cache-path difference,
  not proof the field is broken. `cached=0` at every sample means the cache was
  empty at that instant, not that it never held BOs. Holes fluctuate 25/26 rather
  than growing monotonically; use this as the idle baseline for the 900x900
  transition test.
- **Launch result.** 12 `multisample texture`, 8 `drawable direct present`,
  4 `surface probe commit`, 900x900 surface 315 after the probes, no
  `OutOfMemory(Device)`, probe commit 11 mean `93.9 92.6 9.2 255.0`. The app
  stayed alive; it was killed after the test and both logs were truncated.
- **Open.** The 900x900 transition still needs touch (full power-off cold boot).
  The new `BO cache:` line should show whether it grows the cache/holes; battery
  is low, so a soak is deferred.
- **Phone state.** Maps/debugserver off; `backboardd` 4738, `SpringBoard` 4740;
  `/var/local/mtl2.log` has only post-truncate backboardd telemetry (~42 KB),
  `/var/local/mtl2-bo.log` empty. Battery 64% (2112/3300),
  `ExternalConnected=Yes`, `IsCharging=No`; keep it charging and cool.

### Maps: 60 m2vtest runs and 7 rendered launches leave the pool healthy (2026-11-26)

- **Repeated process exits do not leak the kernel pool.** Ran `m2vtest` 60 times
  against `abd5e650...` (phone-side loop, no debugger). Every run exited 0 with
  `NativeAdreno BO cache: 37 allocations, 10 reused (27.0%), 27 cached now
  (17 MiB), 0 evicted, 0 flushed, 1 free GPU ranges`. That is 1.02 GB of cached
  BOs over the run; if the kernel kept them after exit, the 944 MB pool would have
  failed near run 55. It did not. A single run with `3f799fdc...` printed the same
  line, so the cache code and statistics are present in both A/B dylibs.
- **Seven fully rendered Maps launches also pass.** Killed and relaunched Maps
  seven times (Croatia URL, 8 s each, PIDs 3916/3927/3938/3948/3959/3970/3981).
  Every launch reached 12 `multisample texture`, 8 `drawable direct present`,
  4 `surface probe commit`, and no `OutOfMemory(Device)`; 84/56/28 total. If every
  logged 45 MB MSAA texture stayed live, seven launches would be ~3.8 GB; the pool
  stayed healthy. The old OOM log already contains the deferred-present lines, so
  the deferral alone is not the differentiator; the shared frontend, kernel, and
  BO-cache trim are in all current runs.
- **What this rules out.** A leak across app exits and a simple fifth-frame
  exhaustion are not present in this build. The historical OOM remains a
  long-session/pool-state event (backboardd uptime 27,834 s, 299+ command buffers,
  and the cache-trim comment's earlier 3099 MiB backboardd cache). Proving
  multi-hour stability still needs a soak or free/live BO logging; the current
  short-run evidence is clean.
- **The old OOM follows the 900x900 surface.** In `/tmp/mtl2-tap1.log` the 900x900
  `drawable surface` appears at line 325, then `rp20 dr81` command buffers, then the
  OOM at line 546. Every new launch also creates a 900x900 surface but goes idle
  before rendering it. The likely repro is a view transition (Look Around/3D) that
  renders the 900x900 target while the main map's MSAA textures are still live;
  opening it needs touch, which needs a full power-off cold boot on this image.
- **Cache telemetry is now installed.** The source change in `6178cb2` built
  into `c7e0cf9e`/`02fc875e` and logs a `BO cache:` line after each probe; see
  the newest section for the first results.
- **Phone state at the end of this stress test.** Maps and debugserver were not
  running; `/var/local/mtl2.log` was truncated (backboardd telemetry regrows it),
  `/var/local/mtl2-bo.log` was empty, and the m2v stress logs were truncated.
  `backboardd` 3367, `SpringBoard` 3369. Battery 66% (2178/3300),
  `ExternalConnected=Yes`, `IsCharging=No`; current state is in the newest
  section.

### Maps: large lazy BOs logged; old OOM not reproduced in short runs; debugserver skill (2026-11-26)

- **Installed build.** `libvulkan_freedreno` `abd5e650f9f171c88aa602824d297a5015657e3e8e60146f578164f8a7b6931d`
  (17,294,896 bytes, contains `NativeAdreno BO:`) is in
  `/System/Library/Extensions/SweetMetal2.bundle/libvulkan_freedreno.dylib` and
  `/var/local/bin/libvulkan_freedreno.dylib`; the bundle executable is the regular
  21,586,336-byte `SweetMetal2`, the same size as the previous build.
- **Kernel/boot args unchanged.** `safari4-cold.img` (kernel `bd6aa2bd...`, 0160+0161);
  the full args are in `logs/runs/safari4-cold/cmdline` (including `sweetmtl=2`,
  `sweetgpu=1`, `cepheusreboot=1800`). These Maps tests changed only the userland
  dylib, not the kernel or boot args.
- **25 s debugserver run (Maps 2508, Croatia URL).** Captured 26 × 45,334,528-byte
  `lazy` BOs (`props=0`, `name=lazy vkAllocateMemory()`), 6 × 8,388,608 (`props=0x7`,
  one `reused`), and 2 × 4,505,600; 12 `multisample texture` lines (2 per frame),
  8 `drawable direct present` lines, 4 probes, 900x900 surface 146, and no
  `OutOfMemory(Device)`. Probe commit 11 read mean BGRA `93.9 92.6 9.2 255.0`.
- **Short A/B test: the old OOM does not reproduce.** The old `3f799fdc...` dylib was
  swapped back into the bundle and tested at full speed with the Croatia URL, a
  driving-directions URL, and a 12-step camera URL loop (Maps 3044/3076/3179/3237):
  every run reached 12 `multisample texture`, 8 presents, 4 probes, and the 900x900
  surface with no `OutOfMemory(Device)`, then went idle. The old OOM logs
  (`/tmp/mtl2-afterallow.log`, `/tmp/mtl2-tap1.log`) are from long-running sessions
  (backboardd uptime 21,224 s / 27,834 s, 362-1685 command buffers, 84-134
  pipelines), so the pool was probably consumed over time, not by five fresh frames.
  The BO-cache trim comment records the earlier failure mode: backboardd held 3099 MiB
  once the kernel stopped refusing allocations. A short run cannot prove the
  `abd5e650...` build fixes that; a multi-hour soak or free/live BO logging is needed.
- **Restored build.** The bundle was swapped back to `abd5e650...`; the pulled bundle
  dylib and `/var/local/bin/libvulkan_freedreno.dylib` both hash to
  `abd5e650f9f171c88aa602824d297a5015657e3e8e60146f578164f8a7b6931d` (17,294,896
  bytes). A final 8 s `openapp` launch after the restore reached 12 `multisample
  texture`, 8 presents, 4 probes, the 900x900 surface, and no OOM.
  `/var/local/bin/libvulkan_freedreno.3f799fdcf46e.dylib` is the old one for A/B tests.
- **Caveat.** 26 × 45,334,528 is 1.18 GB, more than the 944 MB pool, so the lazy VMAs
  cannot all be physically backed. The depth attachment (`load 0 store 0`) should
  never be backed; the 45 MB number is the requested image size, not live memory.
  The next step is to log BO free/live transitions (per process, shared file) and
  run a long soak; a short run without the debugger's pty is not enough.
- **Debugserver skill.** Workspace `.opencode/skills/cepheus-debugserver/SKILL.md`
  documents the tested raw-RSP workflow: `--launch=frontboard [::1]:PORT`, SSH `-L`,
  `A`, `qLaunchSuccess`, `c`, O-packet stderr capture, `^C`, `D`; scripts
  `scripts/rsp-launch-capture.py` and `scripts/scp-get.py`. Gotchas: do a
  `qSupported` round-trip before `A` (the first packet after `QStartNoAckMode` can be
  swallowed), the FrontBoard launcher ignores `QSetSTDERR`/`QSetSTDOUT` and the CLI
  stdio paths, and debugserver serves one connection then exits. Use raw RSP, not
  lldb (the 28 KB target XML hangs).
- **Phone state.** See the newer section above for the current state; this
  paragraph records the state at the end of the A/B test. Wi-Fi SSH works; USB 2222
  accepts TCP but the SSH banner times out, and 2223 is not usable because the
  kernel file server starts only with the USB gadget.

### Boot: `boot` partition flashed with the iOS image; normal power-on boots iOS (2026-11-26)

- **One-time exception, user-approved.** The phone had been running only from
  `fastboot boot`; after it shut down on low battery the user asked to flash the current
  image so a normal power-on boots iOS. Only the `boot` partition was written:
  `fastboot flash boot work/boot/runs/safari4-cold.img` (19,128,320 bytes, SHA256
  `cc5b747b8a32fc406f985932016bdd2f8db6d4ace489b75e9ba89ba214c694a1`), output
  `Sending 'boot' (18680 KB) OKAY 0.439s`, `Writing 'boot' OKAY 0.053s`. No ABL, XBL, TZ,
  modem, `vbmeta`, or other partition was touched; the bootloader remains unlocked.
- **Verified.** `fastboot reboot` came up in iOS and SSH answered over Wi-Fi
  (`SpringBoard` pid 25, `backboardd` pid 58). The phone now boots iOS from internal
  storage without a host; the user still joins Wi-Fi manually after each boot.
- **Restore.** The stock boot partition backup is `downloads/cepheus/boot.img` (134,217,728
  bytes, SHA256 `2a09b86ae730bfef2b1d5d2861a5fe09e480ecfbfc902e3fb5a1736b568b6a28`).
  Restore with `fastboot flash boot downloads/cepheus/boot.img`; keep the backup out of
  git. The general rule for future images/partitions is still `fastboot boot` only; this
  was a deliberate one-device exception.

### Maps: large-BO logging added to the Darwin backend (2026-11-26)

- **Patch (CI).** `tools/patches/mesa-darwin-bo-log.patch` adds the logging to
  `src/freedreno/vulkan/tu_knl_darwin.cc`, and `.github/workflows/userland.yml` applies it
  after the UniXNU Mesa series. The patch was checked against a clean Mesa 85fda3b +
  UniXNU-patched tree; the local working-tree file carries the same edit. The line is
  `NativeAdreno BO: <size> bytes (alloc <n>)[ lazy][ reused] props=<flags> name=<name>`.
  A memoryless MSAA target that is only resolved should stay a lazy VMA; a 43.8 MB `lazy` BO
  means the runtime backed it.
- **Next.** Build/install the userland bundle, launch Maps with the Croatia URL, allow location,
  and pull `/var/local/mtl2.log`. Count the 43.8 MB `lazy` BOs and compare with the 12
  `multisample texture` lines; if all 12 are backed, the fix is in the memoryless
  resolve/attachment path, not the descriptor. If no large lazy BOs appear, the pool is consumed
  by other BOs (the log lists them).
- **Phone state.** iOS boots from the flashed `boot` partition; Maps is not running. Keep it
  charging before the next GPU test.

### Maps: the app already requests Memoryless MSAA; the fifth frame still OOMs (2026-11-26)

- **New bundle installed.** `601e3d640fb8675a3ce65589bec3eb216edafaa2673342e426935ef0f3e1ee1a`
  (`libvulkan_freedreno` `3f799fdc...`). With location allowed, the log shows 12
  `multisample texture 1125x2436 type 4 samples 4 usage 4 storage 3` lines: Maps itself
  requests `MTLStorageModeMemoryless` (3); the opt-in conversion did not run and no
  `/var/local/mtl2-memoryless-msaa` file was needed. Colour passes are
  `load 0 store 2` (DontCare -> MultisampleResolve), depth `load 0 store 0`; the runtime
  accepts them (no `MemorylessStore`).
- **The map draws at least once.** Probe commit 11 reads mean BGRA `92.0 96.3 18.2 255.0`
  (green/terrain), unlike the earlier uniform `47.3 45.3 43.2`; the permission gate was
  the blocker for content. But after four probes/eight presents the fifth frame still
  fails: a 900x900 BGRA8 render target (`surface 487`, `usage 4 storage 0`) is created,
  then `command buffer refused: endEncoding: end encoding: OutOfMemory(Device)`.
- **The remaining OOM is not fixed by the descriptor's storage mode.** The app already
  asks for Memoryless; the pool still fills. The next step is to find what consumes it:
  instrument the runtime's image/backing allocations (size and memory class) or run a
  minimal loop that creates and resolves 4x memoryless MSAA targets. The 900x900 surface
  and the app's 12 MSAA textures are the first suspects; the runtime may be giving a
  memoryless attachment a real stand-in/backing, or the Darwin BO cache may retain it.
- **Phone state.** iOS booted from the flashed `boot` partition; Maps is not running.
  Installed bundle is `601e3d64...`; SSH and the file server answer over Wi-Fi.

### Maps: the fifth frame exhausts the kernel's 944 MB GPU pool (2026-11-26)

- **Presentation is fixed; the map is black because the GPU pool is full.** With the
  deferral build installed, the app's drawable is composited, but after the location grant
  the fifth frame's `endEncoding` fails with `OutOfMemory(Device)`.
- **Not an app memory limit.** `footprint` says Maps 7201 is 287 MB (RSS 408 MB);
  SpringBoard 153 MB and backboardd 217 MB. The OOM is a Vulkan device allocation, not
  jetsam.
- **The kernel GPU pool is 944 MB.** xnu patch 0115 (`sweet_gpu_pool_alloc`) gives the GPU
  448 MB at `0xc4000000` and 496 MB at `0xe1000000`; a failed allocation logs
  `pool: no <n> bytes free (<m> MB in use)`. A 4x MSAA colour target at 1125x2436 is
  43.8 MB; the app renders about three full-screen passes per frame, so four frames
  exhaust the pool and the fifth allocation fails.
- **Turnip supports lazy allocation.** The Darwin backend's
  `VK_MEMORY_PROPERTY_LAZILY_ALLOCATED_BIT` type gives a transient attachment a GPU range
  alone until a pass loads or stores it. The new build logs every multisample texture and
  each resolving pass's colour/depth load/store actions, and converts a `Private`
  multisample colour render target to `Memoryless` for Maps only when
  `/var/local/mtl2-memoryless-msaa` exists (checked once per process).
- **Next.** Build `userland`, install, launch Maps with the Croatia URL. First run without
  the file: the log should show `multisample texture ... samples 4 usage 4 storage 2` and
  `resolve pass color 0 load 2 store 2 ...` (load Clear, store MultisampleResolve). If the
  store action is `MultisampleResolve` (2) or `DontCare` (0), create
  `/var/local/mtl2-memoryless-msaa`, kill and relaunch Maps, and check whether the fifth
  frame still OOMs and whether the map draws. If it does, make the conversion
  unconditional.
- **Phone state at handoff.** Installed bundle is `8291cfa948e858c80643ff1a96f08a6e5df18b82969f1155df326511b674a090`;
  `m2vtest` is `f85261bba2495a9f338b9f91dd48cee44016ca5e5db550e69306ed32feb8dd17`.
  Maps 7201 is running with the black map. Wi-Fi SSH and the file server are reachable at
  192.168.1.100.

### Maps: presentation is fixed; the map itself is still uniform gray (2026-11-26)

- **The deferral works.** The `8291cfa9...` bundle (contains `deferred to completion` and
  `drawable layer`) is installed. Maps 7201 logs
  `drawable layer MetalLayer bounds NSRect: {{0, 0}, {375, 812}} position NSPoint: {187.5, 406} hidden 0 opacity 1 superlayer VKMapView`
  and `drawable direct present CAMetalDrawable surface 238 (deferred to completion)`.
  A fourth drawable (241) appears, so the three-drawable pool is no longer stalled.
- **The panel now shows the drawable.** `defer-shot.png` vs `present-shot.png`: 75.6% of
  the channels below the status bar differ (max delta 39); the map area is the drawable's
  gray (row 400 ≈ `32,33,35`) instead of black (`2,2,2`). The stale top band is gone.
- **The map is still uniform gray.** The probe reads `47.0 45.0 43.0 255.0` on surfaces
  238/239/240, i.e. the clear colour, and there are only four probes: Maps renders its
  first frames and then stops at the TCC location alert. The tiles/camera are not drawn.
- **Next.** Tap `Allow While Using App` on the alert, then pull `/var/local/mtl2.log` and
  screenshot again. If the probe content starts changing, the permission gate was the
  blocker and the next issue is the camera/tile fetch; if it stays uniform gray, the
  VectorKit draw path needs the same treatment.
- **Phone state at handoff.** Installed bundle is `8291cfa948e858c80643ff1a96f08a6e5df18b82969f1155df326511b674a090`;
  Maps 7201 is running at the alert. Wi-Fi SSH and the file server are reachable at
  192.168.1.100.

### Maps presents the drawable directly, before the GPU has written it (2026-11-26)

- **The app does not use `presentDrawable:`.** With the presentation-log build
  (`d026e2aa...` bundle) installed, Maps 6266 logs
  `drawable direct present CAMetalDrawable surface 212` (then 213, 214), and each present
  precedes the matching `surface probe commit N (completed)`. The app calls the real
  drawable's `present` itself, immediately after commit.
- **The probe still reads uniform gray.** Mean BGRA `47.0 45.0 43.0 255.0`,
  `nonblack 43005/43005`, centre/upper `47,45,43,255`. The panel below the status bar is
  still the pre-probe frame: 41/7,170,120 channels differ (max delta 9); only the status
  bar changed. The window server samples the drawable before the GPU has written it, so
  every presented frame is the cleared surface.
- **Fix (local, needs a workflow build).** Each resolving command buffer registers its
  resolve surface in a surface→command-buffer table. The `CAMetalDrawable` present hook
  now defers the original present to that command buffer's completion
  (`queuePresentation:`), instead of calling it immediately. A late present after
  completion is shown immediately. The hook also logs the drawable layer's class, bounds,
  position, hidden, opacity, and superlayer once, so a hidden or detached layer is
  distinguishable from a sampling race.
- **Next.** Rebuild with the `userland` workflow, install, relaunch Maps, and check the
  log for `drawable direct present ... (deferred to completion)` plus the `drawable layer`
  line. The screenshot should change; if it does not, the layer line says why.
- **Phone state at handoff.** Installed bundle is `d026e2aa423bed88a76d62e9934596767a63da47b52e95190c84406a47ef4aba`
  (presentation-log build, no deferral); Maps 6266 is running at the TCC alert. Wi-Fi SSH
  and the file server are reachable at 192.168.1.100.

### Maps: the resolve now writes the drawable; presentation is the gap (2026-11-26)

- **The probe reads real content.** With the probe build installed (`4bab4e6b...` bundle,
  `m2vtest` reports `resolve bad 0/4096`), a Maps launch logs drawable surfaces 188, 189,
  and 190 at 1125x2436 row 4608, and the completed probe reads mean BGRA
  `47.2 45.1 43.1 255.0`, `nonblack 43005/43005`, centre `51,49,45,255`, upper
  `47,45,43,255`. The GPU is writing the resolved surface; this is no longer a black
  drawable.
- **But the panel is unchanged.** `/tmp/probe-shot.png` vs the pre-probe `burst-10.png`:
  rows 127..2340 are channel-identical (0/7,170,120 differ, max delta 2); only the status
  bar clock changed (10,469/411,480 channels, max delta 129). The drawable content never
  reaches the window server, so the map area stays black and the top 127-row band remains
  the stale launch snapshot.
- **Why presentation is missing.** `NBCommandBuffer` implements no `presentDrawable:`;
  Maps does not crash and logs no missing selector, so it checks `respondsToSelector:`
  and skips presentation. The layer hands out three full-screen drawables (188/189/190)
  and the render loop stalls, the classic exhausted `CAMetalLayer` pool.
- **Fix (local, needs a workflow build).** `NBCommandBuffer` now implements
  `presentDrawable:`, `presentDrawable:atTime:`, and
  `presentDrawable:afterMinimumDuration:`. The drawable is presented in `finish` after
  the probe, i.e. after GPU completion, so the compositor never samples a half-resolved
  surface; a late present after completion is shown immediately. A diagnostic swizzle on
  `CAMetalDrawable` logs the first direct `present` / `presentAtTime:` /
  `presentAfterMinimumDuration:` calls with the drawable's surface ID, so the log says
  whether Maps presents through the command buffer (new path) or the drawable directly.
- **Next.** Rebuild with the `userland` workflow, install with
  `tools/cepheus-metal2-install.sh`, relaunch Maps (Croatia URL), tap `Allow While Using
  App`, then pull `/var/local/mtl2.log` and look for `present drawable` vs
  `drawable direct present` and the surface IDs. Screenshot after the tap.
- **Phone state at handoff.** Installed bundle is the probe build
  `4bab4e6b389747980af1ed830504cbaa98b35e1e8df7c7562b544eb2cb734039`; `m2vtest` is
  `1963eb07...`; Maps 5643 is running with the TCC alert up. Wi-Fi SSH and the file server
  are reachable at 192.168.1.100; the USB Ethernet link (`en7`) is inactive on the host.

### Maps: black canvas is an unresolved 4x MSAA drawable; resolve plumbing added (2026-11-26)

- **Where it stands.** The resolve plumbing works end to end: the installed bundle logs
  `native-metal: pass resolves into 1125x2436 (surface 1, samples 4)`, Maps keeps running,
  and there are no missing selectors or `vkpipe` failures. The canvas is still black.
- **The visible band is a stale launch snapshot.** `shot-maps-15s` vs `shot-georestart`: the
  top 80 rows are channel-identical (0/132000 differ); the band ends at row 126 and rows
  127+ are pure black, exactly the 44 pt status-bar height scaled to 1080. The full Europe
  map at 2 s is the launch snapshot, not live rendering; the Croatia URL camera never
  applied. A 10-shot burst caught one transition frame (map band mid-screen, doubled clock)
  and then identical static frames: the launch transition is frozen because Maps never
  presents a live frame.
- **Live drawable is black; presentation is unverified.** The resolve is reached, but the
  frontend has no `presentDrawable:` / `CAMetalLayer` implementation and no `MISSING`
  selector was ever logged, so Maps either presents through the real drawable's `present`
  or never presents at all.
- **Rejected: the `sweetsurf10=2` / XR10 mismatch.** Every VectorKit pipeline is BGRA8_sRGB,
  not a 10-bit format, so deep-color surface handling is not the cause.
- **Committed fix.** Resolve plumbing is local commit `1e6e38c` (7 files, 178 insertions),
  installed from the workflow artifact as a 21,569,440-byte bundle, sha256
  `7a2a8e36c56541cf8273731a8292561362079c73cf4f8f79f88b10998475231e`.
- **Self-test bug found and fixed in the working tree.** The resolve step created the 4x
  source as `Type2D` with `sample_count=4`; Metal requires `Type2DMultisample`, so the
  failure was the fixture, not the runtime. The fixture now uses `Type2DMultisample` and
  BGRA8 (the drawable format), the pipeline format follows the target, the expected texels
  follow the byte order, and `m2vtest` labels `0x6506` as resolve and `0x6507` as
  QuartzCore.
- **New probe (committed in `f84cb2b`; build fix `25500e0`).** One-shot logs of the drawable
  import (IOSurface ID, size, row bytes, format, usage, storage), the resolving pass's
  render size and raster sample count, its viewport and scissor; after GPU completion the
  first four resolved surfaces (then every 300th, ~5 s at 60 Hz) are read back through the
  invalidated CPU mapping and logged as mean BGRA, non-black fraction, and centre/upper
  texels. That separates "GPU never wrote the drawable" from "written but not presented".
- **Next.** Rebuild SweetMetal2 with the `userland` workflow, install with
  `tools/cepheus-metal2-install.sh`, cold-boot, launch the URL, tap `Allow While Using
  App`, screenshot, and read the `drawable surface` / `resolve pass` / `surface probe`
  lines. If the probe shows content, the remaining gap is presentation; if black, the
  resolve/copy path.
- **Phone state at handoff.** USB SSH reachable; FlameBridge relay on 127.0.0.1:2223;
  installed bundle is 21,569,440 bytes with the resolve fix (no probe, no self-test fix).
  Maps was killed to cool the phone and `/var/local/mtl2.log` was truncated.

### Maps: locationd hang is fixed; next blocker is SweetMetal2's missing legacy function API (2026-11-25)

- **The `.05` patch works.** `MKLocationManager isAuthorizedForPreciseLocation`
  (`0x18e9ce0b0`), `MKLocationManager isLocationServicesEnabled`
  (`0x18e9e7278`) and `MKCoreLocationProvider _updateAuthorizationStatus`
  (`0x18e9f55a4`) are patched in
  `/System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64.05`. The two
  getters return 1; `_updateAuthorizationStatus` caches status 3
  (`authorizedAlways`), accuracy 0 (`fullAccuracy`) and flag `0x41`, then
  returns. 38 bytes changed in three ranges at file offsets `0xdea0b0`,
  `0xe03278`, `0xe115a4`; patched sha256 `83e36569...`; original
  `7e8c9229...` is in the host temp dir. The file was staged at
  `/var/local/dyld_shared_cache_arm64.05.new`, verified byte-for-byte,
  atomically renamed over the live path, and loaded after a reboot. Maps no
  longer hangs in `CLInternalGetAuthorizationStatus`; it reaches VectorKit
  rendering.
- **Next crash: `NBLibrary -newFunctionWithName:constantValues:pipelineLibrary:error:`.**
  VectorKit's `ggl::MetalResourceManager::newShaderFunction` calls the legacy
  `MTLPipelineLibrary` API, which SweetMetal2 does not implement. A binary
  rename of the unused-looking `SweetTextureLayout copyFromLinearBytes:...`
  selector fixed Maps but broke ImageIO's ASTC decoder: SpringBoard aborted in
  `ASTCTwiddlerImpl::decodeAndCopyFromLinearDataImp` with
  `-[SweetTextureLayout copyFromLinearBytes:...]: unrecognized selector` when
  Settings/Maps opened. That binary was reverted;
  `/System/Library/Extensions/SweetMetal2.bundle/SweetMetal2` now points to
  `/var/local/bin/SweetMetal2.revert` (the pre-patch 21,425,888-byte binary)
  and Settings is stable again.
- **Proper fix (source, not binary).**
  `phone/metal2/NativeBridgeMetalFrontend.mm` now adds
  `newFunctionWithName:constantValues:pipelineLibrary:error:` (forwards to the
  sync variant), `NBRenderEncoder setDepthClipMode:` (no-op; the binary patch
  previously supplied it), and fixes the ARC cast in `initLimits` that blocked
  `build.sh`. Rebuild SweetMetal2 with the `userland` GitHub workflow (manual
  dispatch), copy the artifact's `phone/metal2/out/` into the checkout, install
  with `tools/cepheus-metal2-install.sh` or the staged-symlink swap, then
  relaunch Maps. Until then Maps still aborts at the missing selector.
- **CloudKit abort was a stale signature, not an entitlement (ruled out).**
  The 13:34/13:55 Maps runs aborted in
  `-[PFCloudKitContainerProvider containerWithIdentifier:options:]` with the
  standard `com.apple.developer.icloud-services` message. The cache globals
  resolve to that entitlement name and to `CloudKit` / `CloudKit-Anonymous`
  (`.27.dylddata` file offsets `0x7b7aee0`, `0x7b7ae20`, `0x7b7af00`; strings
  at `0x18e32ddd7`, `0x18e32dcce`, `0x18e32ddfb`). Maps already has
  `com.apple.developer.icloud-services = ['CloudKit']`, so no entitlement was
  missing. The actual cause was `SweetMetal2.maps2`: it was 21,430,272 bytes
  but still carried the 21,425,888-byte `.installed` CodeDirectory (cdhash
  `648cc2a6...`), so `codesign --verify` reported "invalid signature (code or
  signature have been modified)" and the kernel cleared `CS_VALID`
  (`codeSigningFlags` `0x22000001` -> `0x22000000`); CloudKit's entitlement
  lookup then returned nil. Re-signing the same image ad hoc (cdhash
  `81ec8fba...`) restored `CS_VALID=1` and Maps 2109 got past CloudKit, only to
  abort in `ggl::MetalResourceManager::newShaderFunction` on the missing legacy
  function API (`logs/runs/maps2/Maps-2026-11-25-142120.ips`). Do not install
  an unsigned or stale-signed shim.
- **maps2 is not a daily stopgap.** Even correctly signed, `SweetMetal2.maps2`
  burns ~24 CPU-seconds/10 s in SpringBoard (vs ~1-4 for `.revert`) with
  logging off, and it does not fix the legacy function API. Keep the bundle
  symlink on `/var/local/bin/SweetMetal2.revert` until the rebuilt bundle is
  installed. The re-signed `Maps.new` with `com.apple.Maps.Sync.secure` is not
  needed for this crash and remains unused.
- **Cache offset correction.** VA `0x1df4ce168` is `.27.dylddata` file offset
  `0x7bc6168` (mapping 2 base `0x1dcd14000`, file offset `0x540c000`), not the
  flat `0x9bc6168`; the earlier "missing entitlement" reading came from using
  the flat offset. The `.27.dylddata` mapping table is
  `(0x1d5908000,0x5c000,0)`, `(0x1d5964000,0x53b0000,0x5c000)`,
  `(0x1dcd14000,0x5df0000,0x540c000)`, `(0x1e4b04000,0x18000,0xb1fc000)`.

### Maps: hangs on locationd's CLInternalService sync call; service is startup-queue only (2026-11-25)

Maps launches to a blank dark screen. The hang is a synchronous CoreLocation
call, not a renderer crash: `MKMapView _commonInit` -> `goToDefaultLocation` ->
`_rotationPossible` -> `isAuthorizedForPreciseLocation` ->
`MKCoreLocationProvider accuracyAuthorization` ->
`xpc_connection_send_message_with_reply_sync` on locationd's synchronous
service. Maps logs `CL: CLInternalGetAuthorizationStatus` and
`#Cohorting Cannot deduce toSilo serviceName:CLInternalService`, then nothing.
locationd never replies.

- **What serves it.** `CLInternalService` is the daemon side of
  `com.apple.locationd.synchronous`. locationd only manufactures it when a
  client connection is already pending when the daemon starts; the daemon then
  creates an `NSXPCListener` for `com.apple.locationd.synchronous`, resumes the
  queued connections, and handles `_CLDaemonGetAuthorizationStatus`.
  Evidence: `logs/runs/maps1/oslog-location2.txt` (12:32:58.303, daemon 5441)
  and `logs/runs/maps20-oslog.txt` (09:16:49.307, daemon 725).
- **Manufacture trigger is reproducible.** Run
  `synclient com.apple.locationd.synchronous` continuously so every new daemon
  finds a pending connection. In the 09:16 test the daemon resumed the queue
  and handled `_CLDaemonGetAuthorizationStatus`; in the 09:20 test a fresh
  daemon (805) served `#Spi` authorization requests for MapsSupport,
  networkserviceproxy, symptomsd and others. `killloop locationd 9 50` also
  worked but is no longer allowed: the maps33 SIGKILL storm hung the phone (see
  below).
- **The post-startup request still hangs.** Maps 817 launched at 09:20:53.889
  against live daemon 805 with the listener already serving the startup queue;
  its `CLInternalGetAuthorizationStatus` was never logged or served. Empty
  `synclient` probes at 09:24 did get `kCLConnectionMessageError` replies, so
  the listener accepts new connections. The last served `#Spi` request before
  Maps was `NetworkServiceProxy.framework` at 09:20:50.253; the startup queue
  also contains stale connections from dead pids (`SecTaskCopyDebugDescription:
  No such process[509]`, entitlement errors). Working theory: a stale handler
  blocks the service's serial queue, or launchd stops delivering new
  connections after the startup drain.
- **SweetMetal2 patch is installed but unproven.** The VectorKit Metal crash
  (`MISSING NBRenderEncoder -setDepthClipMode:`) is patched by repurposing the
  unused `setTileTexture:atIndex:` method-list entry as `setDepthClipMode:`
  (IMP -> `ret`). The phone now has
  `/System/Library/Extensions/SweetMetal2.bundle/SweetMetal2` patched (original
  kept as `SweetMetal2.orig`); `mtltest` on the phone resolves
  `NBRenderEncoder setDepthClipMode:` and dlopens the bundle. It has not been
  reached at runtime because the location hang comes first.
- **maps33: endService NOP crashed before it could be tested.** The original
  `endService` releases the `NSXPCListener` at ivar `0x840`
  (`0x1012cfdac`, `bl _objc_release_x8`) and does not nil it. The test binary
  replaced that instruction with `nop` (`1f 20 03 d5`), re-signed with the
  original identifier/entitlements, and was installed directly at
  `/usr/libexec/locationd` (not via a symlink). The daemon served the startup
  queue, but the eighth `killloop` SIGKILL hung the phone before the listener's
  survival could be probed, so the NOP's effect is unproven.
- **maps33 was a hang, not a panic or battery shutdown.** The last locationd
  log ends at 10:45:08.989 mid-startup; SSH then returned `Host is down`. TWRP
  recovery showed no panic header in the XNU ring
  (`pram: no panic header (magic 0)`), the ring stops mid-USB logging, and
  dmesg says `PMIC@SID0 Power-on reason: Triggered from KPD (Power Key Press)
  and 'cold' boot`. The `imem 77665500` in the shim log is its own
  `RESTART_BOOTLOADER` cookie, not a crash reason. The SIGKILL storm is the
  trigger; do not use `killloop` for listener tests. At most one controlled
  restart (`psx -k locationd 9`) per boot.
- **Original locationd restored, detours reverted (2026-11-25).** The patched
  binary is parked at `/var/local/bin/locationd` (inactive);
  `/usr/libexec/locationd` is the original again (patch site `24 03 03 94`,
  sha256 `75066240...`), restarted once as pid 289 after a cold boot of
  `safari4-cold.img`. `AutoShutdownDelay` (`com.apple.locationd`) and
  `MKRotateEnabled` (`com.apple.Maps`, `com.apple.MapKit`) were deleted via
  `as501 cfprefs ... current`; all read back `(unset)`.
- **Next test (needs a charged battery).** Cold boot with `safari4-cold.img`
  (kernel `bd6aa2bd...`, 0160+0161; args in
  `logs/runs/safari4-cold/cmdline`), start one
  `synclient com.apple.locationd.synchronous 120 1000` from early boot, and
  launch Maps once. If Maps still hangs, stop probing the daemon queue: the
  listener is drained after startup, so patch MapKit's
  `isAuthorizedForPreciseLocation` / `MKCoreLocationProvider
  accuracyAuthorization` to return a fixed authorization instead of the
  synchronous call. New phone tools this session: `rename`, `mtltest`,
  `killloop` (do not use), `as501`, `cfprefs`, `lsdir`.
- **Client-side bypass identified: patch `MKCoreLocationProvider
  accuracyAuthorization` (2026-11-25).** The crash report
  `logs/runs/maps1/Maps-2026-11-24-104552.ips` confirms the exact stack:
  `-[MKMapView(MKHeadingAdditions) _rotationPossible]` ->
  `-[MKLocationManager isAuthorizedForPreciseLocation]` ->
  `-[MKCoreLocationProvider accuracyAuthorization]` ->
  `_accuracyAuthorizationOnQueue` -> `_updateAuthorizationStatus` ->
  `xpc_connection_send_message_with_reply_sync` on
  `com.apple.locationd.synchronous`. The shared-cache relative method list
  was decoded with the cache's own base, not a guessed one:
  `objc_opt_t.relativeMethodSelectorBaseAddressOffset` at
  `__objc_opt_ro` (`0x1800e8a18`) is `0x21b0d87`, so the selector base is
  `0x18229979f`; method entries are 12 bytes (header `0xC000000F`), with
  the name offset relative to that base and types/IMP relative to their
  own fields. Results:
  `MKLocationManager isAuthorizedForPreciseLocation` IMP
  `0x18e9ce0b0` (list `0x18eb8ad20`), and
  `MKCoreLocationProvider accuracyAuthorization` IMP `0x18e9f4128`
  (type `q16@0:8`, class_ro `0x1d629eed8`, list `0x18eb8a9a0`).
  The latter is in `.05` at file offset `0xe10128`. The first idea was a
  one-site `mov x0,#0; ret` at `accuracyAuthorization`, but the final patch
  is the three-site version at the top of this section: force status 3 and
  full accuracy in `_updateAuthorizationStatus`, and make
  `isAuthorizedForPreciseLocation` / `isLocationServicesEnabled` return true.
  The `.05` was backed up, staged, verified byte-for-byte, atomically renamed,
  and tested after a reboot; see the top section for hashes and offsets.

### Video decode: YouTube fails because the port has no H.264 decoder (2026-11-24)

Safari now renders YouTube correctly with `sweetsurf10=2`, but every video fails
with YouTube's generic playback error (Playback ID `TilHPqRV7crsSU7F` in the
`11:31`/`11:36` screenshots). This is not a YouTube or network problem.

- **Local proof.** `http://192.168.1.12:8000/video.html` (served from the Mac)
  loaded two plain H.264 MP4s (`Big_Buck_Bunny_360_10s_1MB.mp4`,
  `sample-5s.mp4`). Both downloaded fully (HTTP 200 in the server log) and both
  `<video>` elements showed the not-playable icon; the screenshot is
  `logs/runs/safari4-cold/shot-local-video4.png`.
- **Cause.** `oslog` during the load
  (`logs/runs/safari4-cold/oslog-video.txt`) has
  `mediaserverd[...] (AVD.videodecoder) AVDRegister - AppleAVDCheckPlatform() returned FALSE`
  followed by `HTMLMediaElement::mediaLoadingFailed ... error = 6` and
  `entered with networkState Loading, exiting with DecodeError`. The only video
  decoder the iOS media stack knows here is Apple's `AppleAVD`; its platform
  check refuses to register on this non-Apple platform. No other decoder
  (H.264/HEVC/VP9/AV1) is registered.
- **Kernel side.** `work/boot/kernel-audio/kernel.development.sweet` contains no
  AppleAVD driver and no Qualcomm Venus driver; there is no video decoder in the
  kernel at all. `AppleAVD` is a closed-source iPhone-X kext tied to Apple's AVD
  hardware, which the SD855 does not have.
- **Consequence.** YouTube's page, layout, thumbnails and 10-bit rendering work,
  but video playback cannot start. Audio-only playback has not been tested;
  the same missing decoder applies to any H.264/HEVC video, including local
  files and the Photos app.
- **What a fix needs.** Either (a) a software H.264 decoder integrated into the
  media stack/WebKit (needs an iOS userland build route, which is currently
  missing: no iPhoneOS SDK, no `work/userland/bin/ios-cc`), or (b) a Qualcomm
  Venus video driver plus a VideoToolbox/AVD-compatible plugin. Both are large
  projects, not a boot-arg fix. Do not spend more time on YouTube-specific
  network/DRM theories: the local MP4 reproduces it without YouTube.

### Safari: deep-color `b3a8` surfaces fixed with `sweetsurf10=2` (2026-11-24)

Safari live pages were black while the tab-view thumbnails were correct. The
root cause is WebKit's deep-color backing store, not WebContent drawing.

- **Surfaces.** With `screenSupportsExtendedColor()` true, WebKit's GPU process
  allocated two-plane `kCVPixelFormatType_30RGBLE_8A_BiPlanar` (`'b3a8'`,
  `planes 2`, 5 bytes/pixel) for non-opaque layers. Opaque layers used
  one-plane `'w30r'`, which worked.
- **Rejection.** SweetMetal2's
  `newTextureWithDescriptor:iosurface:plane:` returns nil for any surface with
  `IOSurfaceGetPlaneCount(surface) != 0` (and for any `plane != 0`). backboardd
  then logged `Failed to allocate MTLTexture from IOSurface 0x..` and the page
  stayed black. The tab-view thumbnail never took that path.
- **MobileGestalt was not the lever.** `CacheExtra["Aixt/MEN2O2B7f+8m4TxUA"]`
  (`HasExtendedColorDisplay`) set to false survived the `safari2-mg` cold boot
  byte-for-byte, but WebKit still created `'b3a8'` `planes 2` surfaces. The
  original cache was restored byte-for-byte; the copy is in
  `backup/mobilegestalt-2026-11-24/` and is not an active change.
- **The kernel already has the workaround.** `SweetSurface.cpp` remaps the
  10-bit formats (`'w30r'`, `'l10r'`, `'w30R'`, `'b3a8'`) to one-plane BGRA.
  Patch 0124 limits that to `com.apple.WebKit.WebContent` by default;
  `sweetsurf10=2` applies it to every client, `=0` disables it.
- **Proof.** `safari3-surf10` (warm boot of the same kernel/ADT/args plus
  `sweetsurf10=2`) logged every `com.apple.WebKit.GPU` surface as
  `fmt 0x42475241` (BGRA) `planes 0`, with no `'b3a8'` and no `planes 2` left.
  Safari rendered its offline error page, and a local
  `http://192.168.7.1:8000/test.html` served from the Mac rendered full-screen
  red/green/blue with text:
  `logs/runs/safari3-surf10/shot-local-colors.png`.
- **Cold-boot result.** `safari4-cold` (same image/ADT/args plus
  `sweetsurf10=2`) reached Wi-Fi (192.168.1.100) and rendered YouTube and a
  local H.264 test page correctly; screenshots are in
  `logs/runs/safari4-cold/`. Video playback still fails in the decoder, not the
  renderer (see the video-decode section above).
- **Side effect of `=2`.** Clients that hard-code a 10-bit format (CA's software
  renderer in chronod, widget extensions such as NewsToday2) can get wrong
  colours because the remap is global. No such corruption was seen in the
  Safari/YouTube test; if it appears, restrict the remap to the WebKit GPU and
  WebContent process names in `SweetSurface.cpp` instead of using `=2`
  globally.

### audio11: the capture-source wedge is fixed; mic and speaker still work (2026-11-24)

The stale `com.apple.coremedia.capturesource` MachService was removed from the
mediaserverd launchd job and the phone cold-booted. The wedge no longer
reproduces.

- **Patch.** Fetched the current `/System/Library/xpc/launchd.plist` (792698
  bytes, 530 jobs, byte-identical to `work/daemons/launchd.plist.after`) and
  `/System/Library/LaunchDaemons/com.apple.mediaserverd.plist` (4716 bytes) to
  `backup/capturesource-2026-11-24/`. `tools/cepheus-capturesource-plist.py`
  removed only `com.apple.coremedia.capturesource` from the mediaserverd job
  (87 -> 86 MachServices) in both; the readbacks matched the patched files.
  These two plists are the only persistent changes; the rollback is to put the
  two fetched originals back as `0644` and reboot.
- **Boot.** `audio10` was a warm boot used only to apply the patch; the user
  then powered off and cold-booted to fastboot for `audio11`, because the
  touchscreen needs a cold boot. Same kernel (`bd6aa2bd...`, 0160+0161) and
  args as audio9, including `mic=4`; the full command line is
  `logs/runs/audio11/cmdline`.
- **The service is gone.** `machsvc lookup com.apple.coremedia.capturesource`
  returns `unknown error code (0x44e)` (`BOOTSTRAP_UNKNOWN_SERVICE`), so
  launchd no longer hands out the placeholder port. `machsvc` was the
  macOS-SDK fallback build and loaded fine on the phone.
- **First test (SpringBoard 25).** The user opened Control Center, tried the
  volume buttons and home gesture, recorded in VoiceMemos twice (6.2 s and
  7.2 s), and tried Control Center again: everything stayed responsive.
- **Recurrence test (SpringBoard 437).** `psx -k SpringBoard 9` restarted
  SpringBoard; the user repeated Control Center, volume/home and a 4.5 s
  VoiceMemos recording. It stayed responsive. Both thread-0 stacks are in
  `__CFRunLoopServiceMachPort`/`__CFRunLoopRun`, not `mach_msg`/libxpc.
- **Evidence that the old path ran.** The restart log has
  `SpringBoard[437] (AVFCapture) _registerVideoDevicesOnce: Did not find front
  wide camera. registeredVideoDevices: ()` at 10:43:41.751, and the function
  returns; the old wedge was inside `_registerVideoDevicesOnce`. The
  `Tried to copy proprietaryDefaultsSource but got NULL` string did not appear
  in the oslog, so the stronger evidence is the completed registration plus
  the responsive UI.
- **Mic and speaker.** All three VoiceMemos sessions delivered 48000 frames/s,
  0 empty, 0 errors and a clean teardown: recording 1 6.2 s at
  -57.3/-60.0/-59.4 dBFS (peaks 211/330/198), recording 2 7.2 s at
  -55.3/-63.7/-63.7 (peaks 325/141/144), recording 3 4.5 s. The user played
  back the latest memo and heard their voice; `sound_test route` reports
  Speaker and `sound_test tone 2` handed over 96000/96000 frames and was
  audible. The levels are lower than audio9's -42.9 dBFS speech test, but the
  memo is audible; this is level/gain, not a dead path.
- **Logs.** `logs/runs/audio11/` has `live.txt`, `oslog-capture.txt`,
  `oslog-restart.txt`, `pstack-springboard-after.txt`,
  `pstack-springboard-restart.txt`, `psx.txt` and `machsvc-lookup.txt` (the
  `0x44e` readback); the plist backups are in
  `backup/capturesource-2026-11-24/`.
- **Still open.** The correct long-term fix is to make mediaserverd find and
  start `com.apple.CMCapture` so it checks the service in; the framework
  directory has no top-level `CMCapture` binary (the image is in the shared
  cache), so first establish why `FigStartCaptureServers` reports it missing.
  Until then, the plist edit is the fix and the camera stack remains absent.

### audio9: microphone capture works; stopping a recording wedges SpringBoard in the capture-source XPC (2026-11-24)

The audio9 kernel (`bd6aa2bd...`, 0160+0161) booted cold at 23:10 with the
audio8 args plus `mic=4` (`logs/runs/audio9/cmdline`). The microphone now works
end-to-end:

- **The channel define/activate is ACKed.** The audio8 fix works: `the
  messaging bandwidth for the codec's satellite (30 slots): reserved`, then
  `channel 133 ... define and activate (tid 98)` and the TX port is `UP` at
  101.975, **3 ms later**. The same at 139.451 (tid 219) and 283.403 (tid 84);
  no `NO ACK` and no retry. The full DSP-first order still runs (session 2,
  COPP 9, `SLIM_0_TX` port 0x4001, WCD9340 MIC BIAS3/AMIC3/DEC5 writes).
- **Real frames, clean teardown.** Each of the three mic sessions delivered
  48000 frames/s in 50x20 ms periods, 0 empty, 0 errors. The VoiceMemos test at
  t~283 captured speech at -42.9/-37.4/-38.5 dBFS (peaks 1911-3061); the driver
  then logged `the stream, closed`, `the device path, closed`, `channel 133
  ... down` and `the last user: the codec's clocks off`. `sound_test tone 2`
  still handed over 96000/96000 frames and `sound_test route` still reports
  Speaker.

**The stop still wedges SpringBoard.** It happened twice: the first recording
at t~283 (SpringBoard 25, mediaserverd 27), and again after a SpringBoard
restart at 14:31 phone time (SpringBoard 689, mediaserverd 544). Both
`pstack-springboard-wedge*.txt` have the same thread 0: `mach_msg` <- libdispatch
`_dispatch_mach_send_with_result_and_wait_for_reply` <- libxpc
`__xpc_connection_activate_if_needed` <- CMCapture's
`__csr_ensureClientEstablished_block_invoke` (0x1a2030794) waiting for a reply
from `com.apple.coremedia.capturesource`. SpringBoard's main run loop never
returns, so volume/power, the home gesture and Control Center/Notification
Center are ignored while app touch continues through backboardd.

- **Corrected caller chain.** The previous `CoreMedia+0xf3934` frame was a
  nearest-symbol artifact. After subtracting slide `0x4a218000`:
  `_csr_ensureClientEstablished_block_invoke` <- `figXPCCreateXPCConnectionInternal`
  / `FigXPCRemoteClientCreateWithConnectionCreatingBlock` <-
  `-[AVCaptureProprietaryDefaultsSingleton _updateProprietaryDefaultsSource:]`
  <- `+[AVCaptureProprietaryDefaultsSingleton objectForKey:]` <-
  `+[AVCaptureFigVideoDevice _devicesWithPriorRegisteredDevices:]` /
  `__registerVideoDevicesOnce` <- `+[AVCaptureDevice _devicesWithDeviceTypes:
  mediaType:position:]` <- `+[AVCaptureDeviceDiscoverySession
  discoverySessionWithDeviceTypes:mediaType:position:]` <-
  `-[AVControlCenterCaptureDeviceWatcher
  initWithSupportedVideoEffectsDidChangeHandler:]`. The watcher is set up
  once per SpringBoard process (`__registerVideoDevicesOnce`), so the first
  capture after each start wedges again.
- **Root cause shape.** launchd advertises the service because the boot cache
  `/System/Library/xpc/launchd.plist` (the phone boots with
  `launchd_unsecure_cache=1`) has the `com.apple.mediaserverd` job with
  `com.apple.coremedia.capturesource` under `MachServices` (value `true`); the
  per-job `/System/Library/LaunchDaemons/com.apple.mediaserverd.plist` has the
  same entry, and it is the only LaunchDaemon that does. mediaserverd never
  `bootstrap_check_in`s it: a restart 900 -> 2016 with `oslog -l
  mediaserverd` shows no FigCapture, `FigStartCaptureServers` or
  capturesource activity at startup, and MediaSafetyNet stays `Cam(Cold)
  Mic(Cold)`. CMCaptureCore's `_FigStartCaptureServers.cold.1` (0x1d3fdca3c)
  only logs `Could not find com.apple.CMCapture` and returns; it does not
  abort, and mediaserverd's startup produced no such line. The client therefore
  gets launchd's placeholder port, sends its first message, and waits forever.
  `_csr_ensureClientEstablished` is a `dispatch_once`, so every later caller
  waits on the same hung block.
- **Offline validation on the host (macOS launchd).** A temporary user
  LaunchAgent with a `MachServices` entry and `/bin/sleep 600` (a program that
  never checks in) reproduced the phone's behaviour: a
  `xpc_connection_send_message_with_reply_sync` to the advertised name was
  still blocked after 5 s. After removing the `MachServices` key and reloading
  the job, the same call returned immediately with `Connection invalid`. In
  the first setup, `bootstrap_check_in` from an independent process failed with
  `0x44c` (`BOOTSTRAP_NOT_PRIVILEGED`), so a helper cannot claim the service
  while launchd has it assigned to mediaserverd. This is macOS launchd/libxpc,
  not the phone, but it exercises the same mechanism; the on-phone `machsvc
  checkin` is now only a confirmation.
- **Recovery.** Restarting the wedged SpringBoard and mediaserverd restored a
  normal UI; at the end SpringBoard 1781's thread 0 was back in `CFRunLoop`
  and mediaserverd 2016 was running, with VoiceMemos gone. This is a recovery,
  not a fix: the first capture event after a SpringBoard start should wedge
  again.

**Next, in order (the phone is disconnected; the plist edit needs approval):**

1. With the phone connected and booted from the audio9 command below, fetch the
   **current** `/System/Library/xpc/launchd.plist` and
   `/System/Library/LaunchDaemons/com.apple.mediaserverd.plist` with
   `tools/cepheus-files.py get`, and keep those two files as the backups (do
   not use `work/daemons/launchd.plist.before`, which still has the removed
   vmd/dasd jobs; the existing `.orig` is the first-boot copy). Run
   `tools/cepheus-capturesource-plist.py IN OUT` on both, put the patched
   files back as `0644`, and reboot. The tool removes only
   `com.apple.coremedia.capturesource` from the mediaserverd job and leaves its
   other MachServices alone. This is a persistent rootfs edit; the rollback
   is putting the two fetched originals back and rebooting. A failed lookup
   makes `_updateProprietaryDefaultsSource:` log `Tried to copy
   proprietaryDefaultsSource but got NULL` and return. The error path is real,
   not a guess: CMCapture's block stores the `FigXPCRemoteClientCreate...`
   error at `[ctx+8]+0x18` and returns (0x1a2030810-0x1a2030828), and
   AVFCapture tests the returned source for NULL and only logs
   (0x19f0f53dc-0x19f0f54c0).
2. Test a VoiceMemos recording: start, speak, stop. The expected log is
   `Tried to copy proprietaryDefaultsSource but got NULL` from AVFCapture and
   no `mach_msg` wait in SpringBoard; volume buttons, the home gesture and
   Control Center must stay responsive. Then confirm speaker playback and mic
   capture still work.
3. Optional confirmation: install `machsvc` and `xpcsvc` from
   `phone/tools/out/` as `/var/local/bin/` and run `machsvc lookup
   com.apple.coremedia.capturesource` / `machsvc checkin ... 30`. On the host,
   check-in was refused with `BOOTSTRAP_NOT_PRIVILEGED`, so a refusal on the
   phone is expected and means the plist edit is the only fix.
4. The correct long-term fix is to make mediaserverd find and start
   `com.apple.CMCapture` so it checks the service in. The framework directory
   has no top-level `CMCapture` binary (the image is in the shared cache), so
   first establish why `FigStartCaptureServers` reports it missing.

The standard build is blocked: `ios-flame/work/userland/bin/ios-cc` is
present but `xcrun --sdk iphoneos` fails on this host (only
`/Library/Developer/CommandLineTools` is installed; there is no Xcode or
iPhoneOS SDK), so `phone/tools/build.sh` cannot run. `machsvc` and `xpcsvc`
were instead cross-built once with the macOS SDK
(`clang -target arm64-apple-ios16.0 -isysroot "$(xcrun --sdk macosx
--show-sdk-path)"`), which links `/usr/lib/libSystem.B.dylib` and emits an
iOS-platform Mach-O; both are ad-hoc signed at `phone/tools/out/` but have not
been loaded on the phone yet. `xpcsvc` resolves libxpc with `dlopen`/`dlsym`
because the SDK marks `xpc_connection_create_mach_service` unavailable on iOS;
it links only libSystem and was smoke-tested as a macOS build. If the phone
rejects them, rebuild with the iOS SDK when Xcode is back. A boot of audio9 is:

```
tools/cepheus-run.sh audio9 -k work/boot/kernel-audio/kernel.development.sweet \
  -A work/boot/cepheus-amp.adt -G -s 900 \
  -a "adsp=1 sound=4 speaker_probe=2 battmgr=0 sweetusb=2 cepheustouchpanelpor=0 cepheustouchpanel=0 sweetampforcep=1 sweetmtl=2 mic=4"
```

### audio8: the mic path comes up to the channel define; the manager's ACK (2026-11-23)

The audio8 kernel (`700c2c10...`, built from 0160+0161) booted with the audio7
args plus `mic=4` and `-A work/boot/cepheus-amp.adt`. `/dev/hakios-mic` and
`/dev/hakios-audio` both appeared. Holding `/dev/hakios-mic` open ran the whole
path: QMI/QRTR, NGD, codec enumeration (interface 0xce, generic 0xcf, Tavil
0x108), MCLK, WCD9340 bring-up, the DSP stream/COPP port, AFE `SLIM_0_TX`
(0x4001), and the codec's MIC BIAS3/AMIC3/DEC5 writes. It failed at the last
step: `DEF_ACT_CHAN` for channel 133 got `NO ACK within 1000 ms`; the
`CONNECT_SRC` before it was ACKed (`c5 25 ff 5f 20`), so the manager's ACK to
the define was the one missing. The recording broke off cleanly at 1.4 s; no
VoiceMemos/wedge test was run, and speaker playback was not retested.

- **Cause (source comparison).** Linux's `ngd_allocbw()` sends `REQ_BW` + a
  `RECONFIG_NOW` before the first `DEF_ACT_CHAN` (`sched.msgsl !=
  pending_msgsl`, 30 slots), and `ngd_xfer_msg()` waits for `CONNECT_SRC`'s
  generic ACK before returning; the cepheus driver did neither. The NGD holds
  only one received message, so the connect's ACK and the manager's ACK to the
  define raced.
- **Fix in 0160.** `tx_connect_src()` now waits for its generic ACK;
  `tx_reserve_bw()` sends `REQ_BW` (30 slots) + `RECONFIG_NOW` once per bus;
  `tx_define_activate()` logs its TID before the wait; `tx_remove()` waits for
  all three ACKs; a failed `hakios_slim_tx_on()` now removes/disconnects the
  half-up port (as `wcd9xxx_close_slim_sch_tx()` does) so the two retries start
  clean. The timeout log prints NGD status/interrupt state.
- **Patch.** Regenerated (9833 lines, 13 files); `git apply --check` and a full
  apply pass at `1c09a18` in `/private/.../xnu-audio-check`.
- **Not booted.** The phone is disconnected; the new kernel has not been built
  or booted.

**Next (done in audio9):** build the new kernel (same CI flow), connect the
phone, and `fastboot boot` it with the audio8 args:
`tools/cepheus-run.sh audio9 -k <kernel> -A work/boot/cepheus-amp.adt -G -s 900
-a "adsp=1 sound=4 speaker_probe=2 battmgr=0 sweetusb=2
cepheustouchpanelpor=0 cepheustouchpanel=0 sweetampforcep=1 sweetmtl=2 mic=4"`.
Hold `/dev/hakios-mic` open for a few seconds: the serial should show the
bandwidth reserved, `channel 133 ... define and activate`, then `UP`. Then test
VoiceMemos and the SpringBoard wedge, and confirm speaker playback.
Never flash; keep the bootloader rules from NOTES.md. (audio9 confirmed the
ACK path and real mic frames; the remaining wedge is the capture-source XPC,
not the SLIMbus define.)

### audio7: the microphone attempt wedges SpringBoard's main thread (2026-11-22 21:50)

Same kernel (`37c67296...`) and args as `audio6` (`-s 900`), booted 21:31:39.
The display, speed and app touch were good; the buttons/gestures worked until
the user tried to record with VoiceMemos. The app showed the microphone was not
working, and then system input died again while app touch kept working.

- **The wedge is in SpringBoard's main thread, in the capture stack.** `pstack`
  at 21:34-21:40 (`logs/runs/audio7/pstack-*.txt`) shows thread 0 in
  `mach_msg` ← `libdispatch+0x36308/0x36694` ← `libxpc+0xe0ec` ←
  `CoreMedia+0xf3934/...` ← `CMCapture+0x14a820` ← `libdispatch`. That is a
  synchronous XPC call into the capture service; SpringBoard's main run loop
  never returns, so the volume/power buttons, the home gesture and Control
  Center/Notification Center are all ignored. App touch still works because
  backboardd delivers it on its own threads.
- **The other daemons are idle, not deadlocked.** backboardd (58),
  mediaserverd (27, then 463 after a restart), accountsd (107) and lockdownd
  (73, then 411) thread 0 are all in normal CoreFoundation run loops
  (`CoreFoundation+0x74148/0x752e0/0x79d20`), with `Foundation+0x3eef8` where
  a run loop is entered. **Correction to the audio6/edge-forcep reading:** those
  frames are CoreFoundation/Foundation, not `liblockdown`; accountsd and
  lockdownd were not blocked in the Accounts/FairPlay call in these stacks.
  The FairPlay boot hang and its lockdownd patch are still real, but they are
  not what wedges this run.
- **The microphone device does not exist yet.** `/dev/hakios-audio` is the only
  hakios device; `/dev/hakios-mic` is absent. The custom
  `/Library/Audio/Plug-Ins/HAL/HakiosAudio.driver` has an input path that opens
  `/dev/hakios-mic`, and Apple's `VirtualAudio.plugin` is enabled in
  `/Library/Audio/Plug-Ins/HAL/` even though `tools/sweet-root-tweaks.py`
  disables it ("mediaserverd crash") and an identical copy sits in
  `HAL.disabled/`. The capture service is left waiting for an input stream that
  never starts, and SpringBoard's synchronous query waits behind it.
- **Recovery.** `psx -k SpringBoard 9` clears it: the new SpringBoard (732) has
  its main thread back in a normal run loop. The harness timed out
  ("run did not return to fastboot in 1080 s"); the phone stayed up and the xnu
  ring was not pulled.

**Next (superseded by the audio8 entry):** (1) move `HAL/VirtualAudio.plugin`
out of `HAL/` (the repo tweak already does this; the `HAL.disabled` copy is
byte-identical); (2) make the `HakiosAudio` plugin fail the input stream
immediately when `/dev/hakios-mic` is missing, or stop advertising an input
until the mic driver exists; (3) boot `audio8` with the same args and retry
VoiceMemos; if it still wedges, capture SpringBoard/backboardd/mediaserverd
`pstack`s and a live `oslog` during the attempt.

### audio6: correct display and speed; SpringBoard system input wedged (2026-11-22 21:26)

The good graphics/scheduler args fixed the size and the lag: with
`sweetampforcep=1 sweetmtl=2 sweetgpu=1` the display was the right size and
the UI responsive. But system-level input stopped working: volume +/- and the
power button did nothing, and the home gesture and Control
Center/Notification Center swipes were ignored, while app touch worked.

- **Stacks (corrected in the audio7 entry).** `pstack` at 21:21 and 21:26
  (`logs/runs/audio6/pstack-*.txt`): SpringBoard (25) thread 0 is in the same
  `CMCapture` → `CoreMedia` → `libxpc` synchronous XPC wait seen in audio7;
  backboardd, accountsd, lockdownd and runningboardd are in normal
  CoreFoundation run loops. The earlier "Foundation synchronous-XPC" reading of
  `0x186e5c148/0x1d1bee0ec` was wrong: those are CoreFoundation/Foundation
  run-loop frames, not liblockdown.
- **The kernel key driver is not the cause.** `sweet_keys.c` polls PMIC PON
  and GPIO6; the audio4 log shows `SWEET KEYS: key=0` (power) and `key=2`
  (volume down) events, and `sweet_hid_key` maps them to Consumer Power /
  Volume. The audio6 kernel is the same binary (`37c67296...`); the missing
  response is above the kernel.
- The run's live log was empty again (the harness's `cepheus-live.py` did not
  capture), and the phone did not reach the rescue before this entry; the xnu
  ring will be checked when it does.

**Next:** the wedge is the capture/microphone path, not the Accounts/lockdown
XPC: restarting SpringBoard (`psx -k SpringBoard 9`) clears it, but a new
recording attempt wedges it again. Follow the audio7 entry's next steps
(disable `VirtualAudio`, fail the input stream fast, then boot `audio8`).

### audio5: display lit; missing GPU/force-P args made it laggy (2026-11-22 21:20)

The display-safe touch config works: with `cepheustouchpanelpor=0
cepheustouchpanel=0` the panel stayed lit through the FTS rail cycle, the
system reached SpringBoard, and audio still played. But the run was much
laggier than `kernel-wifi-battery` and the display size was wrong because the
`audio5` cmdline omitted the graphics/scheduler args the good run used:

- `sweetampforcep=1`: edge scheduler puts interactive/standard-daemon/app
  threads on the P (A76) pset; without it everything stays on E (little cores).
- `sweetmtl=2`: the Metal2 bridge.
- `sweetgpu=1` (added by `-G`): Adreno GPU presentation. The good run
  presented a 1088-px stride; the CPU path presents 1080/1125, which is the
  wrong-size image the user saw.

`audio6` boots the same kernel with all of them plus the audio and
display-safe touch args (`-s 600`). The `audio5` harness shell died with
`Shell.NotFoundError` and saved no `live.txt`/`xnu.txt`, so the user's
observation is the source for this entry.

### Speaker playback confirmed; panel black after FTS start (2026-11-22 16:16)

The rebuilt kernel with 0160+0161 (SHA256 `37c67296...`,
`work/boot/kernel-audio`) booted cold from fastboot with
`adsp=1 sound=4 speaker_probe=2 battmgr=0 sweetusb=2` (`logs/runs/audio4`).
No `io_submap` panic: the FTS thread mapped its tiles and the system reached
SpringBoard (SSH at `192.168.7.2` works).

- **The speaker plays.** The charging and lock sounds were audible, and a
  controlled `/var/local/bin/sound_test tone 2` played 1 kHz/440 Hz at 0.50 of
  full scale: `sound_test: 96000 of 96000 frames handed over`; `sound_test
  route` reports `Speaker "Speaker"` as the output. This is the first sound
  from the built-in speaker through the ported ADSP/QUAT_MI2S/CS35L41 path.
- **Open: the panel is black, and the cause is now known.** The system is up
  and sounds play, but the display never lights. The `audio4` log shows the
  FTS thread's boot rail cycle dropping panel VCI/reset at 131.472 s
  (`panel por=1`), then the 0144 SET_ON replay at 151.477-151.747 s
  (`34 cmds, 33 sent, 0 errors`; the one skipped command is the intentional
  `0x51` brightness step), and no `panel replay video off` line because
  `cepheustouchvideo` defaults to 0. This is the known 0144/0145 defect: the
  replay itself kills the panel (HANDOFF 0145/0146, `touch-0146-video` showed
  `cepheustouchvideo=1` also stops the command DMA, so it is unusable). The
  log's later display-on events (170.4, 172.5, 200.9, 204.4, 208.0, 414.5 s)
  only reset/sense the touch controller and reassert brightness; they never
  retry the panel init. The fix is the known-good display configuration:
  keep panel VCI/reset powered and skip the replay
  (`cepheustouchpanelpor=0 cepheustouchpanel=0`), which `touch-0146-noreplay-full`
  proved keeps display and power-key wake stable through a full touch rail
  cycle. On a cold boot the panel is already initialized by ABL, so neither
  the panel POR nor the replay is needed.

### First audio boot: ADSP and MI2S verified; io_submap panic fixed (2026-11-22 15:35)

The first CI audio kernel (`work/boot/kernel-audio/kernel.development.sweet`,
SHA256 `c8ae48a0...`) booted with
`adsp=1 sound=1 speaker_probe=0 battmgr=0 sweetusb=2` (`logs/runs/audio3`).
The audio stack itself worked:

- **ADSP up.** Step 11 at 16.140 s: `THE AUDIO DSP IS UP AND LINKED`, node 5,
  8 services, APR channel open; the AFE service (4) answered every request
  (`0x110e8` -> `0x100f3`/`0x100ef`/`0x100e5`/`0x100e6`).
- **MI2S clock at the pins.** `sound:` configured gpio137-140 and asked the DSP
  for the bit clock (`0x106`, 3.072 MHz), the port (I2S, 1x24-bit on SD0,
  48 kHz, word select ours) and start. The GPIO sampler then measured
  **14393 changes / 10000 ones on gpio137** and **1027 changes / 10020 ones on
  gpio138** in 20000 reads: `THE INTERFACE'S CLOCK AND FRAME SYNC RUN at the
  pins`. The test stopped the port, clock and pins cleanly at 21.204 s.
- **Panic at 28.5 s** (photo, and `mach_absolute_time` 0x23061300):
  `kmem_alloc(..., 540672, 0x100021): failed with 3 @vm_kern.c:170`, backtrace
  `fts_thread+0x110 -> io_map -> kmem_alloc`. The FTS thread maps its three
  TLMM tiles (2 x 0x81000 + 0x20000 = 1.2 MB) 20 s into boot. The 8 MB
  `io_submap` had no 528 KB page left because the audio stack had mapped its
  registers with plain `ml_io_map` (sound's 1 MB pin-controller window plus
  ADSP's ~80 KB). `speaker_probe=0` had only moved the failure from ADSP step 7
  (`rail_position`'s `ml_io_map(0xc3f0000)`, the first panic) to the touch
  thread; the speaker probe was never the cause.

**Fix (built and verified):**

- `xnu/patches/0160-cepheus-audio.patch` regenerated (7,379 lines): every audio
  `ml_io_map` is now `ml_io_map_unmappable(..., VM_WIMG_IO)` (kernel_map),
  including the command-database pointer and the CS35L41 TLMM tiles.
- `xnu/patches/0161-cepheus-touch-io-map-kernel-map.patch` (new, 34 lines):
  the FTS thread's three TLMM tiles likewise use `ml_io_map_unmappable`.
  `sweet_touch.c` is disabled by default (`sweettouch=0`) and unchanged.
- `tools/validate-repo.py` passes (157 patches, 0001-0161); 0160 then 0161
  apply cleanly to a detached 0159 worktree.
- The CI kernel built from this (`37c67296...`) contains the fix: `fts_thread`
  and `rail_position` both call `ml_io_map_unmappable`; `audio4` reached
  SpringBoard with no `io_submap` panic.

**Next:** boot with the known-good display config (skip the panel POR and the
SET_ON replay; keep the touch rail cycle):

```
tools/cepheus-run.sh audio5 -k work/boot/kernel-audio/kernel.development.sweet \
  -A work/boot/cepheus-amp.adt -s 300 \
  -a "adsp=1 sound=4 speaker_probe=2 battmgr=0 sweetusb=2 cepheustouchpanelpor=0 cepheustouchpanel=0" \
  -g "adsp:|cs35l41|sound:|hakios-audio|SWEET FTS|SWEET FB: display|SWEET BL: DCS|panic"
```

The display should stay lit (the shim/ABL panel init survives the touch rail
cycle), and the speaker should still play. If it does, the remaining audio work
is microphone capture (`hakios.slim.c` + `hakios.mic.c`) and the touch
ghost/re-arm behavior on warm starts.

### Kernel audio stack ported; CI build, then first speaker test (2026-11-22 14:45)

The ADSP/QUAT_MI2S/CS35L41 stack from `not-exyy/ios-cepheus` (HakiOS) is in
this tree as `xnu/patches/0160-cepheus-audio.patch` (11 files, 7,249 lines
added). Until now the userland `HakiosAudio` HAL had no `/dev/hakios-audio`,
so every write it made was discarded.

- **Drivers.** `bsd/dev/hakios.adsp.c` (PAS boot, SMP2P, GLINK, QRTR, APR,
  battery-manager thread started by default, `battmgr=0` disables it),
  `hakios.sound.c` (QUAT_MI2S + AFE/ASM/ADM, Apps SMMU context, `sound=N`),
  `hakios.cs35l41.c` (bit-banged I2C on GPIO 51/52, reset/IRQ pins,
  OTP/ROM init, boost, DAI), `hakios.guard.c` (integer speaker protection:
  200 Hz high-pass, RMS/thermal averages, peak limiter), `hakios.audio.c`
  (`/dev/hakios-audio`, volume ioctl, sink, recording); headers
  `bsd/sys/hakios.audio.h` and `bsd/sys/hakios.input.h`.
  `bsd/dev/cepheus_audio_glue.c` holds the four shared locks
  (`hakios_aop_mailbox_lock`, `hakios_smem_alloc_lock`, `hakios_rsc_lock`,
  `hakios_smmu_lock`), `loader_sound[3]`, and no-op stubs for the parts not
  built yet (mic, SLIMbus, haptic, torch, camera, virtio-sound, small-image
  file server, battery report, loader hand-off).
- **Adaptations for this tree.** `HAKIOS_SOC_BASE` is now `0x01000000`
  because `pe_arm_get_soc_base_phys()` returns our ADT's `/arm-io` ranges
  base, not `0x00400000`. `choose_board()` maps `device_type = "sweet-io"`
  to `cepheus` in both the ADSP and sound drivers, so `tools/mkadt.py` stays
  unchanged. `root_file()` falls back to `/fw/adsp/%s`: all 14
  `adsp.mdt`/`adsp.b00..b13` files are already there (plus the CS35L41
  `.wmfw`/`.bin` under `/fw/cs35l41/`; the sound driver does ROM/OTP init and
  does not load them).
- **Integration.** `bsd/conf/files` builds the six new sources as `standard`;
  `sweet_ufs_init()` calls `hakios_audio_init()` then `hakios_adsp_init()`
  after `sweet_pmem_init()`; `sweet_rpmh.c` now takes `hakios_rsc_lock` so
  the RPMh sequencer is shared with the ADSP's rail requests instead of being
  raced by `sweet_touch_init()` at boot.
- **Checked here.** The patch applies cleanly to a detached worktree of the
  patched baseline (0159), and `tools/validate-repo.py` passes (156 patches,
  0001-0160 contiguous). This host cannot compile a kernel (no Xcode /
  iPhoneOS SDK), so the first compile is CI's.
- **Next test.** Push, let `.github/workflows/xnu.yml` build, download the
  artifact, make a boot image with `tools/cepheus-run.sh`, and boot it with
  `adsp=1 sound=4 speaker_probe=2 battmgr=0`, for example
  `tools/cepheus-run.sh audio1 -k <downloaded>/kernel.development.sweet
  -a "adsp=1 sound=4 speaker_probe=2 battmgr=0" -s 300
  -g "adsp:|cs35l41|sound:|hakios-audio"`.
  Expected console order:
  `cs35l41: ... device id ...` (probe only, chip put back in reset),
  `adsp: THE AUDIO DSP IS UP AND LINKED ...`, `sound: THE AUDIO STREAM GOES
  THROUGH CONTEXT ... OF THE SMMU`, `sound: WHAT DARWIN PLAYS GOES TO THE
  SPEAKERS ...`, then `hakios-audio: ...` once mediaserverd writes. First
  thing to check on failure is the ADSP image
  read (`adsp: N: no fw/adsp.mdt ...`, which can also mean the root was not
  mounted yet but the thread retries). If the DSP starts but sound does not,
  the numbers to read are the SMMU context, the AFE port, and the CS35L41
  `its start-up` line.
- **Still missing.** Microphone capture needs `hakios.slim.c` +
  `hakios.mic.c` (WCD934x over SLIMbus); `hakios_mic_dsp_up/down` and
  `hakios_slim_dsp_up/down` are deliberate no-ops. Panic/loader quiesce
  hooks are not wired either: the guard keeps levels safe, but a panic while
  playing can leave the amplifier powered until the next boot.

### Audio path corrected: CS35L41 on QUAT_MI2S, not WCD934x/TAS2557 (2026-11-22 13:10)

The earlier speaker plan (WCD934x `LINEOUT1/2` into a `hifi amp`, or the
TAS2557 node) is wrong for cepheus. Evidence:

- The SM8150 machine driver picks the external amplifier by
  `get_hw_version_platform()`: `HARDWARE_PLATFORM_ANDROMEDA` ->
  `tas2557.1-004c`, **`HARDWARE_PLATFORM_CEPHEUS` -> `cs35l41.0-0040`**,
  `HARDWARE_PLATFORM_RAPHAEL` -> `tfa98xx.1-0034`. The live DT's
  `cs35l41@40` is on `i2c@890000` (QUPv3 SE4, GPIO 51/52 function `qup4`),
  with `cs,cdc-reset-gpio = <&tlmm 89 1>`, IRQ TLMM 10, and boost 4 A /
  1 uH / 15 uF. The `tas2557@4c` node is present but not selected on cepheus.
- The static mixer's speaker path is **`QUAT_MI2S_RX`**: one channel,
  S24_LE. The sound card's active pinctrl is `quat_mi2s_active`,
  `quat_mi2s_sd0_active`, `quat_mi2s_sd1_active` = GPIO 136 (MCLK),
  137/138 (SCLK/LRCK), 139 (SD0), 140 (SD1). The CS35L41 is fed from
  QUAT_MI2S. The `hifi amp`/`LINEOUT1/2` route is not the speaker, and
  WSA881x is absent (`qcom,wsa-max-devs = <0>`).
- CS35L41 firmware lives in the vendor partition
  (`cs35l41-dsp1-spk-prot.wmfw` + `.bin`); the vendor driver is
  `techpack/audio/asoc/codecs/cs35l41`. First goal is register/ROM-mode
  init plus QUAT_MI2S, not the DSP.

The ADSP path is unchanged: PAS id 1, carveout `0x8be00000` + `0x2200000`,
SMEM `0x86000000` + `0x200000`, SMP2P items 443/429/423, GLINK APCS bit 8,
SMP2P bit 10, AOP bit 0, GIC SPIs 156/158/389, and the AVS APR services
(`apr_audio_svc`, AFE 4 / ASM 7 / ADM 8).

Prepared `tools/cepheus-audio-fw-extract.sh` (read-only): in TWRP it pulls
`adsp.mdt`/`adsp.bNN` from the modem partition's vfat `/image`, and the
CS35L41 firmware plus mixer/audio XMLs from the vendor partition, into
`work/audio/fw/` (gitignored). No ADSP firmware exists on the host or the
iOS root yet.

### Accounts/lockdown deadlock fixed persistently; Notes and Settings render (2026-11-22 03:10)

Same cold boot as the 00:35 entry (`work/boot/runs/edge-forcep-unlock.img`,
0157/0158/0159, `cepheustouchlog=1`, `cepheusreboot=3600`). No reboot was needed
to install the fix.

- **Root cause.** `lockdownd` blocks in `create_cesm_context` on synchronous
  FairPlay MIG calls. `fairplayd.H2` exits 0 immediately and never serves
  `com.apple.fairplayd.versioned`, so the calls never get a reply. `accountsd`
  then blocks in its `handle_get_value` queries to lockdownd, which blocks
  AccountsUI and leaves Notes black. This is the 00:35 "Accounts/lockdown
  deadlock".
- **In-memory proof.** Attached lldb to lockdownd 73, selected the MIG stub
  frame (`frame select 4`) and did `thread return 0x10000003`
  (`MACH_SEND_INVALID_DEST`) at the 0x4b0 and 0x4b3 stubs. lockdownd logged
  `create_cesm_context: FairPlayGetHWInfo failed: -42184`, completed
  `performBootSessionIntialization`, answered accountsd's
  `[com.apple.mobile.tethered_sync]:[Notes]` query with `MissingValue`, and
  entered its run loop. MobileNotes 372 then rendered the full "Welcome to
  Notes" screen; Settings 900 rendered the Apple ID row and Wi-Fi/Bluetooth
  state.
- **Persistent patch.** Four FairPlay MIG client stubs in
  `/usr/libexec/lockdownd` at file offsets `0x2b090`, `0x2b2f0`, `0x2b47c`,
  `0x2b668` (request IDs `0x4b0`..`0x4b3`, reply IDs `0x514`..`0x517`) now
  begin with `movz w0,#3; movk w0,#0x1000,lsl#16; ret` =
  `60 00 80 52 00 00 a2 72 c0 03 5f d6`, returning `MACH_SEND_INVALID_DEST`
  without a round trip. Adhoc re-sign with the original identifier
  (`com.apple.lockdownd`) and the exact original entitlements. Original hash
  `989b1dd4859125dc126eaab65e5281fd2e75b32b33e1e6c36c8ab453e2b31519`;
  patched hash `3e30e628a7681378489601a73a90ebd530cfa5a1e08cfe0ef84f15890238a5f3`.
- **Install.** `/var/local/bin/lockdownd` is the live patched copy,
  `/var/local/bin/lockdownd.patched` the same copy, and
  `/var/local/bin/lockdownd.orig` the original; `/usr/libexec/lockdownd` is a
  symlink to `/var/local/bin/lockdownd`. Killed the first patched process (856)
  to switch the symlink target; launchd started pid 888 from
  `/var/local/bin/lockdownd` after a TCP connect to 62078.
  Startup now goes from `main: Starting Up` to `intialize_wifi_syncing` in
  ~50 ms, logging the expected `FairPlayGetHWInfo failed: -42184`; no hang.
- **Verified after the swap.** lockdownd 888 in `CFRunLoopRun`; accountsd 109
  in its run loop; MobileNotes 372 and Settings 900 render; Photos 936 renders
  the empty Library ("No Photos or Videos", tab bar), so the Metal2 bridge
  still works on this boot; status bar 35-36% charging.
- **Rollback.** `tools/cepheus-files.py rm /usr/libexec/lockdownd`;
  `tools/cepheus-files.py link /var/local/bin/lockdownd.orig
  /usr/libexec/lockdownd`; `psx -k lockdownd 9`; trigger a restart (connect to
  62078 or reboot). The process name becomes `lockdownd.orig`; point the
  symlink at a copy named `lockdownd` if that matters.
- **FairPlay/pairing stays unavailable.** The patch only turns the infinite
  wait into an immediate error; it does not make fairplayd work.
- **Cold-booted and verified.** Rebooted the same image with `fastboot boot
  work/boot/runs/edge-forcep-unlock.img` at 03:17. The new lockdownd (pid 73)
  is the symlink target; it logged `main: Starting Up` at 03:17:15,
  `FairPlayGetHWInfo failed: -42184` at 03:17:17, and
  `intialize_wifi_syncing` at 03:17:19, with no hang. accountsd 108 is in its
  run loop; MobileNotes 333 rendered the full "Welcome to Notes" screen at
  03:19; lockdownd answered accountsd's
  `[com.apple.mobile.tethered_sync]:[Notes]` queries with `MissingValue`;
  status bar 39% charging. The Metal2 bridge symlinks are still present and
  MobileSlideShow 366 renders the empty Library, so the Photos fix survived
  the cold boot too. The `cepheusreboot=3600` timer restarted with this boot.

### Photos fixed: bridge limits initialized; Notes hang unchanged (2026-11-22 00:35)

Same 0157/0158/0159 kernel and cold boot as the 23:00 entry (`sweetampforcep=1`,
`cepheustouchlog=1`). The phone stayed up past the expected reset and was
genuinely unlocked (home screen, Safari, Photos); SSH was still alive at 00:35.

- **Photos root cause confirmed.** The bridge's empty `initLimits` leaves
  `_MTLDevice`'s limits struct zeroed. `PXGMetalTextureConverter` calls
  `createTextureFromCGImage` for its 1x1 transparent image; that reads
  `maxTextureWidth2D`/`Height2D` at `limits+0x84/+0x88`, gets 0, redraws at
  0x0, and asserts in `PXGCreateContext` (`PXGTextureUtilities.m:290`,
  `!PXPixelSizeAreaIsZero(roundedSize)`).
- **Fix (installed, verified).** Patch the `initLimits` thunk at file offset
  `0xe724` to branch to a cave at `0x12b2000` in executable `__TEXT`:
  `mov w8,#0x4000; str w8,[x0,#0x8c]; str w8,[x0,#0x90]; ret`
  (device+8 = limits, so +0x8c/+0x90 are limits+0x84/+0x88). Branch
  `0x144a8e37`; cave `08 00 88 52 08 8c 00 b9 08 90 00 b9 c0 03 5f d6`.
  Adhoc re-sign; the original nested dylib is kept, so the bundle's existing
  `CodeResources` stays valid.
- **Install method matters.** The first attempt uploaded the 20 MB binary
  directly while backboardd was dead; launchd restarted it mid-write and
  SpringBoard/dyld crash-looped (black screen). The safe method stages the
  binary at `/var/local/bin/SweetMetal2.patched` and makes
  `/System/Library/Extensions/SweetMetal2.bundle/SweetMetal2` a symlink to it.
  The bridge resolves its own path to `/var/local/bin`, so also link
  `/var/local/bin/libvulkan_freedreno.dylib` to the bundle dylib. The swap is
  instant; backboardd logged `device Turnip Adreno (TM) 640 in 616 ms`.
- **Verified:** Photos (pid 1958) stays alive and renders the full Library UI
  (status bar, Recents, tab bar); Safari renders google.com; battery 47%
  charging in both framebuffers.
- **Notes is not the Metal bug.** Retested after a real unlock: still black,
  and thread 0's shared-cache frames are identical to the 23:00 entry's
  Accounts XPC wait (AccountsUI/Accounts -> Foundation -> libxpc ->
  libdispatch -> `mach_msg`); `accountsd` workers are still in `liblockdown`,
  and after subtracting each boot's cache slide their four stacks are identical
  to the 2026-11-21 run (`logs/runs/edge-forcep/pstack-accountsd-112.txt`).
  The "lock screen" guess is disproven; this is a real Accounts/lockdown
  deadlock.
- **Calculator:** `/Applications/Calculator.app` is present with
  `CFBundleIdentifier com.apple.calculator`, but `lsreg -l` does not list it
  and `openapp` is `NotFound`. `lsreg APP` is not enough; next is the
  MobileInstallation/installd route.
- **Tooling:** `tools/cepheus-metal2-install.sh` is broken on this image
  (`rm`/`mv`/`tar`/`toybox` are absent). Use `tools/cepheus-files.py` and the
  staged-symlink swap above. The source `initLimits` now writes the two
  fields; the bridge was not rebuilt (no Rust), so the tested artifact is the
  binary patch.

Still open: Calculator registration and a persistent (non-symlink) install for
the bridge once a rebuild is available. (The Notes/Accounts hang was fixed at
03:10; see the entry above.)

### edge-forcep boot: force-P and battery verified; Notes black, Photos still broken (2026-11-21 23:00)

Ran the user-built `work/boot/kernel-wifi-battery/kernel.development.sweet`
(SHA-256 `ddd2a910...`, contains 0157/0158/0159) with the AMP ADT and
`sweetampforcep=1`; exact args in `logs/runs/edge-forcep/cmdline`. Cold boot,
USB SSH up ~20 s after boot.

- **Force-P works.** 48 `SMP` samples: SpringBoard threads are all `pset 1
  ptype 2`; backboardd's working threads are on P and its `pri 20` utility
  thread stays on E. 0158 is verified under the edge scheduler.
- **Battery is real.** `SweetBatteryPercent=65`, raw MSOC 166, 3989 mV,
  -126 mA, `IsCharging=No`, `FullyCharged=No`, `ExternalConnected=Yes`,
  `Fallback=No`, `SOCEstimated=No`, `HardwareSampleValid=Yes`, charger state 3.
  No 100%/charging transient.
- **Safari renders.** Google homepage, address bar and 65% status bar in the
  framebuffer; ~37 fps with GPU submits active. The GPU-presented stride is
  4352 bytes (1088 px), not 4320/4608.
- **Photos TCC is fixed.** No `Failed to issue sandbox extension` this boot.
  Two app-level failures remain (below).
- **SpringBoard launch-queue wedge** reproduced after a bulk of launches; `kill
  25` cleared it. SpringBoard restarted as pid 839; Safari then launched as pid
  851 with WebKit children.
- **Notes shows a black content area** (status bar and home indicator only).
  `MobileNotes`' main thread is blocked in a synchronous Accounts XPC call
  (Notes+0x100d0 -> AccountsUI+0x4744 -> Accounts+0x255a0 -> Foundation+0x9a224
  -> libxpc+0xe0ec -> libdispatch+0x36308 -> `mach_msg`); FrontBoard logs a 10 s
  `scene-update` watchdog violation but declines to terminate. `accountsd`
  (112) worker threads are blocked in `liblockdown`
  (+0x1fd8/+0x2128/+0x4910). SpringBoard keeps a `Device blocked` wallet
  assertion and `wifid` first saw `unlockedSinceBoot` only at 23:21:16, so the
  device was locked for most of the run; touch could not swipe it up. A second
  launch fails with `FBSOpenApplicationServiceErrorDomain Code=5`
  (`InvalidResponse`). Stacks: `logs/runs/edge-forcep/pstack-*.txt`. **Guess:**
  this may be the lock screen (black clock/wallpaper), not a Notes rendering
  bug; retest after a real cold-boot unlock.
- **Still open:** `PhotosFileProvider` op 4 container path is `ENOENT`;
  `MobileSlideShow` still asserts in `PXGCreateContext`
  (`!PXPixelSizeAreaIsZero(roundedSize)`, `PXGTextureUtilities.m:290`) after
  "Too large image 1x1"; the public `maxTextureWidth`/`maxTextureHeight`
  answers are missing from the Metal bridge. Calculator is still `NotFound` to
  FrontBoard.

The phone resets at ~23:28 (`cepheusreboot=1800`); a warm reset does not
restore touch, so the next run needs a cold power-on. Ask the user whether the
UI felt more responsive and how the heat was.

**Update 2026-11-22 00:35:** Photos is fixed by the limits patch above. Notes
was retested after a real unlock; it still shows black and has the same
Accounts/lockdown hang, so the lock-screen guess is wrong.

### Edge force-P: 0158 written, 0154/0156 were dead code (2026-11-21)

The running 0156 kernel selects the **edge** scheduler (`sched_string="edge"`),
not `sched_amp`: `sched_prim.h` picks `sched_edge_dispatch` whenever
`__AMP__ && CONFIG_SCHED_EDGE`, and `proc_reg.h` defines `CONFIG_SCHED_EDGE`
for `XNU_TARGET_OS_OSX`. The force-P block in `recommended_pset_type()`
(0154/0156) is therefore never called, and `pcore_set` is still NULL because
`sched_amp_pset_init()` never ran. That explains the 447 placement samples:
all `pset 0 ptype 1` (E), even with `sweetampforcep=1`.

`0158-cepheus-edge-force-p.patch` puts the policy in
`sched_edge_thread_preferred_cluster()`: with `sweetampforcep=1`, threads of
app types 1 (interactive daemon), 2 (standard daemon) and 5 (app) whose
`base_pri > BASEPRI_UTILITY` prefer the P pset. It finds the P pset by
scanning `pset_array[]` for `PSET_AMP_P`, because `pcore_set` is NULL under
edge. Utility/background priorities still go to E. `0159` adds `pri` and
`app` to the `SMP` sampler lines for verification.

Both patches apply cleanly in sequence after 0157 on the reconstructed tree
(`0154`-`0159`), and `tools/validate-repo.py` passes. Committed as `8cbdf0b`;
not pushed, not built, not booted.

Superseded by the boot results above: the phone was reachable and the
0157/0158/0159 kernel booted with the AMP ADT.

Next: push `main` (the xnu workflow triggers on `xnu/patches/**`), download
the `xnu-kernel` artifact, then run it with the AMP ADT and the previous
cmdline:

    tools/cepheus-run.sh edge-forcep -k <artifact>/kernel.development.sweet \
      -A work/boot/cepheus-amp.adt -s 1800 \
      -a "sweetampforcep=1 sweetmtl=2 sweetusb=2 cepheustouchpanel=0 \
          cepheustouchpanelpor=0 sweetsamplestart=120 \
          sweetsampleperiod=60 sweetsamplecount=10" -G

The phone must be in fastboot (cold power-on, Vol- + Power). On the boot,
kill `wifid` before ~165 s, then sample backboardd/SpringBoard: look for
`pset 1 ptype 2` and `pri > 20`. Then test Photos, Notes, Safari, Calculator
and the battery, and ask the user whether the UI feels more responsive and
how the heat is.

### Sandbox extensions: 0157 written for Photos (2026-11-21)

Photos' TCC failure is the sandbox stub, not TCC. With the original `tccd`
(no panic, no patched binary) the log shows tccd granting
`kTCCServicePhotos` via `com.apple.private.tcc.allow`, then
`Failed to issue sandbox extension for class: com.apple.tcc.kTCCServicePhotos`
and `kTCCErrorDomain Code=6`; the client preflight returns 0 and
`PHPhotoLibrary` fails with Code=45002. The SWEET stub returned ENOENT for
sandbox op 5 (extension issue), so the whole grant aborted.

The iOS 16.7.16 ABI came from `libsystem_sandbox.dylib` in the SystemCryptex
dyld shared cache (`dyld_shared_cache_arm64.25`, export trie/linkedit in
`.42.dyldlinkedit`), not from the iOS 26 b2l overlay:

- op 4 container path (still ENOENT);
- op 5 issue: 56 bytes {class, type, resource, flags, token buffer, target
  pid, target version}; the caller allocates 0x800 bytes and expects a
  NUL-terminated token;
- op 6 consume: 24 bytes {token, length including NUL, handle out}; the
  wrapper only rejects the literal string "invalid";
- op 7 release: no-op;
- op 0x43 container-expected: two 64-bit out pointers, interpreted as
  booleans; zero means false.

`0157-cepheus-sandbox-extensions.patch` implements these: issue writes
`sweet-<pid>` into the caller's buffer, consume returns handle 1, release
succeeds, and op 0x43 reports false. No sandbox is enforced. Committed as
`0f13540`; applies cleanly after 0114 on the reconstructed tree; not built or
booted.

Do not overwrite a running binary in place. Both kernel panics followed
`cepheus-files.py put` onto the mapped `tccd` (the second even after restoring
the original). Kill the daemon, wait for it to exit, then replace; the
original `tccd` is back and hash-verified (`53ca5d57...`), running as pid 37.

At handoff the phone is on `apps-0156-amp` with the USB route (`ssh -i
work/userland/ssh/id_ed25519 root@192.168.7.2`), up ~35-40 s after boot;
`wifid` must be killed before ~165 s or the Wi-Fi join deletes the USB route.
`ps` works; `cat`, `head` and `uptime` do not.

Next: build 0157 (push to main triggers the xnu workflow), `fastboot boot` the
new image, cold power-on (a warm PSCI reboot does not restore touch), then test
Photos, Notes and Safari with the panel awake, Calculator, and the battery.
Also check where 0156 force-P puts `backboardd`/SpringBoard and ask the user
whether the UI feels more responsive.

### Apps/battery: SpringBoard queue, Calculator staged, 0155 written (2026-11-21)

A later boot of the 0154 AMP kernel with `cpumask=0xF1` (no
`sweetampforcep=1`) was far laggier than the 0152-series `cpumask=0xF1` boot:
`cpumask` leaves only CPU0 as E, and AMP's default policy puts the interactive
daemons there while CPUs 4-7 idle. Do not combine the AMP kernel with
`cpumask` unless force-P is on. The phone was switched back to the 0152-series
`cpumask=0xF1` image (`work/boot/runs/apps-cpumask-good.img`), which booted
faster and restored the known-good responsiveness. A warm PSCI reboot does not
restore touch (the panel needs a cold power-on), so the cold-run image still
needs the user's power cycle.

The battery sample is real: raw MSOC 150 -> 59%, 3.879 V,
-165 mA, charger state 3. `IsCharging=No` is correct because the source is
weaker than the load. The brief 100% came from the first-probe fallback in
`pollCepheus()` (and the legacy `poll()`), which published 100%/full before the
gauge was ready; a transient SPMI failure also cleared `fHaveSample` and
republished it. `0155-cepheus-battery-no-false-full.patch` makes both paths
publish a neutral 50% estimated state and keep the last sample on a transient
failure. Written, applies cleanly; not built or booted.

SpringBoard's FrontBoard launch queue wedges after a while: every `openapp`
then fails with `BSServiceConnectionErrorDomain Code=3` after 5 s, while
already-running apps still answer. `kill <SpringBoard pid>` fixes it; Clock,
Safari and Photos all launched afterwards. This was the cause of the failed
launches; the black-screen rendering of apps that do launch still needs a
screen-awake retest.

The panel is asleep: `IOMFBBrightnessLevel=0`, `brightness-nits=0`; `/dev/pmem`
dumps are black with stale scanline artifacts. Remote `openapp` does not wake
the display. Wake the phone before judging any rendering.

Calculator: the migrator removed the 4-file placeholder container. The full
bundle is staged at `/private/var/staged_system_apps/Calculator.app` (binary
mode 755) and `/private/var/preferences/com.apple.demo.SADForceInstall.plist`
lists `com.apple.calculator`. The IPSW's own staged bundle has the same ad-hoc
CDHash and a detached signature at
`/System/Library/AppSignatures/com.apple.calculator`; ad-hoc signing is normal
here and is not by itself the blocker. A plain `lsreg` of the bundle at
`/Applications` still returns 0 even with the placeholder gone, so it must be
installed, not just registered. Live `runmigrator` cannot complete the install:
with the MobileInstallation SPI entitlement it aborts in
`-[MIDaemonConfiguration init]` with `NOT_CODESIGNED` (ad-hoc binary, no daemon
container). The boot-time SystemAppMigrator, running as the system
`migrationpluginwrapper`, is the expected path to install it on the next boot.

Safari network is healthy: `nettest google.com https://www.google.com/` gives
DNS, TCP, and HTTP 200; WebKit logs show TLS 1.3/QUIC and resource loads with no
network error. The remaining Safari problem is UI/rendering and needs the
screen awake to reproduce.

`lsreg -r` and `lsreg -u` wedge `lsd`; do not use them. Restarting `lsd`
recovers. Even a plain register can block while `lsd` is wedged.

Next: wake the phone and retest Photos/Safari; reconnect USB in fastboot for a
`cpumask=0xF1` boot (and to let the boot migrator install Calculator). Build
0155 with the next kernel.

### UI: AMP boots all eight CPUs but schedules nothing on P (2026-11-21)

The 0153 kernel booted with the `--amp` ADT (`work/boot/cepheus-amp.adt`,
E on CPUs 0-3, P on 4-7) and `cpus=8`, no `cpumask`. The kernel ring shows
`SWEET CPU: 8/8 CPUs initialized`; P CPUs 4-7 (mpidr 0x400-0x700) all came
alive with PSCI rc=0. No panic; the run ended at t~1687 after 720 s.

Placement: 40 sampler rounds, 1,796 valid `SMP` lines, all `pset 0 ptype 1`
(E/A55); zero `pset 1`/`ptype 2` (P/A76). The `cpu` field never shows
4-7. The A76s are online but idle.

Frame rate: the real scroll at t=1182-1258 (16 buckets) averaged 22.4 fps
(min 10.0, max 41.6); an earlier t=897-902 burst read 46-51 fps but was
transient. `SWEET GPU: 5s:` still shows ~4% GPU busy with backboardd
taking the CPU time, so the frame is still CPU-bound in backboardd.
`cpumask=0xF1` remains better (36-38 steady, 50+ bursts).

Cause: AMP's perfcontrol recommendation marks interactive daemons as E,
so backboardd (an interactive daemon) never leaves the A55s. The P cluster
is healthy; the policy is the problem. `0154-cepheus-amp-force-p.patch`
(now in `xnu/patches/`) adds `sweetampforcep=1`: it forces
`TASK_APPTYPE_DAEMON_INTERACTIVE` and `TASK_APPTYPE_APP_DEFAULT` threads
to P after the utility/background checks, so backboardd/SpringBoard can
use the A76s while background/utility work stays on E. The arg defaults
off. Next: push `main`, dispatch the `xnu` workflow, download the kernel
artifact, and boot with `-A work/boot/cepheus-amp.adt` plus
`sweetampforcep=1` (no `-m`). If that still does not use P, revert to
`cpumask=0xF1`.

Logs: `logs/runs/place-amp/` (`live.txt`, `xnu.txt` 13,409 lines,
`shim.txt`, `rescue.txt` empty). The run script died at the 720 s mark
before the automatic rescue; the probe shim + TWRP were run manually.

### UI: cpumask placement run gained ~50%; shim thread still on A55 (2026-11-21)

`place-smp` booted the 0152-series kernel with `cpus=8` and the 20/20/60
sampler; the phone was rebooted manually at t~600, so samples 0-25 were
captured. The scroll buckets at t=494-594 read 17-40 fps, mostly 22-25,
consistent with the known ~28 fps lag.

Placement during the scroll: `backboardd` had 23-31 threads. The worker
group with backboardd stacks (`t7`-`t12`) sat mostly on logical CPUs 0-3
(A55) in every scroll sample; `t11` stayed on cpu6 (P). The only thread
sampled with a non-shared-cache PC was `t5`, whose `lr` is in
`libvulkan_freedreno`, on cpu2 (A55) in sample 22. `SpringBoard` was also
E-heavy. All lines read `pset 0 ptype 0` (no AMP). This is consistent
with, but not proof of, the placement hypothesis: the sampler may mostly
return each thread's saved syscall state, so the sampled CPU is the last
CPU, not necessarily the frame-critical one.

Result: `cpumask=0xF1` booted the same 0152-series kernel with five
logical CPUs (boot A55 + four A76). The phone returned to TWRP cleanly
after ~550 s of uptime; no panic. Clean scroll buckets at t=408-423 read
36.8, 37.4, 37.8, 38.2 fps; t=448-468 read 51.6, 32.2, 33.2, 50.8, 33.4
fps (the 50+ buckets have more swaps than panel copies, so the presented
rate is ~46 fps). Baseline was 22-25 fps, so placement is confirmed as
part of the cost, but not the whole gap. `backboardd` moved from 15-21
threads on A55 to 19-25 on A76 (2-8 left on the boot A55). The only
thread caught executing SweetMetal2 code during the scroll (`t5`, PC
`SM+0xade4b4`) was on cpu0, the remaining A55; if that is the shim's
encode/submit thread it is the next serial cost.

### UI: scheduler-placement test is staged, not run (2026-11-21)

The next boot experiment is CPU placement, not another frequency or
vsync test. Three kernel patches are written and apply cleanly on top of
the series (all three are untested):

- `0151-cepheus-cpumask-without-cpus.patch` lets SWEET use `cpumask=`
  without `cpus=` (they cannot be combined). `cpumask=0xF1` selects the
  boot A55 plus all four A76/prime as five logical CPUs.
- `0152-cepheus-sampler-cpu-pset.patch` adds `cpu N pset N ptype N` to
  every `sweetsample` `SMP` line, from `thread->last_processor`, and
  adds `sweetsamplestart`/`sweetsampleperiod`/`sweetsamplecount`
  (defaults 90/120/40 s) so a short test can sample every 20 s.
- `0153-cepheus-amp-e-p-clusters.patch` turns on `__ARM_AMP__` and
  `MAX_CPU_CLUSTERS=2` for SWEET and panics early if the ADT lacks an E
  or P cluster. It is the intervention, not part of the diagnostic, so
  it is held in `xnu/pending/` and the CI series stops at 0152 until the
  cpumask result is in. Move it to `xnu/patches/` for the AMP build.

`tools/mkadt.py --amp` now emits `cluster-type 'E'` for CPUs 0-3 and
`'P'` for 4-7 (values 69/80); without it every CPU stays type 0. The
default tree is byte-identical to before apart from the random seed.
`tools/cepheus-run.sh` takes `-m CPUMASK` (replaces `cpus=8`) and
`-A ADT` (default `work/boot/cepheus-hi.adt`).

Order: first boot the staged 0151+0152 SMP kernel with the usual
`cpus=8` and `sweetsamplestart=20 sweetsampleperiod=20
sweetsamplecount=60`, then run the full-frame scroll. If backboardd's
render threads are already on logical CPUs 4-7 (P), placement is not
the cause: skip the cpumask and AMP boots. If they run on 0-3 (A55),
boot the same kernel with `cpumask=0xF1` (one A55 + four P) and compare
the fps. Only if that changes the frame rate, build 0153 and boot the
`--amp` ADT. Bit 0 of the cpumask must stay set; disabling the boot CPU
still sets `cpu_config_correct=false` and panics later.

Commands (the CI series must end at 0152 for the first two):

```
tools/cepheus-run.sh place-smp -G -s 900 \
  -a "sweetmtl=2 sweetusb=2 cepheustouchpanel=0 cepheustouchpanelpor=0 \
      sweetsamplestart=20 sweetsampleperiod=20 sweetsamplecount=60"
tools/cepheus-run.sh place-cpumask -G -s 900 -m 0xF1 \
  -a "sweetmtl=2 sweetusb=2 cepheustouchpanel=0 cepheustouchpanelpor=0 \
      sweetsamplestart=20 sweetsampleperiod=20 sweetsamplecount=60"
python3 tools/mkadt.py work/boot/cepheus-amp.adt --highmem --amp
tools/cepheus-run.sh place-amp -G -s 900 -A work/boot/cepheus-amp.adt \
  -a "sweetmtl=2 sweetusb=2 cepheustouchpanel=0 cepheustouchpanelpor=0 \
      sweetsamplestart=20 sweetsampleperiod=20 sweetsamplecount=60"
```

The sampler prints `SMP name[pid] tN cpu C pset P ptype T ...`; on the
SMP boots `pset` is 0 and `cpu` is the logical ID (0-3 A55, 4-7 A76),
while AMP should put user-interactive threads in `pset` 1 (`ptype` 2,
P) and kernel/background work in `pset` 0 (`ptype` 1, E).

The existing `metal2` telemetry already argues against a frontend stall:
`J scheduled wait` 54 ms over 4370 commits, `J completed wait` 26 ms
over 2, `J resource wait` 0. The GPU was 31-37% busy while backboardd
used >100% CPU, so the 27-28 ms frame is CPU work in backboardd, not the
shim waiting on the GPU. Core type/placement is therefore the remaining
non-Rust lever, but it is still a hypothesis until the sampler shows
where those threads actually run.

Open: the phone is charged to 100% and the 0150 battery backend reports
real FG percentage/amperage and the charging flag on the PC port. The
0152-series SMP kernel is booted; the cpumask run is in flight. There is
still no local kernel build environment. Pending from earlier:
`sweetgpufreq=5`, Reduce Motion, a longer pstack, and the clock/timezone
and Wi-Fi status-bar checks.

### UI: 0056 is overridden; frame cost is shim throughput (2026-11-21)

The exact image boots with `sweetfb_hz=60`, so 0056's throttle is
disabled: `fFlushTicks = 1` and the latest pending frame is presented at
every vsync tick. Panel
copies track swaps (233 copies/247 swaps in the 49.4 fps bucket;
137/141 at 28.2 fps), and the kernel's `avg copy` is 0.52-0.65 ms,
about 1.7% of one CPU at 28 fps. 0056 is not the frame-pacing cause; do
not spend a boot on it.

Full-frame cadence is not vsync-locked. At t=2168.752-2169.058 eleven
`rp12 dr56` frames commit every 27-28 ms (about 36 fps instantaneous),
with ctc 10.6-11.2 ms; the 5 s buckets over the same scroll read 29-34
fps. The 49.4 fps bucket is not evidence of a cool full frame: the
nearby t=142 rows are a light `rp1 dr13-15` scene at 17-19 ms, and the
bucket that follows is diluted by idle. CPU clusters are at their top
table entries (A55 1785, A76 2419, prime 2841 MHz) and `sweetddr` votes
are on by default, so frequency is not the missing lever.

At 27-28 ms per full frame, the 12.6 ms age and 10.6 ms ctc are close
to additive, but age includes caller idle; that is consistent with
serialization, not proof. The cheapest boot-arg experiment left is
`sweetgpufreq=5` (585 vs 499 MHz), estimated at ~1-1.5 ms of ctc; it
needs a cold boot. Shaving the CPU side means changing the shim.

Replay logging is structurally on: `Rebinds::any()` is `live > 0` (any
buffer over host pages), and `open_render` creates a `RenderLog` for
every pass while it is true. In the installed binary, `set_viewport` at
+0x267d70 tests the log Vec at encoder+0xd58; when present it allocates
a 48-byte box and appends a 40-byte call per viewport. That is a real
per-call cost, but the 90 SweetMetal2 pstack samples are spread over
~70 functions and do not concentrate in this block, so its share is
unmeasured. `phone/tools/pstack2.c` reads the Vec fields at runtime; it
is written but not built (`work/userland/bin/ios-cc` is absent) and has
not run.

### UI: exact metal2 image is still ~28 fps; the lag is longstanding (2026-11-20)

Re-booted `work/boot/runs/metal2.img` (the exact 2026-11-19 image whose
log showed 58 fps; SHA-256 starts `6d70ec73`) on the current rootfs. A
1200-step 12 s vertical swipe at t=971 held **28.0-28.8 fps** for the
first 10 s (the page then stopped moving), 136-144 presents per 5 s. In
Preferences, launch plus a swipe gave **29.2-34.0 fps**. Backboardd
telemetry showed about 3 submits per presented frame, commits 23-29 ms
apart, commit-to-complete 10-11 ms, and the GPU 31-37% busy. `psx` during
a long swipe read backboardd 115.6%, Preferences 8.8%, SpringBoard 5.2%.
This rules out 0148-vs-0150, the 0149/0150 battery backend, `sweetbl=0`,
and `sweetrtcoff` as the frame-pacing cause. The user confirms it is not
a regression: "It isn't a regression, i always saw it and feel it
laggy". The old 58 fps buckets alternate with ~23 fps and contain no
`SWEET CMD` swipe records, so they were an idle animation, not touch
interaction. Treat ~28 fps as the longstanding baseline.

Also verified: `/System/Library/Extensions/SweetMetal2.bundle/{SweetMetal2,
libvulkan_freedreno.dylib}` are byte-identical to `phone/metal2/out`
(SHA-256 `74df7865...` and `441a16d4...`), so the `nm`/pstack symbols
match the running build.

The early **49.4 fps** bucket (t=84.7) is real interaction: 247 swaps
during 3.7 injected home-screen swipes. The next bucket's 33.6 fps is
diluted by ~2 s with no swipes, so it is not a 5 s collapse. GPU work
was 1.07 ms/submit early versus 3.5-3.9 ms later, which fits a lighter,
still-loading home screen as well as throttling. Do not treat 49 fps as
the baseline until the same scene is measured early and late.

Next: charge the pack and do a cold boot. The 0056 question is closed
(above). For one free test, add `sweetgpufreq=5` to the boot args and
compare the same full-frame scroll at ~15 s and ~10 min; Reduce Motion
is the only other no-rebuild setting worth a try. The thermal A/B and
the Rust install stay deferred. No non-Rust switch was found for the
shim's per-pass/per-call encode; the only substantial fix is in the
shim (Rust), which is not buildable here yet.

### UI: transparency is not the cost; per-pass encode is the suspect (2026-11-20)

Set `com.apple.Accessibility ReduceTransparencyEnabled=1`, respringed
(backboardd 1261), and repeated the Preferences scroll: **25.8 fps**
versus 29-34 fps before, so blur/backdrop is not the frame-pacing cause.
With transparency off the draws per commit grew from 56 to 140-147 while
the pass count stayed 12, and GPU time per submit rose to 4.4 ms. The
setting was put back to 0 and backboardd respringed again (1350).

Backboardd's own telemetry shows one command buffer per frame. A full
frame is `rp12 dr56 kpx8182` (12 passes, 56 draws, 8.18 Mpixels) and a
lighter frame is `rp1 dr37 kpx2676`. Commits are 23-29 ms apart, one per
frame. Creation-to-commit age is 12.6 ms for the full frame and 5.2 ms
for the light one; commit-to-complete is ~10.6 ms and ~8.4 ms. The 7.4 ms
age difference over 11 more passes and 19 more draws was fitted as
roughly **0.5 ms per render pass plus 0.1 ms per draw**, but the fit is
not unique and age includes caller idle. The K rows qualify it: a
`rp1 dr37` frame's ctc is 8.4 ms versus 10.6 ms for `rp12 dr56`, so the
GPU-side cost of the extra 11 passes and 19 draws is only 2.2 ms. The
per-pass CPU cost is still a hypothesis; measure the encode directly
before treating it as the lever.

The J row in the 3202-commit block logs 8800 flushes, 72.3 GB, 3.89 s of
CPU (8.2 MB and 1.2 ms per commit, 2.75 per commit): `flushSurfaces`
runs at commit and again at finish, and flushes every IOSurface render
target whether the CPU wrote it or not.

Blocked on driver work: this Mac has no `rustc`/`cargo`/`rustup`, and
`work/m2v-bridge/` and `work/turnip/build-ios/` are gone, so neither
SweetMetal2 nor Turnip can be rebuilt as-is. Profiling further or
testing a fix needs the Rust 1.98 toolchain + `aarch64-apple-ios` target
(both the bridge and Turnip builds also need the local iOS clang setup).

### Battery: 0150 booted; vmd + dasd/coreduetd cause the heat (2026-11-20)

Booted `work/boot/runs/battery-0150/battery-0150.img` (kernel SHA-256
`bc6bc2b9...`; disassembly confirms it contains 0150's `ma > 0` and
`percent >= 99` gates). 0150 works: on the PC port the FG reads
`RawIBATT` +308...+1260 (`InstantAmperage` -150...-615 mA) and
`IsCharging=No` with `ExternalConnected=Yes`. `FullyCharged=No`.

Heat/drain: iOS was running ~4.1 cores and drawing ~590 mA (2.2 W) at
boot. Two loops:

- `vmd` (VisualVoicemail.framework, no modem) at 51-90% CPU, repeatedly
  hitting its 90 s/180 s CPU limit (`vmd.cpu_resource-*.ips`).
- `dasd` asks `coreduetd` for `_DKPredictionQuery` predictions in a
  tight loop (oslog: `[Storage] Starting executeQuery ... 'dasd'`);
  `coreduetd` used 80-100% of a core, `dasd` ~7%, and ReportCrash wrote
  the vmd reports.
- `aggregated` also peaked at ~100% early; it settled.

Runtime test: `kill -9 <vmd>` dropped total CPU from ~410% to ~127%
(current 586 mA -> ~150 mA); `kill -9 <dasd>` dropped it to ~10% and
~110 mA at 3.86 V. vmd stayed dead, but `dasd` is re-launched on demand
(PID changed, coreduetd resumed at 100%), so a one-shot kill is not
enough.

Persistent fix installed (user approved): both entries were removed
from `/System/Library/xpc/launchd.plist` (532 -> 530 jobs) via
`tools/cepheus-files.py`; the pre-change copy is
`work/daemons/launchd.plist.before` (gitignored). This disables Visual
Voicemail and background task scheduling; both are useless without the
modem. If launchd rescans `/System/Library/LaunchDaemons` and starts
them again, the two per-job plists need the same treatment.

Next image is ready: `work/boot/runs/daemons-off/daemons-off.img`
(sha256 `649b5568...`), cmdline includes `sweetrtcoff=1554650334`.
Boot it after the battery has charged and check `psx` for vmd/dasd,
`coreduetd` CPU, current, and that the clock starts at 2026 rather than
1977.

RTC: the boot still starts in 1977 and jumps when userspace sets the
clock. The kernel logged offset `1554650334` (RTC 240555155 vs time of
day 1795205489); saved in `work/rtc-offset` (gitignored) for the next
cmdline. It did not stop coreduetd's loop, but it avoids the jump.

Battery was down to 27% (raw MSOC 69, 3.1 V loaded) on the PC port; the
port cannot charge this phone. Watchdog ended the boot at ~21:27.

### UI: daemons-off boot is cool, but frames still present slowly (2026-11-20)

Booted `work/boot/runs/daemons-off/daemons-off.img` (kernel 0150,
`sweetrtcoff=1554650334`). The daemon fix held: no `vmd` or `dasd`, and
`coreduetd`/`aggregated` stayed near idle. The clock started in 2026.
Battery read 37% at 3.146 V, `ExternalConnected=Yes`,
`IsCharging=No`, about 149 mA on the PC port.

The UI is still sluggish. During the boot animation the 5 s buckets
peaked at **14.4 fps**; opening Preferences gave **7.8 fps** (39 swaps,
38 panel copies, 697 us average copy). The GPU was not starved: at
93 s it submitted 281 frames in 5 s (56/s), 20% busy, longest 13.5 ms,
while backboardd presented only 87 times (17/s). So rendering is fast
but presentation is paced/blocked.

The fake `AppleARMBacklight` is active on this boot (`sweetbl` default
1): `SWEET BL: setProperties backlight-level = 8128`, then DCS `0x51`
at display-on. The earlier `metal2` run also published
`AppleARMBacklight` (at 15.5 s), but its **58 fps** buckets were an idle
animation (no `SWEET CMD` swipe records), not touch interaction; see the
exact-image recheck above. `sweetbl=0`, the 0149/0150 battery backend,
and `sweetrtcoff` are therefore all ruled out as the pacing cause.

The `sweetbl=0` control (`work/boot/runs/daemons-off-bl0/daemons-off-bl0.img`,
SHA-256 starts `a16280078f`) booted at 22:06 with **no `SWEET BL` lines
at all**, so the fake backlight was completely absent. It is still slow:
the boot buckets ran 14-26 fps, Safari launched at 21.6 fps, and twelve
injected short swipes plus three 1.5 s vertical swipes held **25-26 fps**.
The GPU was not the limit: it presented 125 frames in 5 s while the
renderer submitted 250-340, present calls took ~1 ms, and the GPU was
3-6% busy. Total CPU was ~15% (`kernel_task` 11%); `vmd`/`dasd` stayed
gone. So the fake backlight is **not** the frame-pacing cause.

The exact `metal2` image that reached 58 fps on 2026-11-19 was booted
again at 22:13 on the current rootfs (`logs/runs/metal2-recheck/`) to
separate a 0149/0150 regression from a phone-state change. A 0148
kernel with the current cmdline is also staged at
`work/boot/runs/daemons-off-bl0-0148/daemons-off-bl0-0148.img`
(SHA-256 starts `cdb7393e`). The pack was last seen at 37%; the PC port
does not charge it.

### Battery: 0149 booted; 0150 fixes the charging flag (2026-11-20)

Booted `work/boot/runs/battery-0149.img` with 0123+0148+0149. The
PM8150B backend probed successfully: `SweetBatteryFallback=No`,
`SocReady=1`, `MaxCapacity=3300`, and the FG reported a real, falling
SOC (95 -> 87, 37% -> 34%) with `VBATT` 3.13 -> 3.10 V and net
`InstantAmperage` about -370 mA while on the PC USB port. TWRP's 99%
was a stale Nov 18 reading; 3.79 V at 35% is plausible.

The bug: `IsCharging` came from SMB5 state 3 (CC) alone, so SpringBoard
showed CHARGING while the pack drained. A PC port supplies less than the
phone draws. Patch `0150-cepheus-battery-charging-direction.patch`
requires `currentValid && ma > 0` before setting `IsCharging`, stops
forcing 100% when `BATTERY_CHARGER_STATUS_1` is 5 (gated on
`percent >= 99`), and applies the same current-direction rule to the
PM6150 path.

Also confirmed: `BATT_INFO` temp registers 0x4150/0x4151 read 0, so
`Temperature` is the estimated 25.0 C (`SweetBatteryTemperatureEstimated=Yes`);
TWRP's gen4 path read 18.5 C from SRAM. Real temperature still needs the
FG SRAM access path.

Boot ended at 1121 s when the watchdog (`cepheusreboot=1200`) took the
phone down; no panic. Battery was ~34% and discharging, so wall-charge
before the next cold boot.

### Battery: cepheus PM8150B FG-gen4 backend written as patch 0149 (2026-11-20)

The live battery is still the static fallback (`SweetBatteryFallback=Yes`,
`CurrentCapacity/MaxCapacity=5020/5020`, external, not charging). The
boot cmdline has no `sweetbattery=1`, but that is not the root cause:
`SweetBattery` only implements the PM6150 QG path, and cepheus is a
PM8150B with FG-gen4. Patch `0149-cepheus-fg-gen4-battery.patch` adds a
read-only cepheus backend:

- `SweetBattery::start()` probes SPMI USID 2 for the FG-gen4 subtypes
  (`BATT_SOC` 0x10 at 0x4005, `BATT_INFO` 0x11 at 0x4105). On cepheus it
  selects the new backend automatically; no boot arg is needed.
  `cepheusbattery=0` disables it and keeps the static fallback for A/B.
- SOC is the fuel gauge's own monotonic value (0x4009, matching copy at
  0x400a), scaled 0/255 to 0/100 with the vendor formula, not a voltage
  curve. Voltage is 0x41a0/0x41a1 (little-endian, x122070/1000 uV) and
  current 0x41a2/0x41a3 (little-endian signed, x488281/1000 uA, sign
  flipped to the `IOPMPowerSource` positive-while-charging convention).
  Both use the vendor `_CP` shadow copies for the torn-read check.
- Charger state comes from SMB5: `BATTERY_CHARGER_STATUS_1` 0x1006
  (1-4 charging, 5 terminated/full), power path 0x110b, USB plugin
  0x1310, and the error/JEITA gates at 0x1007/0x100d.
- `sweet_spmi_read()` now accepts USID 2 peripherals 0x10-0x13 and
  0x40/0x41; every access is still an observer read, no PMIC writes.
- Cepheus' cell is 3300 mAh (`batterydata-F1-*-3300mah`), so the backend
  publishes that as the design capacity instead of sweet's 5020.
- Temperature comes from `BATT_INFO` 0x4150/0x4151. The gen3 driver
  documents this block as 0.25 K/LSB while gen4's SRAM copy is Celsius,
  so the decoder accepts a plausible reading from either encoding and
  falls back to 25.0 C marked estimated.
- Bring-up properties: `SweetBatteryRawMSOC`, `RawVBATT`, `RawIBATT`,
  `RawTemp`, `SocReady`, `ChargerState`.

Patch applies cleanly after 0062+0099 (the only earlier patches that
touch these files) and was round-tripped against a reconstructed
post-0099 tree. It was subsequently built into
`work/boot/runs/battery-0149.img` and booted; see the 0150 section above
for the result. The SPMI observer does expose USID 2's FG/charger APIDs.

### WiFi: keepalive and fallback both verified on a cold boot (2026-11-20)

Cold-booted `work/boot/runs/wifi12-cold.img` with the new `wland`
(231,072 bytes, commit `d527dd1`, keepalive + fallback). There is no
`/var/local/wlan.conf`, so the network was joined manually from Settings.
The join completed 33.7 s after `wland` started and the radio reached
`state 5`.

Keepalive: `radio: keepalive: 1 sent` at 93.7 s, exactly 60 s after the
join. The counter logs only every fifth frame, so one line is expected.
The link stayed `state 5` through 300.9 s associated, past the 231 s point
where the AP had previously sent its inactivity deauth; there was no
deauth or link-loss event and RX/TX kept moving. That is the keepalive
fix working.

Fallback: sent `SIGUSR1` to `wland` at 338.6 s. It logged
`join: link lost (asked)` and `bridge: link down`, and `wifid` did not
rejoin. At 358.6 s `wland` logged
`bridge: wifid has not rejoined in 20 s: joining again`, rejoined at
359.0 s, and logged `bridge: fallback join joined`. The radio returned to
`state 5`, `en0` kept its DHCP lease, and `nettest` got an HTTPS `200`
from apple.com. So the fallback path works and does not fight `wifid`
when `wifid` acts first.

Status-bar icon: the fallback link-down/up made it white (the initial
join alone left it grey), so the colour was a stale status update, not
DHCP or the `IEEE80211` service type. A respring then showed one of the
three signal arcs, so the remaining problem is the signal level. The
Apple80211 link event carries the right dBm (`rssi=-54`) but leaves
`snr`/`noise` at zero, and `wifid`'s `GET NOISE` (type 17) returns
`EOPNOTSUPP`; `phone/wifi/radio.c` derives RSSI as firmware SNR over a
`-95` dBm floor, so patch 0148 fills `snr = rssi + 95`, sets
`noise = -95` in the link event, and implements `GET NOISE` with the
same 52-byte layout as `GET RSSI`; `sta_state()` also refreshes the RSSI from the
BSS wland is hearing, instead of the join-time copy. Not built yet. SpringBoard still
lacks `com.apple.private.corewifi.bssid`/`...wifi-info` and its
`GET BSSID` is refused, but that is not what greys the icon. Next:
build/boot with 0148, join manually, and check for three arcs; in the
live `wifid` log, expect `LinkChangeStatus ... rssi=-54 noise=-95` and
`GET NOISE ... return 0`, not `-3903`. Also open: auto-join (a manual
Settings join is still needed after each boot), the `wland` prefetch
fix, and the toybox `<sys/disk.h>` build failure.

### WiFi: killing configd took L3 down; cold boot recovered it (2026-11-20)

To test whether the grey status-bar icon was caused by the active Wi-Fi
service being typed `Ethernet`, `CB3347B7.../Interface/Type` in
`preferences.plist` was changed to `IEEE80211` and configd (`pid 35`) was
killed with `SIGTERM` to apply it. That was a mistake: the USB gadget stayed
enumerated, but the phone sent no packets at all, lost its USB and LAN
addresses, and answered neither IPv6 link-local pings nor the kernel
command server on UDP 5141. configd did not come back on its own.

A cold boot of `work/boot/runs/wifi12-cold.img` restored it. `configd` is
`pid 35` again, USB `ue0` has its address back (service
`5EE7C0DE...`), and configd rewrote the plist
(1752 bytes) keeping `CB3347B7.../Interface/Type = IEEE80211`, so the new
service definition parses.

After a manual join from Settings, configd selected a DHCP service
(`4120C2A2...`), and `en0` got a `/24` lease from
the router, with the router's name servers. SSH to that address works, and
`nettest` got an HTTPS `HTTP 200` from apple.com. So the
`Type=IEEE80211` service change fixed the automatic DHCP/primary-service
selection; if only the manual service was keeping the address before, that
is now gone.

The status-bar icon was still grey at this point; the newer section above
has the follow-up. `wifid` does send SpringBoard the network-name,
access-point, link-change and join-status events. SpringBoard's request
for the access point's address is refused with `PROCESS NOT ALLOWED FOR
REQUEST TYPE` (`Preferences` is allowed), but that denial is not what
keeps the icon grey.

Do not kill configd to apply a preferences change. Reboot, or use
`scutil`/`prefs` so configd owns the update. The new `wland`
(231,072 bytes, SHA-256 `0c7cfa6f...`, with `radio: keepalive` and
`bridge: fallback join`) is installed; it takes effect on the next boot.

Open: the signal-level/icon work above and whether the DHCP service
persists across a link drop/rejoin. Keepalive and fallback are verified.

### SSH: restored; dash had a weak strchrnul import (2026-11-20)

SSH is back on the phone over USB. `.github/workflows/ssh.yml` builds dropbear
2024.86, dash 0.5.12 (toybox still best-effort) and `phone/tools` for iOS 16
arm64; `tools/cepheus-install-ssh.sh` installs the artifact over the file server.

The first working dropbear exposed two bugs:

- dropbear 2024.86 has no `-E` (that is OpenSSH); with syslog off it already logs
  to stderr. The job is now `dropbear -F -e -R -p 22`; `-e` passes the job's PATH
  (including `/var/local/bin`) to the login shell.
- dash's configure found `strchrnul` in the iOS SDK, but iOS 16 only has it as a
  weak import, so the first call jumped to address 0 (`CRASH dash ... pc 0x0`).
  The workflow now configures `ac_cv_func_strchrnul=no` (dash's own fallback in
  `system.c`) and fails the build if any weak imports remain. Rebuilt dash:
  SHA-256 `80348063...`, no weak imports, `_strchrnul` defined locally.

Installed over the phone's USB file-server address; `/bin/sh` is a symlink to
the new dash, and the installer now removes it before relinking so upgrades
work. Verified with `ssh -i work/userland/ssh/id_ed25519` to the phone's USB
address.

The root image is very minimal: `/bin/ps` and `/bin/df` exist, but there is no
`ls`, `cat`, `kill`, `sleep`, `date`, `launchctl` or `chmod`; toybox would fill
that gap but still fails on `<sys/disk.h>`. Guard it with `__APPLE__` and
`!defined(__ENVIRONMENT_IPHONE_OS_VERSION_MIN_REQUIRED__)` to use the generic
stub.

Open: SSH is over USB only for now; Wi-Fi is up but not joined because
`/var/local/wlan.conf` is missing (see the Wi-Fi section).

### WiFi: Settings join works; internet and SSH over Wi-Fi (2026-11-20)

Cold boot `wifi12-cold.img` (`cepheusreboot=1200 sweetmtl=2 sweetusb=2
cepheustouchpanel=0 cepheustouchpanelpor=0`) with SSH installed. `wland`
brought up the modem/WLAN firmware (`FW READY`, `mission mode on`, HTC/WMI)
and scanned every ~15 s. Joining `<ssid>` from the Settings app then
worked through the Apple80211 path:

```
bridge: join '<ssid>' (PMK) -> 0
radio: join: auth reply status 0
radio: join: assoc reply status 0 aid 19
radio: *** joined '<ssid>' ***
bridge: link up '<ssid>'
radio: stats: state 5, tx 2995 ... rx 3437 ...
```

`en0` became the primary interface with the manual service `CB3347B7...`
(a `/24` address, the router, and the configured name servers).
`nettest` on the phone resolved `apple.com`, connected to TCP 80 and got
`HTTP 200`; `ssh -i work/userland/ssh/id_ed25519` to the phone's LAN
address also works. So Wi-Fi is fully usable at L3, and no
`wlan.conf` is needed when Settings supplies the credentials.

At the time, open: automatic DHCP. `preferences.plist` still had two DHCP
services (`E2805781...`, `65C6796F...`) plus the active manual
`CB3347B7...`, and no `PrimaryService`/`ServiceOrder`; configd kept the
manual service. This was later fixed by the `Type=IEEE80211` change in the
newer section. The status bar icon was still grey then; the newer section
has the signal-level follow-up. The `Preferences` crash/16.7.16 Apple80211
layouts are unchanged.

### WiFi: L2 join works; DHCP waits on configd; cold boot hit a TFTP stall (2026-11-20)

`wifi7` (cold boot, race-uploaded `wland`) got the modem and WLAN firmware up: Settings
scanned 8-17 networks and a join to `<ssid>` completed at L2:

```
radio: join: auth reply status 0
radio: join: assoc reply status 0 aid 19
radio: *** joined '<ssid>' ***
bridge: link up
```

The kernel answered `wifid`'s `ASSOCIATE`/`ASSOCIATE_RESULT`/`CURRENT_NETWORK` gets, but
`radio: stats: state 5, tx 4` showed only the four EAPOL frames: no DHCP discover/request
and no ARP reached the radio. The IP side is configd's job on `en0` (bridge.c does not use
`ipnet.c` when `/dev/wlan` is present).

`preferences.plist` was the 192-byte host-names-only file with no `NetworkServices`, and
removing it plus rebooting (`wifi8`/`wifi9`) only recreated it before `en0` existed. `wifi10`
wrote a crafted service instead (`en0`, `Hardware=AirPort`, `Type=IEEE80211`, DHCP) and
configd accepted it: it added its own `en0` service (`Type=Ethernet`, DHCP) and
`Interface/en0/AirPort/JoinMode=Automatic`. `wifid` still did not auto-join (the 5 GHz
network and `Enable5GhzAutoJoinScan=false`), so the next test needs a tap in Settings.

`wifi11` was the first full power cycle after that. It never reached WLFW: the 4 MB
`wlanmdsp.mbn` TFTP read stalled after block ~20, and at 42.6 s the modem logged
`smp2p: modem state 7 ERR-FATAL ready handover`; the radio stayed at `state 0`, so Settings
had no Wi-Fi at all. `wlan7` shows the same transfer succeeding on another cold boot
(`read done (3960 blocks ... 6482 ms waiting)`), so this is a cold-storage timing failure,
not a config error. Fix in the tree: `tftp_init()` now reads `wlanmdsp.mbn` once before
registering the TFTP service (`phone/wifi/tftp.c`, commit `c5b40f6`); for the immediate
boot `work/wifi12-watch.py` also fetches the file over the USB file server as soon as it
answers (4.3 s for 4 MB), before `wland` starts.

Open after DHCP works: the `Preferences` crash (`wifid sets 383 (?): REFUSED`,
`CURRENT_NETWORK` 1164 bytes), the 16.7.16 Apple80211 layouts (`ASSOCIATE_RESULT` currently
returns `0 bytes`), and whether configd receives the `en0` link event.

### WiFi: modem ERR-FATAL was the RMTFS buffer size (2026-11-20)

`wifi5` (patched MPSS constants) got past PAS: `auth and reset -> 0/0`, `modem ready
after 100 ms`, GLINK/QRTR up, services `0x42/0xb401` and `0x2b/0x1202`, RMTFS opened
`modem_fs1`, `modem_fs2`, `modem_fsg`, pd-mapper answered `tms/pdr_enabled` and
`tms/pddump_disabled` with 0 domains, then
`rmtfs: alloc 3145728 bytes for 1 -> 107aa5000` at [4168] and
`[4211] smp2p: modem state 7 ERR-FATAL ready handover` 43 ms later.

Root cause: `phone/wifi/rmtfs.c` had flame's 2 MB `BUF_SIZE`; the cepheus modem asks
for 3 MB. The stock DT confirms it: `/soc/qcom,rmtfs_sharedmem@0` has
`reg = <0 0x300000>` (3 MB). The daemon's `size <= BUF_SIZE` check failed, so the
modem got QMI error 3 for its allocation and asserted. The pd-mapper 0-domain replies
are not the cause: flame's table is identical and its modem stayed up, and those
services are not in either `.jsn` file.

Fix (in the working tree): `BUF_SIZE 0x300000u` in `phone/wifi/rmtfs.c`; the
`/var/local/fw/rmtfs/.buffer` record now includes the size, so a stale 2 MB mapping is
not reused. For the immediate test the constants were binary-patched in
`phone/wifi/out/wland` (`0x200000 -> 0x300000` at file offsets `0xa0c8`, `0xa0f4`,
`0xa380`, `0xa578`) and the binary re-signed ad hoc; `wland.pre-rmtfs` keeps the
pre-fix copy. The patched binary is installed at `/var/local/bin/wland` (SHA-256
`a74209b16168da0183dc6daab2dcc4f8d0884b398ada74cbd635531b34ae7075`), `.buffer` was
removed, and `wifi6` booted with
`-G -k logs/runs/touch-0148-quiet/kernel -s 900 -a "sweetmtl=2 sweetusb=2 cepheustouchpanel=0 cepheustouchpanelpor=0"`.

`wifi6` result: the 3 MB alloc now succeeds (`hyp_assign 107a45000+300000`), the modem
reads `modemst1.img`/`modemst2.img` sector 1+1, then asks for a **single 3 MB iovec**
(`2 7a45400 17fe`, i.e. `fsg` sector 2 + 6142 sectors) and fails at
`rmtfs: iovec out of the buffer (2 7a45400 17fe)`: the source's `tmp[BUF_SIZE]` bounce
buffer is still 2 MB in the patched binary, so the `bytes > sizeof(tmp)` check rejects
it. The modem err-fatals 35 ms later. This is the last missing piece: a real rebuild
with `BUF_SIZE=3 MB` grows `tmp` and makes the check pass. The binary patch cannot do
that safely (`_iovec.tmp` is exactly 2 MB and `_xf` follows it in BSS).

Next: dispatch the `wlan` workflow with the `rmtfs.c` change, put the artifact at
`phone/wifi/out/wland`, reinstall, and boot `wifi7`. Then the modem should finish the
EFS reads, start the WLAN PD, publish WLFW `0x45`, and load `wlanmdsp.mbn`.

The earlier `boot: mem setup 8dc00000+9600000` line is only the printf/compile-time
copy; the SMC literal is patched to `0x8e000000` and auth passed. A real rebuild will
make all copies consistent.

### WiFi: PAS auth failed on flame's modem region; stock cepheus DT has the real one (2026-11-20)

`wifi3` and `wifi4` proved the launchd job works: `exec wland` at 20.0 s, SMMU
`0x640/0x1 -> CB5 ... ok`, all WLAN rails up, QMP clock/image acks, the 77,508,765
bytes of modem segments loaded, then
`boot: auth and reset -> 4291821497/0` (`0xFFCFFFB9`) and wland exits. `sweetusblog=0`
in `wifi4` changed nothing, so the failure is not SMC interruption noise.

Root cause: `phone/wifi/wland.c` carried flame's `MPSS_PA=0x8dc00000` /
`MPSS_SIZE=0x0b400000`, but the stock cepheus DTB (the four appended DTBs in
`downloads/cepheus/boot_unpacked/kernel`) says
`/reserved-memory/modem_region = 0x8e000000 + 0x9600000`, with
`mss@4080000: qcom,pas-id = <4>`, `qcom,firmware-name = "modem"` and
`memory-region` pointing at it. The image is relocatable and `wland` writes the
segments at their absolute `p_paddr` (0x8e000000…); the last segment ends exactly at
0x97600000 and the segment sum is exactly the 77,508,765 bytes in the log. TrustZone
was therefore told the image starts 2 MB lower than where it was written, so its hash
check failed.

Fix (in the working tree): `MPSS_PA=0x8e000000`, `MPSS_SIZE=0x09600000` in
`phone/wifi/wland.c`. For the immediate test the two constants were also binary-patched
in `phone/wifi/out/wland` (literal at file offset 0x143d8, `mov w19,#0xb400000` at
0x5da4) and the binary re-signed ad hoc; `wland.flame-base` keeps the old copy.
`wifi5` race-uploads this binary as soon as the kernel file server listens (~14 s,
before the 20 s launchd job). The result is in the `wifi5`/`wifi6` section above: PAS
now succeeds; the next blocker was RMTFS. The stock DT also confirms `icnss`'s
`iommus = <0x26 0x640 0x1>`, so `radio.c`'s hardcoded WLAN SMMU stream 0x640 is right
for cepheus.

### WiFi: the port is staged, wland is the last piece (2026-11-19)

The kernel side of ios-flame's WiFi (patch 0123, from ios-topaz/darwin-redwood) is
already in the test kernel and in the ADT: `logs/runs/metal3/xnu.txt` has
`cepheus wlan: /dev/wlan ready (major 20)` at 29.9 s and `exec wifid` at 32.3 s, and
`work/boot/cepheus-hi.adt` contains `cepheus,wcn3990`. `tools/mkadt.py` publishes that
`wlan` node because com.apple.wifid's `_LimitLoadToDeviceTree` needs it; the kernel's
`bsd/dev/cepheus_wlan.c` + `iokit/Kernel/arm/RedwoodWLAN.cpp` provide en0 and the
Apple80211 requests.

What is missing is userland: `phone/wifi` (wland, the WCN3990 driver from flame, via
`bsd/dev/cepheus_wlan.c`'s `/dev/wlan`) is not built or installed. The phone's own
modem partition confirms the same chip family as flame: `wlanmdsp.mbn` reports
`WLAN.HL.3.0.c2` (WCN3990) and ships 33 `bdwlan.*` variants plus `bdwlan.bin`. The
modem image (`modem.mdt` + bNN), `modemr.jsn`, `modemuw.jsn`, `wlanmdsp.mbn` and
`bdwlan-cepheus.bin` (= stock `bdwlan.bin`; `wlfw.c` looks for the cepheus name) are
extracted into `work/wifi/fw/modem/`, and the rmtfs partition copies (`modemst1`,
`modemst2`, `fsg`, `fsc`) into `work/wifi/fw/rmtfs/` — both gitignored, the rmtfs
images carry device identifiers and stay phone-only. `tools/cepheus-wifi-fw-extract.sh`
reproduces the extraction from TWRP.

New tooling (2026-11-19):
- `.github/workflows/wlan.yml` builds `phone/wifi` on macos-15 with the iPhoneOS SDK
  (`workflow_dispatch`, artifact `wland-ios16`); this Mac has no iOS SDK.
- `tools/cepheus-wifi-install.sh` uploads `wland` to `/var/local/bin`, the firmware to
  `/var/local/fw/modem`, the rmtfs images to `/var/local/fw/rmtfs`, an optional
  `--conf` file to `/var/local/wlan.conf` (mode 600, never in the repo), and adds the
  `org.iosonpixel.wland` launchd job (`wland auto`, once per boot, log
  `/var/local/wland.log`, off with `/var/local/wland.off` or `sweetwifi=0`).

Next: dispatch the wlan workflow, put the artifact at `phone/wifi/out/wland`, boot
iOS (the file server must be up), run the installer, reboot, and join the network from
Settings (cold boot has touch). Then watch `/var/local/wland.log` and record the result.
Open: the BDF choice (`bdwlan.bin` first; the bXX variants are untested), and the WLAN
SMMU stream 0x640 is flame's value — cepheus' stock DT was not checked.

### GPU: cold Metal boot, and real apps get A640 devices (2026-11-19)

Run `metal3` is the same command as `metal2` with `-s 240`. The phone had been
power-cycled in fastboot, so this was a cold boot and **touch works**: the
`cepheustouchpanel=0 cepheustouchpanelpor=0` args only skip the panel SET_ON replay and
keep VCI/reset powered (patch 0144); they do not disable the touchscreen. `SWEET FTS`
read `sysinfo fw=0060 chip0=3639 ... res=2339x1079` at 50.5 s and the UI accepted input,
which is the expected cold-boot behaviour from the touch work.

Devices this boot: backboardd 1062 ms, SpringBoard 2793 ms,
`com.apple.WebKit.GPU` 418 ms, MobileSafari 2163 ms, MobileSMS 993 ms, each with its own
`/var/local/m2v-cache/<process>`; chronod still excluded. GPU 206–300 submits per 5 s,
`0 missed`, busy 25–30 %, pool peak 306 MB, 2100 frames presented; `SWEET FB` drops to
0 swaps once the screen is idle (4 clients), so present is event-driven, not a fixed
60 fps loop. Safari and Messages were actually browsed on the GPU.

One bridge gap surfaced: `MTL2[342 MobileSMS]: MISSING NBCommandBuffer
-presentDrawable:`. Nothing else failed in this log.

The cold/warm shader-cache comparison was not made: the telemetry marker was removed to
cut the heat after `metal2`, so there are no `vkpipe` counters here, and the device-init
times above do not include Turnip's lazy pipeline compiles. Logs: `logs/runs/metal3/`
(`xnu.txt`, `shim.txt`, `mtl2-latest.log`).

### GPU: Metal draws SpringBoard on the A640 (2026-11-19)

**The CI-built Metal stack works on the phone.** Run `metal2`
(`tools/cepheus-run.sh metal2 -G -k logs/runs/touch-0148-quiet/kernel -s 900 -a
"sweetmtl=2 sweetusb=2 cepheustouchpanel=0 cepheustouchpanelpor=0"`; the existing
ABI v1 test kernel, no rebuild needed). `SweetMetal2.bundle` was installed in
`/System/Library/Extensions/` over the kernel file server (`tools/cepheus-files.py`,
TCP 2223; keep the on-phone copy and the local one in `phone/metal2/out/` in sync) and
the four GPU firmware files came from `research/gpu/fw/` (`-G` → `sweetgpu=1`).

Two on-phone files are required before the first boot:

- `/var/local/mtl2-clients` = `* -chronod` (the plugin gives backboardd a device
  always; SpringBoard must be listed or the unlock swipe does nothing; chronod stays
  on the CPU path, as on ios-flame);
- `/var/local/m2v-cache/` mode 777 (Turnip's shader cache; on this ticket `/var/local`
  itself was missing on the first boot, and backboardd's `mkdir` then failed with
  `PermissionDenied`, so the frontend refused the device and the UI silently stayed
  on the CPU).

`logs/runs/metal2/mtl2-latest.log` and `xnu.txt`:

- `MTL2[57 backboardd]: device Turnip Adreno (TM) 640 in 1142 ms
  (cache /var/local/m2v-cache/backboardd)`; SpringBoard's device in 2124 ms;
  both loaded `libvulkan_freedreno` (non-zero base) and adopted
  `MTLTextureImplementation`; `_MTLDevice is 528 bytes`;
- `chronod: not listed` as intended;
- kernel side: ~550 submits per 5 s, `0 missed`, GPU busy 19 % (7–41 %), mean submit
  1.7–4.2 ms, `present: 4500 frames, avg cache clean ~515 us, GPU blit ~13 us` —
  300 frames per 5 s = 60 fps, pool 85–97 MB;
- no `vkpipe` failure (`failed=0`), only one
  `VK_ERROR_INVALID_DRM_FORMAT_MODIFIER_PLANE_LAYOUT_EXT` warning; nothing in the
  plugin's problem list beyond the "no device answer" hints (gpuCoreCount,
  maxVertexAmplificationCount, …) that the frontend logs and falls back on.

Icon artwork and text render through Turnip (different from the CPU path in several
places); the phone warms up during the first boot because 71 pipelines ≈ 5.3 s of
on-phone compilation plus continuous 60 fps presenting. With `/var/local/m2v-cache`
populated the next boot is expected to be cooler; this was not measured yet.

The first Metal boot (`metal1`) is the negative control: backboardd was refused
(`ShaderCache ... PermissionDenied`) and SpringBoard/PosterBoard/chronod were all
"not listed", so the UI stayed on the CPU even though the plugin had loaded.

**Open:** (1) a USB-side `SWEET USB: busERR ... SMMU cb fsr 400 far 0x154fe6f0aaaba`
line appears every ~5 s in `metal2`; USB and the file server keep working and the GPU
path reports no fault, so this is tracked separately. (2) dropbear did not start this
boot (port 22 closed, `kex_exchange_identification` reset through FlameBridge); the
on-phone key was updated over the file server instead. Check
`/var/local/dropbear.log` on the next SSH-capable boot. (3) `FlameBridge` did not
pick up `tools/flamebridge/ports.txt` (only the 2222 default forward was listening);
set `CEPH_FILES_HOST` to the phone's USB address to bypass it meanwhile. The run was ended early
(`tools/cepheus-cmd.py reboot`) to stop the heat; the runner then does its rescue
boot and leaves the phone in TWRP.

### GPU: the Adreno 640 comes up and presents the panel (2026-11-19)

**First GPU run on cepheus, and it works.** `tools/cepheus-run.sh gpu1 -G
-k logs/runs/touch-0148-quiet/kernel -s 180 -a "cepheustouchpanel=0 cepheustouchpanelpor=0"`
booted the A640 path for the first time. The four firmware files came read-only from the
stock `/vendor/firmware` (TWRP) into `research/gpu/fw/` (gitignored): `a640_gmu.bin`,
`a630_sqe.fw`, `a640_zap.mdt`, `a640_zap.b02`.

`logs/runs/gpu1/xnu.txt`:

- power was off at entry (`cx_gdsc 222001 gx_gdsc 222001`); `cx gdsc -> f8222000 on`,
  GMU RCG `80000000 cfg 1`, `gpucc cx_gmu = 4221`;
- `gmu: 7 firmware blocks loaded`, `init result babeface BOOTED`; HFI start + perf vote
  499 MHz, OOB `gpu_set` acked, `gx gdsc f8222800`;
- `zap: auth and reset rc 0 r1 0`; both rings idle, `hwfault 0`;
- `bring-up done, GPU ready in 294 ms (pool 0x104a00000)`;
- the panel switched to 4352-byte rows and two 686-page surfaces were mapped;
- `5s: 300 submits (0 missed), GPU busy 321 ms (6%) ...; present 300/321ms` and
  `present: 600 frames, avg cache clean 617 us, GPU blit 16 us`;
- no SMMU fault, no GPU timeout, no fallback to the CPU copy.

SpringBoard booted with the image scaled correctly; the UI stays laggy because
`sweetgpu=1` only moves present/scale to the GPU while rendering is still on the CPU.
That run had touch disabled. The `AegirPoster` SIGABRT at 78.5 s is not new: the same
crash is in `brightness-on1` at 183.2 s.

**Still open: Metal.** `sweetmtl=2` needs SweetMetal2.bundle = `phone/metal2` + the
metal2vulkan Rust bridge + Turnip. None of them is built, and this Mac has no
`work/turnip`, `work/metal2vulkan` or `work/m2v-bridge`; it also has no Xcode/iPhoneOS
SDK (`xcode-select` is the Command Line Tools), no meson/ninja/cmake and no Rust/cargo.
Building the stack therefore needs the toolchain first: Xcode, Homebrew meson/ninja/cmake,
rustup 1.98 + the `aarch64-apple-ios` target, Mesa 85fda3b3 + UniXNU's patches and
metal2vulkan 720ef1ce. Until then the GPU result above is present-only.

**Build path chosen: GitHub Actions.** `.github/workflows/userland.yml` is a manual
`workflow_dispatch` job that installs the toolchain on `macos-15`, applies UniXNU's Mesa
patch series (pinned to UniXNU `8542980d`) and `phone/metal2/bridge/patches`, builds
Turnip, the bridge and `SweetMetal2.bundle`, and uploads `sweetmetal2-ios16` with the
bundle and `m2vtest`/`vktest`. All 24 Mesa patches and all 8 bridge patches apply cleanly
to the pins above (checked locally on 2026-11-19).

The first CI run (2026-11-19, Xcode 16.4 / iPhoneOS18.5 SDK) failed in Turnip's first
compile. The SDK ships CarbonCore `Endian.h`, and the runner's filesystem is
case-insensitive, so Mesa's `#include <endian.h>` resolved to it; it has no
`__BYTE_ORDER`, leaving `UTIL_ARCH_*` unset and hiding every `PIPE_FORMAT_*` alias.
`tools/build-turnip-ios.sh` now passes `-DUTIL_ARCH_LITTLE_ENDIAN=1`,
`-DUTIL_ARCH_BIG_ENDIAN=0`, `-DHAVE_DLFCN_H` and `-D_DARWIN_C_SOURCE` in the iOS cross
file; the workflow also probes the SDK and prints the configure/build logs on failure.
The rerun got past the SDK headers and failed in Turnip's first object: the pinned
backend (`tu_knl_darwin.cc`) names ABI v2's optional
`NativeAdrenoMethodSetPriority`/`NativeAdrenoMethodNote`, `NativeAdrenoAbiPriority`,
`NativeAdrenoAbiNote`, `NativeAdrenoNoteWords` and `NativeAdrenoParamsOwnedCoherent`,
while `phone/turnip/NativeAdrenoABI.h` and kernel patch 0115 still serve ABI v1.
The header now declares those v2-only names as optional hints but keeps the wire
version at 1 and 16 IBs per submit, so the existing v1 test kernel can be reused:
the kernel refuses priority/notes and Turnip treats them as hints. The next rerun
is pending. Unzip the artifact at the repository root so
`phone/metal2/out/SweetMetal2.bundle` lands where `tools/cepheus-metal2-install.sh`
expects it.

### Warm: TWRP's full order, a quiet calibration, and the early scan all fail (2026-11-18)

**TWRP's exact probe → DRM blank → unblank order is not enough.** `fts-twrpfull.img`
(`8ef4cadc…`, `SHIM_FTS_TWRPFULL=1`, `SHIM_FTS_LATE_TOUCH_MS=60000`) replays the whole TWRP
order in the late window: sense-on, 2 ms, sense-off, 50 ms, sense-on (`fts_init_sensing`),
300 ms, sense-off + `A2 03 20 00 00 01` + `A0 01` + `C0 02 00 00` (the DRM blank), 267 ms,
`panel_reinit()`, reset, sense-on. Every write returned 0 and the reset ready check passed.
The late window still reported only `43 05 01` + the sense-on echo and **0 touch events in
60 s** (`logs/runs/fts-twrpfull-warm.txt`). The blank-command order is not the difference.

**A quiet late calibration does not help.** `fts-calquiet.img` (`da6f9d61…`,
`SHIM_FTS_CALQUIET_MS=6000`) left the bus idle for 6 s after the late sense-on, then polled:
still 2 events / 0 touch events over 60 s (`logs/runs/fts-calquiet-warm.txt`). The early
scan in the same boot had already failed once (edge burst 3642-3706 ms, `43 05 30` at 3894,
`21` at 4001, `30` at 4126), so this does not by itself rule out polling as the trigger.

**The early polling scan fails too.** `fts-early60.img` (`166095b2…`, `FT_POLL_MS=60000`, no
display init yet) produced the same right-edge/top-row burst at 3661-3776 ms, `43 05 30` at
4258 ms, then silence (`logs/runs/fts-early60-warm.txt`). The failure is not specific to the
post-display bring-up. Note that the `fts-latetouch2` "clean" early window was a *quiet* scan
(no FIFO reads), so its 1 IRQ / 2 events mean the chip was silent, not that it calibrated.

**`43 05 30` is not the killer.** TWRP's own warm dmesg has the same status sequence:
`01` at 1.28-1.87 s, `21` at 2.50 s, `30` at 5.11 s after real taps at 4.95/5.02 s, and touch
then works (1340 samples at 148.5-184.0 s). Warm TWRP can emit `30` and keep scanning; the
shim's failure is the silence after it. The edge burst is the chip's response to contacts
(real grip/palm or injected), not a unique ghost signature.

### Warm control re-read; rescan, GPIO5 and panel drain negative (2026-11-18)

**TWRP gets the same status event and keeps working.** Reading the full warm TWRP control
instead of only its summary lines changes one conclusion: `43 05 30` is not what kills the
chip. `logs/runs/twrp-warm-now/dmesg.txt` is the same boot as
`logs/runs/twrp-now-touch2.txt` (the first captured input event at 148.498903 matches the
dmesg press at 148.498991): a press/release pair at 4.946/5.022 s is followed by
`MS invalid Mutual Strength soft Force cal = 30` at 5.108 s, and the capture then has 1340
`ABS_MT_POSITION_X` samples of coherent touch from 148.5 to 184.0 s. The current live warm
session is cleaner still: only `43 05 01` at sense-on, real presses at 61.4/116.4 s and
`43 05 31` at 163.8 s. So warm TWRP can emit `43 05 30` and keep scanning; the shim's
failure is the silence **after** the status, not the status itself. This corrects the
earlier "TWRP never reports `43 05 30`" note, which came from grepping the spaced hex form.

**Pre-emptive rescan leaves the chip silent.** `fts-rescan.img` (`05f55887...`,
`SHIM_FTS_LATE_RESET_MS=1000`, `SHIM_FTS_LATE_TOUCH_MS=60000`, `SHIM_FTS_RESET2=1`): full
late power-up, sysinfo, reset, sense-on, then a second reset at t=1005 ms right after the
first two events; ready/sysinfo/sense-on all OK. The remaining 59 s contain exactly
`43 05 01` + the sense-on echo and 2 IRQs - no right/top burst and no touch
(`logs/runs/fts-rescan-warm.txt`, first session). Resetting before the burst does not
condition the chip; it produces the same silent state as the dummy scan.

**PM8150B GPIO5 is not it.** `logs/runs/fts-gpio5-warm.txt` entry: `pmic 2 gpio5`
(PM8150B, SID 2) `5=11 10=0 40=0 41=0 42=4 43=0 45=1 46=80` - mode already 0, master
enable set. `SHIM_FTS_GPIO5OFF` clears `46` bit 7 before the FTS rails (`off mode 0->0 (0)
en 80->0 (0)`), and the run still produced 27 events, `43 05 31` and two `43 05 30` at
5213/5451 ms. The always-on `vdd_boost_vreg` is exonerated with the other PMIC GPIOs.

**A 30 s panel drain is not it either.** `logs/runs/fts-drain-warm.txt`: before FTS
power-up the shim held VCI off, DDIC reset low and RPMh L14 off for 30 s (`panel drain
30000 ms, vci=0 rst=0 ldoa14 off=0`), then brought both back. The ghost still fired at
877-897 ms and 3755-4002 ms, with two `43 05 30` at 4272/4423 ms. DDIC/POR residue on the
panel rails is not the source.

**Nov 9 recheck.** The saved `touch-on6` kernel (`logs/runs/touch-on6-recheck`, same
kernel and `cmdline`, no shim log) booted SpringBoard warm and reported zero touch through
repeated swipes and a display off/on. The 11-09 `touch-on6`/`on7` runs were therefore
almost certainly cold-boot successes; the old "warm touch works" claim does not hold.

**Next.** Dump all four TLMM tiles at shim entry, warm vs cold, before touching anything:
the shim has only ever compared its own pins (12/21/55/56/84/122). The unexamined pins are
the fingerprint `goodix` reset 37 (north), IRQ 120 (south) and `fp-gpio-pwr` 125 (west), the
IDT wireless-charger interrupt 90 / enable 104 (north), NFC 41/42 (north), 47 (east) and
113 (west), and the rest of the 176 pads. If those match, the remaining always-on domains
are GCC/dispcc, AOP/RSC, or the QUP-vs-bit-bang I2C runtime.

**TLMM dump, first attempt.** `-DSHIM_FTS_TLMM_ALL` with a save before every read
(`logs/runs/fts-tlmm3-warm.txt`): `tlmm probe 0 at 3d00000`, `--- saved (tlmm) at 7706 ms`,
then nothing. The first read of **pad 0** at `0x03d00000` stalls; the phone resets ~10 s later
(not the 120 s watchdog). TWRP's live `/sys/kernel/debug/gpio` enumerates only pads **4..125
and 130..174**, i.e. 0-3 and 126-129 have no usable GPIO register, so the dump now skips those
eight (`fts-tlmm5.img`, `a8f2b053…`, `tools/cepheus-shim-cold-run.sh`). A cold run of the
image before the skip was wired repeated the pad-0 death (UFS up at 37909 ms), so the cold
comparison is still owed. The same TWRP tree also gives a live warm pin snapshot in
`logs/runs/twrp-pinctrl-warm/` (`gpio`, `pinmux-pins`, `pins`; `pinconf-pins` is empty
because the downstream driver has no pinconf_get).

**Warm dump works.** `logs/runs/fts-tlmm5-warm.txt`: 167 pads in 3.3 s (`pre-tlmm` 7730 ms,
`tlmm done` 11020 ms), then the normal probe flow and `done, resetting` at 11899 ms. Warm
entry state of every pad of interest is the same default: touch 12/55/56/84/122, fingerprint
37/120/125, IDT 90/104 and NFC 41/42/47/113 are all `cfg 1` (pull-down, mux 0/gpio, 2 mA,
input, `io 0`). Only display VCI GPIO 21 is driven (`cfg 3c3`, 16 mA, output high).

**Cold dump matches exactly.** `logs/runs/fts-tlmm5-cold.txt` (full power-off, same image;
`pre-tlmm` 20044 ms because cold UFS init is slower, `tlmm done` 23144 ms): 167 pads, and
`tools/cepheus-tlmm-diff.py` reports **0 of 167 differ**, `io` included. The only difference
between the two dump blocks is the per-pad `saved (tlmm)` timestamps. No TLMM pad state is
retained across a warm reset. The remaining state axes are the always-on blocks
(GCC/dispcc/AOP/RSC) and the I2C runtime: TWRP uses QUP SE17 (GSI/DMA), while both the shim
and the XNU driver bit-bang the same two pads.

**The quiet early scan is not proof of a clean calibration.** `fts-latetouch2` warm and cold
both start with the same 6 s **quiet** early scan (`fts_test()` runs before
`ufs_init()`/`sde_probe()`, while ABL's splash is on): `quiet done 1 irqs`, drain is
`43 05 01` + `43 01 a0`, no `43 05 30`, `st=0 io=1`. But that scan never reads the FIFO, so
"1 IRQ / 2 events" means the chip was silent, not healthy. The early **polling** scan
(`fts-early60`, top) is what shows the warm chip failing ~3.6 s after sense-on, before the
shim's display path. The first divergence in the same-image pair is still the late window:
warm is 2 events / 1 IRQ over 60 s, cold is 1000 events / 2448 IRQs.

### NEGATIVE: the 4.2.14-only commands are dead code on firmware 0060 (2026-11-18)

**Result.** The driver cepheus actually builds (`drivers/input/touchscreen/st/fts.c`, ST
4.2.14, `USE_NOISE_PARAM`) has two paths TWRP's 5.2.4 copy lacks, but firmware `0060`
implements neither, so neither can explain warm boot:

- **Noise save/restore (`C8 01` read -> reset -> `C7 01 <4 bytes>`)**: the shim's
  `SHIM_FTS_NOISEPARAM` flag (`fts-noise.img`, `b9165c02…`) ran it in the 60 s late window.
  `late noise read err=-1` (no event), so the write was skipped; the scan then produced only
  `43 05 01`, 1 IRQ and no touch (warm). Direct TWRP `driver_test`: `01 C8 01` then
  `11 02 17 01 07 D0` -> `pollForEvent: ERROR 80000007` (2 s, zero events), both with scan
  on (`01 A0 00 01` first) and scan off; same for `C7 01 00 00 00 00`. Sysinfo still answers
  (`FW VER 0060`, `CONFIG VER 0037`, `CX VER FFFF`), so the chip is alive and the commands
  are simply unsupported. 4.2.14 also ignores `readNoiseParameters()`' return and only ever
  writes back its static zero buffer, so this path is inert even on Android.
- **Chip info / full init (`B8 FF FF` -> event `13 FF FF` -> `D0 8000` 164 bytes -> `0xA5`)**:
  `01 B8 FF FF` gets no event (1 s and 2 s polls), and `02 D0 80 00 00 A4 01` returns 164
  zero bytes. Without chip info the tuning-version and MP-flag preconditions for
  `FTS_CMD_FULL_INITIALIZATION 0xA5` cannot be met, so the full-init path can never start on
  this firmware. Do not port it.
- **Conclusion:** the earlier "LineageOS has nothing new" note stands. The remaining
  difference from TWRP is still its fuller boot order / display notifier / re-arm, not these
  commands.

### NEGATIVE: dummy scan + rail cycle silences the ghost but leaves touch dead (2026-11-18)

**Result.** A new flag `SHIM_FTS_DUMMYSCAN_MS=N` (`shim/ftstest.c`) does one throwaway
power-up/scan (`a0 00 01` for N ms, `a0 00 00`), drops the rails for 300 ms, then runs the
real bring-up. It removes the warm ghost, but the conditioned chip **does not report real
touch** — so it is not a fix. The "clean" run 2 of `fts-retry` was almost certainly the same
silent state; absence of ghost frames is not enough.

- Dose response (quiet 6 s scan, no finger): N=500 (`7d72a13c…`) ghosts; N=1500
  (`f38666d6…`) leaves one `43 05 30`; **N=2000/2500/3000 (`2ad4c54f…`/`cb9afecf…`/
  `cdf7541c…`) show only `43 05 01` + the sense-on echo**.
- Real-touch test, early blind window (`fts-dummy3-touch.img`, `cc9acab0…`, N=3000,
  `-DFT_POLL_MS=60000`, user swiped for 40 s): **0 touch frames, 2 status events**.
- New `SHIM_FTS_LATE_TOUCH_MS=N` runs a second bring-up **after** the display console is up
  and polls for N ms, so the person can see the screen. `fts-latetouch.img` (`8930f2d6…`,
  N=3000): 0 touch frames in 60 s, only 1 IRQ. `fts-latetouch2.img` (`93a12a56…`, adds
  `SHIM_FTS_RESET2=1`, XNU's post-sysinfo reset): same, 1 IRQ over 60 s.
- **Cold control, same image, full power-off (`logs/runs/fts-latetouch2-cold.txt`): real
  touch works.** 2448 IRQs, 1000 logged events, continuous mid-screen `report`/`move`/
  `leave` frames (e.g. x=771 y=937; x=740 y=883; x=530 y=1014) for the whole 60 s window.
  The shim's I2C/event path is fine; the warm chip is what is broken.
- The cold log also shows `pon spare 0 -> 4`, same as warm, so PON spare does not
  distinguish the two boots.

**Conclusion.** Rail cycling a warm chip only stops it reporting; the underlying warm-boot
fault survives. Any candidate fix must be validated with **real touch**, not just a quiet
FIFO. TWRP's Linux driver still gets real touch on a warm boot, so the fault is recoverable
in software; the missing piece is in TWRP's fuller init (lockdown/CRC probe, display
notifier, or re-arm), not in the rail state.

### Post-sysinfo reset replayed from the shim: same ghost (2026-11-18)

**Result.** `work/boot/runs/fts-reset2.img` (`d0aff594…`, `-DSHIM_FTS_TEST -DSHIM_FTS_QUIET
-DSHIM_FTS_RESET2=1`) ran warm with the exact order that made XNU touch work on 11-09 (0125,
`touch-on6`): power-up reset, `0xa6` sysinfo, a second hardware reset (`post-sysinfo reset 1
ready err=0`), then `a0 00 01` with no sense cycle in between. The chip still failed:
`43 05 31` and two `43 05 30` in the FIFO drain plus the usual 8-contact right-edge/top-row
burst (`logs/runs/fts-reset2-warm.txt`). The known-good XNU order does not reproduce from the
shim, so command order alone does not decide the calibration.

**Timeline for reference.** A polling run (`fts-softrec90`) shows the shape plainly: `43 05 01`
(mutual-negative force cal, benign) at sense-on, silence for ~3.0 s, then 20+ whole-line
contacts on x=1079 and y≈176, with `43 05 30` only later. Nothing is wrong at sense-on; the
baseline drifts into the failure.

**TWRP's missing commands.** TWRP's DRM-blank path (`fts_mode_handler`, FOD branch) writes
`A2 03 20 00 00 01`, then `A0 01` (scan mode LOW_POWER, 2-byte form) and `C0 02 00 00`
(single tap only): the chip runs its gesture/low-power scan for 267 ms before the unblank reset
and final `A0 00 01`. The shim's `SHIM_FTS_TWRPSEQ` replays the sense on/off/on pairs but never
this low-power mode. `fts-blankcmd.img` (`c3bc6486…`, `-DSHIM_FTS_BLANKCMD=1`) adds it before
the final reset.

**Also new.** `tools/cepheus-shim-run.sh NAME IMAGE` wraps the warm loop (reboot, probe, TWRP,
log pull, summary) so each test is one command. `SHIM_FTS_RETRY_MS=N`
(`fts-retry.img`, `d41b88e4…`) does a second full power-cycle bring-up and quiet scan in the
same boot: if run 2 comes up clean, the first power-up is what misframes the chip; if both
ghost, the cause is outside the controller.

### PMIC GPIO blocks: the last un-dumped retained state (2026-11-18)

**Cold run of `a856c75a...` done; the entry dump is clean.** Cold boot into fastboot, same
probe image, log `logs/runs/fts-pmic2-cold.txt`. The whole entry block (arbiter APID map and
owners, SID 1/3/5 LDO banks, SMPS/BOB, PON, panel rails, touch/panel TLMM) diffs against the
warm run in exactly four lines: PM8150 `1:2f00`/`1:3000` `40=8` (warm) vs `40=c` (cold) and
PM8150L `5:1d00`/`5:1e00` `40=20` (warm) vs `40=24` (cold). All four are FTS-SMPS voltage
set points (0x40), i.e. leftover DVFS state, not a touch or panel rail. Every APID, owner,
LDO and pin is identical.

**The gap: PMIC GPIOs were never dumped.** Pinctrl-spmi-gpio blocks (SID 0/2/4, `0xc000 +
0x100*(n-1)`) are not regulators, and no ABL path writes them, but Linux's regulator-fixed
consumers do. In the live DT the only always-on one is `vdd_boost_vreg` on **PM8150B GPIO5**
(`0xc400`, `regulator-always-on`, no DT consumer): a full power-off returns it to POR, a
warm reset from TWRP keeps whatever TWRP left. That is the last candidate that is (a)
retained across a warm reset, (b) cleared by a battery-off, and (c) invisible to every dump
so far. The other PMIC GPIO users are inputs or disabled: `pm8150b_gpios 12` is
`ext_5v_boost` (`status = "disabled"`), `pm8150b_gpios 7` is WPC detect, `pm8150_gpios
6/9/10` are the volume key and VBUS inputs, `pm8150_gpios 1` is the disabled QBT1000
finger-detect.

**New image + test.** `log_pmic_gpios()` in `shim/shim.c` dumps type/subtype/RT-status/mode/
vin/pull/dig-in/out-ctl/enable for every GPIO block on SID 0/2/4 at shim entry; it runs in
`log_panel_state()` before `fts_test()`, so it records what ABL left. `fts-gpio5.img`
(`2300496f...`, `-DSHIM_FTS_TEST -DSHIM_FTS_GPIO5OFF`) additionally releases PM8150B GPIO5
just before the rails: mode `0x40 = 0` (digital input) and enable `0x46` bit 7 cleared,
logging before/after. One warm run answers both questions: GPIO5's entry state, and whether
releasing it clears the right/top-edge burst and `43 05 30`. If the GPIOs match cold vs warm,
the next block is GCC/dispcc always-on (`0xaf03000`) and AOP/RSC entry state.

### DSI link and USB/charger state exonerated; APID map + full rail banks dumped (2026-11-17)

**DSI0 PHY off does not clear the ghost.** `fts-dsioff.img` (`3db96611...`) adds
`-DSHIM_FTS_DSIOFF`: after the panel POR, `ft_dsi_off()` runs the
`dsi_phy_hw_v4_0_disable()` sequence (LPRX off, lanes off, blocks off, `ctrl0 = 0`) before
the FTS rails come up and leaves the PHY off through the scan. The PHY genuinely went down
(`lprx 3->0`, `ctrl0 7f->0`, `block 1f->0`, `st 7->5`) and the ghost still fired at
4261/4475 ms (`logs/runs/fts-dsioff-warm.txt`). Lane activity and the live link are not the
trigger; this was the last display-side block that differs from a cold boot.

**USB/charger state at reset does not matter.** Warm reset performed with the cable
unplugged (TWRP Reboot -> Bootloader on battery, replugged once fastboot appeared), so SBL1
saw `vbus_low` and skipped charger/CDP detection: `logs/runs/fts-pmic2-warm-novbus.txt`,
26 events, `43 05 30` at 3965/4122 ms. The entry register dump is identical to the
USB-attached warm run except two PM8150 SMPS set-points (`1:2f00`/`1:3000` `40=8` vs
`40=c`), neither touch-related.

**Entry state, warm.** `a856c75a...` (`-DSHIM_FTS_TEST`) dumps the whole arbiter map plus
SID 1/3/5 LDO banks and SMPS/BOB. 345 mapped APIDs; owners 0:99, 1:14, 2:12, 4:220.
PM8150B (SID 3) exposes only APIDs 304-308 (`b0`,`b1`,`b2`,`c0`,`d0`, owner 0); its
charger/regulator blocks (`0x10`-`0x31`) are absent from the apps-EE map, so SID 3 LDO
reads report `no apid` (that is a map property, not a failed read). PM8150L L1 (touch AVDD)
entry: `8=3 42=0 43=0 46=0`; powered: `4=4 5=71 8=84 40=8 41=7 42=8 43=7 44=7 45=2 46=80
48=0 4c=0 53=43 60=14 62=1 64=1 88=d0 a0=80`; powered-off restores the entry values. Log:
`logs/runs/fts-pmic2-warm.txt`.

**Still different.** TWRP boots warm and works; the shim reproduces its commands, rails,
rail order, resets, panel state, DSI state, and entry registers and still ghosts. Remaining
candidates: PMIC GPIO always-on state (new section above), GCC/AOP/RSC always-on state that
only a full power-off clears, a non-USB difference in ABL's warm path, and a shim-vs-TWRP
runtime difference (Linux IRQ-driven drain; regulator ramp under QUP/I2C load).

**New shim instrumentation (uncommitted).** `SHIM_FTS_DSIOFF` + `ft_dsi_off()`,
`spmi_dump_map()`, `log_ldo_bank()` for SID 3/5, the full L1 register dump in
`ft_l1_log()` entry/powered/off, `log_pmic_gpios()`, and `SHIM_FTS_GPIO5OFF` + `ft_gpio5_off()`.

### Panel exonerated; TWRP driver_test, mid-scan panel blank, pre-probe (2026-11-17)

**Panel emission is not the trigger.** `fts-bldim60.img` (`2ab67032...`), warm: the shim
brings the panel up fully (VCI, SET_ON, backlight `0x7ff`), sends DCS `0x51 = 0` *before*
the FTS rails/sense-on, restores `0x7ff` 15 s after sense-on, then polls for 60 s
(`SHIM_FTS_BLDIM_MS=15000`, `FT_POLL_MS=60000`). The same 10-contact right/top-edge burst
arrived at 3260-3471 ms **while the panel was dark**, then silence; no touch after the
backlight came back. With `fts-quiet-paneloff30` (VCI + reset held low 30 s, panel off
through the whole scan) also ghosting, both OLED emission and DDIC drive are out.

**LineageOS 23.2 has nothing new for warm boot.** `drivers/input/touchscreen/xiaomi/fts_521`
is the same ST 5.2.4 code as TWRP's (`fts_lib/*` differs only in whitespace; `fts.c` differs
only in Android 13/14 plumbing: `linux/msm_drm_notify.h`, `tp_common`,
`CONFIG_TOUCHSCREEN_XIAOMI_TOUCHFEATURE`). Cepheus does not even use it:
`arch/arm64/configs/vendor/xiaomi/cepheus.config` sets
`CONFIG_TOUCHSCREEN_ST_FTS_V521=y` and the overlay DT has `fts@49 compatible = "st,fts"`, so
the shipped driver is `drivers/input/touchscreen/st/fts.c` **4.2.14** (with
`CONFIG_FTS_FOD_AREA_REPORT=y`). Its probe path is `fts_system_reset` -> `readChipInfo` ->
`fts_interrupt_install` -> delayed `fts_fw_update` -> sense-on, with an ESD/watchdog
power-cycle recovery; there is no warm-boot-specific init. It does define `USE_NOISE_PARAM`
(5.2.4 does not) and reads/writes `C8`/`C7` around the resume reset, but firmware 0060
implements neither command (see the 2026-11-18 entry above), so that path is inert.

**Status decode correction.** `43 05 01` is `EVT_TYPE_STATUS_FORCE_CAL` subtype `0x01`,
"Mutual negative detect Force cal" - a normal status emitted right after sense-on, which
TWRP also reports and works with. The earlier note that TWRP emits a distinct `43 05 02`
was a misread (the extra byte is `event[7]`, the FIFO counter). `43 05 30` remains
`EVT_TYPE_STATUS_FORCE_CAL` subtype `0x30`, "MS invalid Mutual Strength soft Force cal".

**What is still different.** TWRP boots warm and works; every attempt to reproduce its
environment from the shim still ghosts: full command sequence (`fts-twrpseq`, 32 events then
`43 05 30`), TWRP rail order (`fts-twrppwr`), panel POR with or without age, panel held off,
300 s in fastboot, and an entry register dump that is byte-identical cold vs warm. A full
power-off is still the only thing that clears it, yet `twrp-after-xnu` shows touch working
again in TWRP after a failed XNU run. So the remaining difference is not the FTS command
list, the rails, the panel, or AP-visible entry state.

**TWRP's own driver cycles cleanly.** `tools/cepheus-fts-driver-test.sh` drove TWRP
3.5.2's `/proc/fts/driver_test` with the screen awake:

- `baseline logs/runs/fts-dt-baseline`: sysinfo OK, MS raw/filter/strength/baseline read
  (16x34 shorts, all four frames distinct; raw mean +283, strength -0.4, baseline -7.7).
  `GETMSFRAME` stops the scan; the script re-arms `A0 00 01` afterwards.
- `cycle logs/runs/fts-dt-cycle3`: `14` (power cycle, 20.4 ms: VDDIO off, AVDD off, reset
  low, VDDIO on, 1 ms, AVDD on, 5/10 ms, reset high), `12` (system reset, 22 ms),
  `01 A0 00 01`, then `17 01`. `43 05 01` arrived 1 ms later; no `43 05 30` and no contact
  events in the 8 s watch; frames still read normally. A 15 s `getevent` capture of
  `/dev/input/event4` then recorded a real swipe (207 `ABS_MT_POSITION_X` events), i.e. the
  chip is fully functional after the driver's own power cycle.

Two traps for the next run. Driver_test's `14` masks the AP IRQ (`fts_disableInterruptNoSync`)
and never restores it; TWRP's ESD path enables it last, so the script sends `17 01` after
sense-on. And TWRP's screen timeout blanked the panel after ~400 s idle, which put the
driver in FOD/gesture mode ("Sense OFF by FOD") and invalidated the first `cycle` run; also
`adb wait-for-device` hangs on TWRP's `recovery` transport, so the script uses `adb get-state`.

**Reading.** This matches `twrp-after-xnu`: the command/rail/reset sequence does not ghost
a chip that TWRP has already brought up. The one ordering element never replayed is TWRP's
DRM blank: it senses on at 1.272 s, senses off and drops the panel rails at 1.579 s, the
unblank replays SET_ON at 1.828 s, and only then resets and senses on again (1.850 s).
Every shim replay put the panel power change *before* the FTS bring-up, or ran with the
panel off for the whole scan.

**Mid-scan panel transition also ghosts.** `fts-midpanel.img` (`0e469cf1...`), warm,
payload-less shim with `-DSHIM_FTS_TWRPSEQ -DSHIM_FTS_TWRPSEQ_PANEL -DSHIM_PANEL_INIT
-DSHIM_PANEL_CYCLE`: TWRP's exact ordering - on1, off1, 50 ms, on2, 350 ms, off2 (the DRM
blank's sense-off), 250 ms, `panel_reinit()` (VCI/L14 off, TE stops, back on, DDIC reset,
34/34 SET_ON, backlight `0x7ff`), then the controller reset and final sense-on. Ghost
burst at 3698-3788 ms (20 contacts), `43 05 30` at 4070, water-mode enter/exit at
4183/4440. Panel ordering and DDIC state are now fully exonerated.

**The controller is genuinely unpowered at a warm entry.** `fts-preprobe.img`
(`d3b92977...`, `-DSHIM_FTS_PREPROBE`), same warm entry: `preprobe recover=0 ack=-1
sda=0 scl=0` - with VDDIO/AVDD still off the bus cannot even be raised, and the entry
dump has GPIO 84 `io=0` (VDDIO off), reset low and PM8150L L1 `46=0 41=7 45=2`. After
`ft_power_off()`, L1 reads `46=0`, so the RPMh off vote really lands. The same run ghosted
again (44 events, `43 05 30` at 4895 ms). Together with the 300 s fastboot dwell, this
rules out retained state inside the touch controller: the poison is on the AP/PMIC side,
or a difference between the shim's and TWRP's driver *runtime* that has not been isolated.

**What is left.** Every AP-visible entry register (touch pins, RPMh TCS, PM8150L L1, panel
pins, PON) is byte-identical cold vs warm, and the panel, command order and chip state are
out. Remaining candidates, in rough order: (1) an always-on domain the dumps do not cover
(GCC/AOP/RSC, PM8150 SID 0 which the shim cannot read) - dump those at entry on a warm and
a cold boot; (2) a shim-vs-TWRP runtime difference (the only untested ones are the
Linux IRQ-driven event drain and the regulators' ramp under the QUP/I2C load, both hard to
change from the shim); (3) temperature - every "cold" run also let the phone cool, and the
ghost is stochastic. A cool phone with a warm reset, or a warm phone with a full power-off,
would separate (3) from the reset type before investing in (1).

### 0147 warm no-replay: re-arm works, but the AFE stays silent (2026-11-17)

**Run.** `touch-0147-noreplay` with kernel `e16c5dc0...` (0147), warm from TWRP,
`cepheustouchdelay=20 cepheustouchlog=1 cepheustouchpanel=0 cepheustouchpanelpor=0`.
The user reports SpringBoard booted and that they touched the lit screen and pressed
power twice. Logs: `logs/runs/touch-0147-noreplay/`.

**Timeline.** rails 30.251, sense-on 30.967, `43 05 01` 30.969; ghost burst
34.226-34.348 (10 contacts, IDs 0-9, right/top edges); `43 05 30` 34.593 and 34.806;
`force cal; re-arm 1 after 600 ms` 35.193; `re-arm 1 off=0 on=0` 35.245; `43 05 01`
35.255; display on 55.068 with the 0141 reset (`display reinit err=0` 55.331, `43 05 01`
55.339); power-key wake 71.273 (`43 05 01` 71.546); auto-lock wake 103.213 (`43 05 01`
103.486). Every `alive` line reports `irq=1` (none asserted). **There is not one
`SWEET FTS: enter`, `motion`, or `leave` in the whole run**, although the display was
lit and SpringBoard was running while the user touched it.

**Reading.** `43 05 01` is a status response to the scan command, not proof of a sensing
AFE; the 0147 re-arm only removes the *second* force cal. A hardware reset + sense-on at
55 s and 71 s did not revive the AFE either, so this is not a one-shot FIFO stall that a
reset clears. The 5 ms-polled, RAM-logged shim `fts-softrec90` run showed the same silence
after its 3.08 s burst, so the serial-logging stall is not required to reproduce it.

**Tested since.** The panel-emission hypothesis in the older version of this section was
tested and rejected (`fts-bldim60`, above); LineageOS and the real `st/fts.c` 4.2.14 driver
were checked as well. See the newer section at the top.

### Panel POR cannot fix the warm ghost; AFE matches TWRP; soft re-arm test (2026-11-17)

**TWRP source + live DT re-check.** Cloned TeamWin's `android_device_xiaomi_cepheus`
and `LasagnaTeam/TWRP_Kernel_Cepheus` (`twrp-9.0`) into `work/twrp-src/`.  The panel
supplies are `vddio` (PM8150 L14) and `vcie` (`disp_vci_vreg`, east TLMM GPIO 21); the
DT's `vci-supply` (L13) is not used by any ea8076 panel entry.  TWRP's
`dsi_panel_power_on`: vddio -> 10 ms -> vcie -> reset low 1 ms/high 10 ms; power-off is
the exact reverse with 10 ms pre/post sleeps.  `touch_vddio_vreg` (north GPIO 84) is the
FTS VDDIO load switch, not panel VDDIO.

**TWRP's FTS probe/blank sequence** (source + dmesg): probe resets, sense-on `A0 00 01`
(1.2216 s), sense-off `A0 00 00`, 50 ms (`WAIT_AFTER_SENSEOFF`), sense-on (1.272 s); DRM
blank senses off (1.579 s); panel SET_ON system-resets at 1.828-1.850 s and the final
sense-on is at 1.850 s.  Only `43 05 01` appears; no `43 05 30`.  FOD blank sends gesture
`A2 03 20 00 00 01`, low-power `A0 01`, `C0 02 ...`; unblank resets and senses on.

**AFE and rails match.**  New shim readback: `si[28..30] = cfg/cx/panel = 3/3/3`,
`si[22..23] = 0x3e`, `si[26..27] = 0x3e`, `si[16..17] = 0x60`; TWRP reports
`AFE VER: CFG = 03 - CX = 03 - PANEL = 03`, config `0037`, fw `0060`.  Firmware/config
mismatch is ruled out.  PM8150L L1 SPMI readback (`ft_l1_log`): entry `46=0 41=7 45=2`,
after the TWRP-order vote `46=80 41=7 45=2`, proving the RPMh vote enables AVDD.

**Shim panel-POR series** (all warm, same phone boot cycle; logs under `logs/runs/`):

- `fts-panelpor.img` (`6a33e04c...`): true L14+VCIE POR + full 34-command SET_ON
  (34/34, 0 errors, pos 458/458, backlight `0x7ff`), TWRP rail order, quiet drain.
  Ghost at 6028/6031 ms.  Log: `fts-panelpor/`.
- `fts-panelpor-poll.img` (`65c9ecec...`): same but continuous polling.  **First run
  clean (no `43 05 30`), then the same image ghosted on two repeats.**  The clean run is
  a fluke, not a fix.  Logs: `fts-panelpor-poll/`, `fts-panelpor-poll2/`.
- `fts-age25.img` (`adc68720...`): POR, then 25 s of panel-on age, fast polling.
  Ghost at 3677/3878.  Log: `fts-age25/`.
- `fts-evdelay6.img` (`617da611...`): POR, 6 ms delay per logged event (models XNU's
  synchronous serial printf) -> ghost at 3476/3695.  Log: `fts-evdelay6/`.
- `fts-age25-repor.img` (`7dd4ba7d...`): 25 s age, then a **second full POR immediately
  before FTS power-up** -> still ghost at 3608/3821.  Log: `fts-age25-repor/`.

Every POR reports `init 34 cmds, 0 errors, pos 458/458`, backlight `0x7ff`, `te after
init 6 edges`, so the panel itself is healthy each time.  **Conclusions:** a panel POR
before sense-on does not clear the warm ghost; panel age at sense-on is not the
differentiator (the second POR rules it out); the 6 ms/event stdin stall alone also
ghosts.  The defect tracks the warm FTS start itself, and the outcome is stochastic
(identical images clean/ghost across runs).

**New shim flags.** `SHIM_FTS_PREDELAY_MS` (panel-on age), `SHIM_FTS_EVDELAY_MS`
(per-event delay), `SHIM_FTS_REPOR` (second POR after the age delay),
`SHIM_FTS_SOFT_RECOVER` (recover in software after the force-cal).

**Soft re-arm works (`fts-softrec.img`, `bf517818...`; `fts-softrec12.img`,
`0929e62c...`).**  On the first `43 05 30`, the shim waits 600 ms, sends sense-off
`A0 00 00`, waits 50 ms and senses on `A0 00 01` again.  In both runs the chip came back:
`43 05 30` at 3958 / 3690 -> (water pair in the 12 s run: `43 06 01` 3797, second
`43 05 30` 3923, `43 06 00` 3992) -> sense off/on -> `43 1 a0 00` + **`43 05 01`** at
4350-4363, then **no further events for the remaining 7.6 s** (baseline bursts recur at
~3.3 s).  Logs: `logs/runs/fts-softrec/`, `logs/runs/fts-softrec12/`.  This is the first
recovery that returns the controller to an armed, sensing state without a panel or rail
cycle.

**`xnu/patches/0147-cepheus-fts-force-cal-rearm.patch`** ports that to the FTS thread:
on `43 05 30/31` or water-mode enter within 10 s of sense-on and at most 4 times, arm a
`rearm_at = now + cepheustouchrearmms` (default 600 ms) deadline; the poll loop keeps
draining events until the deadline, then sends sense-off/50 ms/sense-on and refreshes
`sense_time`.  `cepheustouchrearm=0` disables it; the existing 0137 power-cycle recovery
remains as the fallback when the re-arm is disabled or its budget is spent.  The patch
applies cleanly after 0146 (checked with `git apply --check` against a reconstructed
post-0146 tree).

**First warm 0147 run (`touch-0147-warm`, kernel `e16c5dc0...`; default panel replay).**
The re-arm works exactly as in the shim: sense-on 31.204, ghost burst 34.824-34.926
(six contacts), `43 05 30` 35.502, `force cal; re-arm 1 after 600 ms` 36.097,
`re-arm 1 off=0 on=0` 36.149, then `43 01 a0 00` + `43 05 01` at 36.158.  No second burst
and no second force-cal afterwards.  The display-on reset at 54.734 re-sensed cleanly
(`43 05 01` 55.331) and the power-key wake at 71.615 did too (`43 05 01` 71.692).  The
screen went black at the display-on SET_ON replay (54.936-55.207), the known 0144/0145
defect; the user pressed power twice (display off 71.310 / on 71.615) but the panel stayed
dark.  **SpringBoard was nevertheless alive**: SMP SpringBoard samples at 99.762,
`SWEET AKS: SpringBoard` calls and 60 fps / 3000 framebuffer swaps through 135 s, so the
"SpringBoard did not boot" impression came from the unlit panel.  Log:
`logs/runs/touch-0147-warm/`.

**Next:** the no-replay warm run above answered this: the re-arm works but real touch
still does not.  If the first ghost burst injects phantom taps, add a HID quarantine
until the first re-arm completes.

### 0145/0146: skip the replay for a stable display; warm FTS calibration still fails (2026-11-16)

**Warm runs of the 0144 kernel** (`e94f1b6f...`, built from `892a586`):

- `touch-0144-warm` (delay 55, por=1): rails 65.36, replay 65.66-65.95, reassert 65.99,
  sense-on 66.46. Ghost 71.21, `43 05 30` 71.71. **Screen black from ~66 s**; power
  presses 97.6-102.6 only toggled the logical display.
- `touch-0144-nopor` (delay 55, por=0): rails 65.2 (VDDIO still dropped), replay 65.5,
  reassert 65.88. Ghost 66.8/70.1, `43 05 30` 70.52. **Screen black again.**
- `touch-0144-default` (delay 20, por=0): rails 30.2, ghost burst 34.8; display-on 54.52,
  replay 54.73-55.08, reinit 55.19. **Screen never lit.**

**Warm runs of the 0145 kernel** (`93b0d415...`, built from `6f76c61`; marker
`panel por=%u, vddio=%u` verified):

- `touch-0145-keepvddio` (`por=0 vddio=0`): rails 30.25 (`panel por=0, vddio=0`), sense-on
  30.97; display on 49.97, `DCS 0x51` 442 at 50.03, replay 50.18-50.54 (33 sent, 0
  errors), reassert 50.59, reinit 50.65. **Screen black exactly at the replay**, even
  though north GPIO 84 never dropped. Power presses 74.8-88.5 logical only.
- `touch-0145-noreplay` (`panel=0 por=0 vddio=0`): rails 30.25, sense-on 30.97; **no
  ghost burst at 34.8 and no `43 05 30`**; display on 50.15, brightness 442; power
  off/on 66.38/67.24 restored the screen (442 again at 67.45). FTS was alive
  (`sysinfo`, probe, sense-on all OK) but produced **zero touch events**: the AVDD-only
  cycle leaves the controller half-reset and silent.

**0145 conclusion was partly wrong.** `touch-0145-noreplay` used `vddio=0`, so north
GPIO 84 (the shared VDDIO rail) stayed low from boot and the FTS was never properly
powered. The clean "no ghost, no touch" result proved only that, not that AVDD alone
causes the ghost. With `vddio=1`, the warm ghost returns with or without the cycle (0146
runs below).

**0146 patch.** `xnu/patches/0146-cepheus-fts-panel-video-toggle.patch` (after 0145) adds
`cepheustouchvideo=1` (default 0, so existing behaviour is unchanged): before the replay
it saves `DSI_CTRL` (0xae94004) and writes `ctrl & ~7u` to stop the video engine, waits
20 ms; after the sequence's 50 ms `0x29` wait it restores `DSI_CTRL`, waits 20 ms, then
`sweet_bl_reassert()` runs as before. Logs: `panel replay video off ctrl %x -> %x` and
`panel replay video on ctrl %x -> %x`.

**Warm runs of the 0146 kernel** (`042044ff...`, built from `181838b`; strings
`panel replay video off/on` and `panel por=%u, vddio=%u` verified):

- `touch-0146-video` (`por=0 video=1`): rails 30.25, display on 77.95, `DCS 0x51` 442,
  replay 78.18-79.92 with `34 cmds, 33 sent, 33 errors`; `video off ctrl 1f5 -> 1f0`,
  `video on ctrl 1f0 -> 1f5`. Clearing `DSI_CTRL & ~7u` also stops the command DMA, so
  every replay command failed and the video engine never resumed: the panel froze on the
  Apple logo while SpringBoard booted underneath (0 fps). A second replay at 272.6-274.5
  failed the same way. **Unusable as implemented.**
- `touch-0146-noreplay-full` (`por=0 panel=0`): full VDDIO+AVDD cycle at 30.2, display on
  54.47, brightness 442 at 54.53; ghost at 34.14 (3 edge contacts), `43 05 30` at 34.44,
  recovery power cycle 34.44-35.53, then silent. Power off/on 64.01/65.17 restored the
  screen at 442 and a later wake at 144 s worked. **Full rail cycle with no replay keeps
  display and wake stable.**
- `touch-0146-nopwr` (`por=0 panel=0 pwr=0`): rails unchanged 29.68, display on 49.74,
  brightness 442; ghost at 33.39 (10 contacts), `43 05 30` 33.63, recovery 33.63-34.72,
  then silent. Power off/on 57.44/58.76 restored the screen. **The rail cycle is not the
  ghost's cause.**
- `touch-0146-late` (`delay=45 por=0 panel=0 pwr=0`): display on 49.71; FTS starts 54.69,
  sense-on 55.43; ghost 58.55 (~3.1 s later), `43 05 30` 58.6, recovery 58.8-59.88; power
  off/on 70.43/71.13 restored the screen. **Starting after display-on does not help.**

**Conclusions.** (1) The 34-command SET_ON replay is the only display killer: with
`panel=0` the display, brightness and power-key wake survive a full FTS rail cycle. (2)
`cepheustouchvideo=1` cannot be used: `DSI_CTRL & ~7u` disables command DMA too. (3) The
warm ghost/`43 05 30` is intrinsic to the FTS warm start, not the rail cycle or start
time: it appears ~3 s after sense-on in all three configurations. The recovery power
cycle runs but the chip stays silent afterwards. (4) `touch_vddio_vreg` on GPIO 84 is the
shared VDDIO rail; dropping it does not kill the panel (display on at 54.5 s after the
cycle) and is not the ghost's cause.

**`touch-0146-minimal` (2026-11-17).** Same kernel with every optional step off:
`cepheustouchpanelpor=0 cepheustouchpanel=0 cepheustouchpwr=0 cepheustouchprobe=0
cepheustouchreset2=0 cepheustouchsensecycle=0 cepheustouchdisplay=0 cepheustouchrecover=0`.
Entry `reset=0x1/0 vddio=0x1/0 irq=0x1/0 vci=0x3c3/0x3 prst=0x2c3/0x3` at 29.703 s, rails
unchanged, sysinfo 29.838 s, **one** `a0 00 01` at 29.839 s, `43 05 01` at 29.841 s, ghost
burst 33.193-33.229 s (same right/top edges), `43 05 30` at 33.454 s, **no recovery sent**,
no further events. Display on 49.744 s, DCS brightness 442 at 49.809 s; power off/on
58.842/59.363 s restored 442. Logs: `logs/runs/touch-0146-minimal/`.

**Conclusion: the defect needs nothing from our probe.** One hardware reset, the sysinfo
read and one sense-on are enough to reproduce the warm ghost and `43 05 30`. Probe replay,
extra resets, the sense cycle, display reinit, recovery and rail cycling are exonerated as
causes (they may still matter as fixes).

**Not off-first.** TWRP's probe sequence was re-read from its dmesg: after three probe
resets it senses on (1.221 s), immediately sends sense-off, waits 50 ms and senses on again
(1.272 s); the DRM blank then senses off (1.579 s), and the panel SET_ON path system-resets
and senses on a third time (1.850 s). 0140 already implemented the init-sensing toggle
exactly (`on, 2 ms, off, 50 ms, on`) and failed warm; 0142 added a reset before the final
on (`on 350 ms, off 50 ms, reset, ready, on`) and failed too. The only TWRP ordering still
untested is the **third** scan: ON->OFF(50 ms)->ON->307 ms->OFF->250 ms->reset->ready->ON.
`shim/ftstest.c` has `SHIM_FTS_TWRPSEQ` to replay that whole sequence before a 6 s quiet
drain.

**Next.** Warm shim run of `-DSHIM_FTS_TEST -DSHIM_FTS_QUIET -DSHIM_FTS_TWRPSEQ`. If the
drain has no edge burst and no `43 05 30`, port the sequence to 0147. If it still ghosts,
FTS command order is exonerated; next test `cepheustouchpwrms=2000` with the full
VDDIO+AVDD cycle and `panel=0`, then look at the rail ramp and the ABL warm path rather
than more FTS commands. Logs: `logs/runs/fts-twrpseq/`.

### 0144 FTS panel POR + brightness reassert: tested warm, superseded by 0145/0146 (2026-11-16)

**Why.** 0143's register-only replay is clean on the bus but does not fix the warm path.
In `touch-0143-warm` the replay ran at 65.510-65.873 (33 sent, 0 errors, pos 458/458, DSI
`hw 20030000 ctrl 1f5 status 5 fifo 1010 int 501 dma 10000000`) and the sense-on at
66.391 was clean, but the ghost burst still came at 70.084-70.165: x=1079 at
y=0/1346/1754/2187/2572 plus (717,1754) and (946,1754), `43 05 30` at 70.419, then the
early recovery power cycle. No touch after it. Worse, the power-key wake at 84.3 s left
the screen dark: the 83.7 s `0x51 0` was deferred as "still busy" (the 0143 replay clears
the DMA-done bit that 0136's `pending`/`last` state relies on), so `last` stayed 442 and
the wake's identical 14125-level write was skipped, while the 84.52 s replay skipped the
sequence's own `51 00 00`. The phone had to be rebooted.

**Patch.** `xnu/patches/0144-cepheus-fts-panel-power-cycle.patch` (both files; applies
after 0143):

- `fts_rails_off()` now sends TWRP's `DSI_CMD_SET_OFF` (`28 00` then `10 00`, 120 ms
  after sleep-in) and then drops panel VCI (east TLMM GPIO 21) and reset (south TLMM
  GPIO 6); VDDIO (north GPIO 84) is already dropped by the touch rail cycle.
  `fts_rails_on()` restores the DTB order: VDDIO -> AVDD -> 20 ms -> VCI -> 10 ms ->
  reset high -> 10 ms. This is the DDIC POR the shim tests could not do (link off) and
  TWRP gets from its DRM driver.
- `fts_panel_replay_on()` is now shared by the boot path, the first display-on and the
  early recovery; it sets `ft.panel_ready` so later power-key wakes do not replay SET_ON
  (the 0143 wake replay is what reset the brightness/gamma state).
- `sweet_bl_reassert()` in `SweetFramebuffer.cpp` resends the last `0x51` level after a
  replay, clearing the stale `pending` flag and bypassing the `level == last` skip.
- waits 200 ms after display-on so CoreBrightness's first `0x51` lands before the replay.
- boot args: `cepheustouchpanelpor=0` keeps VCI/reset powered (control);
  `cepheustouchpanel=0` still disables the replay itself.

**Apply check.** The first CI build (run #62, `eec9fde`) silently skipped the patch:
`git apply --check` failed on `SweetFramebuffer.cpp` because the generated hunk was
missing the blank-line context before `IOReturn` (the local apply-test used a synthesized
baseline). Fixed 2026-11-16; the patch now passes `git apply --check` against the #62
buildtree with all six hunks.

**Warm test.** Build, then from TWRP:
`tools/cepheus-run.sh touch-0144-warm -k <kernel> -s 200 -a "cepheustouchdelay=55 cepheustouchlog=1"`
Expected: display on ~49.9 s, FTS start ~64.7 s, SET_OFF + POR then `panel replay`
~65.2 s, the `sweet_bl_reassert` DCS 0x51 level 0x372d, sense-on ~66 s, no x=1079 burst
and no `43 05 30`; then press power twice: brightness 0 must be sent (no "still busy"),
no second replay, and the screen must visibly return. Logs: `logs/runs/touch-0144-*`.

**Controls / next.** If the screen stays dark, rerun with `cepheustouchpanelpor=0` to
separate the POR from the reassert. If the ghosts persist, the DDIC state is not the
whole story and the next step is moving the replay into `SweetFramebuffer.cpp`, where
brightness and display-on are owned. Known cosmetic cost: on a normal boot the logo goes
dark when FTS starts (SET_OFF + VCI off) and returns with the replay at display-on.

### 0143 panel SET_ON replay from XNU: design (superseded by 0144 in the warm test)

**Why the replay has to come from XNU.** In the warm shim-entry state the DSI0 link is off
(`DSI_CLK_STATUS` `0x2343` vs cold `0x8037c3`), which is why the shim's 34-command panel
replay never reached the DDIC (`touch-0144`/`0145`/`panelinit`). XNU's DSI FIFO path is
live: the DCS `0x51` brightness writes work. TWRP has a live DSI link and works warm after
`DSI_CMD_SET_OFF` at 1.706 s, `DSI_CMD_SET_ON` at 1.838 s and FTS sense-on at 1.880 s. So
the replay has to run from XNU, not from the shim.

**Patch.** `xnu/patches/0143-cepheus-panel-set-on-replay.patch` (only `bsd/dev/sweet_fts.c`;
applies after 0142):

- copies the live DTB's 34-command EA8076 on sequence (the same bytes as `shim/panel.c`
  `f1mp_on`, 458 bytes) and sends each command through the DSI0 command FIFO with the
  shim's packing, wait values and LP mode;
- runs it at display-on before the 0141 reset/sense-on, and at FTS start when the display
  is already up (the `cepheustouchdelay` case), which is TWRP's order: panel SET_ON, then
  FTS reset + sense-on;
- skips the sequence's `51 00 00` (it would blank the panel; XNU owns brightness), waits
  200 ms after the display-on counter so CoreBrightness's first `0x51` (~57 ms) is not
  overlapped, and 50 ms after `0x29` like TWRP;
- logs `SWEET FTS: panel replay ...` at entry and `panel replay N cmds, N sent, N errors`;
- boot args: `cepheustouchpanel=0` disables the replay, `cepheustouchpanelhs=1` sends it
  in HS instead of the DTB's LP mode. The panel can blink once while the gamma table is
  rewritten; that is expected.

**Result (2026-11-16).** The replay itself is clean (33 sent, 0 errors, pos 458/458) but
the warm ghost burst survives and the next power-key wake is dark. See the 0144 section
above for the run details and the follow-up design. Logs: `logs/runs/touch-0143-warm/`.

### Panel VCI + reset off 30 s does not clear the warm poison (`fts-quiet-paneloff30`, 2026-11-16)

**Run.** Warm from TWRP, shim built with `-DSHIM_FTS_QUIET -DSHIM_FTS_PANELOFF_MS=30000`
(`work/boot/runs/fts-quiet-paneloff30.img`). It drives panel VCI (east TLMM GPIO 21) and
panel reset (south TLMM GPIO 6) low, sleeps 30 s, and keeps both off through the scan.
Log: `logs/runs/fts-quiet-paneloff30/shim.txt`.

**Result.** 32 events / 24 contacts, still the warm signature: `43 05 01`, then
`43 01 a0 00 01`, then `43 05 31` (SS invalid self strength) before any contact, and
24 contacts with y=174 dominant (x=972, 432, 1003, 1016, 573, 951), plus two `43 05 30`
(MS invalid mutual strength) and two `43 06` errors. Events are drained after the 6 s
window, so their `t=` values are read times, not event times. Compare the panel-on quiet
run (`fts-quiet`): 23 events / 20 contacts, no `43 05 30`/`43 06`.

**Reading.** Dropping VCI and holding reset low for 30 s does not clear the warm state.
The scan is *worse*, not better: `43 05 31` appears immediately, which is expected when the
panel's ground plane is removed, so this test cannot separate DDIC state from the missing
panel. What it does show is that a crude VCI-only power-down is not TWRP's panel POR; the
shared VDDIO (GPIO 84) and the DTB power-up ordering are still untested.

### Warm poison survives 300 s in fastboot: it is latched, not charge (`fts-probe-warm-wait300`, 2026-11-15)

**Run.** Warm from TWRP (`adb reboot bootloader`), then **300 s idle in fastboot**
(15:05:17-15:10:17), then the same pre-XNU probe image (sha256 `5a6513aa0cbf9550...`).
Logs: `logs/runs/fts-probe-warm-wait300/shim.txt`.

**Result.** Entry block, rails (`vddio=1`, `ldoc1 err=0`), sysinfo and `sense on err=0` all
match the earlier warm probe. 17 events: the two startup events (`43 05 01` t=0,
`43 01 a0 00 01` t=6 ms) and **15 contacts from t=3.598 to 3.688 s**: right edge x=1079
at y=1343, 1496, 1754, 2207; top row y=175/176 at x=106, 704, 1024; interior 1038,1496.
Same signature as the 31-contact burst (`fts-probe-pre-xnu`), smaller. No `43 05 30` in
the 6 s window. A five-minute dwell does not clear it: the poison is a latched state, not
a decaying charge or temperature transient.

**ABL logs (corrects the earlier "identical" claim).** `logs/runs/abl-after-probe/` holds
the logfs dump. The two probe boots are identified by the probe image cmdline
(`... cepheusreboot=600`) and by the EBS -> shim-entry match (+240 ms in both):

- **Cold = `UEFILOG1`**: PON 128, KeyPress 8, UEFI start 1283 ms, UEFI Total 2103 ms,
  EBS 9202 ms, shim entry 9.44 s.
- **Warm = `UEFILOG3`**: PON 1, KeyPress 0, UEFI start 2158 ms, UEFI Total 769 ms,
  EBS 6460 ms, shim entry 6.70 s.

Panel/power init text is identical (panel id 00070000, 1080x2340, same regulator steps).
The differences are USB/charger order and boot timing: warm does CDP charger detection in
SBL1 (~0.9 s; cold sees `vbus_low` and detects USB later in UEFI), cold spends ~2.2 s
longer between `display picture 1` and `display picture 2` (3116 vs 903 ms), and boot
reason/keypress/haptics differ. Net warm reaches the image 2.74 s earlier. USB/charger is
already ruled out (`touch-0150-warmnousb`) and the panel/power state is identical, so this
is a timing/boot-reason difference, not a panel or rail difference.

**Next.** Warm boot of the 0141+0142 kernel with `cepheustouchdelay=0 cepheustouchpoll=0`
(IRQ-only reads, no 10 ms FIFO polling): if the burst disappears and real touches work,
host FIFO polling during calibration is the trigger and the driver default should change.

### Cold probe is clean: the warm poison is pre-XNU reset state (`fts-probe-pre-xnu-cold`, 2026-11-15)

**Run.** Same image as the warm probe (sha256 `5a6513aa0cbf9550...`), booted at 15:02:15
from a true cold fastboot (phone powered off in TWRP, Vol- + Power). Logs:
`logs/runs/fts-probe-pre-xnu-cold/shim.txt`.

**Entry state is byte-identical.** The shim entry block (lines 9-52) diffs empty against
the warm probe: same touch pins, RPMh RSC/TCS 0-7, PM8150L LDO1 (`46=0`), panel pins,
`pon:` registers and reboot reason. `saved (ufs up)` is 15.961 s cold vs 13.222 s warm,
but entry-to-UFS is 6.52 s in both; the 2.74 s difference is inside ABL (cold EBS 9.202 s,
warm 6.460 s; see the wait300 section), not in the shim or UFS.

**Clean scan.** Same rails (`vddio=1`, `ldoc1 err=0`), ready (`err=0`, idle SDA/SCL high),
sysinfo (`a5 01 ...`), `sense on err=0`. The 6 s window logged **2 events**: `43 05 01`
at t=0 and `43 01 a0 00 01` at t=6 ms. No ghost contacts and no `43 05 30`. The warm twin
logged 33 events: the same two plus **31 contacts from t=3.786 to 3.978 s**.

**Consequence.** The shim setup (bit-bang, no `.ftb` load, pre-UFS, early boot) is not the
confound: the same binary calibrates correctly cold and mis-calibrates warm. The warm
poison is created before ABL hands off and survives a warm reset, but a full power-off
clears it. The ABL cold/warm logs differ only in USB order and boot timing (wait300
section), so the leading candidate is always-on state the dumps do not cover (GCC/AOP/
RSC/PMIC); the 300 s dwell rules out a decaying charge/thermal transient.

### Pre-XNU shim FTS probe reproduces the burst (`fts-probe-pre-xnu`, 2026-11-15)

**Run.** Payload-less shim built with `-DSHIM_FTS_TEST`
(`shim/build.sh "" work/boot/runs/fts-probe.img`, image sha256 `5a6513aa0cbf9550...`),
warm from TWRP. `fts_test()` runs right after `wdt_off()`, before `ufs_init()` and
before any XNU code (a few seconds after handoff; `saved (ufs up)` at 13.2 s). Logs:
`logs/runs/fts-probe-pre-xnu/shim.txt`.

**Setup.** Entry state matches every warm run (touch pins GPIO input/pull-up, panel pins
unchanged, PM8150L LDO1 `46=0`, RPMh TCS 0-7 empty). VDDIO high, ldoc1 1800 mV (`err=0`,
ACTIVE TCS0 3 commands, done; the off vote later shows TCS0 `first 4=0`). Reset low 10 ms /
high 50 ms: ready event `err=0`, idle SDA/SCL high; sysinfo `err=0` (`a5 01 ...`);
sense-on `err=0`.

**Result.** `43 05 01` at t=0 and `43 01 a0 00 01` at t=6 ms, then **31 contacts from
t=3.786 to 3.978 s** (33 events with the two status events), the same coordinates as XNU
warm: x=1079 right edge (y=175, 1465, 1759, 2175), y=174-176 top row (x=0, 165, 169,
372), and the same interior points (728,1512 / 169,1508 / 372,1472). No real touch. No
`43 05 30` in the 6 s window (the probe stops there); both rails were then restored off
with reset asserted before returning to fastboot.

**Consequence.** The identical warm mis-calibration happens with no XNU code, 3.8 s
after a clean reset and scan started a few seconds after ABL handoff. The poison is in
pre-XNU warm-reset state (ABL warm path, an always-on domain, or something the shim
setup shares with warm XNU boots). The cold control (see the section above) is clean, so
the shim setup is not the confound; the poison predates XNU.

### Warm early scan fails: the poison is present before ~11 s (`touch-warm-early`, 2026-11-15)

**Run.** Same 0141+0142 kernel (`logs/runs/touch-0150-warmnousb/kernel`), warm from TWRP,
cmdline `cepheustouchdelay=0 cepheustouchlog=1 cepheusreboot=150`. Logs:
`logs/runs/touch-warm-early/`. The user confirmed SpringBoard booted, display on, no touch.

**Timeline.** FTS thread 9.696 s; first rails-off probe 9.862 s unpowered; rails off
200 ms unpowered 10.226 s; rails cycled 10.253 s; ready 10.335 s (`sda=55 scl=56
idle=1/1`); `sense on err=0 ... cycle=1 display=1` 10.970 s; `43 05 01` 10.973 s; ghost
burst 14.373-14.520 s (+3.4 s) with the same ten contacts (x=1079 right edge at y=174,
450, 1488, 2180; y=174-176 top row at x=0, 233, 306, 430, 569; interior 1050,1757);
`43 05 30` 14.690 s; power cycle 14.690-15.778 s; display on 50.289 s; `display reinit
err=0` 50.353 s; no real touch.

**Consequence.** Starting the first scan at ~11 s, ~20 s before XNU's display-on and
before backboardd, still produces the identical burst. The poison is present at the start
of XNU bring-up; it is not created by later XNU subsystems (USB, display, GPU, UI).

### Cold with the panel already on works: the warm poison is host-side, not panel/chip (`touch-cold-delay55`, 2026-11-15)

**Run.** Same 0141+0142 kernel (`logs/runs/touch-0150-warmnousb/kernel`), cmdline
`cepheustouchdelay=55 cepheustouchlog=1 cepheusreboot=150`, booted at 14:33:28 from a true
cold fastboot (power off in TWRP, Vol- + Power). Logs: `logs/runs/touch-cold-delay55/`.
The user confirmed display on and touch working.

**The panel was live 15.7 s before the chip powered up.** `SWEET FB: display on` 65.966 s;
FTS thread start 25.398 s + 55 s. `controller before rails-off: unpowered` 80.565 s,
`rails off 200 ms: controller unpowered` 80.928 s, rails cycled 80.954 s, ready 81.038 s,
sysinfo 81.061 s (fw 0060 cfg 0037 cx ffff afe 03/03/03, identical to warm), reset2
81.206 s, `sense on ... cycle=1 display=1 ms=350 cr=1` 81.673 s, `43 05 01` 81.681 s,
`43 05 21` (SS invalid self strength soft force cal) 82.567 s.

**Touch works.** Real contacts from 82.967 s through the end of the log (user swipes at
spread-out coordinates, no edge column). No ghost burst and no `43 05 30`. Later soft
force-cals at 125.021 s (`43 05 21`) and 137.533 s (`43 05 31`) did not stop touch.

**Warm comparison.** `touch-0142-delay` is the same panel environment (display on
49.706 s, sense-on 65.012 s, 15.3 s later) and failed with the usual ghosts and
`43 05 30`. `touch-warm-paneloff` held the panel reset low through the failed 30-33 s
scan and still produced the identical right/top-edge burst. The panel/DDIC is therefore
not the warm differentiator, and an active panel is not a poison by itself.

**Entry state is identical cold vs warm.** `touch-cold-delay55/shim.txt` and
`touch-warm-prepower/shim.txt` have the same touch pin state (all five pins `cfg 1
(pull D mux 0 2mA in) io 0`), the same empty TCS 0-7, the same PM8150L LDO1/LDO2
registers (LDO1 enable `46=0`), and the same panel pins. The chip is unpowered in both.

**Consequence.** The warm defect needs no OS in between (`touch-ablwarm-0138`: cold
fastboot -> `fastboot reboot-bootloader` -> XNU, failed), is not chip state, supply
ramp/POR, rails, panel, temperature, VBUS or display timing, and is present with every
visible entry state identical. It is host-side state created after ABL and surviving a
warm reset, or an ABL cold-vs-warm boot-path difference.

**Next control: scan early on a warm boot.** Done as `touch-warm-early` (see the section
above): first sense-on at 10.97 s still fails with the same burst at +3.4 s. A shim-side
FTS bring-up (`fts-probe-pre-xnu`) also fails at +3.8 s with no XNU code, so the poison
predates XNU. The same probe image is clean cold (`fts-probe-pre-xnu-cold`, top section):
the poison is pre-XNU reset state cleared by a full power-off.

### Pre-powered rails do not fix warm touch; rail ramp/POR timing is ruled out (`touch-warm-prepower`, 2026-11-15)

**Run.** Same 0141+0142 kernel (`5cc977a1...`) as 0149/0150, shim rebuilt with
`-DSHIM_TOUCH_PREPOWER`, cmdline `cepheustouchpwr=0 cepheustouchlog=1 cepheusreboot=150`,
warm from TWRP (`adb reboot bootloader` -> `fastboot boot`). Logs:
`logs/runs/touch-warm-prepower/`. The user confirmed no touch; SpringBoard booted normally.

**What the shim did.** Entry `reset 1/0 vddio 1/0`. It then held reset low, drove VDDIO
(GPIO 84) high, waited 50 ms, enabled ldoc1 at 1800 mV (ACTIVE RPMh vote, err 0), waited
200 ms, and released reset at 8.561 s (`reset 2c3/3 vddio 200/3`). The chip therefore ran
with both rails stable for ~22 s before the driver touched it.

**The RPMh vote is real at the PMIC.** The payload-less control
`work/boot/runs/prepower-probe.img` (`logs/runs/prepower-probe/shim.txt`) read PM8150L
LDO1 at both SPMI SIDs. SID 4 has no regulator block (all reads error/zero); SID 5 is the
real LDO and changed `46=0 -> 80`, `08=3 -> 84`, `42=0 -> 8` after the enable. This is the
missing positive control for the ldoc1 vote; the earlier `touch-pmic-cold/warm` dumps at
SID 5 were reading the right rail.

**Still fails, with the same burst.** FTS TLMM 30.073 s, `rails unchanged, off 200 ms,
avdd ldoc1 err=0` 30.100 s, sysinfo/lockdown/CRC unchanged, reset2 30.354 s, `sense on ...
cycle=1 display=1 ms=350 cr=1` 30.820 s, `43 05 01` + `43 01 a0 00 01` 30.823 s. At
**32.607-32.665 s (+1.79 s)** six contacts entered with the same right/top-edge pattern as
all other warm runs: x=1079 at y=175/1754/1343/1466 and y=176 at x=170/4. There was **no
`43 05 30`** this time (the `pwr=0` path also suppressed it in `touch-0139-pwr0`); the chip
went silent. Display on 50.654 s, `display reinit err=0` 50.720 s, clean `43 05 01`
50.729 s, alive ticks through 93.3 s, zero real finger events. The log ends at 103.5 s
because the user rebooted to TWRP.

**Consequence.** A 22 s stable supply before the driver's reset does not change the
failure; only the ghost-burst timing moved earlier (+1.8 s vs +3.2 s) and the explicit
`43 05 30` disappeared. The chip's power-up ramp, POR timing and rail settling are ruled
out. The defect is created during scanning, after a correctly powered and reset chip, and
needs a warm-specific environment difference (or a host-side difference in how the first
scan is serviced).

**Next control: cold boot with the display on before sense-on.** Done as
`touch-cold-delay55` (see the section at the top): it works, with the panel live 15.7 s
before the chip powers up. Panel/chip state is ruled out; the warm poison is host-side.

### 0150 warm with USB unplugged: VBUS makes the +0.5 s burst, not the +3.5 s failure (2026-11-15)

**Run.** `touch-0150-warmnousb`, same 0141+0142 kernel (`5cc977a1...`), warm from TWRP,
default shim, `cepheustouchlog=1`, 150 s. `adb reboot bootloader` -> `fastboot boot`; the
USB cable was unplugged when the Mac spoke, 6 s after the image was sent (before XNU start
at 9.459 s), and stayed off through the run. Logs: `logs/runs/touch-0150-warmnousb/`
(`xnu.txt`, `shim.txt`).

**Still warm, still fails.** Shim jump 9.459 s (warm UFS 7.5 s); FTS rails 30.163-30.190 s,
sysinfo 30.298 s (same fw/cfg/afe/res), reset2 30.443 s, `sense on ... cycle=1 display=1
ms=350 cr=1` 30.910 s, `43 05 01` + `43 01 a0 00 01` 30.913 s. XNU's battery line still
prints `external=1` with `100% 4200mV`, but SWEET BATTERY is a hardcoded static fallback
(the battery was at 92% when checked in TWRP), so it is not evidence of VBUS; the cable was
physically off.

**The +0.5 s ghost burst is gone.** In 0148 (USB on) five contacts appeared at +0.47 s;
here there is **no event at all between sense-on and +3.22 s**. The early burst was
USB/charger-coupled noise, and it also explains the "touch" seen at +0.45 s in 0147.

**The main failure is unchanged.** At 34.133-34.206 s (+3.22 s after sense-on) six contacts
entered: x=1079 at y=176/1481/1343 and y=176 at x=697/440/149, the same right/top edge
pattern. `43 05 30` at 34.481 s (+3.57 s), early recovery 34.481-35.583 s, clean status
35.583 s. Display on 49.929 s, reinit 49.991 s; second display on 92.138 s, reinit 92.201 s;
alive ticks through 81.9 s (`irq=1 errors=0`); no finger events after the 34.2 s burst.

**Consequences.** VBUS/charger is dead as the cause of the main failure: without a cable the
chip still mis-calibrates at +3.2 s and goes silent. The early burst is a separate charger
transient, not the defect. The phone is not hot either (battery 25.5 C, SoC 30-34 C in TWRP
after the run), so the remaining cold/warm delta is not power, not temperature, and not the
FTS chip's retained state (unpowered at entry, POR'd in both). The next clean control is a
**cold boot with the display on before sense-on** (`cepheustouchdelay=55`): if it fails like
the old touch-on4/on5, the panel's active state is a sufficient poison and the warm failure
may be the same mechanism; if it works, the warm reset itself is the cause.

### 0149 cold control: 0142 works cold, no ghosts, 0141 display reinit harmless (2026-11-15)

**Run.** `touch-0149-cold`, same 0141+0142 kernel (SHA-256 `5cc977a1...`), **cold**
(power off, power+vol to fastboot) at 12:16:50, default shim, `cepheustouchlog=1`, 150 s.
The user touched only after SpringBoard was up. Logs: `logs/runs/touch-0149-cold/`
(`cmdline`, `kernel`, `xnu.txt`, `shim.txt`).

**Cold timing.** XNU starts at 40.237 s (cold ABL takes ~40 s; warm ABL ~9.5 s). FTS
`starting in 20 s` 40.395 s, TLMM 60.397 s, rails-off positive probe 60.562 s
(`controller before rails-off: unpowered`), rails off 200 ms 60.927 s, rails on 60.954 s,
ready 61.038 s, sysinfo 61.062 s (fw 0060, cfg 0037, cx ffff, afe 03/03/03, 2339x1079
tx=16 rx=34), lockdown 61.079 s, CRC 61.080-61.144 s, reset2 61.207 s, `sense on ...
cycle=1 display=1 ms=350 cr=1` 61.674 s, then only `43 05 01` and `43 01 a0 00 01`
(61.677 s).

**No ghosts.** From sense-on 61.674 s to display-on 80.365 s (18.7 s, exactly the window
where a warm chip fires its first five-contact burst at +0.47 s) there are **zero** events.
Display on 80.365 s, `display on 1; reset and sense on` 80.367 s, `display reinit err=0`
80.430 s, clean status 80.438 s; still nothing after the reinit. Alive ticks at
74.165/86.653/99.120 s with `irq=1 errors=0`. No `43 05 30` anywhere in the run.

**Touch works.** First finger: `enter 13 01 64 02 8b 00 07 00`, `touch 0 down at
612,2224` 105.858 s (25.4 s after display-on, 44.2 s after sense-on), then normal
enter/motion/leave through `touch 0 up at 464,1642` 135.338 s; 24 down/up pairs (48 events)
in that window. One `43 05 31` at 192.677 s, immediately after the user's volume-up/power
key events (192.515/192.557 s) and far outside the 5 s early-failure window, so it is not
a failure; touch had already worked for 30 s.

**What it settles.** (a) 0142 and 0141's display-on reset/reinit do not break cold touch;
(b) a cold chip stays quiet through the whole warm failure window; (c) the shim's
pre-XNU dump is identical warm vs cold except SDE scanout counters: PON/PS_HOLD,
`reboot reason: pon spare 0 -> 4 (imem 77665500)`, panel VCI/VDDIO (both off), AMOLED
AB/IBB, pm8150l ldo1/ldo2 and UFS all match. The differentiator is not a register the
shim sees; it is either the warm environment during the scan (USB/charger, temperature)
or state the shim does not dump.

**Next experiment: warm boot with USB unplugged right after `fastboot boot`.** Sense-on
is at ~30.9 s warm (XNU ~9.5 s + 21.4 s), so unplugging the cable 2-3 s after the image is
sent removes VBUS/charger negotiation well before the first scan. Logs live on userdata;
replug and pull from TWRP afterwards. A 5 s rails-off warm run (`touch-warm3`) already
failed, so discharge time and FTS retained state are ruled out. Cold with USB connected
works (0149), so a warm-unplugged pass would isolate VBUS; a warm-unplugged fail would
rule the charger out. **Done as `touch-0150-warmnousb`: the main failure is unchanged, so
VBUS/charger is ruled out; only the +0.5 s burst disappeared. See 0150 above.**

### 0148 quiet run: the chip mis-calibrates by itself on a warm boot (2026-11-15)

**Run.** `touch-0148-quiet`, same 0141+0142 kernel (`5cc977a1...`), warm from TWRP,
default shim, `cepheustouchlog=1`, 150 s. The user was told **not to touch at all** until
SpringBoard had been visible for ~20 s. Logs: `logs/runs/touch-0148-quiet/` (`xnu.txt`,
`shim.txt`).

**Init identical to 0147.** FTS thread 9.654 s, TLMM 29.656 s, rails off 200 ms 30.185 s,
rails on 30.212 s, ready 30.297 s, sysinfo/lockdown/CRC 30.320-30.402 s, reset2 30.466 s,
`sense on ... ms=350 cr=1` 30.932 s.

**The chip produced ghosts on its own.** At **31.405-31.443 s**, only 0.47 s after the
second sense-on and ~18 s before XNU's display on, five contacts entered and left within
38 ms: (135,988), (300,1763), (589,352), (591,1636), (589,2073). No finger was on the
panel. A second five-contact burst followed at 34.599-34.646 s, four of them on the
x=1079 edge plus (443,175); `43 05 30` came at 34.965 s (+4.03 s after sense-on), then
the early recovery power cycle (34.965-36.057 s).

**No touch ever worked.** Display on 49.825 s, `display reinit err=0` 49.895 s; second
display on 88.358 s, reinit 88.427 s. The user swiped after the display was up; the log
has **zero** finger events after 36 s.

**Consequences.** The early-swipe confound is dead: a warm boot mis-calibrates with an
untouched panel. The single "touch" seen at +0.5 s in 0147 and 0143 was this same early
ghost burst, not a real finger; 0150 later showed that burst is USB/charger noise and that
it is not the defect. The defect is the chip-side calibration/baseline that trips
`43 05 30` ~4 s later.

**Next: cold control with this kernel** (same protocol: no touch until display-on + 20 s).
Open questions it answers: (a) does cold still work with 0142, (b) does 0141's display-on
reinit at ~50 s poison an otherwise healthy cold boot, and (c) what does the panel do
during a cold `fastboot boot` (the shim's SDE probe shows a live scanning pipe with
autorefresh on both cold and warm, so the panel is *not* simply off on cold). **Done as
`touch-0149-cold`: cold touch works, no ghosts, the reinit is harmless; see above. Next:
the warm USB-unplugged test.**

### 0147 sense-window run: the cycle ran, an early ghost, then the same failure (2026-11-15)

**Run.** `touch-0147-sensewindow`, 0141+0142 kernel (SHA-256 `5cc977a1...`, contains
`cepheustouchsensems` and the `ms=%u cr=%u` format), warm from TWRP, default shim (no
`SHIM_PANEL_*`), `cepheustouchlog=1`, 150 s. Logs: `logs/runs/touch-0147-sensewindow/`
(`xnu.txt`, `shim.txt`).

**The cycle ran.** FTS thread at 9.656 s (`starting in 20 s`), probe at 29.658 s, rails
off 200 ms at 30.188 s, rails cycled 30.215 s, ready 30.299 s, sysinfo 30.323 s (fw 0060,
cfg 0037, cx ffff, afe 03/03/03, 2339x1079 tx=16 rx=34), lockdown 30.340 s, CRC 30.341 s,
crc reset 30.405 s, reset2 30.468 s, and `sense on err=0 ... cycle=1 display=1 ms=350 cr=1`
at 30.935 s. The first (cut) sense-on was at ~30.47 s, so the 350 ms window, the 50 ms
sense-off and the reset all executed. The usual `43 05 01` (mutual negative detect) and
`43 01 a0 00 01` arrived at 30.938 s.

**An early ghost, not a finger.** `SWEET HID: touch 0 down at 199,172` at 31.389 s and up
at 31.404 s (17 ms after the second sense-on). The controller is not dead at sense-on (the
status is clean), but 0148 later produced this exact burst with no finger on the panel, so
this contact is display/touch noise, not a valid touch. The user was swiping from ~30 s as
instructed.

**Then the same failure, slightly later.** Ghost burst 35.146-35.235 s: six contacts,
x=1079 (y=176, 1754), x=1068 (y=1482), x=983 (y=2190), x=981 (y=1758 edge), x=429
(y=176), x=830 (y=1480). `43 05 30` (MS invalid Mutual Strength soft Force cal) at
35.523 s, i.e. +4.21 s after the second sense-on and +4.68 s after the first one. Early
recovery: `early status failure; power cycle 1` 35.523 s, `power cycle 1 err=0` 36.615 s,
clean `43 05 01` + `43 01 a0 00 01` 36.623 s, and **no finger events after that** through
the end of the run. Display on 49.537 s, `display on 1; reset and sense on` 49.539 s,
`display reinit err=0` 49.602 s, `43 05 01` 49.611 s; second display on 71.025 s, reinit
71.092 s, same status; alive ticks through 119.5 s with `errors=0`.

**Reading.** The reset-before-the-latch idea is wrong: the chip still goes MS-invalid
~4 s after scan start. The clean status right after the second calibration shows the
controller and the I2C path are healthy at sense-on, so the failure is a later
calibration/baseline event, not a dead bus or a rejected sense-on. The cycle also moved
the failure later (from ~3.5 s to ~4.2-4.7 s after the first sense-on), so the 350 ms
first scan did change the chip's timing.

**Open confound (answered by 0148).** In every failing warm run the user was swiping a
black screen from ~30 s, i.e. during/just after the chip's calibration; the cold runs that
work were touched only after the display came on (~60-80 s). `touch-on5` (cold, delay 55,
untouched at sense-on) failed on the first touch at +3.7 s, so early touch is not proven to
be the trigger, but the warm runs never had a clean no-touch calibration. `touch-0148-quiet`
(warm, same kernel, no touch before ~75 s) was the control: it produced the ghost burst at
~35 s with no touch at all, so the warm state itself is the trigger.

### 0142 sense-window patch: cut the first scan early, reset, sense-on (2026-11-15)

**Patch.** `xnu/patches/0142-cepheus-fts-sense-window.patch`, on top of 0141 (only
`bsd/dev/sweet_fts.c`; applies cleanly with `git apply`). `fts_sense_cycle()` now does
sense-on, waits `cepheustouchsensems` ms (default 350), sense-off (`A0 00 00`), waits
50 ms, then `fts_release_all()` + `fts_reset()` + `fts_bb_recover()` + `fts_wait_ready(500)`
before the final sense-on. The sense-on line ends with `ms=350 cr=1`;
`cepheustouchsensecycle=0` still gives the old single sense-on, and
`cepheustouchcyclereset=0` keeps the 350 ms pulse but skips the reset (control).

**Rationale.** TWRP cuts its first scan at 1.6048 s, ~373 ms after sense-on at 1.2315 s,
then power-cycles the panel, system-resets FTS at 1.8582 s and senses on at 1.8805 s; its
second calibration stays healthy. A warm XNU scan left running latches the bad mutual
baseline after ~3.5 s, and a reset *after* that does not clear it (0140/0141). The untested
variable is a reset *before* the latch, on a chip whose first scan was stopped the way
TWRP stops it.

**Test (ran as `touch-0147-sensewindow`; failed, see above).** Build 0141+0142, boot warm
from TWRP with the default shim (no `SHIM_PANEL_*` flags), `cepheustouchlog=1`, and swipe
from ~30 s to the end of the run. Expected: `sense on ... ms=350 cr=1`, no edge ghost
burst, no `43 05 30`, real `SWEET HID: touch` events. Actual: the cycle ran, one early
ghost at +0.45 s, then the ghost burst and `43 05 30` at +4.2 s.

### 0146 shim PHY cycle restores TE, not touch; panel state is ruled out (2026-11-14)

**Probe.** Image built with `SHIM_CFLAGS="-DSHIM_PANEL_INIT -DSHIM_PANEL_CYCLE
-DSHIM_PHY_CYCLE"` and the 0141 kernel (`35b48585...`), booted warm from TWRP with
`cepheustouchlog=1`, 300 s. Shim log: `phy entry ctrl0 7f pll 1 rbuf 1 vreg 5b/19 ctrl3 4
cfg 21/84 clk 31/31 st 7`, `phy cycle done ctrl 1f5 clk 23f status 0`,
`init 34 cmds, 0 errors, pos 458/458`, `backlight 0x7ff -> 0`, **`te after init 6 edges`**,
`dma restored 14000000`. The full DSI0 PHY/controller re-init does revive the DDIC's TE
after the panel rail POR.

**Touch unchanged.** XNU: sense-on 31.145 s, ghosts 34.856-34.921 s, `43 05 30` 35.166 s,
recovery 35.8 s, display on 50.394 s, `display reinit err=0` 50.457 s. The user touched
repeatedly; no HID touch events through 97 s. `SWEET FB: 5s: 0 swaps` throughout (the
screen stayed black: the re-init breaks XNU scanout, while the DDIC itself is scanning).

**Consequence.** With the DDIC reinitialized and TE streaming *before* FTS calibrates, the
warm FTS failure is identical. The panel/DDIC state theory is dead; the 0142-delay control
(display on with content before sense-on) already pointed the same way. The remaining delta
is FTS chip calibration timing/state, not the panel.

**TWRP blank path decoded.** At 1.6048 s TWRP's `fts_mode_handler` takes the FOD branch
(`fod_status` set): it sends `A2 03 20 00 00 01` (gesture + longpress), `A0 01` (low-power
scan, 2 bytes) and `C0 02 00 00` (single-tap delay). The non-FOD branch sends only
`A0 00 00`. XNU has no FOD/gesture client, so `A0 00 00` is the correct analog; the gesture
command does not belong in the kernel cycle.

### 0145 rail-only cycle + TE probe: the RPMh vote really cuts panel VDDIO (2026-11-14)

**Probe.** Image `work/boot/runs/touch-0145-teprobe/touch-0145-teprobe.img` (SHA-256
`0a5f9651...`) is the 0144 code with the DCS 0x28/0x10 sleep/display-off removed: it only
cycles VCIE + LDO14, so the DSI link stays alive, and samples the panel's TE output (north
TLMM GPIO 8 pad level) for 50 ms at three points. Log:
`logs/runs/touch-0145-teprobe/shim.txt`.

**Result: TE 6 -> 0 -> 0.** `panel: cycle vcie cfg 3c3 io 3 te 50ms 6 edges` before the
cycle, `panel: vcie off, ldoa14 off -> 0`, `panel: te with rails off 0 edges`, then
`panel: ldoa14 on -> 0`, `panel: rails cycled, vcie io 3 te 50ms 0 edges`. Both RPMh votes
report `done=1 ... ACTIVE vote complete`, so the vote reaches the RSC. Six edges per 50 ms
(~60 Hz, two edges per frame) collapse to zero while LDO14 is off: **the shim's RPMh
`ldoa14` vote genuinely removes panel VDDIO.** But the panel never resumes scanning when
VDDIO returns. The DSI controller state at replay is unchanged (`hw 20030000 ctrl 1f5
status 0 fifo 11111010`), yet the DDIC is left in a state only a DSI controller/PHY
re-init recovers — the same dead end as 0144, now without the DCS sleep-in as an excuse.

**Touch is unchanged.** Sense-on 31.082 s, ghost burst 34.607-34.680 s (four edge contacts
at x=1072-1079), `43 05 30` 34.880 s, recovery 35.568 s, display on 50.353 s (dark), no
real touch. A real POR of VDDIO alone neither fixes nor changes the warm FTS failure.
Logs: `logs/runs/touch-0145-teprobe/`.

### DSI0 PLL/PHY configuration is identical cold and warm (`dsi-probe`, 2026-11-14)

**Probe.** Payload-less image `work/boot/runs/dsi-probe/dsi-probe.img` (SHA-256
`953282ac...`), built with `SHIM_CFLAGS=-DSHIM_DSI_PROBE shim/build.sh "" OUT`. At shim
entry it samples TE (north TLMM GPIO 8) for 20 ms and dumps the whole DSI0 controller
(`0xae94000`, `0x400`), PHY (`0xae94400`, `0x760`) and PLL (`0xae94900`, `0x260`) blocks
with offsets. Warm run from TWRP: `logs/runs/dsi-probe-warm/shim.txt`; cold run (phone
powered off, Vol- + Power to fastboot, then `fastboot boot`):
`logs/runs/dsi-probe-cold/shim.txt`.

**Result: every PLL and PHY configuration register matches, word for word.** The only
differences are volatile link status:

- `DSI_LANE_STATUS` (`0xa8`): warm `0x1f0f`, cold `0x1f00`. Bits 8-12 (all five lanes not
  in ULPS) are set in both. The low nibble is the per-lane stop-state status.
- `DSI_CLK_STATUS` (`0x120`): warm `0x2343`, cold `0x8037c3`. Bit 16 is the sticky
  PLL-unlocked flag (set on cold, from the ABL PLL startup; cold works), bit 31 is the
  byte-clock/link state. Warm is the "link off" signature TWRP leaves when it powers the
  panel down for reboot; it is not a configuration difference.
- PHY lane blocks at `0x144`/`0x1c4` differ only in bit 0 (`0x4e` warm vs `0x4f` cold),
  the matching link-active bit. The PLL range `0x1bc-0x1c4` changes between two reads of
  the same address inside one run (it is a live counter/status).

TE measured 2 edges/20 ms warm and 4 edges/20 ms cold; a 20 ms window is 1.2 frames, so
this is pulse phase, not a refresh-rate difference (the 0145 50 ms probe gives ~60 Hz).

**Consequence.** The "warm PLL/PHY/SSC register state" theory is dead: the SoC-side DSI
configuration is already the cold one on a warm boot. Therefore the panel difference that
TWRP repairs cannot be read from the AP's DSI registers; it is either DDIC-internal state
or the link on/off state, which XNU (or ABL) already recovers for scanout in the working
0142 run. Note the PHY node's 0x760 window overlaps the PLL node (`0xae94400 + 0x500 =
0xae94900`), which is why the last 19 lines of the PHY dump repeat the PLL dump.

### 0144 full shim panel POR: RPMh works, panel does not come back (2026-11-14)

**Implementation.** `shim/rpmh.c` (new) ports the XNU ACTIVE-set transaction from
`bsd/dev/sweet_rpmh.c` (0062/0102) to the shim's identity-mapped Device memory, and
`shim/panel.c` (`SHIM_PANEL_CYCLE`) now does TWRP's `dsi_panel_power_off/on` analogue
sequence: reset low, VCIE (east TLMM GPIO 21) off, PM8150 LDO14 (`ldoa14`, panel VDDIO)
off via RPMh, 20 ms, LDO14 on (1800 mV / mode 7 / enable), VCIE on, then the existing
34-command replay. A failed probe skips the cycle so the panel is left as ABL had it.

**0144 warm run (`touch-0144-panelpor`).** Image SHA-256 `1ec633a1...`, booted warm from
TWRP with the 0141 kernel and the usual `cepheustouchlog=1`. Shim log:
`rpmh: ldoa14 addr=0x42100 slave=4`, `probe ldoa14 ok, TCS0 free`, the 1-command disable
and 3-command enable both `done=1 ... ACTIVE vote complete`; panel `vcie off, ldoa14 off
-> 0`, `ldoa14 on -> 0`, replay `34 cmds, 0 errors`, backlight sent. **Screen stayed dark
for the whole run.** XNU: sense-on 31.109 s, ghost burst 34.742-34.806 s, `43 05 30`
35.057 s, recovery 35.737 s; display on 50.248 s but no visible output. The DCS 0x51
`int ... (pending)` at display-on is not a clue: the working 0142 run logs the same.
Logs: `logs/runs/touch-0144-panelpor/`.

**Why it is dark.** TWRP recovers from a panel power cycle because `dsi_display_enable`
re-initializes the DSI controller and PHY. The shim only replays DCS commands through
ABL's DSI state; after the DDIC loses power (and especially after DCS 0x10 sleep-in),
the replay reports DMA done at the controller but the panel never accepts it. So this
run cannot yet test the panel-state theory: the touch result is the same as before
because the panel state after the cycle is not TWRP's state.

### 0141 display-on reinit failed; TWRP's real panel power cycle is the remaining delta (2026-11-14)

**0141 warm run (`touch-0141`).** Kernel with 0141 (`work/boot/kernel-brightness/kernel.development.sweet`,
SHA-256 `35b48585...`), booted warm from TWRP, `cepheustouchlog=1`. Sense-on at 30.503 s
(`cycle=1 display=1`), then the usual ghosts at 34.137-34.173 s, `43 05 30` at 34.430 s,
clean recovery at 35.112 s, display on at 49.743 s, `display reinit err=0` at 49.813 s and
`43 05 01` + `43 01 a0 00 01` at 49.821 s. A second display off/on at 110.158/110.261 s
reinit'd again at 110.265-110.329 s with `err=0`, still **no real touch** through 117 s.
Logs: `logs/runs/touch-0141/`.

**TWRP comparison, part 2.** `fts_fw_update` (1.209-1.282 s) does not burn: CRCs clean,
one system reset, no CX/panel initialization, then `fts_init_sensing` sends the same
`a0/00/01` sense-on and IRQ enable as us. `fts_read_touchmode_data` only reads
(`0xc1/05`, `0xc1/08`); the `0xc0`/`0xa2` writes are sysfs-only (edge rejection, FOD,
gesture) and never run during TWRP's boot. **There is no missing chip command left.**

**New reading of the failure.** TWRP's first scan starts at 1.231 s but it senses OFF at
1.586 s — only 0.35 s later, before the +3.5 s point where a warm scan reports the ghost
burst and `43 05 30`. It then does a real panel power cycle (`FB_BLANK POWER DOWN` 1.586,
`DSI_CMD_SET_OFF` 1.706, `DSI_CMD_SET_ON` 1.838) and resets FTS + senses on at 1.860.
Our 0141 reinit is only an FTS reset: `SweetFramebuffer`'s display off/on never powers the
panel off, so every scan still runs in the same stale warm panel environment and dies at
+3.5 s. The `43 05 30` (MS invalid mutual strength) is an analogue/panel-state failure,
which is why rail-cycling the touch controller and resetting FTS cannot recover it.

**Next test 1 (no rebuild, cheapest).** Boot 0141 with
`cepheustouchdelay=55 cepheustouchpwr=0 cepheustouchrecover=0`, so the first calibration
happens after the iOS display/UI is up and after the framebuffer has taken over, skipping
the early bad calibration entirely. If touch works, the early scan poisons the chip and
the fix is to gate the first sense-on on display-on. If it fails, the panel environment is
the variable.

**Next test 2 (shim).** Cycle VCI (east TLMM GPIO 21) off/on plus panel reset before the
existing 34-command replay, then jump to XNU. The earlier replay only toggled panel reset
with VCI live; a real VCI POR is the part of TWRP's panel power cycle that replay missed.
Expect the screen to come back; if it does, check FTS with the same kernel.

### 0140 sense cycle failed; display-on reinit is next (2026-11-14)

**0140 warm run (`touch-0140`).** Kernel built with 0140
(`work/boot/kernel-brightness/kernel.development.sweet`, SHA-256 `9635bbb...`), booted
warm from TWRP 3.5.2. The sense-on line reports `cycle=1`: sense-on at 30.495 s, then the
usual failure: ghost multi-touch burst at 34.027-34.137 s, `early status failure` at
34.320 s (+3.8 s), clean recovery power cycle at 35.000 s, display on at 49.554 s, alive
through 90 s, **no real touch**. Logs: `logs/runs/touch-0140/`.

**Result.** The sense-on/off/on cycle is not the trigger either. The last TWRP difference
is its DRM notifier: on `DSI_CMD_SET_ON` it resets the FTS controller (reset
1.838-1.860 s) and sends sense-on (1.8604 s). XNU's display turns on at 49.554 s, long
after the first scan and recovery.

**Next: 0141.** `xnu/patches/0141-cepheus-fts-display-reinit.patch` makes
`SweetFramebuffer.cpp` bump `sweet_fb_display_on_count` in `kSweetFBRequestPowerChange`
when `!off`; the FTS thread polls it and, on a change, resets the controller
(`fts_reset`), waits for ready and sends sense-on (`a0 00 01`, no rail cycle), matching
TWRP's `fts_drm_state_chg_callback`. `cepheustouchdisplay=0` disables it, and the sense-on
line now ends `display=1`. Build on top of 0140, boot warm from TWRP, swipe from ~30 s to
~90 s: expect `SWEET FTS: display on 1; reset and sense on` around 49.5 s, and touch
should start after it. Run with `cepheustouchlog=1` to see the force-cal byte that follows
the reinit; the reinit itself logs regardless. If it still fails, rerun the same kernel
with `cepheustouchpwr=0 cepheustouchrecover=0` to remove every rail cycle and isolate the
display reinit.

### 0139 probe replayed, warm touch still fails; test the sense-on/off/on cycle (2026-11-14)

**0139 warm run (`touch-0139`).** Kernel built with 0139
(`work/boot/kernel-brightness/kernel.development.sweet`, SHA-256 `bfe8dcd0...`), booted
warm from TWRP 3.5.2. The probe matches TWRP exactly: `lockdown sig=a5 id=70 70 cnt=1/2
data=4838320546313200`, `crc reg err=0 val=00`, `crc reset ready=1 events=0 cfg=0 cx=0`,
`sense on err=0 ... probe=1` at 30.443 s. Then the usual failure: ghost 8-finger burst at
34.120-34.199 s, `early status failure` at 34.456 s (+4.0 s), clean power-cycle recovery at
35.082 s, alive through 93.5 s, **no real touch**. Logs: `logs/runs/touch-0139/`.

**Rails-on run (`touch-0139-pwr0`).** Same kernel with `cepheustouchpwr=0` (TWRP resets an
already-powered chip and never power-cycles the rails). Sense-on at 29.922 s, no rail
cycle. Ghost 8-9-finger burst at 33.530-33.615 s (+3.6 s) but **no `43 05 30/31`**; the
driver does not recover (none was requested) and IRQ stays idle through 117 s. No real
touch. Display on at 49.527 s. Logs: `logs/runs/touch-0139-pwr0/`.

**Result.** Neither the lockdown/CRC probe nor the rail power-cycle is the trigger: the
first scan calibrates badly either way. What TWRP still does that we do not is in
`fts_init_sensing` (fts_521, `CONFIG_FTS_FOD_AREA_REPORT`): after the screen-on sense-on
(`a0 00 01`) it immediately sends sense-off (`a0 00 00`), waits `WAIT_AFTER_SENSEOFF`
(50 ms), and sends sense-on again. The first calibration is aborted before it completes.
TWRP's force-cal event then carries sub-status `02`; ours carries `01` (the cold-boot
success also logs `01`, so the byte alone proves nothing).

**0140 (tested, failed).** `xnu/patches/0140-cepheus-fts-sense-cycle.patch` adds
`fts_sense_cycle()` (on, 2 ms, off, 50 ms, on) and uses it at init and recovery;
`cepheustouchsensecycle=0` keeps the old single sense-on, and the sense-on line ends
`cycle=1`. The warm test still failed (see the 0140 section above). The last TWRP step is
the display-notifier: a system reset + sense-on right after the panel's `DSI_CMD_SET_ON`
(TWRP 1.838-1.860 s; XNU display-on was 49.527 s in `touch-0139-pwr0`).

### Panel re-init replay: DSI path works, display stays dark, touch unchanged (2026-11-14)

**Implementation.** `shim/panel.c` replays the live DTB's 34-command EA8076 f1mp on-command
sequence through the DSI0 command FIFO at shim entry (`SHIM_PANEL_INIT`): panel reset GPIO 6
low 1 ms / high 10 ms, then every command from `timing@0` in LP mode, with the FIFO image
format from downstream `dsi_cmd_dma_add()` (`03 00 39 c0` for long writes, `80` last-packet
short writes). `send_image()` mirrors `dsi_ctrl_hw_cmn_reset_cmd_fifo()` +
`kickoff_fifo_command()` (TPG FIFO, embedded mode, SW trigger, poll `CMD_MODE_DMA_DONE`),
resets the FIFO after each command, and restores `COMMAND_MODE_DMA_CTRL` to its entry
value. `sde_restart()` (disptest phase G: autorefresh off, `CTL_FLUSH 0x3|1<<17`, kick,
40 ms, autorefresh on) restarts scanout afterwards.

**Probe-only run.** `work/boot/runs/panel-init-probe/panel-init-probe.img` (no XNU
payload): all 34 commands complete with 0 errors, DSI entry
`hw 20030000 ctrl 1f5 status 5 fifo 1010 int 500 dma 14000000`, exit
`status 0 fifo 11111010` (`logs/runs/panel-init-probe/shim.txt`). The command path is
correct.

**XNU run 1 (`touch-panelinit`).** All 34 commands complete, backlight `0x7ff` sent, DMA
restored. Screen stays dark. FTS: sense-on 30.664 s, `43 05 01` at 30.666 s, then
`43 05 31` at 31.248 s (+0.58 s); recovery power cycle clean at 31.881 s; ghost
six-finger burst at 32.965-33.025 s and `43 05 30` at 33.237 s; second recovery at
33.872 s. No real touch. Logs: `logs/runs/touch-panelinit/`.

**XNU run 2 (`touch-panelinit2`, `sde_restart` + LP backlight).** All 34 commands complete;
tear count advances after the restart (`sde after panel: 30c17/924 df8/5ca ...`), so the
MDP is sending frames again. Screen still dark. FTS: sense-on 30.898 s, `43 05 01`
30.901 s, `43 05 31` 31.514 s (+0.62 s), recovery 32.149 s, ghost burst 33.087-33.174 s,
no real touch. Logs: `logs/runs/touch-panelinit2/`.

**Result.** The shim can talk to DSI0 and restart scanout, but a panel reset + DCS replay is
not enough to bring the EA8076 back: the display stays dark and the FTS failure is unchanged
(same `43 05 31` 0.6 s after sense-on). Panel command state is not the variable the
warm-boot failure depends on (or this partial replay does not reproduce TWRP's full
DSI/PHY/controller init). Do not spend more boots on this path; TWRP's remaining unexplored
difference is its FTS probe sequence (lockdown echo read + CRC register read + system reset
+ checksum-error event poll) and the display-notifier reset/sense-on after panel init.

### Next test: replay TWRP's FTS probe steps (`0139`, 2026-11-14)

**Patch.** `xnu/patches/0139-cepheus-fts-twrp-probe.patch` adds TWRP's two missing probe
steps to `bsd/dev/sweet_fts.c`, on top of 0138. The reference is TWRP's actual driver,
ST fts_521 (`work/fts/cepheus_ftsCore.c`, `cepheus_ftsIO.c`), which is what the TWRP dmesg
logs (`fts_crc_check`, `fts_get_lockdown_info`) match:

- `fts_get_lockdown_info()`: read the 4-byte header with `0xa6/00/00`, request the record
  with `0xa4/06/70`, wait 10 ms, poll for the echo (`0x43 0x01 a4 06 70`), then read the
  28-byte record and require its sequence counter to advance. No dummy byte: fts_521 sets
  `DUMMY_CONFIG=0` for I2C (the st-fts driver's dummy comment does not apply).
- `fts_crc_check()`: read HW register `0x20000078` with `0xfb` + 32-bit address (one byte,
  no dummy on I2C), mask `0x03`; if clean, GPIO system reset and a 500 ms event scan for
  config (`0x20/0x21`) or Cx (`0xa0/0xa1/0xa5/0xa6`) checksum errors.
- Both run after the sysinfo read and before the existing extra reset/sense-on, matching
  TWRP's `fts_init` -> lockdown -> fw-update/CRC -> `fts_init_afterProbe` order.
  `cepheustouchprobe=0` skips them; the sense-on line now logs `probe=1`.
- Expected log lines: `SWEET FTS: lockdown sig=a5 id=70 70 cnt=1/2 data=4838320546313200`,
  `SWEET FTS: crc reg err=0 val=00`, `SWEET FTS: crc reset ready=1 events=0 cfg=0 cx=0`,
  then `sense on ... probe=1`.

**Test.** Build the kernel with 0139, boot warm from TWRP (`fastboot boot`), and swipe at
~30 s. Success means no `43 05 30/31` and real touch events. If it still fails, the only
remaining TWRP difference is the display-notifier system reset + second sense-on after the
panel is initialized (TWRP: display blank/unblank at 1.586/1.838 s, FTS reset 1.838-1.860 s,
second sense-on 1.8604 s); the shim's panel replay could not reproduce that state.

### Warm-boot touch: reset count and panel state ruled out; TWRP recovers the chip (2026-11-13/14)

**Panel held in reset still fails.** `work/boot/runs/panel-off/touch-paneloff.img` (0138
payload + shim built with `SHIM_PANEL_OFF`) drives panel reset GPIO 6 low and holds it
across the jump to XNU, so the display stays dark while FTS initializes. The failure is
unchanged: ghost six-finger enters at 34.03 s and `43 05 30` at 34.311 s
(`logs/runs/panel-off/xnu.txt`). The display panel's state is not the trigger.

**Three resets do not fix it.** `work/boot/runs/touch-reset3/touch-reset3.img` is the 0138
payload with the cmdline patched in place (`cepheustouchreset2=2 cepheusreboot=120`, no
kernel rebuild), booted warm from TWRP at 23:55:11. The log shows `reset 2 ready` and
`reset 3 ready`, sense-on at 30.407 s, then the identical signature: ghost six-finger
enters at 33.918 s, `43 05 30` at 34.173 s, the driver's power-cycle recovery at 34.708 s
restores `43 05 01` at 34.808 s, and **no real touch is ever reported afterwards** (the
user's swipe at ~40-60 s produced none; alive ticks continue to 155.9 s). Springboard
booted normally. Logs: `logs/runs/touch-reset3/shim.txt`, `xnu.txt`. Reset count is not
the variable.

**TWRP recovers the chip after the failed XNU run.** With TWRP 3.5.2 booted afterwards, a
swipe produced 805 `ABS_MT_POSITION_X` samples / 31 `BTN_TOUCH` events
(`logs/runs/twrp-after-xnu/events.txt`). TWRP's init therefore undoes whatever our failed
run leaves behind; the chip is not latched.

**What the failure looks like.** Init and sense-on succeed; ~3.5 s later the chip reports a
burst of ghost multi-finger contacts at the edges and then `43 05 30` (MS invalid mutual
strength). It is a baseline/calibration failure during scanning, not a reset or handshake
failure, and the driver's own power cycle does not recover it. That points at an
environment difference at scan time, not at reset count.

**Init timing is ruled out.** `work/boot/runs/touch-early/touch-early.img` (0138 payload,
cmdline patched to `cepheustouchdelay=1`) starts FTS at 10.645 s, right after XNU's display
init at 9.592 s. It still fails, and sooner: `43 05 31` (MS invalid *self* strength) at
13.299 s, only 1.9 s after sense-on; the recovery power cycle restores `43 05 01` at
13.934 s but no touch is ever reported. So the failure is not boot-time-dependent: it is
relative to the start of scanning, and starting earlier just moves it earlier. Logs:
`logs/runs/touch-early/shim.txt`, `xnu.txt`.

**Panel VCI and AMOLED rails are identical too.** `panel-probe2` (payload-less image
`work/boot/runs/panel-probe2/panel-probe2.img`) adds `disp_vci_vreg` GPIO 21 (east TLMM)
and the PM8150L AMOLED blocks (SID 5: IBB `0xdc00`, AB `0xde00`, OLEDB `0xe000`) to the
shim-entry probe. Warm run `logs/runs/panel-probe2-warm/shim.txt`, cold run
`logs/runs/panel-probe2-cold/shim.txt` (phone fully powered off, Vol- + Power to fastboot).
The whole panel/touch/AMOLED section is identical line for line: VCI is `cfg 3c3` (pull-up,
16 mA, output) `io 3`, and the three AMOLED blocks read the same on both boots. So no
AP-visible rail or pin state at XNU entry explains the warm failure; the remaining
differences are what the driver does after power-on (TWRP's extra resets/probe commands) or
the display panel's internal DDIC state, which the shim cannot see.

**Done: both cmdline tests failed, and the panel-init replay is now ruled out.** `cepheustouchsysinfo=0`
and `cepheustouchreset2=3` both still fail with `43 05 30/31` and no touch; the shim's
34-command panel re-init (with and without `sde_restart`) leaves the display dark and the
FTS failure unchanged. See the two newest sections above. The next differentiator is TWRP's
FTS probe sequence (lockdown echo read, CRC register read, system reset, checksum-error
event poll), not the panel.

### Panel/touch pin state at shim entry is identical cold and warm (`panel-probe`, 2026-11-13)

**Probe.** Payload-less image `work/boot/runs/panel-probe/panel-probe.img` (SHA-256
`cbc4b9f026f0a411...`) logs, at shim entry: the five touch pins, panel reset GPIO 6, TE
GPIO 8, PM8150 LDO13/LDO14 (`0x4c00`/`0x4d00`), and the PM8150L LCDB block (`0xec00`).
Warm run: `logs/runs/panel-probe-warm/shim.txt`. Cold run (phone fully powered off, Vol- +
Power to fastboot, then `fastboot boot`): `logs/runs/panel-probe-cold/shim.txt`.

**Result: identical, line for line.** Touch SDA 55 / SCL 56 / IRQ 122 / reset 12 / VDDIO 84
are all `cfg 1` (pull-down, mux 0, input) and `io 0` on both boots. Panel reset GPIO 6 is
`cfg 2c3` (pull-up, mux 0, 8 mA, output) with `io 3` (high); TE GPIO 8 is `cfg 4` (mux 1 TE,
input) `io 0`. PON and both PM8150L LDO1/LDO2 dumps match byte for byte, including
`a0=80`. **ABL leaves the panel and touch pins in the same state on cold and warm boots, so
"ABL skips panel init on warm" is not supported by the observable state.**

**Two probes are dead ends.** LDO13/LDO14 reads fail on both boots (every register `!`):
their APIDs are not in the apps-EE SPMI map because RPMh/AOP owns them, so the shim cannot
read them. LCDB `0xec00` reads succeed but return zero on both boots; cepheus is an OLED
panel, and the live DTB's OLED rail node is `qcom,amoled` (AB `0xde00`, IBB `0xdc00`, OLEDB
`0xe000`, `status = "disabled"` in the base DTB), not LCDB. The panel VCI switch is
`disp_vci_vreg` (TLMM GPIO 21), not LDO13. Do not spend more boots on LDO13/14 or LCDB from
the shim.

**TWRP 3.5.2 needs its AVB footer stripped.** `twrp-3.5.2_9-0-cepheus.img` is 66,965,504
bytes of Android image plus a 512-byte vbmeta and a 64-byte footer at 67,108,800
(`avbtool info_image`: `Algorithm: NONE`, `Partition Name: recovery`). ABL rejects the
whole file with `Failed to load/authenticate boot image: Load Error`; `avbtool erase_footer`
truncates it back to 66,965,504 bytes and it boots in ~12 s. The bootable copy is
`downloads/twrp/twrp-3.5.2-nofooter.img`; `tools/cepheus-twrp.sh` now creates it
automatically and prefers 3.5.2. The 3.6.1 image also carries a footer and is only a
fallback.

**Warm-booted TWRP touch works.** From a TWRP session, `adb reboot bootloader` (warm reset)
then `fastboot boot downloads/twrp/twrp-3.5.2-nofooter.img`. TWRP came up in 11 s, and a
one-finger swipe produced 682 `ABS_MT_POSITION_X` samples / 27 `BTN_TOUCH` events with clean
enter/leave (`logs/runs/twrp-warm-touch/events.txt`, `dmesg2.txt`). TWRP's dmesg shows only
the normal `Mutual negative detect Force cal = 01 00 00 00 00 02` and no `43 05 30` during
the swipes. **The FTS chip and panel are usable after a warm reset under Linux; the failure
is specific to what our XNU driver does (or does not do), not a permanently latched chip
state.** Note TWRP re-initializes the display panel from scratch, which XNU never does; the
next test holds the panel in reset across the XNU jump to isolate that difference.

**Follow-up: the panel is not involved.** `work/boot/runs/panel-off/touch-paneloff.img`
holds panel reset GPIO 6 low across the XNU jump and FTS still fails with the same
`43 05 30`; see the newest section above.

### Touch warm-boot: PMIC pull-down, reset type and TWRP's init path are ruled out (2026-11-13)

**AVDD pull-down is `0xa0` bit 7, and it is already enabled.** Downstream and mainline
`qcom_spmi-regulator.c` map the PM8150L LDO subtype read from register `0x05` (`0x71`,
`LDO_510`) to the `hfsmps` ops, whose output pull-down is `0xa0` bit 7. `0x48` is the
common LDO pull-down and is not wired for this subtype. `touch-pmic-cold`/`touch-pmic-warm`
dumped LDO1, LDO2 and PON byte-for-byte identically, with `a0=80` in all four LDO dumps, so
the AVDD rail already has its discharge path on both boots. Residual rail charge is ruled
out (also independently by `touch-warm-railsoff`). The image
`work/boot/runs/touch-avdd/touch-avdd.img` was built on the wrong premise and **must not be
booted**; its shim code has been removed.

**Reset type is ruled out.** The failing warm runs already took the PS_HOLD hard-reset path
(`ctl 7 -> 7, ctl2 80 -> 80`), so "PSCI soft reset vs PMIC hard reset" is not the variable.

**TWRP v5.2.4 proves the panel-init-command hypothesis wrong.** Fresh TWRP dmesg
(`logs/runs/twrp-fts512/dmesg-fts.txt`, 126 lines): probe at 1.135 s, `System resetting...`,
sysinfo `FW 0060 / CONFIG 0037 / CX FFFF / AFE 03-03-03`, then **"No Config CRC Error", "No
Cx CRC Error", "No Panel CRC Error"**, so `fts_chip_initialization` chose `NO_INIT` and no
`A4 00 02/03` panel init was sent. The only `A2 03` writes in the OSS driver are the gesture
command `{0xA2,0x03,0x20,0x00,0x00,0x01}`; `production_test_initialization` is
`{0xA4,0x00,type}` and runs only after a CRC error. TWRP then does the same mode-handler
"Screen ON" + interrupt-enable sequence as our driver and gets a normal `43 05 01 ... 02`.
No kernel rebuild for `cepheustouchnative`.

**State note.** TWRP's FTS driver is currently unbound. Rebind fails
(`fts_gpio_setup: Failed to get gpio 122 (code: -16)`, `Probe Failed!`); reboot TWRP to
restore touch.

**Next (in progress).** Compare panel-side state at shim entry cold vs warm: panel reset
GPIO 6 and TE GPIO 8 on TLMM, PM8150 LDO13/LDO14 (VCI/VDDIO), and PM8150L LCDB
(`0xec00`: enable/status/LDO/NCP). If ABL skips a panel reset on warm boots, pulse GPIO 6
from the shim (active low; the screen stays dark because XNU has no panel-init path) and
check whether FTS calibration recovers.

### Full rail power-down before a warm reboot still fails (`touch-warm-railsoff`, 2026-11-13)

**Setup.** In TWRP: panel powered down with a synthetic KEY_POWER (already off, so a second
press confirmed `pm8150_l13/l14` disabled), then `echo 2-0049 >
/sys/bus/i2c/drivers/fts/unbind`, which runs `fts_remove` -> `fts_enable_reg(info, false)` and
drops both touch rails. Readback confirmed `pm8150l_l1` (AVDD) and `disp_vddio_vreg` (VDDIO)
**disabled, users=0**, and both panel rails disabled, before `adb reboot bootloader` ->
`fastboot boot` of the same `0138` image. No physical power cycle.

**Result.** Controller unpowered at XNU entry (30.604 s), rails cycled 200 ms (30.968 s),
sysinfo matched cold, `sense on err=0` (31.168 s), normal `43 05 01` (31.170 s). This time
there was **no `43 05 30` status event at all**. Instead, a ghost-touch burst at
34.674-34.708 s (four contacts, no user input), then only `alive ticks` (irq=1, errors=0)
through 93.564 s and silence. Display on at 50.607 s; the user confirmed no touch.
**Residual chip/panel power is ruled out.** A genuine full power-down of both supplies and
the panel rails before the warm reset does not restore touch; it only changes the failure
from an explicit `0x30` early-failure status to a ghost-touch burst followed by silence.
Whatever survives the warm SoC reset is not on the touch/panel rails: the remaining
candidate is PMIC/always-on (AOP/RPMH) state or another non-AP domain.

### Warm boot with touch init delayed to 90 s: still fails (`touch-warm-delay90`, 2026-11-13)

**Setup.** Same `0138` kernel (SHA-256 `c36667c5...`), repacked as
`work/boot/runs/touch-warm-delay90.img` with `cepheustouchdelay=90 cepheusreboot=240
cepheuswdt=0 cepheustouchlog=1 sweetbl=1`, booted from TWRP via bootloader.

**Result.** The driver started at 9.532 s, then powered the chip at 99.699-100.088 s
(already unpowered at XNU entry; rails cycled 200 ms; `avdd ldoc1 err=0`). Sysinfo matched
cold (`fw=0060 cfg=0037 res=2339x1079`), `sense on err=0` at 100.259 s, the normal force-cal
`43 05 01` at 100.267 s, garbage contacts at 103.889-103.971 s, `43 05 30` at 104.040 s,
recovery power cycle 1, clean `43 05 01` at 104.672 s, then no more FTS events. The user
confirmed no touch, waited, and rebooted to TWRP; the log ends at 104.672 s. SpringBoard's
display-on was at 49.435 s, 50 s before the chip was powered, so init timing relative to
display-on is ruled out.

**Consequence.** The chip fails ~3.6 s after sense-on on every warm boot, regardless of
when it is powered or what the panel is showing. Both follow-ups are now done and are
recorded above: `touch-cold-0138` works, `touch-ablwarm-0138` fails without TWRP.

### ABL-only warm reboot also breaks touch (`touch-ablwarm-0138`, 2026-11-13)

Phone powered off, cold fastboot, then `fastboot reboot-bootloader` followed by `fastboot
boot` of the same `0138` image. **No TWRP and no prior XNU touch driver ran before this
boot.** The controller was unpowered at XNU entry (35.435 s), rails were cycled 200 ms
(35.800 s), sysinfo matched, `sense on err=0` at 35.999 s, and the normal `43 05 01` came at
36.001 s. Then, 3.615 s later, `43 05 30` (39.616 s), the early-failure recovery power cycle
(40.243 s), a clean `43 05 01` (40.251 s), and no further status events; display on at
55.568 s. The user confirmed touch did not work. **TWRP is ruled out.** Cold and warm reach
XNU with the same unpowered chip and run the same init, so the trigger is the SoC warm reset
/ the second ABL pass, not any driver state left by TWRP or XNU.

### Cold boot with the current 0138 kernel: touch works (`touch-cold-0138`, 2026-11-13)

The only earlier cold success (`brightness-dcs4`) used `0136`, before the 0137/0138 rail
cycling, so this closed that gap. Phone powered off, Vol- + Power to fastboot, then
`fastboot boot` of the same `touch-warm-paneloff.img`. The controller was unpowered at XNU
entry (31.489 s), rails were cycled 200 ms (31.880 s), sysinfo matched, `sense on err=0` at
32.052 s, and the only status event was the normal `43 05 01` (32.055 s) - no `0x30` or
`0x31`. Touch worked; `SWEET FB: display on` at 51.515 s. **No 0137/0138 regression.** The
warm failure therefore depends on the boot history, not the driver version or init sequence.

### Warm boot with dimming off: touch still fails, and the DSI state was cold-like (`touch-warm-dimmingoff`, 2026-11-13)

**Pre-warm state.** TWRP's panel was awake (`brightness=1200`, `panel_info` populated), woken with
a synthetic KEY_POWER if needed. Raw DCS through the writable sysfs node
`/sys/devices/platform/soc/ae00000.qcom,mdss_mdp/drm/card0/card0-DSI-1/mipi_reg`
(`/proc/mipi_reg` is read-only): dim `0x51 0x0100`, restore `0x51 0x04b0`, then the panel's own
`dimmingoff` (`0x53 0x20`, packet `390100000100025320`). All three writes returned 0 with no
`panel not ready`; a DCS 0x53 readback is `0x00` both before and after, so the panel does not
expose dimming state to a read. Booted `work/boot/runs/touch-warm-paneloff.img` (0138,
`cepheuswdt=0 cepheustouchlog=1 sweetbl=1`, 200 ms rail-off, `cepheusreboot=300`) with
`fastboot boot`.

**Result.** Identical to `touch-warm-paneloff`: chip unpowered at XNU entry (29.665 s), rails
cycled (30.030 s), sysinfo normal, `sense on err=0` (30.229 s), `43 05 31` (30.864 s), ghost
contacts (33.9 s), `43 05 30` (34.194 s), recovery 2, then only `alive ticks`/`irq=1
errors=0`. The user confirmed SpringBoard booted with no touch. Dimming is ruled out.

**New observation that changes the next test.** The first DCS at 49.850 s read `status
0x00000000 fifo 0x11111010` — the cold-boot DSI signature, not the `status 0x5 fifo 0x1010`
warm signature seen in `touch-warm-paneloff`. So a warm boot can reach the cold DSI state and
touch still fails; the DSI controller state is not the differentiator at the time of the first
DCS. The failure is already decided earlier: the chip reports `43 05 31` 0.6 s after sense-on
(30.229 s), while cold reports the same event only at 177.7 s and then keeps working.

**Timeline clue (unconfirmed).** The only XNU "display on" is `SWEET FB: display on`, which
patch 0079 shows is backboardd's `RequestPowerChange` state, not a DSI/panel power command,
and it arrives at 49.8 s — ~20 s after touch init. The panel is on from ABL in both cases, so
the difference is the panel content/refresh state when the chip first calibrates (boot logo /
TWRP leftovers at 30 s versus a settled fastboot screen at 145 s on cold). Follow-up (done,
failed): `cepheustouchdelay=90` ran with the same 0138 kernel; see `touch-warm-delay90` at
the top. The chip was powered 50 s after display-on and still failed identically, so display
state/timing at init is ruled out.

### Warm boot with the TWRP panel powered off: touch still fails (`touch-warm-paneloff`, 2026-11-13)

**Pre-warm state.** TWRP's screen timeout blanked the panel (`dsi_panel_disable:
DSI_CMD_SET_OFF` at 247.12 s); `pm8150_l13`/`l14`, `disp_vci_vreg`, `lcdb_ldo` and
`lcdb_ncp` were disabled before the reboot (`disp_vddio_vreg` stayed enabled for touch).
Booted the `0138` kernel (SHA-256 `c36667c5...`, `cepheuswdt=0 cepheustouchlog=1 sweetbl=1`,
default 200 ms rail-off) with `cepheusreboot=300`.

**Result.** The chip was already unpowered at XNU entry (`controller before rails-off:
unpowered` at 29.742 s). The driver cycled the rails (`rails cycled, off 200 ms, avdd ldoc1
err=0` at 30.100 s), sysinfo was normal, `sense on err=0` at 30.272 s, and then the same
warm failure: `43 05 31` at 30.864 s, ghost contacts at 32.87 s, `43 05 30` at 33.221 s,
recovery 2, then only `alive ticks` with `irq=1 errors=0`. No touch. The first DCS write at
50.248 s still saw the warm DSI signature (`status 0x00000005 fifo 0x00001010`, `int
0x00000500` pending), i.e. powering the panel off in TWRP did not give ABL/XNU a cold DSI
state. This rules out a simple "panel rail still on in TWRP" explanation, but not the panel
register state itself.

**Follow-up (done, failed).** The `dimmingoff` test was run; see `touch-warm-dimmingoff` above.
TWRP sends `dimmingon` (`0x53 0x28`) on every panel enable and XNU never clears it, so this was
the obvious panel-register candidate. The writable DCS node is the sysfs one
(`.../card0-DSI-1/mipi_reg`), not `/proc/mipi_reg`; format is 2-digit read flag, space,
2-digit read length, space, then the hex packet, e.g. `00 00 390100000100025320`. The panel
ignores a 0x53 readback, so the write cannot be confirmed by reading back. Dimming-off did not
fix touch, and that boot reached the cold DSI signature anyway.

### Warm-boot touch: `0137` failed; `0138` probes the rail-off (2026-11-13)

**`0136` brightness result (`brightness-dcs4`, cold boot).** The user cold-booted to
fastboot and booted `work/boot/kernel-brightness/kernel.development.sweet` with
`cepheuswdt=0 cepheustouchlog=1 sweetbl=1 sweetfb_sel_log=1`. Touch initialized
(`sense on err=0`; the first force-cal was later, at 177.7 s, and recovered) and the
Control Center slider changed the panel brightness.

The DCS path is proven: the display-open write `brightness = 1` / `backlight-level = 0`
sent level 2 (`DCS 0x51 level 0x002 ... int 0x00000501`), and the first slider moves sent
`572 -> 0x013 (19)`, `857 -> 0x01c (28)`, `1428 -> 0x02e (46)`, `3856 -> 0x07a (122)`,
`4427 -> 0x08c (140)`, `4569 -> 0x090 (144)`, `4712 -> 0x095 (149)`. These match
`2 + value * (0x7ff - 2) / 0x10000`; `int` bit 0 (`0x501`) shows command-done, so no
further DCS/FIFO debugging is needed. The first eight sends are logged; later slider
values still update the panel even though they are not printed.

**Warm-boot touch still fails with `0137` (`touch-warm2`).** The rails were released
(`rails cycled, avdd ldoc1 err=0` at 29.713 s), but the chip still reported `43 05 31`
at 30.469 s, then five ghost contacts at 32.273 s, `43 05 30` at 32.595 s, and stayed
silent after recovery 2 (`power cycle 2 err=0`), with `irq=1 errors=0` to 80 s. The
100 ms off window evidently did not produce a POR.

**Cold boot also sees a force-cal, but recovers.** `brightness-dcs4` logged `43 05 31`
at 177.708 s (12 s after display-on) and normal touches from 183.781 s. The panel
turning on can trigger a force-cal even on a working boot; the difference is that a
cold-started chip recovers, while a warm-started chip fails from the first second.

**`0138` touch (written, not yet built).** `cepheustouchpwrms=N` (default 200, clamped
200..30000) sets the rails-off window. The window is a busy-wait with reset asserted,
so neither the RPMh sleep set nor phantom power through the reset ESD diode can
re-power the chip. The driver probes the `0xa6` sysinfo frame once before the rails
drop (positive control) and once at the end after releasing reset at 2 mA:
`controller before rails-off: alive` validates the probe, and `rails off N ms:
controller unpowered` then proves the rail really dropped; `alive` means it did not.
The power-up order is back to the verified `0136` sequence (VDDIO, then AVDD). Build
`0138` and test a **warm** boot with `cepheuswdt=0 cepheustouchlog=1 sweetbl=1
cepheustouchpwrms=5000`; if the probe says `unpowered` but touch still fails, the chip
is no longer the difference and the panel's warm state is next.

### Brightness: `0135` matched the BC control; `0136` drives DCS 0x51 (2026-11-13)

**`0134` result (`brightness-rec1`).** Booted from `0134` with `cepheuswdt=0
cepheustouchlog=1 sweetbl=1 sweetfb_sel_log=1`. All 33 `SWEET FB: rec` lines are
`p 00 b 0000000000 n 0.000 raw 0 0 0 0 0`; there is no `sel 51` and no `SWEET FB:
setProperties`. The UI stayed at 0.2 fps and frames stopped at 380.334 s; the slider
attempt at 410.398-416.177 s produced no swaps at all. `SwapSetBrightness` never took its
cached path, i.e. `[IOMFB+0xb39]` is still 0 because the BC control never matched.

**Why the match fails.** The IOMFB match callback (`0x1af225ddc`) requires
`BCBrtControlGetIsValid` and non-nil capabilities; the embedded-panel path also requires
`capabilities["BuiltIn"]`. `BCAppleBacklightBrtControl initWithService:` (`0x20314a660`)
reads `IODisplayParameters` from the service and returns nil at `0x20314b80c` when the
property is absent, so the fake service is discarded before `BuiltIn`/`MaxNits` can be
built. The accepted shape was recovered from the iPhone X `AppleARMBacklight` in the
`AppleARMPlatform` kext (`__PLK_TEXT_EXEC`, `0xfffffff005616b60`-`0xfffffff005616d40`):

- `brightness`: `min` 0, `max` 0x10000, `value` 0x8000 (16.16 user brightness)
- `rawBrightness`: `min` 0, `max` 0x7ff, `value` 0
- `BrightnessMicroAmps`: `min` 0, `max` 25000, `value` 0 (BC multiplies by 1000)
- `BrightnessMilliNits`: `min` 0, `max` 600000, `value` 0, `uncalMilliNits` 0 (BC
  divides by 1000, so 600 nits)
- `force-brightness-control` = true sets BCAppleBacklight's `_override` (`+0xa2`);
  without it `setNits:error:`/`getNitsWithError:` reject the embedded panel with
  `NotSupported`

BC then reports `_minUser` 0/`_maxUser` 0x10000, `_maxNits` 600/`_minNits` 0 and builds
`capabilities` with `BuiltIn`, `MaxNits`/`MaxNitsPanel` 600, `MinNits` 0 and `RegistryID`.
`BuiltIn` is exactly what the embedded-panel match tests.

**`0135` result (`brightness-params1`, booted 2026-11-13).** The match worked:

- `SWEET BL: IODisplayParameters published (...)` at 171.242 s, immediately before
  `SWEET BL: AppleARMBacklight published (DBV 0x8b..0x7ff)`.
- `BCAppleBacklightBrtControl` matched (`SWEET FB: backboardd sel 50 ... [65536 0 0 0]`),
  and the slider no longer stalls the UI: SpringBoard ran at up to 39 fps while interacting
  and touch stayed responsive.
- The slider reaches the fake backlight as `SWEET BL: setProperties brightness = ...` /
  `backlight-level = ...` in 16.16 units: for example 32197 at 245.315 s, 65536 at
  261.491 s, 0 at 262.428 s. `brightness-nits` is only written once as 0 when the display
  opens; it is not the slider path.
- The `SWEET FB: rec` SwapEnd records stay `p 00 b 0000000000 n 0.000` even while the
  slider moves. Brightness does **not** ride the SwapEnd record; ignore that path.

The panel did not change because `AppleARMBacklight::setProperties` only logged the value.
`0136` now maps it and sends the panel command.

**`0136` (booted 2026-11-13; result above).** In `AppleARMBacklight::setProperties`, `brightness`
(or `backlight-level`) is mapped from 16.16 to the EA8076 DCS range: 0 stays 0, everything
else is `2 + value * (0x7ff - 2) / 0x10000` (live DTB `qcom,mdss-dsi-bl-min-level` 2,
`qcom,mdss-dsi-bl-max-level` 0x7ff). The panel takes DCS `0x51` with a two-byte big-endian
level (`qcom,mdss-dsi-bl-dcs-type-ss`, confirmed by the `qcom,mdss-dsi-on-command` byte
stream, which sends `39 .. 03 51 00 00`), so the command is a DCS long write packaged as
the 8-byte command FIFO image `03 00 39 c0 51 msb lsb ff`. It goes through the DSI0 command
FIFO at `0xae94000` (`DSI_TEST_PATTERN_GEN_CTRL` 0x015c,
`DSI_TEST_PATTERN_GEN_CMD_DMA_INIT_VAL` 0x017c, embedded bit 28 in
`DSI_COMMAND_MODE_DMA_CTRL` 0x003c, `DSI_DMA_CMD_LENGTH` 0x004c, trigger
`DSI_CMD_MODE_DMA_SW_TRIGGER` 0x0090). The ABL left the controller in command mode and
XNU only adds commands, so no IOVA/SMMU or DSI mode setup is done. The first use logs
`SWEET BL: DSI ctrl0 hw ... ctrl ... status ... fifo ... int ... dma ...`, then the first
eight sends as `SWEET BL: DCS 0x51 level 0x... packet c0390003 ... int 0x...`.
Completion is `DSI_INT_CTRL` bit 0 (`CMD_MODE_DMA_DONE`); a command still in flight is not
reset: the next update waits up to 20 ms and defers the new level rather than corrupting
the FIFO (after four failed waits it assumes the status is not visible and takes the FIFO
back). `sweetbl_dcs=0` disables the DCS writes (default 1); `sweetbl=3` is unchanged and
still logging-only.

**Test (passed on `brightness-dcs4`).** Boot `0136` with `cepheuswdt=0
cepheustouchlog=1 sweetbl=1 sweetfb_sel_log=1`. Wait for SpringBoard, then move the
Control Center brightness slider. Expected evidence, in order:

1. On the first slider write, `SWEET BL: DSI ctrl0 hw 0x...` with `ctrl` bit 2 set
   (command engine on), plus the raw status/fifo/int/dma values.
2. `SWEET BL: setProperties brightness = ...` followed by
   `SWEET BL: DCS 0x51 level 0x... packet c0390003 ...51 ...` for the first eight moves.
   The first line may end in `(pending)`; later lines should not, which proves the
   command-done status is visible.
3. The panel brightness follows the slider; 0 turns it off and 0x10000 reaches
   `level 0x7ff`.

If the DCS log appears but the panel does not change, capture the register line and the
first packet lines. The remaining variables are the packet data type/byte order and the
DSI controller mode (`ctrl` bit 2, `status`). If every line says `(pending)`, the
command-done status is not visible and the next step is a different completion check, not
resetting the FIFO blindly.

### Brightness: selector 55 is SetMatrix; brightness rides in the SwapEnd record (2026-11-11)

**Correction to the earlier note.** Selector 55 is `_IOMobileFramebufferSetMatrix`
(`0x1af2237d0`): one scalar input (`9` in the gate3 run) plus a 72-byte 3x3 matrix, no outputs.
Selector 50 is `_IOMobileFramebufferSetBrightnessCorrection` (`0x1af223610`, vtable `+0x7c8`).
Neither one carries the brightness level, so `0133` is correct logging of a different call and
does not answer the brightness question. Do not boot just for selector 55.

**The real brightness stack.** `IOMobileFramebuffer.framework` loads
`BrightnessControl.framework` and resolves `BCBrtControl*` functions.
`_IOMobileFramebufferSetBrightnessControlCallback` (`0x1af225b70`) installs the monitor
callback `0x1af225ddc`: a BC control that is valid, has capabilities, and matches the IOMFB
`BuiltIn`/`DFR`/`DisplayContainerID` becomes this display's control. On match it sets
`[obj+0xb39]=1`, stores the BC object at `[obj+0xb70]`, MaxNits at `[obj+0xb48]`, MinNits at
`[obj+0xb50]`, and calls `BCBrtControlSetDisplayService`. `_IOMobileFramebufferSwapSetBrightness`
(`0x1af227540`, vtable `+0x6f0`) then calls `BCBrtControlSetNits` with the value and caches it
in the `obj+0x18`/`0x46c` swap record that `SwapEnd` sends to the kernel: present flag at
record+`0x2e7` (`obj+0x2ff`) and nits as a double at record+`0x2ec` (`obj+0x304`). With
`[obj+0xb39]` clear it only logs `SwapSetBrightness: Brightness control is not enabled` and
writes nothing. `SwapSetBrightnessLimit` (`0x1af2275dc`, `+0x6f8`) uses record+`0x2e8`/
`+0x2f4`; `+0x700` record+`0x2e9`/`+0x2fc`; `+0x708` record+`0x2ea`/`+0x304`; `+0x710`
(ambient lux) record+`0x2eb`/`+0x363`; `+0x718` (contrast enhancer) record+`0x37b`/`+0x37f`;
`+0x720` (user luminance) record+`0x383`/`+0x387`.

**The 5 s stall.** CoreBrightness commits brightness with a swap-done callback
(`CommitBrightness: %f with swap done callback`, block `0x1af0bd25c`); success logs
`... has been swapped on the display` (`0x1af0bd2ec`) and the observed 5 s spacing matches
`Last update has not been swapped on display in timeout %f.` (`0x1af0bd83c`). The leading
hypothesis is a brightness commit waiting for a display swap-done signal, not a MIG async
completion.

**`0134` (booted as `brightness-rec1`; see the section above).** With `sweetfb_sel_log=1`, `AppleCLCD::swap` now dumps
every `SwapEnd` record: presence bytes `p` (+0x2e2) and `b` (+0x2e7..+0x2eb), the five doubles
as raw hex, the nits double also as milli-nits, and the two floats. Boot `cepheuswdt=0
cepheustouchlog=1 sweetbl=3 sweetfb_sel_log=1`, move the Control Center brightness slider, and
look for `SWEET FB: rec p .. b .. n <x>.<yyy> raw ...`. If `b` stays `0000000000` and `n` stays
`0.000` while the slider moves, the BC control never matched and `SwapSetBrightness` is not
writing the record; the next step is then to make the fake backlight pass BCBrtControl
validation (capabilities/container/max/min nits, `IODisplayParameters`). If `n` becomes
nonzero, the record path works and what remains is mapping it to DCS `0x51` (DTB `bl-min` 2,
`bl-max` 0x7ff) and the 5 s commit wait. The panel is still not touched.

**`0132` is ruled out (static).** XNU's async MIG completion is not the wait: the userland
IOMFB framework does not import `IOConnectCallAsyncScalarMethod`/`AsyncStructMethod`, so the
5 s delay is not an unsent async completion. Do not spend another boot on `0132`.

### Brightness: the fake backlight stalls the UI; `0129` gates publication and logs selectors (2026-11-10)

**`0131` and `0132` were superseded (see the section above).** `0131` showed that nothing ever
registers an IOMFB notification port, and that the stall is real (a swipe produced one swap in
5 s). The async-completion hypothesis behind `0132` was ruled out statically; the current
suspect is the CoreBrightness brightness commit waiting for a swap-done signal. Full reasoning
and results are under "`0131` result" below.

**Phase-1 stall (`brightness-on1`, `0127` only).** The user was actively swiping from
165.689 s to 297.384 s (sessions of 11.5 s, 16.8 s and 30.3 s), and the touch driver logged
5279 enter/motion/leave events, but the framebuffer did exactly **1 swap per 5 s (0.2 fps)**
from 143 s onward. `touch-on6` without the fake backlight ran at 8-26 fps over comparable
interaction. The fake `AppleARMBacklight` causes a real display/UI stall, not idle
throttling.

**Why publishing it changes the path.** `_DisplayOpen` returns **nonzero on success**. Its
success paths set `DisplayBrightnessAuto=false`; with an ARM-conforming backlight service
present it also unconditionally sets `DisplaySyncBrightnessTransactions=true`. So display
`+0x129` is 1, and `_SetIOMFBBrightness` takes the sync branch instead of the registry branch:
`_SendSyncDBVNotification` → block → `display+0x10(display+0x18,
"FrameSynchronizedBrightnessTransaction", message)` (`0x1af035f20`, stored by `_DisplayOpen`)
→ module queue → block `0x1af037d9c` → `-[CBDisplayModuleiOS
handleNotificationForKey:withProperty:]` and `_DisplaySetInternalDictionaryProperty` with
`DisplayBrightness`/`DisplayNitsKey`. That chain is entirely userland, so with the ARM node
published no `IOMFBBrightnessLevel` registry write is expected at all; a silent
`SWEET FB: setProperties` is consistent with the current understanding. The earlier "with the
property absent the registry path is the one we want" note is superseded: the ARM container
sets the sync property itself.

**`0129`/`0130` (gating + instrumentation).** `sweetbl` selects what/when the fake
backlight is published: `0` never, `1` at `AppleCLCD::start` as `AppleARMBacklight` (default,
same as `0127`), `2` as `AppleARMBacklight` on the first display-on requested by backboardd,
`3` at `AppleCLCD::start` as a non-conforming `SweetBacklight` (`0130`). Mode 3 still has
`backlight-control=true`, so CoreBrightness matches it, but `IOObjectConformsTo(...,
"AppleARMBacklight")` is false and `CBDisplayContaineriOS` should take its non-ARM path,
leaving `DisplaySyncBrightnessTransactions` off and using the registry write.
`sweetfb_sel_log=1` logs every IOMFB `externalMethod` call with up to four scalar inputs, not
just the first call per selector. The panel is still not touched.

**Test (one phase at a time; let the user observe each step).** Build from `0130` and
`fastboot boot` with `cepheuswdt=0`:

1. `sweetbl=0` control: expect `SWEET BL: disabled (sweetbl=0)`, no backlight match, and a
   responsive UI while swiping (well above 0.2 fps). This proves the stall comes from the
   fake backlight.
2. `sweetbl=1 sweetfb_sel_log=1`: expect publication at ~93 s, the match, and the stall. Move
   the slider and capture any `SWEET FB: setProperties`, raw `sel 50/51/84` lines, and the
   5 s swap stats.
3. `sweetbl=3 sweetfb_sel_log=1`: non-ARM service. Expect `SweetBacklight (non-ARM)
   published`, the same `backlight-control` match, and — if the non-ARM path works — a
   responsive UI and `SWEET FB: setProperties IOMFBBrightnessLevel = <millinits>` writes when
   the slider moves.
4. `sweetbl=2`: publication waits for the first display-on. If the stall disappears but
   brightness does not move, the ARM container was created too late for CoreBrightness to use
   it.
5. `sweetbl=3 sweetfb_sel_log=1` from `0132`: same as (3), but the IOMFB user client now
   completes MIG async calls. Expect `sel <n> async wake` / `sel <n> async reply` lines and a
   responsive UI; move the brightness slider and note the `sel 50` values.

Open: `0131` ruled out the IOMFB notification port as the wait (see the `brightness-notify1`
result below): `registerNotificationPort` is never called, so the ~5 s stall is a MIG async
completion that our `externalMethod` override swallows. `0132` sends the completion
(`sendAsyncResult64`) and logs the first async call/reply per selector. Phase 2 (DCS `0x51`)
starts only after a runtime write path is confirmed.

**Control result (`brightness-gate0`, 2026-11-10).** Booted from the `0129`+`0130` build with
`cepheuswdt=0 cepheustouchlog=1 sweetbl=0`. `SWEET BL: disabled (sweetbl=0)` at 53.916 s;
backboardd's `backlight-control` match returned `none` at 59.007 s and `0 found` at 94.522 s;
display on at 94.558 s. Touch worked (97 HID down/up events from 109.4 s to 181.9 s) and the
5 s swap buckets ran at **1.6-13.8 fps** throughout the interaction, versus 0.2 fps in
`brightness-on1`. Brightness could not be changed, as expected with no backlight service.
This confirms the stall comes from the fake backlight publication, not from the kernel or
touch path.

**Non-ARM result (`brightness-gate3`, 2026-11-10).** Booted with `sweetbl=3
sweetfb_sel_log=1`. `SweetBacklight (non-ARM) published` at 9.536 s, the `backlight-control`
match returned `SweetBacklight` at 14.701 s and `1 found` at 50.238 s. Display on at 50.290 s;
the 5 s buckets were already 0.2 fps from the first one (59.538 s), and the user reported the
UI unusable. Only 11 HID touch events were logged (all at 33.888 s, before display on), and
the display cycled off/on at 65.3/67.9 s and 95.4/109.9 s. Brightness-related IOMFB calls:
`sel 84` with 4 bytes of zero at 50.292 s, `sel 50` with `0x10000, 0` at 50.292 s and again at
60.306 s. There were **no** `SWEET FB: setProperties` and no `SWEET BL: setProperties` lines.
So non-ARM conformance does not avoid the stall; the trigger is having a matched backlight
service present when the display opens. The next test is `sweetbl=2` (publish only at first
display-on), which keeps `_DisplayOpen` from seeing a backlight service at startup.

**Delayed-publication result (`brightness-gate2`, 2026-11-10).** Booted with `sweetbl=2
sweetfb_sel_log=1`. `SWEET BL: deferred to first display-on (sweetbl=2)` at 9.479 s; the
`backlight-control` match returned `none` at 14.072 s and `0 found` at 49.583 s;
`AppleARMBacklight published` at 49.627 s, immediately followed by display on (off at
50.072 s, on again at 52.817 s). The UI was responsive at first: the 5 s buckets were 38
swaps at 57.571 s, 87 at 72.571 s, 21 at 77.571 s, then 1 at 82.571 s. The 72.571 s bucket
covers a 15 s window (the vsync timer lost ~10 s between 57.5 and 67.5 s), so the real rate
was ~5.8 fps, not the printed 17.4. The IOMFB call timeline shows the stall exactly:
backboardd's last frame before the first stall is at 56.279 s and the next is at 70.587 s
(**14.3 s**), then frames until 73.424 s, then a **5.06 s** gap to 78.483 s, after which
frames are ~5 s apart. A 5 s frame spacing is a timeout, not a slow frame. The service was
published after `_DisplayOpen` had already matched `0 found`, yet CoreBrightness still
picked it up later and switched to the frame-synchronized path. Only 19 HID touch events
were logged, all at 33.45-33.48 s (before display on); the FTS thread stayed alive
(`alive ticks=... irq=1` every ~12.5 s) but no touches were delivered after display on. No
`SWEET FB: setProperties` and no `sel 51` calls; `sel 84` (4 zero bytes) and `sel 50`
(`0x10000, 0`) were called at 49.628 s, with `sel 50` again at 49.655 s. The 5 s timeout
points at the frame-synchronized brightness transaction waiting for a display notification
that the fake IOMFB never sends; `0131` logs `registerNotificationPort` and dropped
`notify` calls to confirm.

**`0131` (notification-port instrumentation).** Logs every
`IOMobileFramebufferUserClient::registerNotificationPort` call (client, type, port, refCon),
the first two dropped `notify` calls per type (with the reason: no callback function or no
port), the first successful send per type, and the client count in the 5 s stats. Instrumentation
only; the panel is still not touched.

**`0131` result (`brightness-notify1`, 2026-11-10).** Booted with `cepheuswdt=0
cepheustouchlog=1 sweetbl=3 sweetfb_sel_log=1`; the user waited 1 min after SpringBoard and
then rebooted to TWRP. `SweetBacklight (non-ARM) published` at 53.243 s; the
`backlight-control` match returned `SweetBacklight` at 57.824 s and `1 found` at 93.339 s;
display on at 93.388 s. There is **no `registerNotificationPort` line at all** in the run, and
no selector 72 (`notifications`) call, so no client ever registered an IOMFB notification
port. The only `notify` lines are `kernel_task notify type 5 dropped: func 0 port 0x0` (one
or two per display-on), i.e. the vsync timer finds no callback; the 5 s stats report `2
clients` (kernel_task + backboardd) but neither has a port. The stall is real and not idle:
the user swiped up repeatedly from 183.03 s to 188.04 s (touch 0, y 1107 -> 1503) and only
one swap happened in that whole window (184.734 s); every 5 s bucket after display on is
`1 swaps (0.2 fps)`. `sel 84` (4 zero bytes) and `sel 50` (`0x10000, 0`) appear at display on
(93.389 s) and `sel 55`/`sel 50` again at 103.403 s, always returning immediately with no
`setProperties` and no `sel 51`.

**Conclusion and `0132`.** Since every IOMFB call is logged on return and the 5 s gap sits
between calls, the wait is in userland. `IOUserClient::callExternalMethod` invokes our
`externalMethod` override directly, so XNU's async machinery never sends the MIG completion
for `IOConnectCallAsyncScalarMethod`/`AsyncStructMethod`; the caller then waits on its wake
port until its own 5 s timeout. `0132` adds `sweet_fb_async_reply()`: when
`args->asyncWakePort` is non-null it calls `IOUserClient::sendAsyncResult64` with the
`asyncReference` array XNU filled in, and logs `sel %u async wake` / `sel %u async reply`
once per selector (`sweetfb_async_log=1` logs all). Build from `0132` and boot with
`cepheuswdt=0 cepheustouchlog=1 sweetbl=3 sweetfb_sel_log=1`. Expected: one `async wake` /
`async reply` line per async selector (the selector number identifies the transaction),
no more 5 s spacing while swiping, and `sel 50` with other values when the brightness slider
moves. If the UI is still 0.2 fps, the async lines will show which selector is left
uncompleted.

### Brightness: phase 1 matched; the write goes to AppleCLCD, not the backlight node (2026-11-10)

**Phase-1 result (`brightness-on1`).** `0127` booted with `cepheuswdt=0 cepheustouchlog=1`.
`AppleARMBacklight` published at 93.036 s, backboardd's `backlight-control` match returned
`AppleARMBacklight` at 97.518 s and `1 found` at 133.043 s, and the display came on at
133.093 s. There were **no `SWEET BL: setProperties` lines**, even while the slider was
moved. The match is solved; the write target was wrong.

**Why no writes were seen.** CoreBrightness's `_DisplayOpen` calls
`IOMobileFramebufferCreateDisplayList`, then `IOMobileFramebufferOpenByName` and
`IOMobileFramebufferGetServiceObject`; it stores that service object at display `+0x6c`.
`_SetIOMFBBrightness` writes `IOMFBBrightnessLevel` to `+0x6c` with
`IORegistryEntrySetCFProperty`, i.e. to the **IOMobileFramebuffer service (AppleCLCD)**,
not to the `AppleARMBacklight` child. `brightness-nits` is written the same way by
`_DisplaySetBLDriverProperty`.

**DBV vs registry.** `_SetIOMFBBrightness` checks `+0x129`, which is set by the display
property `DisplaySyncBrightnessTransactions` (CFString at CoreBrightness data
`0x1d8897148`); `+0x12a` is set by `DisplayFasterEDREngaged`. With `+0x129 == 0` the registry
branch writes `IOMFBBrightnessLevel`. The ARM-backed `_DisplayOpen` success path sets it to
1, so the sync branch runs instead (see the `0129` section above).

**Units.** `_SetBLDriverNitsValue(self, int millinits, bool force)` logs
`Setting BL nits value to %f` after dividing by 1000.0, and passes the same integer to
`_SetIOMFBBrightness`. `IOMFBBrightnessLevel` is therefore an integer in **millinits**
(750000 = 750 nits), not 16.16 fixed-point. The iPhone X max-nit-value is 0x2ee (750).

The iPhone X `backlight` ADT node supplies the properties CoreBrightness expects: `DBVMax`
0x7ff, `DBVMin` 0x8b, `override-boot-brightness` 0x2e4, `backlight-update-policy` 0x4,
`backlight-level-encoding` 0xb, `use-AAP` 1, `use-AAB-architecture` 1, `max-nit-value`
0x2ee. `0127` publishes those on the `AppleARMBacklight` child of `AppleCLCD`.

**`0128` (phase 1b, logs only).** `SweetFramebuffer.cpp` now overrides
`IOMobileFramebuffer::setProperties(OSObject *)` (inherited by `AppleCLCD`) with the same
key/value logging as `AppleARMBacklight`, stores `IOMFBBrightnessLevel`/`brightness-nits`
back as properties, and returns success. The shared helper also keeps the
`SWEET BL: setProperties` logging. `externalMethod` now logs the raw inputs of IOMFB
selectors 50 (`SetBrightnessCorrection`), 51 (ICC curve) and 84 (float setter) on every
call, so we can tell if the slider uses that path too. **It does not change the panel
yet.** The DCS path is still `panel0-backlight` (max 0x7ff, DTB
`qcom,mdss-brightness-max-level`); WLED is not the display backlight.

**`0128` test (superseded).** This build was never run on hardware; the `0129` test above
covers it and adds the `sweetbl` control. If `0128` is booted anyway, expect publication at
~93 s, the match at ~97 s, and
`SWEET FB: setProperties IOMFBBrightnessLevel = <millinits>` only if the registry branch is
reached. Phase 2 maps millinits to the panel DCS `0x51` range (DTB `bl-min` 2, `bl-max`
0x7ff) and writes it through the MDSS/DSI path.

### Touch works: the missing post-sysinfo reset was the fix (2026-11-09)

`touch-on6` booted the user-built kernel (`kernel.development.sweet`, sha1
`739d184dfa30c37b31e332ba85a5c9aad9981c13`, built from patch `0125`) with the standard debug
args plus:

```
cepheuswdt=0 cepheustouch=1 cepheustouchdelay=55 cepheustouchlog=1
```

and `-s 180`. Touch init ran at 74.45 s, sysinfo reported
`fw=0060 chip0=3639 cfg=0037 cx=ffff afe=03/03/03 proto=00`, the extra reset logged
`reset 2 ready err=0`, and sense-on at 74.63 s succeeded. The first real touch was at
88.58 s, i.e. after SpringBoard was up; the screen was fully usable.

The whole run is clean:

- 2378 enter/motion samples, all touch id 0, all type 1 (finger); 59 down events and
  59 matching up events. One-finger tracking was smooth.
- **No `43 05 30` (MS invalid mutual strength) and no `43 06` water enter/exit** for the
  entire run. The pathological edge cross from `touch-on2`..`on5` is gone.
- The only status during use was `43 05 21` at 139.83 s, which the vendor table names
  "SS invalid Self Strength soft Force cal" (a self-cap soft recal), not water and not an
  MS error; touch input continued immediately before and after it.
- The HID edge flag fires: 18 samples were marked `edge`, including y=2339 (bottom clamp)
  and y=55 (top). x stayed within 18..993, so the right edge was not exercised in this run.
- One 4 ms `edge` tap at x=18,y=1000 at 192.69 s while the phone was otherwise idle
  (`touch 0 down`/`up` 0.4 ms apart). It did not repeat; likely a stray/grip contact.
  Worth watching, but it did not affect the session.

**Why it works.** Xiaomi's probe reads sysinfo after reset #1 and then resets the chip
again before its final `a0/00/01`; our old driver went straight from the `0xa6` frame read
to sense-on. `0125` adds one reset after sysinfo (`cepheustouchreset2=1`). The earlier
fallback knobs (`reset2=2`, `poll=0`, `sysinfo=0`) are no longer needed.

**Default changed.** `0126` enables touch by default (`cepheustouch=1`) and leaves the
delay at its existing 20 s default, per the user's choice; `cepheustouch=0` still turns
it off. This timing (init ~20 s after the FTS thread starts, i.e. before display-on) has
not been booted yet. Next test: boot with no touch args and confirm `sysinfo ...
afe=03/03/03`, `reset 2 ready err=0`, and a working first touch; if it fails, retry with
`cepheustouchdelay=55`. The sysinfo line prints `res=2339x1079` (x/y swapped or a
field-layout mistake) even though the coordinate decode is correct, so check `si[..]`
before changing it. Separately, restore `wdt_arm(30)` and drop `cepheuswdt=0` once
bring-up is finished.

### TWRP grip test is clean; XNU fails even with a clean baseline (2026-11-09)

- TWRP grip reproduction (`logs/runs/twrp-touch/events-grip.txt`,
  `dmesg-grip.txt`): the phone was held normally with fingers wrapping the edges
  and the centre was swiped for ~10 s. Contacts reached x=8/1061 and y=94/2274;
  the driver logged only the normal `Mutual negative detect Force cal`, with no
  `43 05 30`, no water mode and no lost events.
- `touch-on5` (same kernel as touch-on4, delay 55): the phone was flat and
  untouched at sense-on (64.64 s); the first touch at 68.30 s was a single
  centre circle. It still produced six contacts -- x=1079 at y=176/1347/2221,
  x=0 at y=1754, x=18 at y=176 and (305,969) -- then `43 05 30` at 68.89 s and
  complete silence until the manual reboot at ~150 s. Baseline contamination at
  `a0/00/01` is ruled out.
- Difference in the vendor probe: TWRP reads sysinfo after reset #1 and then
  performs **two more resets** before its final `a0/00/01`; our driver went
  straight from the `0xa6` frame read to sense-on. `0125` adds
  `cepheustouchreset2=N` (default 1) extra resets after sysinfo, logs
  `cfg/cx/afe/proto/res/tx/rx`, and adds `cepheustouchsysinfo=0` (skip `0xa6`)
  and `cepheustouchpoll=0` (IRQ-only) for no-rebuild comparisons.

**Result.** Built by the user and booted as `touch-on6`; touch works, see the section at
the top. The extra reset after sysinfo is the fix; the fallback knobs were not needed.

### Touch runs touch-on2..on4: chip answers, mutual sensing fails, water mode silences it (2026-11-09)

The bit-bang transport and the `fts_521` command/event layer work: the chip resets, reports
`ready`, returns sysinfo (`fw=0060 chip0=3639`), ACKs `a0/00/01`, and delivers 8-byte events.
But the event data is invalid, and after ~0.3 s of "MS invalid" the chip enters water mode
and stops reporting touches.

- `touch-on2` (delay 30, warm boot, kernel start 440 s): display on 480.2 s, touch init
  470.2 s (before display-on), sense on 470.25 s. First events 473.8 s: **ten** simultaneous
  `enter` contacts on panel edges. `43 05 30` (MS invalid mutual strength) at 474.08,
  `43 06 01` water enter 474.20, `43 06 00` exit 474.37. No further events.
- `touch-on3` (delay 100): the driver was scheduled at 109.5 s but the XNU log ended at
  103 s; the user's swipes happened before init. Inconclusive.
- `touch-on4` (delay 55, cold boot, kernel start 9.5 s): display on 53.06 s, touch init
  64.55 s (**after** display-on), sense on 64.66 s. Burst at 65.52 s: (58,176), (43,1754),
  (40,1479). Burst at 68.60-68.69 s: `x=1079` at `y=0/170/1754/2182` plus `y~=176` at
  `x=0/20/300/436/575/717` and single points elsewhere. `43 05 30` 68.96, water
  69.07-69.29, then **no events at all** until the log ends at 129 s. Zero FIFO read errors.
  Re-initialising after display-on therefore does not fix it.

The contacts sit on complete panel rows and columns, which is not a hand grip: it is what a
failed mutual-capacitance measurement looks like, and the chip's own status event says the
same (`MS invalid Mutual Strength soft Force cal`). TWRP on the same phone is clean: one
finger at (498,1243), a smooth 213 px swipe, and only the normal
`Mutual negative detect Force cal` after touch-down; no water events.

**Ruled out today**

- Touchmode/grip setup is not the difference: `fts_read_touchmode_data` only reads
  (`0xc1 05` / `0xc1 08`) and `fts_init_touchmode_data` only sets host-side defaults.
- The resume path is exactly `setScanMode(SCAN_MODE_ACTIVE, 0x01)` (`a0/00/01`); the real
  driver sends nothing else at screen-on, only logs `0x43` status events, and does not act
  on water mode either.
- Panel/AFE config: TWRP reads `AFE VER: CFG = 03 - CX = 03 - PANEL = 03`; the chip loads
  this from its own flash, so our reset should expose the same values.
- Power: `ldoc1` (AVDD 1.8 V) and the GPIO-84 `touch_vddio_vreg` (VDDIO) are referenced by
  the FTS node only, not shared with the display. Our order matches `fts_chip_powercycle`:
  reset held low, VDDIO, 4 ms, AVDD, 20 ms, reset high. Pre-init dump shows both rails off,
  so touch-on4 was a real cold power-up of the chip.
- Pin config matches `pmx_ts_active` (reset 12 + IRQ 122: gpio, pull-up, 8 mA).
- FIFO stack read (1 event + `event[7]&0x1f` more, 8 bytes each) matches
  `fts_event_handler`; coordinate decode matches `fts_enter_pointer_event_handler` exactly.

**Next test (no rebuild):** reproduce the edge-contact pattern in TWRP while the working
driver runs. Hold the phone the way it is held during use (fingers wrapping the edges) and
swipe the centre. If TWRP also logs `43 05 30`/water and stops reporting, the trigger is
contact handling; if TWRP stays clean, the chip is in a different state under XNU and the
next step is to log `si[28..31]` AFE/protocol, `si[84..85]` TX/RX plus a FIFO/IRQ heartbeat,
and try a full `fts_chip_powercycle` at init (`cepheustouchpc=1`).

### SE17 FIFO is disabled in hardware; touch moved to bit-banged I2C (2026-11-09)

**Phone run `touch-on1` (kernel built from the GENI stack).** SpringBoard booted with the
touch-enabled kernel; touch stayed dead and the log stopped at SE17's FIFO-disable check:

```
[  74.630] SWEET FTS: se17 fw=0x303 proto=3 status=0 tx=0x20102964 rx=0x20104900 ios=0x3 qup=0x10030000 depth=16/16
[  74.630] SWEET FTS: need ABL-loaded I2C firmware and 32-bit FIFOs; stopping
```

All other SE registers were valid. TWRP's debug log
(`/sys/kernel/debug/ipc_logging/i2c-2/log`) says `i2c in GSI ONLY mode`: on cepheus
`GENI_IF_FIFO_DISABLE_RO` (0x64) reads 0x64 and the QUP runs I2C through GPI DMA, not the
legacy FIFO. Porting GSI rings, DMA descriptors and IOMMU/firmware work to XNU for one slow
bus is not practical, so the FIFO path is abandoned. The GENI driver never reached the
chip: the FIFO check stops before the first transfer.

**Decision: bit-bang the same two pins.** `0085` keeps the FTS power/reset code and
replaces the transport with a software I2C master on GPIO 55/56 (qup17, south TLMM at
0x03d00000); the command/event layer follows Xiaomi's cepheus `fts_521` driver (`0x86`
event read, `0xa0/00/01` sense-on, `0xa6/00/00` system info, event `0x03`
controller-ready), not mainline `stmfts`. Details:

- `cepheustouch=1` starts after `cepheustouchdelay` seconds; `cepheustouchlog=1` logs every event.
- 19.2 MHz `mach_absolute_time` ticks, 4 us setup, 2 us low / 3 us high (~150-200 kHz),
  START/repeated START/STOP, ACK/NACK, SCL clock stretching (10 ms) and 9-clock recovery.
- Probes SDA=55/SCL=56 first, then the swapped pair; a wrong order only NACKs and a reset
  between attempts leaves the chip in a known state.
- Reset GPIO 12 is **active low** (Xiaomi's cepheus driver drives it low for 10 ms, then
  high; the live DT's flag 0 is not a polarity). Reset and IRQ 122 use the DT active state:
  function gpio, pull-up, 8 mA. SDA/SCL use the qup17 sleep state: pull-up, 2 mA.
- VDDIO is GPIO 84 (`touch_vddio_vreg`, active high, 4 ms), AVDD is `ldoc1` at 1.8 V.
- IRQ is polled: read the event stack when GPIO 122 is low, plus once every 10 ms; after
  10 consecutive read errors the bus is recovered and a release is sent for held fingers.

**Patch stack.** `0085` was regenerated with the 774-line `bsd/dev/sweet_fts.c` (blob
`8954729db921f60ff4476884435887bc2a5dad9f`); the obsolete `sweet_fts.c` GCC-halt hunk was
removed from `0086`. Host `clang -fsyntax-only` (kernel stubs, `-Wall -Wextra`) passed for
`0085`, and `tools/validate-repo.py` passes for 0001-0126. The stack has since been built
and booted on the phone (`touch-on2`..`touch-on6` above); `0125` made touch work on
`touch-on6`, and `0126` makes it the default.

**Boot setup used.** The successful `touch-on4` and `touch-on6` boots used the standard
debug arguments plus:

```
cepheuswdt=0 cepheustouch=1 cepheustouchdelay=55 cepheustouchlog=1
```

The transport is confirmed in the log: `SWEET FTS: ready try 1 sda=55 scl=56`, then
`sysinfo fw=0060 chip0=3639`, then `sense on err=0`; events arrive and decode into the
expected `enter`/`motion`/`leave` shapes. If the chip never ACKs on a future change, check
the idle levels printed before START (`idle=1/1`), the SDA/SCL order, and whether GPIO 84
really powers `touch_vddio_vreg`.

**Open.** The transport and the `fts_521` command/event layer work; the mutual-sensing
fault was fixed by the post-sysinfo reset in `0125` and verified in `touch-on6` (see the
top section). Still open: decide whether `cepheustouch` should default to 1, and restore
`wdt_arm(30)` in `shim/shim.c` / drop `cepheuswdt=0` after bring-up.

### Superseded: GENI I2C driver (2026-11-09)

The earlier 666-line GENI driver (SE17 at 0xc80000, wrapper 0xcc0000) is kept in patch
history only. Its SE register reads were valid, but `touch-on1` shows the FIFO interface
is hardware-disabled; the wrapper/FIFO-depth work is moot for the current transport.

### Hardware read from live phone (DONE 2026-11-05)

Read from the Xiaomi Mi 9 (cepheus) via adb (root). All key hardware facts are now in NOTES.md:

- **Display**: Samsung EA8076 FHD CMD, 1080x2340 @60 Hz, command mode
- **Splash FB**: cont_splash_region 0x9c000000/0x2400000; the VIG0 source register says the panel scans out 0x9c000000 itself (flame's FB is at 0x9c400000 — copying that number shifted the UI down 4 MB)
- **Touch**: ST FTS on I2C 0xc80000, addr 0x49, IRQ 122, x=1080 y=2340
- **Memory**: banks 0x80000000/0x3cc00000, 0xc0000000/0x80000000, 0x1_4000_0000/0xc0000000 (~6 GB)
- **Most SoC addresses identical to flame** (GIC, PMIC, USB, UFS, WDT, MDP, GPU)
- **Keys**: GPIO keys (vol_up code 115, ai_key code 689) — needs GPIO keys driver

### 1. Update remaining TBD values in code

Files still needing cepheus-specific addresses:
- `xnu/patches/0083-cepheus-display-keys-watchdog.patch` — WDT address confirmed (0x17c10000), but
  keys and touch drivers need rework (GPIO keys vs PMIC keys, I2C touch vs SPI touch)
- `xnu/patches/0085-cepheus-fts-touch.patch` — complete rewrite needed for I2C ST FTS at 0xc80000
- `xnu/patches/0088-cepheus-usb.patch` — USB PHY addresses confirmed same as flame
- `shim/sde.c` — panel comment updated (Samsung EA8076), register offsets same as flame

### 2. Build first test kernel and shim

```sh
python3 tools/mkadt.py work/boot/cepheus-hi.adt
tools/build-xnu.sh work/build-0083.log
cp work/dxb/build/xnu.obj/DEVELOPMENT_ARM64_SWEET/kernel.development.sweet work/boot/kernel-0083
# build shim + payload + boot image
# fastboot boot work/boot/shim-boot-0083.img
```

### 3. Boot and read logs from TWRP

```sh
fastboot boot downloads/twrp/twrp-...-cepheus.img
tools/cepheus-log-pull.sh shim logs/boot-0083.txt
tools/cepheus-log-pull.sh xnu logs/boot-0083-xnu.bin
```

## Where things stand

**Initial skeleton created.** Project structure copied from ios-flame with all flame→cepheus renames.
Hardware facts confirmed from live FDT. Most SoC addresses are identical to flame (same SM8150).
Key remaining work: touch driver (I2C not SPI), keys driver (GPIO not PMIC), and verifying
Xiaomi ABL boot image rules.

## Milestones (to be filled in as work progresses)

Each milestone entry should include:
- Date
- Kernel number and boot args
- Exact results (what worked, what broke)
- What is still open

Format (copy from ios-flame/HANDOFF.md):

```
### Milestone title (YYYY-MM-DD, HH:MM) - kernel NNNN
- **What worked:** ...
- **What broke:** ...
- **Open:** ...
```
