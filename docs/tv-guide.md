# TV & Setup Guide

This companion guide covers three things: getting the best picture and lowest lag on each brand of TV, setting up game controllers with a Mac, and building Sunshine TV from source if you'd rather compile it yourself.

---

## 1. TV-by-TV Tips

Most living-room TVs ship with "motion smoothing" and extra image processing turned on by default. That looks fine for broadcast TV, but it can add **80 milliseconds or more of lag** when moving a mouse or playing a game. Turning on your TV's **Game Mode** fixes that in ten seconds.

### Apple TV 4K

- **Install:** Download **Moonlight Game Streaming** from the Apple TV App Store.
- **Wired vs. Wi-Fi:** If you have the **Apple TV 4K (Wi-Fi + Ethernet)** model, plug in an Ethernet cable — unlike Smart TVs, the Apple TV has a real **Gigabit (1000 Mbps)** port and handles 100–150 Mbps streams effortlessly.
- **Match Content settings:** In Apple TV **Settings → Video and Audio → Match Content**:
  - **Match Dynamic Range:** Leave **On** if you stream in HDR so the Apple TV switches cleanly between SDR and HDR10.
  - **Match Frame Rate:** Try leaving this **Off** if your TV blinks black for a couple of seconds whenever you start or stop a stream (60 Hz output already matches a 60 FPS stream cleanly).
- **TV picture mode:** On the TV itself, switch the Apple TV's HDMI input to **Game Mode** (or **Game Optimizer** on LG TVs) whenever you're using a mouse or controller.

### LG Smart TV (webOS)

