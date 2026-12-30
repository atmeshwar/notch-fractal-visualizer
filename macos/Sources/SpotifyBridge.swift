import Foundation
import AppKit
import simd

struct SpotifyState: Equatable {
    var isRunning: Bool = false
    var isPlaying: Bool = false
    var trackName: String = ""
    var artistName: String = ""
    var albumName: String = ""
    var trackID: String = ""
    var artworkURL: String = ""
    var boringNotchRunning: Bool = false
    var boringNotchScreenUUID: String? = nil
}

/// Top 4 primary colors extracted from the active Spotify album cover via k-means++ clustering.
struct AlbumPalette {
    var colors: [SIMD3<Float>] // Always 4 RGB colors in [0, 1]

    static let defaultPalette = AlbumPalette(colors: [
        SIMD3<Float>(0.96, 0.36, 0.24),
        SIMD3<Float>(0.98, 0.74, 0.28),
        SIMD3<Float>(0.42, 0.76, 0.98),
        SIMD3<Float>(0.86, 0.38, 0.88)
    ])

    func blended(toward target: AlbumPalette, fraction t: Float) -> AlbumPalette {
        let clamped = max(0, min(1, t))
        var out: [SIMD3<Float>] = []
        out.reserveCapacity(4)
        for i in 0..<4 {
            let a = colors[i]
            let b = target.colors[i]
            out.append(a + (b - a) * clamped)
        }
        return AlbumPalette(colors: out)
    }

    var nsColors: [NSColor] {
        colors.map { c in
            NSColor(calibratedRed: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: 1.0)
        }
    }
}

final class SpotifyBridge {
    private(set) var state = SpotifyState()
    private(set) var palette: AlbumPalette = .defaultPalette
    private var lastLoadedArtworkTrackID: String = ""
    private var lastAttemptedArtworkTrackID: String = ""
    private var pollTimer: Timer?
    private let bgQueue = DispatchQueue(label: "com.notchfractal.app.spotify", qos: .utility)

    var onStateChange: ((SpotifyState) -> Void)?
    var onPaletteChange: ((AlbumPalette) -> Void)?

    init() {
        readBoringNotchPrefs()
    }

