<div align="center">
  <img src="sunshine.svg" alt="Sunshine TV" width="160" />
  <h1>Sunshine TV</h1>
  <p><strong>Put your Mac on your living-room TV — crisp, smooth, and without cables.</strong></p>
  <p>A macOS-first edition of Sunshine built for streaming your MacBook or Mac mini to any TV running Moonlight.</p>
</div>

---

Watch anything on your Mac from the couch, play games on the big screen, or use your TV as a giant wireless monitor. Sunshine TV runs quietly in your Mac's menu bar and pairs with the free **Moonlight** app on your TV.

Looking for TV-by-TV picture tips, game controller setup, or manual build instructions? Check out the **[TV & Setup Guide](docs/tv-guide.md)**.

---

## Step 1: Install Sunshine TV on Your Mac

**If you have a prebuilt copy (with `Sunshine.app` already included):**
- Open the folder in Finder and double-click **`Install Sunshine TV.command`**.
- *(Prefer Terminal? Run `./scripts/install-sunshine-tv.sh` from the folder.)*

**If you downloaded this repository directly from GitHub (no `Sunshine.app` yet):**
- Open **Terminal** in the `sunshine-tv` folder and run:

```bash
./scripts/install-sunshine-tv.sh --build
```

This one command installs any missing Homebrew build tools, builds `Sunshine.app` and `tvscreen`, copies `Sunshine.app` into `/Applications/Sunshine.app`, and signs it for you.

> **Why use the installer instead of dragging the app yourself?**
> It creates a personal local signing certificate in your Mac's Keychain (`Sunshine TV Local Signing`) and stamps `/Applications/Sunshine.app`, so macOS remembers your Screen Recording, Accessibility, and Audio permissions across updates instead of nagging you again.

The installer also links the optional `tvscreen` helper into `~/.local/bin/tvscreen` (or `/usr/local/bin/tvscreen` if writable) and keeps a copy inside `/Applications/Sunshine.app/Contents/Resources/tvscreen`.

---

## Step 2: Open Sunshine & Approve Permissions

1. Open **Sunshine** from your **Applications** folder (`/Applications`).
2. Look at the top-right corner of your Mac's menu bar, click the **sun icon**, and choose **Open Sunshine**.
3. Your web browser will open `https://localhost:47990` and show a **"Your connection is not private"** warning.
   - **This is completely normal.** You are only connecting to your own Mac, which created its own private security certificate locally rather than buying one from a public website authority.
   - In **Chrome / Edge / Brave**: click **Advanced** → **Proceed to localhost (unsafe)**.
   - In **Safari**: click **Show Details** → **visit this website**.