- **Install:** Install `moonlight-tv` onto your LG TV using [webOS Dev Manager](https://github.com/mariotaku/moonlight-tv) from your Mac. *(If you'd rather skip Developer Mode altogether, plugging an Apple TV 4K or Google TV into an HDMI port is the easiest alternative.)*
- **Kill motion-smoothing lag:** Open your TV's **Picture** menu and switch the mode to **Game Optimizer** — this turns off TruMotion and drops TV processing lag dramatically.
  - *Using an Apple TV / streaming box on HDMI?* You can also open **Home Dashboard → Edit Inputs** and change the HDMI port's icon/label to **PC** for crisp text and minimal lag.
- **Ethernet limit:** LG OLED and QNED TVs have a **100 Mbps** Ethernet port. If your LG TV is plugged into Ethernet, cap Moonlight's bitrate at **60–75 Mbps**, or switch the TV to **5 GHz Wi-Fi** for higher bitrates.

### Samsung Smart TV (Tizen)

- **Install:** You can sideload [`moonlight-tizen`](https://github.com/OneLiberty/moonlight-tizen) onto supported Samsung TVs. Because Samsung's sideloading process requires Tizen Developer Mode and periodic renewal, most friends and family find it much simpler to plug an **Apple TV 4K**, **Google TV**, or **Fire TV stick** into a spare HDMI port.
- **Kill motion-smoothing lag:** Go to **Settings → Connection → Game Mode Settings** and turn **Game Mode** **On** (or **Auto**). This disables Picture Clarity / Auto Motion Plus smoothing so the mouse cursor feels instant instead of floaty.
- **Ethernet limit:** Samsung TVs also use a **100 Mbps** Ethernet port — keep Moonlight at **60–75 Mbps** on wired TV Ethernet, or use **5 GHz Wi-Fi**.

### Google TV / Android TV / Sony / TCL / Hisense / Nvidia Shield / Fire TV

- **Install:** Search for **Moonlight Game Streaming** in the Google Play Store (or Amazon Appstore on Fire TV).
- **Turn on Game Mode:** Switch your TV's picture mode to **Game** so motion interpolation is disabled.
- **Codec & Bitrate:** Make sure **Video Codec** is set to **HEVC (H.265)** in Moonlight settings.
- **Ethernet note:** Built-in Google TV / Android TV sets (Sony, TCL, Hisense) almost always have a **100 Mbps** Ethernet port — use **60–75 Mbps** over Ethernet or switch to **5 GHz Wi-Fi**. The **Nvidia Shield TV** has a real **Gigabit (1000 Mbps)** Ethernet port and handles `100–150 Mbps` easily.

---

## 2. Game Controllers, Mouse & Keyboard on macOS

### Keyboard & Mouse
A wireless keyboard or mouse connected to your TV or Apple TV works **right out of the box** as soon as you approve **Accessibility** for Sunshine on your Mac.

### Game Controllers (Xbox, PlayStation DualSense, Switch Pro)

You have two ways to connect a controller — pick whichever fits your room:

#### Option A: Pair the controller directly to your Mac *(easiest — recommended if your Mac is in the same room)*
1. Put your Xbox, PlayStation DualSense, or Nintendo Switch Pro controller into Bluetooth pairing mode.
2. On your Mac, open **System Settings → Bluetooth** and click **Connect**.
3. That's it — zero extra software, lowest possible latency, and macOS games recognize it right away.

#### Option B: Pair the controller to your TV / Apple TV / Shield *(best when your Mac is in another room)*
When a controller is paired to your TV instead of your Mac, Moonlight sends button presses over your home network. Because macOS restricts apps from creating virtual USB gamepads on their own, you need one extra helper from the Sunshine team called **Virtual HID Broker** (`libvirtualhid`):

1. Download the latest macOS universal DMG from [LizardByte/libvirtualhid Releases](https://github.com/LizardByte/libvirtualhid/releases/latest).
2. Open the DMG and double-click **`Install libvirtualhid.command`**.
3. Open **System Settings → Privacy & Security → Device Control and Data Access**, add `/Applications/VirtualHIDBroker.app`, and switch it **On**.
4. If you changed that permission after installing, restart the broker once in Terminal:
   ```bash
   sudo launchctl kickstart -k system/dev.lizardbyte.app.libvirtualhid
   ```
5. Open Sunshine's web page (`https://localhost:47990`), go to **Troubleshooting → Virtual HID Broker License**, and activate your machine license.
6. Go to **Configuration → Input**, turn on **Enable Gamepad Input**, and pick the controller type you want emulated.

*(You can always check your broker status from the **Virtual HID Broker** submenu under the sun icon in your Mac's menu bar.)*

---

## 3. Building Sunshine TV from Source (Apple Silicon & Intel)

If you prefer to compile Sunshine TV yourself on macOS instead of using a prebuilt bundle, here is the complete step-by-step path.

### What You Need
- **macOS 15.0 (Sequoia) or newer** (Apple Silicon or Intel Mac)
- **Xcode Command Line Tools** — if you don't have them yet, run:
  ```bash
  xcode-select --install
  ```
- **[Homebrew](https://brew.sh)** — if you don't have it installed yet, grab the install command from [brew.sh](https://brew.sh).

### Quick Build & Install (Recommended)

1. Clone the repository (including submodules):
   ```bash
   git clone --recursive https://github.com/joanvelja/sunshine-tv.git
   cd sunshine-tv
   ```
2. Run the installer with `--build`:
   ```bash
   ./scripts/install-sunshine-tv.sh --build
   ```

Here is what that command does for you automatically:
- Installs any missing Homebrew build dependencies (`cmake`, `ninja`, `pkgconf`, `openssl@3`, `qt@6`, `opus`, `miniupnpc`, `curl`, and `node`, while CMake fetches pinned Boost and FFmpeg automatically) on either Apple Silicon (`/opt/homebrew`) or Intel (`/usr/local`).
- Compiles `Sunshine.app` and the `tvscreen` helper binary (the first build takes a few minutes; later rebuilds are much faster).
- Copies `Sunshine.app` to `/Applications/Sunshine.app`.
- Creates (or reuses) your local `Sunshine TV Local Signing` Keychain certificate and signs `/Applications/Sunshine.app` so macOS preserves your privacy permissions across rebuilds.
- Links `tvscreen` into `~/.local/bin/tvscreen` (or `/usr/local/bin/tvscreen` if writable).

### Building a Standalone `.dmg` or Customizing CMake Flags

If you are packaging a release `.dmg` or want step-by-step control over `deps`, `cmake`, `build`, and `dmg`, you can use the lower-level packaging script:

```bash
./scripts/macos_build.sh --help
```

For local unsigned test builds without a Developer ID certificate, pass `--skip-codesign --skip-notarize`:

```bash
./scripts/macos_build.sh --step=deps
./scripts/macos_build.sh --skip-codesign --skip-notarize
```

Afterward, you can still run `./scripts/install-sunshine-tv.sh` to sign `/Applications/Sunshine.app` with your personal local Keychain certificate so macOS keeps your permissions intact.
