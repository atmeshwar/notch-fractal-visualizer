import Foundation
import CoreAudio
import Accelerate
import os

struct AudioFeatures {
    // Musical Tune (Shape)
    var dominantFrequency: Double = 440.0
    var secondaryFrequency: Double = 220.0
    var melodyPitchNorm: Double = 0.5        // 0..1 log-pitch height of active melody
    var chromaAngle: Double = 0.0            // -pi..pi circular harmonic pitch-class angle (12-tone chroma)
    var harmonicTension: Double = 0.5        // 0..1 spectral richness / chord density
    var detectedNote: String = "A"

    // True Musical Volume (Size)
    var rms: Double = 0.0                    // normalized loudness
    var volumeLevel: Double = 0.0            // track-relative dynamic volume (quiet verse -> small, loud drop -> huge!)
    var bass: Double = 0.0
    var mid: Double = 0.0
    var treble: Double = 0.0

    // Live Tempo / Rhythm (Speed)
    var beatPulse: Double = 0.0              // 0..1 transient beat impulse
    var liveBPM: Double = 116.0              // real-time autocorrelation tempo estimate (70..175 BPM)
    var bpmConfidence: Double = 0.0          // 0..1 lock confidence
    var beatPhase: Double = 0.0              // 0..1 phase within current beat, advancing at liveBPM/60

    var spectrum: [Double] = Array(repeating: 0.0, count: 24)
    var hasLiveAudio: Bool = false
    var tapActive: Bool = false
    var statusMessage: String = "Initializing CoreAudio tap..."
}

final class AudioAnalyzer {
    // Upgraded to 2048-point FFT (~23.4 Hz bin spacing at 48 kHz) for crisp melody & chord chroma resolution
    private let fftSize = 2048
    private let log2n: vDSP_Length = 11
    private var fftSetup: FFTSetup?

    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var sampleRate: Double = 48000.0

    private var ringBuffer: [Float]
    private var ringWriteIndex: Int = 0
    private var receivedNonZeroFrames: Bool = false
    private var lastNonZeroTime: CFAbsoluteTime = 0
    private var lock = os_unfair_lock()

    private var hannWindow: [Float]
    private var prevMagnitudes: [Float]

    // Slow track-level peak for genuine dynamic range (so quiet parts stay small and drops swell huge!)
    private var fastAgcPeak: Double = 0.08
    private var trackPeakRef: Double = 0.14

    // Smoothed musical descriptors
    private var smoothFreq: Double = 440.0
    private var smoothSecFreq: Double = 220.0
    private var smoothPitchNorm: Double = 0.5
    private var smoothChromaCos: Double = 1.0
    private var smoothChromaSin: Double = 0.0
    private var smoothTension: Double = 0.45
    private var detectedNote: String = "A"

    private var smoothRMS: Double = 0.0
    private var smoothVolume: Double = 0.0
    private var smoothBass: Double = 0.0
    private var smoothMid: Double = 0.0
    private var smoothTreble: Double = 0.0
    private var beatPulse: Double = 0.0
    private var smoothSpectrum: [Double] = Array(repeating: 0.0, count: 24)

    // Real-time Live BPM tracker (6-second rolling onset envelope at 60 Hz -> autocorrelation over 70..175 BPM)
    private let onsetRateHz: Double = 60.0
    private let onsetCapacity: Int = 360 // 6.0 seconds
    private var onsetHistory: [Double] = []
    private var onsetAccumDT: Double = 0.0
    private var onsetAccumVal: Double = 0.0
    private var onsetAccumCount: Int = 0
    private var bpmEvalAccumDT: Double = 0.0
    private var smoothBPM: Double = 116.0
    private var bpmConfidence: Double = 0.0
    private var beatPhase: Double = 0.0
    private var recentOnsetAvg: Double = 0.02

