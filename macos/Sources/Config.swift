import Foundation

enum ColorTheme: String, CaseIterable {
    case album = "album"
    case original = "original"
    case neon = "neon"

    var displayName: String {
        switch self {
        case .album: return "Album Cover (4 Primary Colors)"
        case .original: return "Fractal Fire (Original R/G/B)"
        case .neon: return "Iridescent Prism"
        }
    }
}

enum JuliaMode: Int, CaseIterable {
    case harmonicSwing = 2
    case continuousOrbit = 0
    case volumePulse = 1
    case mouseWarp = 3

    var displayName: String {
        switch self {
        case .harmonicSwing: return "Harmonic Swing (Mode 2)"
        case .continuousOrbit: return "Continuous Orbit (Mode 0)"
        case .volumePulse: return "Volume Pulse (Mode 1)"
        case .mouseWarp: return "Mouse Warp (Mode 3)"
        }
    }
}

final class AppConfig {
    var hoverDelay: TimeInterval = 1.2
    var colorTheme: ColorTheme = .album
    var juliaMode: JuliaMode = .harmonicSwing
    var zoomLoopSpeed: Double = 1.0
    var fractalOpacity: Double = {
        let saved = UserDefaults.standard.double(forKey: "fractalOpacity")
        return (saved >= 0.08 && saved <= 1.0) ? saved : 0.85
    }()
    var allAudio: Bool = false
    var demoMode: Bool = false
    var quiet: Bool = false
    var pinnedSpread: Bool = false
    var boringCompanion: Bool = false

    func saveOpacity(_ value: Double) {
        let clamped = min(1.0, max(0.08, value))
        fractalOpacity = clamped
        UserDefaults.standard.set(clamped, forKey: "fractalOpacity")
    }

    static func parse(arguments: [String]) -> AppConfig {
        let cfg = AppConfig()
        var i = 1
        while i < arguments.count {
            let arg = arguments[i]
            switch arg {
            case "--hover-delay":
                if i + 1 < arguments.count, let v = Double(arguments[i + 1]), v >= 0.2, v <= 10.0 {
                    cfg.hoverDelay = v
                    i += 1
                }
            case "--theme", "--color-mode":
                if i + 1 < arguments.count, let t = ColorTheme(rawValue: arguments[i + 1].lowercased()) {
                    cfg.colorTheme = t
                    i += 1
                }
            case "--mode":
                if i + 1 < arguments.count, let mInt = Int(arguments[i + 1]), let m = JuliaMode(rawValue: mInt) {
                    cfg.juliaMode = m
                    i += 1
                }
            case "--zoom-speed":
                if i + 1 < arguments.count, let z = Double(arguments[i + 1]), z >= 0.2, z <= 3.0 {
                    cfg.zoomLoopSpeed = z
                    i += 1
                }
            case "--opacity":
                if i + 1 < arguments.count, let o = Double(arguments[i + 1]), o >= 0.08, o <= 1.0 {
                    cfg.saveOpacity(o)
                    i += 1
                }
            case "--all-audio":
                cfg.allAudio = true
            case "--demo":
                cfg.demoMode = true
            case "--pinned":
                cfg.pinnedSpread = true
            case "--boring-companion":
                cfg.boringCompanion = true
            case "--quiet", "-q":
                cfg.quiet = true
            case "--help", "-h":
                printHelpAndExit()
            default:
                break
            }
            i += 1
        }
        return cfg
    }

    static func printHelpAndExit() -> Never {
        print("""
        NotchCymatics — GPU Julia Fractal Visualizer for Spotify + BoringNotch

        Usage:
          ./notch-cymatics [options]

        Options:
          --mode <0|1|2|3>      Julia set mode from fractal-music-visualizer (default: 2)
          --theme <mode>        original | album | neon (default: original)
          --zoom-speed <mult>   Zoom loop speed multiplier 0.2..3.0 (default: 1.0)
          --hover-delay <sec>   Long-hover duration over notch to widen (default: 1.2)
          --all-audio           React to all system audio even when Spotify is paused
          --demo                Preview visuals immediately without Spotify playing
          --pinned              Start locked in full screen
          --boring-companion    Auto-activate only while BoringNotch is open
          --quiet, -q           Suppress live terminal status telemetry
          --help, -h            Show this help message
        """)
        exit(0)
    }
}