4. On the welcome screen, pick a **username and password** (this only protects Sunshine's settings page on your Mac).
5. Approve **Screen & System Audio Recording** and **Accessibility** when macOS prompts you — or click **Review Permissions** inside the Sunshine web page to jump straight to the right switches. If macOS asks for **Local Network** access, click **Allow** so your TV can find your Mac automatically.

---

## Step 3: Install Moonlight on Your TV & Pair

Install **Moonlight** on your TV or streaming box:

- **Apple TV 4K**: App Store → **Moonlight Game Streaming**
- **Google TV / Android TV / Sony / TCL / Hisense / Nvidia Shield / Amazon Fire TV**: Google Play Store or Amazon Appstore → **Moonlight Game Streaming**
- **LG Smart TV (webOS)**: Install `moonlight-tv` using [webOS Dev Manager](https://github.com/mariotaku/moonlight-tv)
- **Samsung Smart TV (Tizen)**: Install [`moonlight-tizen`](https://github.com/OneLiberty/moonlight-tizen) *(or plug an Apple TV, Google TV, or Fire TV stick into an HDMI port for a zero-sideload setup)*

Now connect your TV to your Mac:

1. Make sure your Mac and TV are on the **same home Wi-Fi or network**.
2. Open **Moonlight** on your TV and select your Mac — a **4-digit PIN** will appear on your TV.
3. On your Mac, open Sunshine's **PIN** tab (`https://localhost:47990/pin`), enter the 4-digit PIN, give your TV a name (like `Living Room TV`), and click **Send**.
4. Back on your TV, select **Desktop**. Your Mac is now live on your TV!

---

## What Happens Automatically While You Stream

You don't need to tweak display settings or unplug cables every time you want to watch on the TV:

- **A clean 16:9 TV screen appears automatically.** Sunshine creates a virtual display matched to your TV — for example, a crisp 4K Retina screen (`3840x2160`) scaled to comfortable `1920x1080`-sized text and menus. No black bars on the sides, no MacBook notch cutting into the top.
- **Your MacBook stays dark and quiet.** While streaming, your MacBook's built-in screen dims to black so it doesn't light up a dark living room, and your Mac's audio plays through your TV while muting the MacBook speakers.
- **Everything snaps back when you're done.** As soon as you exit Moonlight on your TV, the virtual screen disappears, all your windows move back to your MacBook, and your MacBook's brightness and speakers come right back — even after an unexpected crash or power loss.

---

## Best Moonlight Settings for Your TV

Open **Settings** inside Moonlight on your TV and start with these values:

| Setting | Recommended Value | Notes |
| --- | --- | --- |
| **Resolution** | `4K (2160p)` or `1080p` | Match your TV. 4K looks razor-sharp on 4K TVs. |
| **Frame Rate** | `60 FPS` (or `120 FPS`) | Use `120 FPS` only if your TV and streaming box support 120 Hz. |
| **Video Codec** | `HEVC (H.265)` | Best image quality and required for HDR. |
| **Video Bitrate** | `60–75 Mbps` (wired TV) or `100–150 Mbps` (5 GHz Wi-Fi / Gigabit) | See the Ethernet warning right below! |
| **HDR** | `On` (HDR10 TVs) / `Off` (SDR TVs) | Turn on for OLED / HDR10 TVs; leave off if colors look washed out on older TVs. |
| **Audio** | `Stereo` or `5.1 / 7.1 Surround` | Use `Stereo` for built-in TV speakers; choose `5.1` or `7.1` if you have a surround soundbar or AV receiver. |

> [!WARNING]
> **Watch out for the 100 Mbps Smart TV Ethernet trap!**
> Almost all Smart TVs — even flagship LG OLEDs, Samsung QLEDs, and Sony Bravias — ship with a cheap **100 Mbps** Ethernet port on the back. If your TV is plugged into Ethernet and you push Moonlight's bitrate above ~80 Mbps, the video will stutter or freeze.
>
> **How to avoid it:**
> - **Keep using the TV's Ethernet cable?** Set Moonlight's bitrate to **60–75 Mbps** (still looks great!).
> - **Want 100–150 Mbps?** Unplug the TV's Ethernet cable and connect it to **5 GHz Wi-Fi / Wi-Fi 6** instead — modern Wi-Fi is faster than the TV's Ethernet jack.
> - **Want full wired speed?** Use an **Apple TV 4K (Ethernet model)** or **Nvidia Shield**, both of which have real Gigabit (1000 Mbps) Ethernet.

For TV-specific tips (like turning on Game Mode so your TV doesn't add lag), see the **[TV & Setup Guide](docs/tv-guide.md)**.

---

## Optional: `tvscreen` Command-Line Helper

You never need to touch Terminal for normal streaming — Sunshine manages the virtual TV screen automatically. If you ever want to turn on a virtual 16:9 display manually without opening Moonlight first (for example, on a headless Mac mini or to arrange windows beforehand), you can use `tvscreen`:

```bash
tvscreen on                          # Start a 4K 60 Hz Retina virtual TV display
tvscreen status                      # Check if it's active and see its resolution
tvscreen off                         # Turn it off and restore your MacBook screen
```

Handy options you can pass to `tvscreen on`:

- `--1080p` or `--1440p` — use 1080p or 1440p instead of 4K
- `--fps 120` — set the refresh rate (supports `120`, `60`, `59.94`, `30`, `24`, `23.976`)
- `--hdr` — turn on HDR10 (macOS 15+)
- `--blank` — dim your MacBook's built-in screen to black while `tvscreen` is active

Example:

```bash
tvscreen on --1440p --fps 120 --hdr --blank
```

---

## Quick Troubleshooting

**1. Moonlight on my TV can't find my Mac.**
- Make sure both your Mac and TV are on the same Wi-Fi network (not a "Guest" network, which blocks devices from seeing each other).
- On your Mac, open **System Settings → Privacy & Security → Local Network** and make sure **Sunshine** is turned on.
- Still missing? Find your Mac's local IP in **System Settings → Wi-Fi → Details** (something like `192.168.1.42`) and enter it manually using the **+** button in Moonlight.

**2. The TV shows a black screen, or my mouse and keyboard don't move anything.**
- Open **System Settings → Privacy & Security** and make sure **Sunshine** is enabled under both **Screen & System Audio Recording** and **Accessibility**.
- If Sunshine was already enabled before an update, select it, click the **`–`** button to remove it, and add `/Applications/Sunshine.app` back (or re-run `Install Sunshine TV.command`).

**3. The picture stutters or feels sluggish.**
- Check the **100 Mbps Smart TV Ethernet trap** above — if your TV is wired directly to Ethernet, lower Moonlight's bitrate to **60–75 Mbps** or switch the TV to **5 GHz Wi-Fi**.
- Switch your TV's picture mode to **Game Mode** / **Game Optimizer** so your TV isn't adding motion-smoothing delay (step-by-step instructions are in the **[TV & Setup Guide](docs/tv-guide.md)**).

**4. There's no sound on the TV, or my MacBook screen stayed dark after disconnecting.**
- **No sound:** In Sunshine's web page under **Configuration → Audio/Video**, leave **Audio Sink** completely blank so macOS uses native audio capture, and verify **Screen & System Audio Recording** is enabled in System Settings.
- **MacBook screen stayed dark:** Tap the brightness-up key (`F2`) on your MacBook keyboard, or run `tvscreen off` in Terminal. Sunshine also restores saved brightness automatically the next time it launches.

---

<details>
<summary><strong>Under the Hood: macOS Enhancements & License (for technical readers)</strong></summary>

Sunshine TV builds on upstream [LizardByte/Sunshine](https://github.com/LizardByte/Sunshine) with macOS-focused capture, encoding, audio, and display improvements:

- **Metal 8/10-bit Sharp-YUV chroma filter:** GPU-accelerated chroma subsampling integrated directly with VideoToolbox so colored UI text (especially red and blue text on dark backgrounds) stays sharp instead of bleeding on 4:2:0 TVs.
- **Zero-reorder H.264/HEVC SPS VUI rewriting:** Rewrites VideoToolbox SPS VUI timing/reordering flags (`max_num_reorder_frames = 0` / bitstream restriction flags) to prevent Smart TV hardware decoders from buffering multiple frames and adding unnecessary decode latency.
- **CoreAudio tap resampler continuity & discrete 5.1/7.1 surround:** Eliminates resampler EOF clicks/pops, prevents raw-buffer corruption, handles host speaker mute safely, and preserves discrete 5.1 and 7.1 surround channel mapping over Apple's native Audio Tap API.
- **Accurate SDR colorimetry (Display P3 → Rec.709 / BT.2020):** Enforces proper SDR color conversion and bounded ScreenCaptureKit frame waits so desktop colors on living-room TVs match your Mac without blown-out saturation.
- **Stream-managed `CGVirtualDisplay` & crash-safe backlight blanking:** Automatically spins up a matched 16:9 HiDPI/HDR virtual display on stream start and dims the built-in MacBook backlight via `DisplayServices` with persistent state recovery across crashes or unexpected power loss.

### License & Credit

Sunshine TV is free software distributed under the **GNU General Public License v3.0 (GPLv3)** — see [`LICENSE`](LICENSE). Credit and thanks to the [LizardByte](https://github.com/LizardByte/Sunshine) team and all upstream Sunshine contributors.

</details>