    private static let noteNames = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]

    private(set) var tapActive: Bool = false
    private(set) var statusMessage: String = "Starting audio tap..."

    init() {
        ringBuffer = Array(repeating: 0.0, count: fftSize * 2)
        hannWindow = Array(repeating: 0.0, count: fftSize)
        prevMagnitudes = Array(repeating: 0.0, count: fftSize / 2)
        onsetHistory.reserveCapacity(onsetCapacity)
        vDSP_hann_window(&hannWindow, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))
    }

    deinit {
        stop()
        if let setup = fftSetup {
            vDSP_destroy_fftsetup(setup)
        }
    }

    /// Call when Spotify switches tracks so the live BPM & track loudness reference adapt immediately to the new song.
    func resetTrackTrackers() {
        onsetHistory.removeAll(keepingCapacity: true)
        bpmConfidence = 0.0
        bpmEvalAccumDT = 0.0
        trackPeakRef = 0.14
        recentOnsetAvg = 0.02
    }

    func start() {
        stop()
        if #available(macOS 14.2, *) {
            startCoreAudioTap()
        } else {
            statusMessage = "CoreAudio Process Tap requires macOS 14.2+"
            tapActive = false
        }
    }

    @available(macOS 14.2, *)
    private func startCoreAudioTap() {
        let tapDesc = CATapDescription(monoGlobalTapButExcludeProcesses: [])
        tapDesc.name = "NotchCymaticsAudioTap"
        tapDesc.uuid = UUID()
        tapDesc.muteBehavior = .unmuted
        tapDesc.isPrivate = true

        var newTapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &newTapID)
        guard tapStatus == noErr, newTapID != kAudioObjectUnknown else {
            statusMessage = "Audio tap unavailable (err \(tapStatus)) — grant System Audio Recording permission"
            tapActive = false
            return
        }
        tapID = newTapID

        var tapUID = tapDesc.uuid.uuidString
        var cfTapUID: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(tapID, &uidAddr, 0, nil, &uidSize, &cfTapUID) == noErr,
           let str = cfTapUID?.takeRetainedValue() as String?, !str.isEmpty {
            tapUID = str
        }

        let aggUID = "com.notchfractal.app.agg.\(UUID().uuidString)"
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "NotchCymaticsTapDevice",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: true
                ]
            ]
        ]

        var newAggID: AudioObjectID = kAudioObjectUnknown
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &newAggID)
        guard aggStatus == noErr, newAggID != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
            statusMessage = "Aggregate device creation failed (err \(aggStatus))"
            tapActive = false
            return
        }
        aggregateDeviceID = newAggID

        var nominalRate: Float64 = 48000.0
        var propSize = UInt32(MemoryLayout<Float64>.size)
        var rateAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(aggregateDeviceID, &rateAddr, 0, nil, &propSize, &nominalRate) == noErr,
           nominalRate >= 8000.0 {
            sampleRate = nominalRate
        }

        let ioQueue = DispatchQueue(label: "com.notchfractal.app.audio", qos: .userInteractive)
        var procID: AudioDeviceIOProcID?
        let createStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateDeviceID, ioQueue) {
            [weak self] _, inInputData, _, _, _ in
            guard let self = self else { return }
            self.handleAudioInput(inInputData)
        }

        guard createStatus == noErr, let validProcID = procID else {
            stop()
            statusMessage = "IOProc setup failed (err \(createStatus))"
            return
        }
        ioProcID = validProcID

        let startStatus = AudioDeviceStart(aggregateDeviceID, validProcID)
        guard startStatus == noErr else {
            stop()
            statusMessage = "AudioDeviceStart failed (err \(startStatus))"
            return
        }

        tapActive = true
        statusMessage = "Live CoreAudio tap active (\(Int(sampleRate)) Hz)"
    }

    private func handleAudioInput(_ bufferListPtr: UnsafePointer<AudioBufferList>) {
        let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferListPtr))
        guard let firstBuffer = bufferList.first, let rawPtr = firstBuffer.mData else { return }

        let channelCount = max(1, Int(firstBuffer.mNumberChannels))
        let totalFloats = Int(firstBuffer.mDataByteSize) / MemoryLayout<Float>.size
        let frameCount = totalFloats / channelCount
        if frameCount <= 0 { return }

        let samples = rawPtr.assumingMemoryBound(to: Float.self)
        var peakAbs: Float = 0.0

        os_unfair_lock_lock(&lock)
        let cap = ringBuffer.count
        var idx = ringWriteIndex
        if channelCount == 1 {
            for f in 0..<frameCount {
                let s = samples[f]
                let a = abs(s)
                if a > peakAbs { peakAbs = a }
                ringBuffer[idx] = s
                idx = (idx + 1) % cap
            }
        } else {
            let invCh = 1.0 / Float(channelCount)
            for f in 0..<frameCount {
                var sum: Float = 0.0
                let base = f * channelCount
                for c in 0..<channelCount {
                    sum += samples[base + c]
                }
                let mono = sum * invCh
                let a = abs(mono)
                if a > peakAbs { peakAbs = a }
                ringBuffer[idx] = mono
                idx = (idx + 1) % cap
            }
        }
        ringWriteIndex = idx
        if peakAbs > 1e-5 {
            receivedNonZeroFrames = true
            lastNonZeroTime = CFAbsoluteTimeGetCurrent()
        }
        os_unfair_lock_unlock(&lock)
    }

    func stop() {
        if let proc = ioProcID, aggregateDeviceID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateDeviceID, proc)
            AudioDeviceDestroyIOProcID(aggregateDeviceID, proc)
            ioProcID = nil
        }
        if aggregateDeviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            if #available(macOS 14.2, *) {
                AudioHardwareDestroyProcessTap(tapID)
            }
            tapID = kAudioObjectUnknown
        }
        tapActive = false
    }

    func sampleFeatures(dt: Double, fallbackActive: Bool, fallbackSeed: Int, time: Double) -> AudioFeatures {
        var frame = Array(repeating: Float(0.0), count: fftSize)
        var hasRecentLiveAudio = false

        os_unfair_lock_lock(&lock)
        let cap = ringBuffer.count
        let endIdx = ringWriteIndex
        let startIdx = (endIdx - fftSize + cap) % cap
        if startIdx + fftSize <= cap {
            for i in 0..<fftSize {
                frame[i] = ringBuffer[startIdx + i]
            }
        } else {
            let firstPart = cap - startIdx
            for i in 0..<firstPart {
                frame[i] = ringBuffer[startIdx + i]
            }
            for i in 0..<(fftSize - firstPart) {
                frame[firstPart + i] = ringBuffer[i]
            }
        }
        hasRecentLiveAudio = receivedNonZeroFrames && (CFAbsoluteTimeGetCurrent() - lastNonZeroTime < 2.5)
        os_unfair_lock_unlock(&lock)

        if hasRecentLiveAudio, let setup = fftSetup {
            return analyzeLiveFrame(frame: &frame, setup: setup, dt: dt)
        }

        if fallbackActive {
            return synthesizeMusicalFallback(dt: dt, seed: fallbackSeed, time: time)
        }

        let decay = exp(-dt * 6.0)
        smoothRMS *= decay
        smoothVolume *= decay
        smoothBass *= decay
        smoothMid *= decay
        smoothTreble *= decay
        beatPulse *= exp(-dt * 9.0)
        for i in 0..<smoothSpectrum.count { smoothSpectrum[i] *= decay }

        return AudioFeatures(
            dominantFrequency: smoothFreq,
            secondaryFrequency: smoothSecFreq,
            melodyPitchNorm: smoothPitchNorm,
            chromaAngle: atan2(smoothChromaSin, smoothChromaCos),
            harmonicTension: smoothTension,
            detectedNote: detectedNote,
            rms: smoothRMS,
            volumeLevel: smoothVolume,
            bass: smoothBass,
            mid: smoothMid,
            treble: smoothTreble,
            beatPulse: beatPulse,
            liveBPM: smoothBPM,
            bpmConfidence: bpmConfidence,
            beatPhase: beatPhase,
            spectrum: smoothSpectrum,
            hasLiveAudio: false,
            tapActive: tapActive,
            statusMessage: statusMessage
        )
    }

    private func analyzeLiveFrame(frame: inout [Float], setup: FFTSetup, dt: Double) -> AudioFeatures {
        // 1. Real-time loudness (RMS) with BOTH fast envelope & slow track-level reference
        //    so Volume -> Size genuinely shrinks on quiet verses and swells huge on loud choruses/drops!
        var rawRMS: Float = 0.0
        vDSP_rmsqv(frame, 1, &rawRMS, vDSP_Length(fftSize))
        let rawD = Double(rawRMS)

        if rawD > fastAgcPeak {
            fastAgcPeak = fastAgcPeak * 0.85 + rawD * 0.15
        } else {
            fastAgcPeak = max(0.035, fastAgcPeak * exp(-dt * 0.25))
        }
        let normRMS = min(1.0, max(0.0, rawD / max(0.035, fastAgcPeak)))

        // Slow track-level peak (decays gently over ~14 seconds, preserving real verse-vs-chorus volume contrast)
        if rawD > trackPeakRef {
            trackPeakRef = trackPeakRef * 0.78 + rawD * 0.22
        } else {
            trackPeakRef = max(0.06, trackPeakRef * exp(-dt * 0.07))
        }
        // Perceptual loudness curve (dB-like sqrt/pow compression without erasing dynamics)
        let dynamicVol = min(1.0, max(0.0, pow(rawD / max(0.06, trackPeakRef * 0.92), 0.78)))

        // 2. 2048-point Hann-windowed FFT
        vDSP_vmul(frame, 1, hannWindow, 1, &frame, 1, vDSP_Length(fftSize))

        let halfN = fftSize / 2
        var real = Array(repeating: Float(0.0), count: halfN)
        var imag = Array(repeating: Float(0.0), count: halfN)
        var magnitudes = Array(repeating: Float(0.0), count: halfN)

        real.withUnsafeMutableBufferPointer { realBuf in
            imag.withUnsafeMutableBufferPointer { imagBuf in
                var splitComplex = DSPSplitComplex(realp: realBuf.baseAddress!, imagp: imagBuf.baseAddress!)
                frame.withUnsafeBytes { rawBytes in
                    let complexPtr = rawBytes.bindMemory(to: DSPComplex.self)
                    vDSP_ctoz(complexPtr.baseAddress!, 2, &splitComplex, 1, vDSP_Length(halfN))
                }
                vDSP_fft_zrip(setup, &splitComplex, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvabs(&splitComplex, 1, &magnitudes, 1, vDSP_Length(halfN))
            }
        }

        let scale = 1.0 / Float(fftSize)
        vDSP_vsmul(magnitudes, 1, [scale], &magnitudes, 1, vDSP_Length(halfN))

        let binHz = sampleRate / Double(fftSize)

        // 3. Band energies, 12-tone musical chromagram (TUNE), and percussive spectral flux (BPM)
        var bassSum = 0.0, bassCount = 0.0
        var midSum = 0.0, midCount = 0.0
        var trebleSum = 0.0, trebleCount = 0.0
        var lowFlux = 0.0
        var highFlux = 0.0

        var chroma = Array(repeating: 0.0, count: 12)
        var chromaTotal = 0.0

        var peakBin = 6
        var peakVal = 0.0
        var secondBin = 12
        var secondVal = 0.0
        var weightedPitchNum = 0.0
        var weightedPitchDen = 0.0

        let maxAnalysisBin = min(halfN - 1, Int(12500.0 / binHz))
        let maxMelodyBin = min(halfN - 2, Int(2200.0 / binHz))

        for b in 1..<maxAnalysisBin {
            let hz = Double(b) * binHz
            let m = Double(magnitudes[b])
            let prev = Double(prevMagnitudes[b])
            let diff = m - prev
            if diff > 0 {
                if hz >= 35.0 && hz <= 380.0 {
                    lowFlux += diff * 1.4
                } else if hz > 380.0 && hz <= 6000.0 {
                    highFlux += diff * 0.55
                }
            }

            if hz >= 24 && hz < 260 {
                bassSum += m; bassCount += 1
            } else if hz >= 260 && hz < 2200 {
                midSum += m; midCount += 1
            } else if hz >= 2200 && hz < 12000 {
                trebleSum += m; trebleCount += 1
            }

            // 12-tone Musical Chromagram across C2 (65 Hz) .. C7 (2093 Hz)
            if hz >= 65.0 && hz <= 2093.0 && m > 1e-5 {
                let midi = 69.0 + 12.0 * log2(hz / 440.0)
                let pc = ((Int(midi.rounded()) % 12) + 12) % 12
                // Favor vocal / melody / harmony range (140 Hz .. 1800 Hz)
                let melodicWeight = (hz >= 140.0 && hz <= 1800.0) ? 1.35 : 0.72
                let power = m * m * melodicWeight
                chroma[pc] += power
                chromaTotal += power
            }

            if b >= 3 && b <= maxMelodyBin {
                let melodicWeight = (hz >= 130.0 && hz <= 1700.0) ? 1.25 : 0.72
                let score = m * melodicWeight
                if score > peakVal {
                    secondVal = peakVal
                    secondBin = peakBin
                    peakVal = score
                    peakBin = b
                } else if score > secondVal && abs(b - peakBin) > 3 {
                    secondVal = score
                    secondBin = b
                }
                if hz >= 75.0 {
                    let logPitch = log2(hz)
                    weightedPitchNum += logPitch * m * m
                    weightedPitchDen += m * m
                }
            }
        }
        prevMagnitudes = magnitudes

        // Parabolic peak interpolation for smooth melody pitch tracking
        var interpPeakHz = Double(peakBin) * binHz
        if peakBin > 1 && peakBin < halfN - 1 {
            let alpha = Double(magnitudes[peakBin - 1])
            let beta = Double(magnitudes[peakBin])
            let gamma = Double(magnitudes[peakBin + 1])
            let denom = alpha - 2.0 * beta + gamma
            if abs(denom) > 1e-7 {
                let p = 0.5 * (alpha - gamma) / denom
                interpPeakHz = (Double(peakBin) + max(-0.5, min(0.5, p))) * binHz
            }
        }

        let avgLogPitch = weightedPitchDen > 1e-10 ? (weightedPitchNum / weightedPitchDen) : log2(max(80.0, interpPeakHz))
        let centroidHz = pow(2.0, avgLogPitch)
        let blendedMelodyHz = max(55.0, min(2000.0, interpPeakHz * 0.55 + centroidHz * 0.45))
        let secHz = max(55.0, min(2000.0, Double(secondBin) * binHz))
        let pitchNorm = min(1.0, max(0.0, (log2(blendedMelodyHz) - log2(80.0)) / (log2(1600.0) - log2(80.0))))

        // Circular mean over the 12 pitch classes (C -> B) for smooth, musical tune-driven shape morphing!
        var cCos = 0.0
        var cSin = 0.0
        var topPC = 0
        var topPCVal = 0.0
        var activeBins = 0.0
        if chromaTotal > 1e-10 {
            for pc in 0..<12 {
                let w = chroma[pc] / chromaTotal
                let ang = Double(pc) * (2.0 * .pi / 12.0)
                cCos += cos(ang) * w
                cSin += sin(ang) * w
                if chroma[pc] > topPCVal {
                    topPCVal = chroma[pc]
                    topPC = pc
                }
                if w > 0.09 { activeBins += 1.0 }
            }
            detectedNote = Self.noteNames[topPC]
        }
        // Harmonic richness / chord density (single pure note -> 0.15, rich full chord -> 0.85)
        let tension = min(1.0, max(0.0, activeBins / 6.0))

        // 4. Band levels & onset beat detection
        let normBass = min(1.0, (bassCount > 0 ? bassSum / bassCount : 0.0) / max(0.015, fastAgcPeak * 0.62))
        let normMid = min(1.0, (midCount > 0 ? midSum / midCount : 0.0) / max(0.012, fastAgcPeak * 0.40))
        let normTreble = min(1.0, (trebleCount > 0 ? trebleSum / trebleCount : 0.0) / max(0.008, fastAgcPeak * 0.20))

        let onsetVal = lowFlux * 0.72 + highFlux * 0.28
        recentOnsetAvg = recentOnsetAvg * 0.96 + onsetVal * 0.04
        let normOnset = min(1.0, onsetVal / max(0.02, recentOnsetAvg * 2.4))

        let isBeatHit = (normOnset > 0.56 && beatPulse < 0.48)
        if normOnset > 0.44 {
            beatPulse = max(beatPulse, min(1.0, normOnset * 1.12))
        }
        beatPulse *= exp(-dt * 8.5)

        // 5. Real-Time Autocorrelation BPM Tracker + Phase-Locked Beat Clock!
        updateLiveBPM(onsetVal: onsetVal, dt: dt, isBeatHit: isBeatHit)

        // 6. Smooth envelopes
        let fastAlpha = 1.0 - exp(-dt * 15.0)
        let volAlpha = 1.0 - exp(-dt * 9.5)
        let tuneAlpha = 1.0 - exp(-dt * 5.2)

        smoothFreq += (blendedMelodyHz - smoothFreq) * tuneAlpha
        smoothSecFreq += (secHz - smoothSecFreq) * tuneAlpha
        smoothPitchNorm += (pitchNorm - smoothPitchNorm) * tuneAlpha
        if chromaTotal > 1e-10 {
            smoothChromaCos += (cCos - smoothChromaCos) * tuneAlpha
            smoothChromaSin += (cSin - smoothChromaSin) * tuneAlpha
        }
        smoothTension += (tension - smoothTension) * tuneAlpha

        smoothRMS += (normRMS - smoothRMS) * fastAlpha
        smoothVolume += (dynamicVol - smoothVolume) * volAlpha
        smoothBass += (normBass - smoothBass) * fastAlpha
        smoothMid += (normMid - smoothMid) * fastAlpha
        smoothTreble += (normTreble - smoothTreble) * fastAlpha

        // 24 log-spaced spectrum bars
        let minLog = log2(35.0)
        let maxLog = log2(6000.0)
        for i in 0..<24 {
            let f0 = pow(2.0, minLog + (maxLog - minLog) * Double(i) / 24.0)
            let f1 = pow(2.0, minLog + (maxLog - minLog) * Double(i + 1) / 24.0)
            let b0 = max(1, Int(f0 / binHz))
            let b1 = min(halfN - 1, max(b0 + 1, Int(f1 / binHz)))
            var sum = 0.0
            for b in b0..<b1 { sum += Double(magnitudes[b]) }
            let avg = sum / Double(b1 - b0)
            let barNorm = min(1.0, pow(avg / max(0.01, fastAgcPeak * 0.45), 0.72))
            smoothSpectrum[i] += (barNorm - smoothSpectrum[i]) * fastAlpha
        }

        let bpmRounded = Int(smoothBPM.rounded())
        return AudioFeatures(
            dominantFrequency: smoothFreq,
            secondaryFrequency: smoothSecFreq,
            melodyPitchNorm: smoothPitchNorm,
            chromaAngle: atan2(smoothChromaSin, smoothChromaCos),
            harmonicTension: smoothTension,
            detectedNote: detectedNote,
            rms: smoothRMS,
            volumeLevel: smoothVolume,
            bass: smoothBass,
            mid: smoothMid,
            treble: smoothTreble,
            beatPulse: beatPulse,
            liveBPM: smoothBPM,
            bpmConfidence: bpmConfidence,
            beatPhase: beatPhase,
            spectrum: smoothSpectrum,
            hasLiveAudio: true,
            tapActive: tapActive,
            statusMessage: "Live FFT · \(bpmRounded) BPM · Note \(detectedNote)"
        )
    }

    /// Estimates the song's live BPM (70..175 BPM) from the rolling 6-second onset envelope
    /// via autocorrelation + octave reinforcement, and advances a phase-locked musical beat clock.
    private func updateLiveBPM(onsetVal: Double, dt: Double, isBeatHit: Bool) {
        // Advance phase-locked beat clock strictly at `smoothBPM / 60.0` beats per second!
        let beatsPerSec = smoothBPM / 60.0
        beatPhase = (beatPhase + dt * beatsPerSec).truncatingRemainder(dividingBy: 1.0)

        // Gentle phase pull toward real detected downbeat/kick transients so visual motion locks tight onto the groove!
        if isBeatHit {
            let phaseErr = (beatPhase < 0.5) ? -beatPhase : (1.0 - beatPhase)
            beatPhase = (beatPhase + phaseErr * 0.16 + 1.0).truncatingRemainder(dividingBy: 1.0)
        }

        // Resample onset strength cleanly onto a fixed 60 Hz grid
        onsetAccumDT += dt
        onsetAccumVal += onsetVal
        onsetAccumCount += 1

        let stepInterval = 1.0 / onsetRateHz
        if onsetAccumDT >= stepInterval {
            let avgOnset = onsetAccumVal / Double(max(1, onsetAccumCount))
            onsetHistory.append(avgOnset)
            if onsetHistory.count > onsetCapacity {
                onsetHistory.removeFirst(onsetHistory.count - onsetCapacity)
            }
            onsetAccumDT = onsetAccumDT.truncatingRemainder(dividingBy: stepInterval)
            onsetAccumVal = 0.0
            onsetAccumCount = 0
        }

        // Re-evaluate live BPM every 0.45 seconds once we have at least 2.2s of audio
        bpmEvalAccumDT += dt
        guard bpmEvalAccumDT >= 0.45, onsetHistory.count >= 132 else { return }
        bpmEvalAccumDT = 0.0

        let n = onsetHistory.count
        var mean = 0.0
        for v in onsetHistory { mean += v }
        mean /= Double(n)

        var centered = [Double](repeating: 0.0, count: n)
        var energy = 0.0
        for i in 0..<n {
            let c = onsetHistory[i] - mean
            centered[i] = c
            energy += c * c
        }
        guard energy > 1e-7 else { return }

        // Evaluate candidate tempos 70..175 BPM
        var bestBPM = smoothBPM
        var bestScore = -1.0
        var totalScore = 0.0
        var evalCount = 0.0

        for bpmInt in 70...175 {
            let bpm = Double(bpmInt)
            let lag1 = Int(((60.0 / bpm) * onsetRateHz).rounded())
            guard lag1 >= 18 && lag1 < n - 24 else { continue }

            var r1 = 0.0
            let limit1 = n - lag1
            for i in 0..<limit1 {
                r1 += centered[i] * centered[i + lag1]
            }
            r1 /= Double(limit1)

            // 2-beat harmonic reinforcement (strongly favors the true tempo over spurious noise lags)
            var r2 = 0.0
            let lag2 = lag1 * 2
            if lag2 < n - 16 {
                let limit2 = n - lag2
                for i in 0..<limit2 {
                    r2 += centered[i] * centered[i + lag2]
                }
                r2 /= Double(limit2)
            }

            let rawCorr = max(0.0, r1 + 0.55 * max(0.0, r2))

            // Gentle perceptual tempo prior centered at 118 BPM (prevents double-time/half-time octave flipping)
            let z = (bpm - 118.0) / 42.0
            let prior = 0.72 + 0.28 * exp(-0.5 * z * z)
            // Mild continuity preference near current locked BPM to avoid jumpy glitches
            let contZ = (bpm - smoothBPM) / 22.0
            let continuity = 1.0 + (bpmConfidence * 0.18 * exp(-0.5 * contZ * contZ))

            let score = rawCorr * prior * continuity
            totalScore += score
            evalCount += 1.0
            if score > bestScore {
                bestScore = score
                bestBPM = bpm
            }
        }

        let avgScore = evalCount > 0 ? totalScore / evalCount : 1e-6
        let peakRatio = bestScore / max(1e-9, avgScore)
        let conf = min(1.0, max(0.0, (peakRatio - 1.35) / 2.2))
        bpmConfidence = bpmConfidence * 0.7 + conf * 0.3

        if conf > 0.15 {
            // Fast initial lock when confidence is low, silky smooth tracking once locked!
            let alpha = (bpmConfidence < 0.45) ? 0.35 : 0.18
            smoothBPM += (bestBPM - smoothBPM) * alpha
        }
    }

    private func synthesizeMusicalFallback(dt: Double, seed: Int, time: Double) -> AudioFeatures {
        let bpm = 96.0 + Double(abs(seed) % 36)
        smoothBPM = bpm
        bpmConfidence = 0.9
        let beatPos = time * (bpm / 60.0)
        let beatFrac = beatPos - floor(beatPos)
        beatPhase = beatFrac
        let kick = exp(-beatFrac * 7.5)

        let phrase = sin(time * 0.35 + Double(seed % 7)) * 0.5 + 0.5
        let targetFreq = 180.0 + phrase * 520.0 + sin(time * 1.4) * 110.0
        let targetSec = max(60.0, targetFreq * 0.5)

        let alpha = 1.0 - exp(-dt * 8.0)
        smoothFreq += (targetFreq - smoothFreq) * alpha
        smoothSecFreq += (targetSec - smoothSecFreq) * alpha
        smoothPitchNorm += (phrase - smoothPitchNorm) * alpha
        let synthChromaAngle = (time * 0.45).truncatingRemainder(dividingBy: 2.0 * .pi) - .pi
        smoothChromaCos = cos(synthChromaAngle)
        smoothChromaSin = sin(synthChromaAngle)
        detectedNote = Self.noteNames[abs(Int((phrase * 12.0).rounded())) % 12]

        let volWave = 0.32 + 0.45 * (0.5 + 0.5 * sin(time * 0.25)) + kick * 0.22
        smoothRMS += ((0.42 + kick * 0.42) - smoothRMS) * alpha
        smoothVolume += (min(1.0, volWave) - smoothVolume) * alpha
        smoothBass += ((0.25 + kick * 0.72) - smoothBass) * alpha
        smoothMid += ((0.35 + phrase * 0.45) - smoothMid) * alpha
        smoothTreble += ((0.25 + 0.35 * abs(sin(time * 3.7))) - smoothTreble) * alpha
        beatPulse = kick

        for i in 0..<24 {
            let x = Double(i) / 23.0
            let wave = max(0.06, (1.0 - x * 0.55) * (0.28 + kick * 0.55 * exp(-x * 2.2) + 0.25 * abs(sin(time * 3.1 + Double(i) * 0.45))))
            smoothSpectrum[i] += (min(1.0, wave) - smoothSpectrum[i]) * alpha
        }

        return AudioFeatures(
            dominantFrequency: smoothFreq,
            secondaryFrequency: smoothSecFreq,
            melodyPitchNorm: smoothPitchNorm,
            chromaAngle: synthChromaAngle,
            harmonicTension: 0.5,
            detectedNote: detectedNote,
            rms: smoothRMS,
            volumeLevel: smoothVolume,
            bass: smoothBass,
            mid: smoothMid,
            treble: smoothTreble,
            beatPulse: beatPulse,
            liveBPM: smoothBPM,
            bpmConfidence: bpmConfidence,
            beatPhase: beatPhase,
            spectrum: smoothSpectrum,
            hasLiveAudio: false,
            tapActive: tapActive,
            statusMessage: tapActive
                ? "Waiting for System Audio Recording permission (preview \(Int(bpm)) BPM)"
                : statusMessage
        )
    }
}