    func start() {
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleSpotifyNotification(_:)),
            name: Notification.Name("com.spotify.client.PlaybackStateChanged"),
            object: nil
        )

        refreshInitialState()

        pollTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.checkRunningAppsAndSync()
        }
    }

    func stop() {
        DistributedNotificationCenter.default().removeObserver(self)
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func readBoringNotchPrefs() {
        if let defaults = UserDefaults(suiteName: "theboringteam.boringnotch") {
            state.boringNotchScreenUUID = defaults.string(forKey: "preferred_screen_uuid")
        }
    }

    @objc private func handleSpotifyNotification(_ note: Notification) {
        guard let info = note.userInfo else { return }
        let playerState = (info["Player State"] as? String) ?? ""
        let name = (info["Name"] as? String) ?? state.trackName
        let artist = (info["Artist"] as? String) ?? state.artistName
        let album = (info["Album"] as? String) ?? state.albumName
        let trackID = (info["Track ID"] as? String) ?? state.trackID

        var next = state
        next.isRunning = true
        next.isPlaying = (playerState == "Playing")
        next.trackName = name
        next.artistName = artist
        next.albumName = album
        next.trackID = trackID
        next.boringNotchRunning = isAppRunning(bundleID: "theboringteam.boringnotch", nameContains: "boringnotch")

        let trackChanged = !trackID.isEmpty && trackID != lastLoadedArtworkTrackID
        updateState(next)

        if trackChanged {
            fetchArtworkPaletteForCurrentTrack(trackID: trackID)
        }
    }

    private func isAppRunning(bundleID: String, nameContains: String) -> Bool {
        for app in NSWorkspace.shared.runningApplications {
            if let bid = app.bundleIdentifier?.lowercased(), bid == bundleID.lowercased() {
                return true
            }
            if let name = app.localizedName?.lowercased(),
               name == nameContains.lowercased() || name == "the\(nameContains.lowercased())" {
                return true
            }
        }
        return false
    }

    private func refreshInitialState() {
        checkRunningAppsAndSync(forceAppleScript: true)
    }

    private func checkRunningAppsAndSync(forceAppleScript: Bool = false) {
        let spotifyRunning = isAppRunning(bundleID: "com.spotify.client", nameContains: "spotify")
        let boringRunning = isAppRunning(bundleID: "theboringteam.boringnotch", nameContains: "boringnotch")

        if !spotifyRunning {
            var next = state
            next.isRunning = false
            next.isPlaying = false
            next.boringNotchRunning = boringRunning
            updateState(next)
            return
        }

        var next = state
        next.isRunning = true
        next.boringNotchRunning = boringRunning
        updateState(next)

        let needsArtwork = !state.trackID.isEmpty && state.trackID != lastLoadedArtworkTrackID && state.trackID != lastAttemptedArtworkTrackID
        if forceAppleScript || state.trackName.isEmpty || needsArtwork {
            querySpotifyAppleScript()
        }
    }

    private func querySpotifyAppleScript() {
        bgQueue.async { [weak self] in
            guard let self = self else { return }
            let script = """
            if application "Spotify" is running then
                tell application "Spotify"
                    set pState to player state as string
                    set tName to ""
                    set tArtist to ""
                    set tAlbum to ""
                    set tID to ""
                    set tArt to ""
                    try
                        set tName to name of current track
                        set tArtist to artist of current track
                        set tAlbum to album of current track
                        set tID to id of current track
                        set tArt to artwork url of current track
                    end try
                    return pState & "|||" & tName & "|||" & tArtist & "|||" & tAlbum & "|||" & tID & "|||" & tArt
                end tell
            end if
            """
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", script]
            let outPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = FileHandle.nullDevice

            do {
                try proc.run()
                proc.waitUntilExit()
                guard proc.terminationStatus == 0 else { return }
                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                guard let output = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                      !output.isEmpty else { return }

                let parts = output.components(separatedBy: "|||")
                guard parts.count >= 5 else { return }
                let isPlaying = parts[0].lowercased() == "playing"
                let tName = parts[1]
                let tArtist = parts[2]
                let tAlbum = parts[3]
                let tID = parts[4]
                let tArt = parts.count > 5 ? parts[5] : ""

                DispatchQueue.main.async {
                    var next = self.state
                    next.isRunning = true
                    next.isPlaying = isPlaying
                    next.trackName = tName
                    next.artistName = tArtist
                    next.albumName = tAlbum
                    next.trackID = tID
                    next.artworkURL = tArt
                    self.updateState(next)

                    if !tID.isEmpty && tID != self.lastLoadedArtworkTrackID {
                        self.lastAttemptedArtworkTrackID = tID
                        if tArt.hasPrefix("http") {
                            self.loadAlbumPalette(from: tArt, trackID: tID)
                        } else {
                            self.fetchArtworkViaOEmbed(trackID: tID)
                        }
                    }
                }
            } catch {
                // Fallback to Spotify oEmbed if AppleScript is unavailable
                if !self.state.trackID.isEmpty && self.state.trackID != self.lastLoadedArtworkTrackID {
                    self.fetchArtworkViaOEmbed(trackID: self.state.trackID)
                }
            }
        }
    }

    private func fetchArtworkPaletteForCurrentTrack(trackID: String) {
        lastAttemptedArtworkTrackID = trackID

        bgQueue.async { [weak self] in
            guard let self = self else { return }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", "tell application \"Spotify\" to return artwork url of current track"]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                proc.waitUntilExit()
                if proc.terminationStatus == 0 {
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    if let urlStr = String(data: data, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                       urlStr.hasPrefix("http") {
                        self.loadAlbumPalette(from: urlStr, trackID: trackID)
                        return
                    }
                }
            } catch {}

            // Fallback: fetch thumbnail_url from Spotify public oEmbed endpoint (zero permissions needed)
            self.fetchArtworkViaOEmbed(trackID: trackID)
        }
    }

    private func fetchArtworkViaOEmbed(trackID: String) {
        guard trackID.contains("spotify:track:"),
              let encoded = trackID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://open.spotify.com/oembed?url=\(encoded)") else { return }

        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self = self,
                  let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let thumbURL = json["thumbnail_url"] as? String,
                  thumbURL.hasPrefix("http") else { return }
            self.loadAlbumPalette(from: thumbURL, trackID: trackID)
        }.resume()
    }

    private func loadAlbumPalette(from urlString: String, trackID: String) {
        guard let url = URL(string: urlString) else { return }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self = self,
                  let data = data,
                  let image = NSImage(data: data),
                  let extracted = Self.extractPrimaryColors(from: image, count: 4) else { return }
            DispatchQueue.main.async {
                self.lastLoadedArtworkTrackID = trackID
                self.palette = extracted
                self.onPaletteChange?(extracted)
            }
        }.resume()
    }

    /// Extracts the `n = 4` primary colors from an album cover using deterministic k-means++ clustering,
    /// ranked by dominance + vibrancy and lifted gently so dark covers still glow clearly on transparency.
    private static func extractPrimaryColors(from image: NSImage, count k: Int = 4) -> AlbumPalette? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let size = 36
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))

        var samples: [SIMD3<Float>] = []
        var allSamples: [SIMD3<Float>] = []
        samples.reserveCapacity(size * size)
        allSamples.reserveCapacity(size * size)

        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = Float(pixels[i]) / 255.0
            let g = Float(pixels[i + 1]) / 255.0
            let b = Float(pixels[i + 2]) / 255.0
            let rgb = SIMD3<Float>(r, g, b)
            allSamples.append(rgb)
            // Ignore near-pure black margins/voids when colorful content exists
            if max(r, max(g, b)) > 0.08 {
                samples.append(rgb)
            }
        }

        let working = samples.count >= 32 ? samples : allSamples
        guard !working.isEmpty else { return nil }

        // Deterministic k-means++ initialization for maximally distinct primary album colors
        var centroids: [SIMD3<Float>] = []
        centroids.reserveCapacity(k)

        // Seed 0: pick the highest-scoring prominent color
        var bestSeed = working[0]
        var bestScore: Float = -1.0
        for p in working {
            let mx = max(p.x, max(p.y, p.z))
            let mn = min(p.x, min(p.y, p.z))
            let sat = mx > 0.01 ? (mx - mn) / mx : 0.0
            let lum = 0.299 * p.x + 0.587 * p.y + 0.114 * p.z
            let score = sat * 0.75 + (lum > 0.15 && lum < 0.90 ? 0.35 : 0.05)
            if score > bestScore {
                bestScore = score
                bestSeed = p
            }
        }
        centroids.append(bestSeed)

        // Seeds 1..k-1: pick pixels farthest in RGB space from already-chosen primary colors
        while centroids.count < k {
            var nextSeed = working[0]
            var maxMetric: Float = -1.0
            for p in working {
                var minDistSq: Float = 1e9
                for c in centroids {
                    let d = p - c
                    let distSq = simd_dot(d, d)
                    if distSq < minDistSq { minDistSq = distSq }
                }
                let mx = max(p.x, max(p.y, p.z))
                let mn = min(p.x, min(p.y, p.z))
                let sat = mx > 0.01 ? (mx - mn) / mx : 0.0
                let metric = minDistSq * (0.45 + sat * 0.85)
                if metric > maxMetric {
                    maxMetric = metric
                    nextSeed = p
                }
            }
            centroids.append(nextSeed)
        }

        // Run 12 iterations of k-means clustering
        var counts = [Int](repeating: 0, count: k)
        for _ in 0..<12 {
            var sums = [SIMD3<Float>](repeating: .zero, count: k)
            counts = [Int](repeating: 0, count: k)

            for p in working {
                var bestIdx = 0
                var bestDist: Float = 1e9
                for j in 0..<k {
                    let d = p - centroids[j]
                    let dist = simd_dot(d, d)
                    if dist < bestDist {
                        bestDist = dist
                        bestIdx = j
                    }
                }
                sums[bestIdx] += p
                counts[bestIdx] += 1
            }

            for j in 0..<k {
                if counts[j] > 0 {
                    centroids[j] = sums[j] / Float(counts[j])
                }
            }
        }

        // Sort the 4 primary clusters by area dominance * visual richness
        var ranked: [(color: SIMD3<Float>, score: Float)] = []
        for j in 0..<k {
            let c = centroids[j]
            let mx = max(c.x, max(c.y, c.z))
            let mn = min(c.x, min(c.y, c.z))
            let sat = mx > 0.01 ? (mx - mn) / mx : 0.0
            let weight = Float(counts[j]) / Float(working.count)
            let score = weight * (0.55 + sat * 0.90) + sat * 0.08
            ranked.append((polishForTransparentGlow(c), score))
        }
        ranked.sort { $0.score > $1.score }

        var finalColors = ranked.map { $0.color }
        while finalColors.count < 4 {
            finalColors.append(finalColors.last ?? SIMD3<Float>(0.9, 0.7, 0.4))
        }
        return AlbumPalette(colors: Array(finalColors.prefix(4)))
    }

    /// Preserves the album cover's true hue & mood while lifting overly dark shades so they glow crisply
    /// on a transparent desktop without turning monochrome covers artificially neon.
    private static func polishForTransparentGlow(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        let ns = NSColor(calibratedRed: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 1.0)
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        ns.usingColorSpace(.deviceRGB)?.getHue(&h, saturation: &s, brightness: &b, alpha: &a)

        let polishedS: CGFloat = s > 0.10 ? min(0.95, s * 1.16) : s
        let polishedB: CGFloat = min(1.0, max(0.60, b * 1.18 + 0.12))

        let out = NSColor(calibratedHue: h, saturation: polishedS, brightness: polishedB, alpha: 1.0)
        var r: CGFloat = 0.8, g: CGFloat = 0.8, bl: CGFloat = 0.8
        out.usingColorSpace(.deviceRGB)?.getRed(&r, green: &g, blue: &bl, alpha: &a)
        return SIMD3<Float>(Float(r), Float(g), Float(bl))
    }

    private func updateState(_ next: SpotifyState) {
        if next != state {
            state = next
            onStateChange?(next)
        }
    }
}
