# StosDebug

An on-device JIT enabler for iOS 17.4+ (including iOS 26.4+ and 27), powered by
[jkcoxson/idevice](https://github.com/jkcoxson/idevice).

This tree adds **VPN-free JIT**: on a pairing file that contains a classic
lockdown record, StosDebug can reach its own `lockdownd` directly and build the
same RSD connection that `tunnel_create_rppairing` used to build over
LocalDevVPN. DDI mounting, app list, URL scheme and the JIT scripts work over
that connection as well.

## Connection modes

| Mode | Pairing record | Network requirement | Notes |
| --- | --- | --- | --- |
| **Direct (No VPN)** | classic lockdown (`HostID`, certificates, …) | Wi-Fi (`en*`) IPv4, or Personal Hotspot's `bridge100` IPv4 | Preferred by default; no VPN slot is used |
| **LocalDevVPN** | Remote Pairing (`rppairing`: `public_key`, `private_key`, `identifier`) | LocalDevVPN connected | Original StosDebug route to `10.7.0.1:49152` |
| **Combined file** | both | either of the above | Direct is tried first, with LocalDevVPN as fallback |

Settings has a **Prefer LocalDevVPN** toggle (off by default). It reverses the
order for combined files; a lockdown-only file has no VPN route to fall back to.
The Settings **Connection** section shows the active transport and which pairing
formats the imported file contains, and the previous app footer now also shows
the transport.

## Pairing files for VPN-free mode

A VPN-free direct connection needs a **classic lockdown pairing record**, not
just a Remote Pairing file:

* classic lockdown: a computer-made record such as `idevice_pair`'s Lockdown
  export, `jitterbugpair`, or a combined pairing file (for example iLoader's
  combined export);
* Remote Pairing only (`pairingFile.plist` from newer `idevice_pair` Remote
  Pairing flows): still needs LocalDevVPN. The Remote Pairing listener on port
  49152 rejects connections originating from the phone itself, so there is no
  VPN-free path for this file format;
* an iPhone that paired itself on iOS 27 has only a Remote Pairing record and
  therefore still needs the loopback VPN unless a lockdown record is imported.

StosDebug detects the format from the plist contents and filters the keys before
handing the record to idevice-ffi, so combined files work with either parser.

## Requirements and limitations

* **Wi-Fi or Personal Hotspot.** The direct transport sources from an on-link,
  non-loopback, non-point-to-point IPv4 address: `en*` (Wi-Fi) or `bridge*`
  (Personal Hotspot). With Personal Hotspot enabled, iOS creates `bridge100`
  (`172.20.10.1/28`) even with no tethered clients, so cellular + Hotspot works.
  Pure cellular (`pdp_ip0` is point-to-point) and Airplane Mode do not, and the
  app reports that rather than pretending to connect.
* **LocalDevVPN is still the fallback.** If there is no usable Wi-Fi/Hotspot
  address, if the direct handshake fails, or if the pairing file lacks a
  lockdown record, StosDebug uses the original `10.7.0.1:49152` route.
* **One heartbeat per pairing.** iOS expects a host-like connection to answer
  `com.apple.mobile.heartbeat`; a direct tunnel keeps one heartbeat alive for its
  lifetime. Another app using the same pairing and starting its own heartbeat
  (SideStore, StikDebug, Feather) ends this one, as does a reboot.
* **JIT scripts** are StikDebug's current scripts (see below); enabling still
  goes through `process_control_launch_app` + the debug proxy + the bundled
  JavaScriptCore scripts.

## TXM detection and Always Runs Scripts

StosDebug uses StikDebug's hardware/OS based TXM detection instead of the old
`/System/Volumes/Preboot/.../Ap,TrustedExecutionMonitor.img4` file probe, which
is not reliably visible to a sandboxed app on newer iOS builds:

* iOS 27+: every device except `iPad8,11` / `iPad8,12`.
* iOS 26.x: TXM hardware only (`iPhone14,2+` / `iPad14,5+`).
* iOS < 26: Non-TXM.

Settings shows the hardware identifier (`uname`), iOS version and effective TXM
status, so a mis-detection is visible rather than silent.

The **Always Runs Scripts** toggle (stored as `alwaysRunScripts`; an enabled
legacy `forceTXM` value is migrated once at launch) forces the script path even
when detection says Non-TXM. It applies to both app taps and
`stosdebug://enableJIT` URLs, and takes effect immediately. Unlike StikDebug's
override (which only flips the TXM flag and still has no script for apps
outside its auto map or on iOS < 26), StosDebug always resolves a runnable
script: an explicit per-app assignment wins, otherwise the app gets its
StikDebug auto-map script, and everything else falls back to `universal.js`.

## JIT scripts

The bundled scripts are copied from StikDebug's latest set:
`universal.js`, `Geode.js`, `legacy.js` and `maciOS.js`. App assignment
follows StikDebug's `AutoScriptAssignments`:

| Apps | Script |
| --- | --- |
| Amethyst, Andarium, MeloNX, XeniOS, MeloCafe / MeloCafé, Manic EMU, DukeX, TachyonU, touchHLE, HyperHLE, Applesauce, RPCS3, AetherPS4, Husk, Utsuro, Henge, Swipterm | `universal.js` |
| Geode | `Geode.js` |
| UTM, DolphiniOS, Flycast, ARMSX2 iOS | `legacy.js` |
| maciOS | `maciOS.js` |
| anything else | `universal.js` |

The old `classic.js`, `classic_geode.js` and `universal+manic.jitrpl` patch
format were removed. `listApps()` now prefers `CFBundleDisplayName` (falling
back to `CFBundleName`) so app names match these assignments.

## Script management and per-app assignments

The **Scripts** tab in the bottom tab bar manages scripts, modelled on
StikDebug's script library:

* Built-in scripts are copied from the app bundle into `Documents/scripts` on
  first use. They are read-only in the UI; open one and tap **Duplicate** to
  make an editable copy.
* **Import Script…** accepts one or more `.js` files from Files. Name clashes
  get ` (2)`, ` (3)`, … like StikDebug. **New Script** creates an empty `.js`
  file; custom scripts can be edited in-app, duplicated, and deleted via
  swipe or the context menu.
* Each app row has a **⋯** menu with **Assign Script…**. The picker offers
  **Automatic** (the built-in StikDebug map) plus every built-in and custom
  script. Selecting a script overrides automatic selection for that bundle
  identifier only; **Use Automatic Script** removes the override.
* Assigned apps show a `Script: …` badge in the Apps list; unassigned apps
  show `Auto: <script>` so the active default remains visible.
* Resolution order is: explicit assignment (if the file still exists) →
  built-in app-name mapping → `universal.js`. Assignments are stored in
  UserDefaults under `BundleScriptMap` (the same key StikDebug uses) and are
  also honoured by the `stosdebug://enableJIT` URL scheme. Assignments also
  record the app's display name (`BundleScriptAppNames`) so a URL from
  LiveContainer — which sends the container's own bundle ID plus the guest
  app's name — resolves the guest app's assignment by name and does not apply
  the container's own assignment to a guest.
* Deleting a custom script clears assignments to it, so affected apps return
  to automatic selection. A stale or unreadable assignment (the file
  disappeared or became unreadable outside the app) also falls back to
  automatic selection and is cleared.

Automatic selection remains the default and is never removed; per-app
assignments are an optional override.

## Language

Settings → **Language** offers:

| Option | Behaviour |
| --- | --- |
| **System Default** | Follow the device's preferred language |
| **English** | Force English UI |
| **简体中文** | Force Simplified Chinese UI |

Changing the picker applies immediately, without restarting the app. SwiftUI
strings are translated by [Localizable.xcstrings](StosDebug/Localizable.xcstrings)
(English source + `zh-Hans`); alert titles, errors and formatted labels go
through `L10n` in [Localization.swift](StosDebug/Backend/Localization.swift),
which resolves the selected language's `Localizable.strings` at runtime.
System-provided pickers such as the Files browser still follow the device
language, as noted in the Settings footer.

## Metal HUD

Settings → **Performance → Metal HUD** toggles injection of Apple's Metal
Performance HUD for apps launched from StosDebug. This follows
[iOS-MetalHUD-Injector](https://github.com/wurezhwe/iOS-MetalHUD-Injector):
Metal reads `MTL_HUD_ENABLED=1` from the process environment, and CoreDevice
process control's `launch_app` accepts an environment dictionary. Because that
path does not check code signing, it also works for App Store apps without
`get-task-allow`.

The switch only affects apps launched while it is on (an already running app
may be relaunched so the variable takes effect). JIT launches also receive the
variable, so the JIT tab enables both JIT and Metal HUD when the switch is on.

## Apps screen

The first tab has a segmented mode bar and a search box (matches app name and
bundle identifier):

| Mode | App list | Tapping an app |
| --- | --- | --- |
| **JIT** | apps with `get-task-allow` | enables JIT (script when TXM/Always Runs Scripts, otherwise attach/detach) and, when Metal HUD is on, relaunches with `MTL_HUD_ENABLED=1` |
| **All Apps** | every user-installed app | with Metal HUD on: launches the app with `MTL_HUD_ENABLED=1`; with it off: just opens the app |

`All Apps` never enables JIT or attaches a debugger and does not require a
mounted Developer Disk Image. Per-app script assignment (the **⋯** menu) is
available in JIT mode; All Apps rows show `Launch with Metal HUD` or `Open App`
instead of the script badge.

## Background keep-alive and reconnect

The tunnel is kept alive while StosDebug is in the background, using the same
mechanisms as StikDebug:

* **Silent Audio** (default): a looping `AVAudioEngine` plays silence in the
  background and recovers if another app interrupts the audio session.
* **Background Location**: low-accuracy location updates keep the app running;
  this requires Always location permission. If denied, StosDebug falls back to
  Silent Audio.

Choose the method in Settings → **Background Keep-Alive**. Keep-alive starts
when the tunnel connects and only runs while StosDebug is in the background.
The old view-owned location manager (gated on TXM, recreated on SwiftUI
re-renders, with no audio fallback) has been removed in favour of singletons
ported from StikDebug's `BackgroundAudioManager` / `BackgroundLocationManager`.

[TunnelNetworkMonitor.swift](StosDebug/Backend/TunnelNetworkMonitor.swift)
handles recovery:

* `NWPathMonitor` watches Wi-Fi/hotspot/interface changes. When the network
  changes to a usable path, the tunnel is rebuilt with fresh source candidates
  and a new heartbeat.
* Returning to the foreground runs a lightweight RSD liveness check and
  reconnects if the tunnel died while the app was suspended.
* A periodic health check and the lockdown heartbeat's unexpected-end callback
  also trigger a reconnect. A failed probe is confirmed with a second probe
  before a live tunnel is torn down, and foreground/periodic probes never run
  at the same time. A probe that merely exceeds the 4 s timeout is not counted
  as a failure; the shared in-flight probe is reused so its late result can
  still be used and slow FFI calls are not duplicated.
* Reconnects are serialized and retried with backoff. A fresh direct reconnect
  does not reuse an old, possibly dead heartbeat; old adapter/handshake handles
  are still left unfreed because an in-flight JIT script may hold local copies.
  Explicit Retry/Restart actions force a fresh attempt as well.
* After a successful reconnect the app list reloads and DDI state is checked
  automatically. A DDI operation stuck on a previous connection is superseded
  so it cannot block the new connection's auto-mount.

## Developer Disk Image

DDI handling follows StikDebug's `DeveloperDiskImageService` /
`MountingProgress` design in [DDI.swift](StosDebug/Backend/DDI.swift):

* `ProductType` and `ProductVersion` are read from lockdownd. iOS up to 26.3
  uses the personalized DDI (`Xcode_iOS_DDI_Personalized`); iOS 26.4+ (including
  iOS 27) uses the cryptex DDI (`Xcode_iOS_DDI_Cryptex`). The cryptex
  install/query APIs come from the upgraded idevice-ffi under
  `StosDebug/Backend/Dependencies`.
* DDI files are downloaded once into `Documents/DDI/<variant>/` and reused on
  later tunnel connections and app launches; only missing files are fetched.
  The old in-memory downloader also used a `github.com/.../blob` URL for the
  trustcache (HTML, not the file); the persistent downloader uses raw URLs.
* After every tunnel connection StosDebug checks whether the matching DDI is
  already mounted and mounts it from the cache if needed. Settings → **Mount
  DDI** remains available for manual checks and retries.
* Mounting uses `image_mounter_mount_personalized_rsd` for personalized images
  and `cryptex1_assets_load` + `cryptexd_install_ddi` for cryptex images. A
  mount reported as failed is verified against the device state before an
  error is shown.

## How the VPN-free transport works

Based on the socket technique published by [zhosix/ldprobe](https://github.com/zhosix/ldprobe)
and the pairing/lockdown handling in SideStore's minimuxer:

1. On iOS 26.4+, lockdownd resets connections whose source is a loopback VPN
   peer (`10.7.0.1`), while the sandbox refuses a plain `connect()` to
   `127.0.0.1:62078` or to the phone's own Wi-Fi address.
2. A dual-stack `AF_INET6` socket (`IPV6_V6ONLY = 0`) with destination
   `::ffff:<own en0/bridge100 IPv4>`, `IPV6_BOUND_IF = lo0`, and a source on
   the on-link address gets past both: the kernel delivers it locally (bypassing
   the sandbox rule) while lockdownd sees a real on-link source.
3. `idevice_from_fd` wraps that socket. A classic lockdown session is started,
   then the `com.apple.mobile.heartbeat` service is kept answering on its own
   thread, followed by the `com.apple.internal.devicecompute.CoreDeviceProxy`
   service. Its TCP adapter plus `adapter_connect(rsdPort)` and
   `rsd_handshake_new` produce the same `AdapterHandle`/`RsdHandshakeHandle`
   pair that `tunnel_create_rppairing` returns.
4. `DeviceManager` tries the direct route first (when a lockdown record exists),
   then falls back to the LocalDevVPN route. A reconnect reuses the still-live
   heartbeat rather than starting a second one (which would end the tunnel in
   use). Old adapter/handshake handles are intentionally left alone because
   in-flight work (JIT scripts, DDI mounting, icon fetches) may still hold
   local copies, matching the original app's replace-without-free behaviour;
   only the old heartbeat is stopped when it is not the reused one. The tunnel
   supervisor's fresh reconnect (after a network change or health failure)
   stops the old heartbeat and builds a new tunnel without reusing it.

The socket dance is an independent implementation written against Darwin's
headers; no ldprobe code is copied. The lockdownd → heartbeat →
CoreDeviceProxy → RSD chain follows the same public idevice-ffi calls SideStore
uses for its lockdown gateway.

Connection diagnostics are appended to `Documents/stosdebug_connection.log`
(visible in Files because `UIFileSharingEnabled` is on) and printed to the Xcode
console.

## Building

```sh
xcodebuild -project StosDebug.xcodeproj -scheme StosDebug \
  -sdk iphoneos -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath /tmp/StosDebugDD \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
```

The project uses a file-system-synchronized group, so new Swift files under
`StosDebug/` are compiled automatically.

To package an unsigned IPA:

```sh
WORK=/tmp/StosDebug_build
xcodebuild -project StosDebug.xcodeproj -scheme StosDebug \
  -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
  -archivePath "$WORK/StosDebug.xcarchive" -derivedDataPath "$WORK/DerivedData" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  OTHER_SWIFT_FLAGS="-disable-sandbox" \
  archive
mkdir -p "$WORK/ipa/Payload"
ditto "$WORK/StosDebug.xcarchive/Products/Applications/StosDebug.app" \
  "$WORK/ipa/Payload/StosDebug.app"
(cd "$WORK/ipa" && zip -qry "$WORK/StosDebug-unsigned.ipa" Payload)
```

The default command compiles the original Icon Composer asset (`AppIcon.icon`)
into `Assets.car`, so the Home Screen icon is included. `actool` launches
`AssetCatalogSimulatorAgent`, which writes under `~/Library/Logs/CoreSimulator/`
and needs a normal macOS permission context. If a restricted sandbox reports
`Failed to launch AssetCatalogSimulatorAgent via CoreSimulator spawn`, run the
build outside that sandbox (Full Disk Access may be needed) or add
`EXCLUDED_SOURCE_FILE_NAMES="AppIcon.icon"` to produce an iconless build.
`OTHER_SWIFT_FLAGS="-disable-sandbox"` avoids Swift macro expansion failing
inside a nested sandbox. The included `build/StosDebug-unsigned.ipa` was built
with the original icon asset.

## Credits

* [zhosix/ldprobe](https://github.com/zhosix/ldprobe) — the VPN-free lockdownd
  socket technique.
* [SideStore](https://github.com/SideStore/SideStore) — pairing protocol
  handling, lockdown/debugserver and JIT flows.
* [SideInstaller](https://github.com/FrizzleM/SideInstaller) — notes and an
  earlier implementation of the VPN-free lockdown → heartbeat →
  CoreDeviceProxy → RSD route, used as a reference while building and
  cross-checking this transport.
* [StikDebug](https://github.com/StikDebug/StikDebug) — TXM detection logic,
  the latest JIT scripts and the app-to-script assignments.
* [iOS-MetalHUD-Injector](https://github.com/wurezhwe/iOS-MetalHUD-Injector) —
  the Metal HUD `MTL_HUD_ENABLED` launch-environment approach.
* [jkcoxson/idevice](https://github.com/jkcoxson/idevice) — the FFI used by this
  app.
