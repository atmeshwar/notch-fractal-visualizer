# Notch Fractal Visualizer

A real-time, transparent, GPU-accelerated **Julia Set fractal music visualizer** designed as a seamless companion for **[BoringNotch](https://github.com/TheBoredTeam/boring.notch)** on macOS (with a zero-dependency WebGL edition included for Windows).

Fractals emerge from the MacBook notch with their thinnest tendrils spreading outwards in response to **Spotify**, colored automatically from the **4 primary colors of the current album cover**, and animated by your song's live **tune**, **volume**, and **BPM**.

---

## Features

- **Tune -> Shape**: A real-time 2048-point FFT extracts a 12-tone musical chromagram (`C`–`B`), melody pitch height, and chord density to morph the Julia set parameter `c` (`z = z² + c`).
- **Volume -> Size**: Dynamic loudness controls how far the fractal spreads out from the notch and scales the pattern (compact during quiet verses, sweeping and expansive during loud choruses/drops).
- **Live BPM -> Speed**: A 6-second rolling onset autocorrelation tracker estimates live tempo (`70–175 BPM`) and locks the **8-bar continuous zoom-in / pull-back loop**, **4-bar color flow**, and rotation sway directly to the track's tempo.
- **Album Cover 4-Color Palette (macOS)**: Automatically pulls the active Spotify track's album cover and runs k-means++ clustering to extract its **4 primary colors**, smoothly cross-fading when tracks change.
- **100% Transparent Overlay + Work-Friendly Opacity Pill (macOS)**:
  - Completely hidden until you hover over the notch while Spotify plays.
  - **Click** the notch or visible fractal to lock it open across your **full screen** (completely click-through so you can keep working in any app underneath). Click the notch again or press `Esc` to close.
  - Hovering over BoringNotch reveals a sleek, non-activating **transparency slider pill (`8%–100%`)** tucked right beneath BoringNotch so you can lower opacity and keep working without stealing window focus.
- **Zero-Touch BoringNotch Companion (macOS)**: Installs as a lightweight user LaunchAgent that automatically wakes when BoringNotch opens and sleeps at 0% CPU whenever BoringNotch is closed.

---

## Installation

### macOS (Full Native Metal GPU + BoringNotch Integration)

#### Requirements
- macOS **14.2 (Sonoma) or newer** (Apple Silicon recommended; uses Metal & CoreAudio Process Tap — no virtual audio drivers like BlackHole required)
- [Xcode Command Line Tools](https://developer.apple.com/xcode/resources/) (`xcode-select --install`)
- [Spotify](https://www.spotify.com/) desktop app
- [BoringNotch](https://github.com/TheBoredTeam/boring.notch) installed and configured with Spotify

#### Step-by-Step Setup

1. **Clone or download this repository** and open Terminal in the `macos` folder:
   ```bash
   git clone https://github.com/atmeshwar/notch-fractal-visualizer.git
   cd notch-fractal-visualizer/macos
   ```

2. **Make the scripts executable and compile the native Metal app**:
   ```bash
   chmod +x build.sh install-autostart.sh uninstall-autostart.sh
   ./build.sh
   ```

3. **Install automatic BoringNotch companion startup**:
   ```bash
   ./install-autostart.sh
   ```
   This installs `NotchFractalVisualizer.app` into `~/Applications/` and registers a macOS LaunchAgent (`~/Library/LaunchAgents/com.notchfractal.app.plist`). From now on, simply open **BoringNotch** and play music on **Spotify** — no Terminal needed.

4. **Grant Audio Capture Permission (one-time)**:
   - On first run, macOS will ask for **System Audio Recording Only** permission so the visualizer can analyze Spotify's live audio stream. Click **Allow** (or enable `NotchFractalVisualizer` under **System Settings -> Privacy & Security -> Screen & System Audio Recording -> System Audio Recording Only**).

#### macOS Controls
| Action | Behavior |
|---|---|
| **Hover over BoringNotch** | Reveals the transparent fractal spreading from the notch + the opacity slider pill beneath BoringNotch |
| **Drag opacity slider / tap `−` `+`** | Adjusts transparency (`8%–100%`) live without stealing focus from your current app |
| **Click notch or fractal** | Locks visuals open and extends to **full screen** |
| **Click notch again / `Esc`** | Exits full screen and retracts into the notch |
| **Menu bar waveform icon (`∿`)** | Switch color themes (**Album Cover**, **Fractal Fire**, **Iridescent Prism**), Julia modes (`0–3`), zoom loop speed, opacity presets, or **Demo Preview** |

#### Uninstall Auto-Start (macOS)
```bash
cd notch-fractal-visualizer/macos
./uninstall-autostart.sh
rm -rf ~/Applications/NotchFractalVisualizer.app
```

---

### Windows 10 / 11 (WebGL Companion Edition)

> **Note:** [BoringNotch](https://github.com/TheBoredTeam/boring.notch) and Apple's Metal / CoreAudio APIs are macOS-only, so the native MacBook notch overlay cannot run directly on Windows. However, the `windows/` folder includes a **zero-dependency GPU WebGL edition** with the exact same **Tune -> Shape, Volume -> Size, Live BPM -> Speed**, top-center notch-spreading Julia fractal, continuous zoom loop, and opacity slider.

#### Requirements
- Windows 10 or 11
- **Google Chrome** or **Microsoft Edge** (for browser system/tab audio capture)
- No Node.js, Python, or external dependencies required

#### Step-by-Step Setup

1. **Download or clone this repository**:
   ```powershell
   git clone https://github.com/atmeshwar/notch-fractal-visualizer.git
   ```
2. Open the `windows` folder and **double-click `start-windows.bat`**.
   - This starts a lightweight built-in PowerShell localhost server at `http://localhost:8765` and opens your default browser automatically.
3. Click **`Capture System / Tab Audio`** in the top notch pill:
   - Choose either your **Spotify Web Player tab** (check **Share tab audio**) or **Entire Screen** (check **Share system audio**) to react to the Spotify desktop app.
4. Use the **Opacity** slider, **Theme** dropdown, or **`⛶`** fullscreen button in the top bar anytime.

*(Alternative: if you have Python installed, you can also run `python -m http.server 8765` inside the `windows/` folder and visit `http://localhost:8765`.)*

---

## Project Structure

```text
notch-fractal-visualizer/
├── macos/
│   ├── Sources/
│   │   ├── AppDelegate.swift           # Menu bar controls & BoringNotch companion watcher
│   │   ├── AudioAnalyzer.swift         # CoreAudio Process Tap, 2048-pt FFT, chromagram & live BPM tracker
│   │   ├── Config.swift                # CLI flags, persisted opacity & themes
│   │   ├── JuliaStateEngine.swift      # Tune->Shape, Volume->Size, Live BPM->Speed & zoom loop math
│   │   ├── MetalJuliaView.swift        # Native Apple Silicon Metal fragment shader & transparent layer
│   │   ├── NotchOpacityHUD.swift       # Non-activating floating transparency pill below BoringNotch
│   │   ├── NotchWindowController.swift # Hover detection, click-to-full-screen & window layering
│   │   ├── SpotifyBridge.swift         # Spotify playback sync & 4-color k-means++ album art extractor
│   │   └── main.swift                  # Entrypoint
│   ├── Info.plist
│   ├── build.sh
│   ├── install-autostart.sh
│   └── uninstall-autostart.sh
├── windows/
│   ├── index.html                      # Standalone WebGL GPU Julia fractal visualizer
│   └── start-windows.bat               # Zero-dependency PowerShell localhost launcher
├── LICENSE
└── README.md
```

---

## Credits & Inspiration

This project would not exist without the incredible open-source work of:

- **[BoringNotch](https://github.com/TheBoredTeam/boring.notch)** by **TheBoredTeam** — the MacBook notch media & utility app that this visualizer pairs with and anchors to.
- **[Fractal Music Visualizer](https://github.com/womogenes/fractal-music-visualizer)** by **womogenes** — the original real-time audio-reactive Julia Set WebGL fractal visualizer (`z = z² + c`, `|c| = 0.7885`, and audio-mapped RGB luminescence) that directly inspired the Metal and WebGL shaders here.

---

## License

MIT License — see [LICENSE](LICENSE) for details.
