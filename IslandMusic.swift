import Accelerate
import AppKit
import AudioToolbox
import Combine
import CoreAudio
import Security
import SwiftUI

// MARK: - Screen & Notch Metrics

struct NotchMetrics: Equatable {
    var hasNotch: Bool = true
    var notchWidth: CGFloat = 185
    var notchHeight: CGFloat = 32

    var topPillTopPadding: CGFloat {
        hasNotch ? notchHeight + 6 : 4
    }

    var compactWidth: CGFloat {
        hasNotch ? max(276, notchWidth + 92) : 186
    }

    var compactHoverWidth: CGFloat {
        hasNotch ? compactWidth + 12 : compactWidth + 8
    }

    var compactHeight: CGFloat {
        hasNotch ? notchHeight : 28
    }

    static func measure(for screen: NSScreen) -> NotchMetrics {
        let safeTop = screen.safeAreaInsets.top
        let hasNotch = safeTop > 0
        if hasNotch,
           let left = screen.auxiliaryTopLeftArea,
           let right = screen.auxiliaryTopRightArea {
            let width = max(140, right.minX - left.maxX)
            return NotchMetrics(hasNotch: true, notchWidth: width, notchHeight: max(30, safeTop))
        }
        return NotchMetrics(hasNotch: false, notchWidth: 0, notchHeight: 0)
    }
}

// MARK: - Live Audio Output Device Monitor (CoreAudio)

struct AudioOutputInfo: Equatable {
    var name: String = "MacBook"
    var symbolName: String = "laptopcomputer"
}

final class AudioOutputMonitor {
    private var listenerBlock: AudioObjectPropertyListenerBlock?
    private var onChange: (AudioOutputInfo) -> Void

    init(onChange: @escaping (AudioOutputInfo) -> Void) {
        self.onChange = onChange
        onChange(Self.currentOutput())
        startListening()
    }

    deinit {
        stopListening()
    }

    private func startListening() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            let info = Self.currentOutput()
            DispatchQueue.main.async {
                self?.onChange(info)
            }
        }
        listenerBlock = block
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
    }

    private func stopListening() {
        guard let block = listenerBlock else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
        listenerBlock = nil
    }

    static func currentOutput() -> AudioOutputInfo {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr, 0, nil, &size, &deviceID
        )
        guard status == noErr, deviceID != 0 else {
            return AudioOutputInfo(name: "MacBook Speakers", symbolName: "laptopcomputer")
        }

        // Read device name safely via Unmanaged<CFString>
        var unmanagedName: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let nameStatus = AudioObjectGetPropertyData(deviceID, &nameAddr, 0, nil, &nameSize, &unmanagedName)
        let deviceName: String = (nameStatus == noErr ? unmanagedName?.takeRetainedValue() as String? : nil) ?? "MacBook Speakers"

        // Read transport type
        var transport: UInt32 = 0
        var tSize = UInt32(MemoryLayout<UInt32>.size)
        var tAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectGetPropertyData(deviceID, &tAddr, 0, nil, &tSize, &transport)

        let lower = deviceName.lowercased()
        let symbol: String
        if lower.contains("airpods max") {
            symbol = "airpodsmax"
        } else if lower.contains("airpods pro") {
            symbol = "airpodspro"
        } else if lower.contains("airpods") {
            symbol = "airpods"
        } else if transport == kAudioDeviceTransportTypeAirPlay || lower.contains("homepod") {
            symbol = "airplayaudio"
        } else if transport == kAudioDeviceTransportTypeHDMI || transport == kAudioDeviceTransportTypeDisplayPort {
            symbol = "display"
        } else if transport == kAudioDeviceTransportTypeBluetooth
                    || transport == kAudioDeviceTransportTypeBluetoothLE
                    || lower.contains("headphone")
                    || lower.contains("наушник")
                    || lower.contains("beats")
                    || lower.contains("buds")
                    || lower.contains("sony")
                    || lower.contains("bose")
                    || lower.contains("jbl")
                    || lower.contains("marshall") {
            symbol = "headphones"
        } else if transport == kAudioDeviceTransportTypeBuiltIn
                    || lower.contains("macbook")
                    || lower.contains("динамики")
                    || lower.contains("speakers") {
            symbol = "laptopcomputer"
        } else {
            symbol = "hifispeaker.fill"
        }

        return AudioOutputInfo(name: deviceName, symbolName: symbol)
    }
}

// MARK: - Real-Time Audio Spectrum Analyzer (CoreAudio Process Tap + vDSP FFT)

final class RealTimeAudioSpectrum {
    private let fftSize = 512
    private let log2n: vDSP_Length = 9 // 2^9 = 512
    private var fftSetup: FFTSetup?
    private var hannWindow: [Float]
    private var ringBuffer: [Float]
    private var ringIndex = 0
    private var smoothedBands: [Float] = Array(repeating: 0, count: 6)
    private var lastNonZeroAt = Date.distantPast
    private let lock = NSLock()

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioDeviceID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var uiTimer: Timer?
    private var isRunning = false

    private let onUpdate: ([CGFloat], Bool) -> Void

    init(onUpdate: @escaping ([CGFloat], Bool) -> Void) {
        self.onUpdate = onUpdate
        self.hannWindow = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&self.hannWindow, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        self.ringBuffer = [Float](repeating: 0, count: fftSize)
        self.fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))
    }

    deinit {
        stop()
        if let setup = fftSetup {
            vDSP_destroy_fftsetup(setup)
        }
    }

    func start() {
        guard !isRunning else { return }
        guard #available(macOS 14.2, *) else { return }

        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        tapDesc.muteBehavior = .unmuted
        tapDesc.isPrivate = true

        var createdTapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &createdTapID)
        guard tapStatus == noErr, createdTapID != kAudioObjectUnknown else { return }

        var unmanagedUID: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let uidStatus = AudioObjectGetPropertyData(createdTapID, &uidAddr, 0, nil, &uidSize, &unmanagedUID)
        guard uidStatus == noErr, let tapUID = unmanagedUID?.takeRetainedValue() as String?, !tapUID.isEmpty else {
            AudioHardwareDestroyProcessTap(createdTapID)
            return
        }

        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "IslandMusicSpectrumTap",
            kAudioAggregateDeviceUIDKey: "io.github.sodik4647.musicnotch.spectrum.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: true
                ]
            ],
            kAudioAggregateDeviceTapAutoStartKey: true
        ]

        var createdAggID = AudioDeviceID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &createdAggID)
        guard aggStatus == noErr, createdAggID != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(createdTapID)
            return
        }

        var createdProcID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&createdProcID, createdAggID, nil) { [weak self] _, inInputData, _, _, _ in
            self?.ingestAudio(inInputData)
        }
        guard ioStatus == noErr, let procID = createdProcID else {
            AudioHardwareDestroyAggregateDevice(createdAggID)
            AudioHardwareDestroyProcessTap(createdTapID)
            return
        }

        let startStatus = AudioDeviceStart(createdAggID, procID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(createdAggID, procID)
            AudioHardwareDestroyAggregateDevice(createdAggID)
            AudioHardwareDestroyProcessTap(createdTapID)
            return
        }

        tapID = createdTapID
        aggregateID = createdAggID
        ioProcID = procID
        isRunning = true

        // ~24 Hz UI update timer (smooth & low CPU)
        uiTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 24.0, repeats: true) { [weak self] _ in
            self?.computeAndPublish()
        }
    }

    func stop() {
        uiTimer?.invalidate()
        uiTimer = nil
        if let proc = ioProcID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, proc)
            AudioDeviceDestroyIOProcID(aggregateID, proc)
        }
        ioProcID = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioDeviceID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            if #available(macOS 14.2, *) {
                AudioHardwareDestroyProcessTap(tapID)
            }
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        isRunning = false
        lock.lock()
        smoothedBands = Array(repeating: 0, count: 6)
        ringBuffer = [Float](repeating: 0, count: fftSize)
        ringIndex = 0
        lock.unlock()
    }

    func restart() {
        guard isRunning else { return }
        stop()
        start()
    }

    private func ingestAudio(_ inputData: UnsafePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        guard let firstBuf = buffers.first,
              let rawPtr = firstBuf.mData else { return }
        let sampleCount = Int(firstBuf.mDataByteSize) / MemoryLayout<Float>.size
        guard sampleCount > 0 else { return }
        let floats = rawPtr.assumingMemoryBound(to: Float.self)
        let channels = max(1, Int(firstBuf.mNumberChannels))

        lock.lock()
        let n = fftSize
        var idx = ringIndex
        var maxAmp: Float = 0
        var i = 0
        while i < sampleCount {
            // Mix down interleaved channels to mono
            var sample: Float = 0
            for ch in 0..<channels where i + ch < sampleCount {
                sample += floats[i + ch]
            }
            sample /= Float(channels)
            let absS = abs(sample)
            if absS > maxAmp { maxAmp = absS }
            ringBuffer[idx] = sample
            idx = (idx + 1) % n
            i += channels
        }
        ringIndex = idx
        if maxAmp > 0.0005 {
            lastNonZeroAt = Date()
        }
        lock.unlock()
    }

    private func computeAndPublish() {
        guard let setup = fftSetup else { return }
        var samples = [Float](repeating: 0, count: fftSize)
        let hasSignal: Bool

        lock.lock()
        let idx = ringIndex
        for i in 0..<fftSize {
            samples[i] = ringBuffer[(idx + i) % fftSize]
        }
        hasSignal = Date().timeIntervalSince(lastNonZeroAt) < 1.2
        lock.unlock()

        guard hasSignal else {
            onUpdate(Array(repeating: 0, count: 6), false)
            return
        }

        // Apply Hann window
        vDSP_vmul(samples, 1, hannWindow, 1, &samples, 1, vDSP_Length(fftSize))

        let half = fftSize / 2
        var real = [Float](repeating: 0, count: half)
        var imag = [Float](repeating: 0, count: half)
        var magnitudes = [Float](repeating: 0, count: half)

        real.withUnsafeMutableBufferPointer { realBuf in
            imag.withUnsafeMutableBufferPointer { imagBuf in
                var split = DSPSplitComplex(realp: realBuf.baseAddress!, imagp: imagBuf.baseAddress!)
                samples.withUnsafeBufferPointer { sampleBuf in
                    sampleBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { complexPtr in
                        vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(half))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(half))
            }
        }

        // 6 musical logarithmic frequency bands across 256 FFT bins (~48kHz / 512 ≈ 93Hz per bin)
        let ranges: [Range<Int>] = [
            1..<3,     // Sub-bass & kick (~90–280 Hz)
            3..<6,     // Bass (~280–560 Hz)
            6..<12,    // Low-mid (~560–1.1 kHz)
            12..<24,   // Mid / vocals (~1.1–2.2 kHz)
            24..<52,   // Upper-mid (~2.2–4.8 kHz)
            52..<120   // Treble / hi-hats (~4.8–11 kHz)
        ]

        // Per-band perceptual tilt so highs & mids dance as lively as bass
        let gains: [Float] = [1.1, 1.35, 1.7, 2.2, 2.9, 3.8]
        var output = [CGFloat](repeating: 0, count: 6)

        for b in 0..<6 {
            let r = ranges[b]
            var sum: Float = 0
            for bin in r {
                sum += sqrtf(magnitudes[bin])
            }
            let avg = (sum / Float(r.count)) / Float(half)
            // Log compression for natural musical dynamics
            let scaled = log1pf(avg * gains[b] * 28.0) / log1pf(8.5)
            let clamped = min(1.0, max(0.0, scaled))
            // Fast attack, smooth decay
            let prev = smoothedBands[b]
            let coeff: Float = clamped > prev ? 0.62 : 0.24
            let smooth = prev + (clamped - prev) * coeff
            smoothedBands[b] = smooth
            output[b] = CGFloat(smooth)
        }

        onUpdate(output, true)
    }
}

// MARK: - Local Token Storage & Yandex Music Likes API

enum TokenStore {
    private static var tokenFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MusicNotch/yandex_token")
    }

    static func load() -> String? {
        guard let data = try? Data(contentsOf: tokenFileURL),
              let raw = String(data: data, encoding: .utf8),
              let token = extractToken(from: raw) else { return nil }
        return token
    }

    static func save(_ rawInput: String) -> String? {
        guard let token = extractToken(from: rawInput) else { return nil }
        let dir = tokenFileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data(token.utf8).write(to: tokenFileURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenFileURL.path)
            return token
        } catch {
            return nil
        }
    }

    static func delete() {
        try? FileManager.default.removeItem(at: tokenFileURL)
    }

    /// Accepts either a raw OAuth token or a full redirect URL containing `#access_token=...`
    static func extractToken(from input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let range = trimmed.range(of: "access_token=") {
            let after = trimmed[range.upperBound...]
            let token = after.split(whereSeparator: { $0 == "&" || $0 == "#" || $0.isWhitespace }).first
            if let token, !token.isEmpty {
                return String(token)
            }
        }
        if trimmed.hasPrefix("OAuth ") {
            return String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }
}

final class YandexMusicLikesClient {
    static let oauthURL = URL(string: "https://oauth.yandex.ru/authorize?response_type=token&client_id=23cabbbdc6cd418abb4b39c32c41195d")!

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        return URLSession(configuration: cfg)
    }()

    private var token: String?
    private var uid: Int?
    private(set) var login: String?
    private var likedTrackIDs: Set<String> = []
    private var trackIDCache: [String: String] = [:]
    private var failedSearchKeys: Set<String> = []
    private var lastLikesRefresh = Date.distantPast
    private var inFlightSearches: Set<String> = []

    var isAuthorized: Bool { token != nil && uid != nil }
    var hasToken: Bool { token != nil }

    var onStateChanged: (() -> Void)?

    init() {
        if let saved = TokenStore.load() {
            self.token = saved
            authenticateAndLoadLikes(completion: nil)
        }
    }

    func connect(rawToken: String, completion: @escaping (Result<String, Error>) -> Void) {
        guard let saved = TokenStore.save(rawToken) else {
            completion(.failure(NSError(domain: "YandexLikes", code: 1, userInfo: [NSLocalizedDescriptionKey: "The token is empty or invalid"])))
            return
        }
        token = saved
        uid = nil
        login = nil
        likedTrackIDs.removeAll()
        trackIDCache.removeAll()
        failedSearchKeys.removeAll()
        authenticateAndLoadLikes(completion: completion)
    }

    func disconnect() {
        TokenStore.delete()
        token = nil
        uid = nil
        login = nil
        likedTrackIDs.removeAll()
        trackIDCache.removeAll()
        failedSearchKeys.removeAll()
        onStateChanged?()
    }

    func refreshLikesIfNeeded(force: Bool = false) {
        guard token != nil else { return }
        if uid == nil {
            authenticateAndLoadLikes(completion: nil)
            return
        }
        if force || Date().timeIntervalSince(lastLikesRefresh) > 45 {
            fetchLikes(completion: nil)
        }
    }

    func cachedLikeState(title: String, artist: String) -> Bool? {
        guard isAuthorized else { return nil }
        let key = Self.cacheKey(title: title, artist: artist)
        if let trackID = trackIDCache[key] {
            return likedTrackIDs.contains(trackID)
        }
        if !failedSearchKeys.contains(key) && !inFlightSearches.contains(key) {
            resolveTrackID(title: title, artist: artist) { [weak self] matchedID in
                guard matchedID != nil else { return }
                DispatchQueue.main.async {
                    self?.onStateChanged?()
                }
            }
        }
        return nil
    }

    func setLiked(_ like: Bool, title: String, artist: String, completion: @escaping (Bool) -> Void) {
        guard isAuthorized else {
            completion(false)
            return
        }
        resolveTrackID(title: title, artist: artist) { [weak self] trackID in
            guard let self, let trackID, let uid = self.uid, let token = self.token else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            let endpoint = like
                ? "https://api.music.yandex.net/users/\(uid)/likes/tracks/add-multiple"
                : "https://api.music.yandex.net/users/\(uid)/likes/tracks/remove"
            guard let url = URL(string: endpoint) else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("OAuth \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.httpBody = "track-ids=\(trackID)".data(using: .utf8)

            self.session.dataTask(with: req) { [weak self] _, response, error in
                let ok = error == nil && ((response as? HTTPURLResponse)?.statusCode ?? 500) < 300
                DispatchQueue.main.async {
                    if ok {
                        if like {
                            self?.likedTrackIDs.insert(trackID)
                        } else {
                            self?.likedTrackIDs.remove(trackID)
                        }
                        self?.onStateChanged?()
                    }
                    completion(ok)
                }
            }.resume()
        }
    }

    // MARK: Private API calls

    private func authenticateAndLoadLikes(completion: ((Result<String, Error>) -> Void)?) {
        guard let token, let url = URL(string: "https://api.music.yandex.net/account/status") else { return }
        var req = URLRequest(url: url)
        req.setValue("OAuth \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        session.dataTask(with: req) { [weak self] data, response, error in
            guard let self else { return }
            if let error {
                DispatchQueue.main.async { completion?(.failure(error)) }
                return
            }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200,
                  let data,
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let result = json["result"] as? [String: Any],
                  let account = result["account"] as? [String: Any],
                  let accountUID = account["uid"] as? Int else {
                let err = NSError(domain: "YandexLikes", code: code, userInfo: [NSLocalizedDescriptionKey: "The token was rejected (code \(code)). Check it and try again."])
                DispatchQueue.main.async { completion?(.failure(err)) }
                return
            }
            let accountLogin = (account["login"] as? String) ?? "ID \(accountUID)"
            DispatchQueue.main.async {
                self.uid = accountUID
                self.login = accountLogin
                self.fetchLikes {
                    completion?(.success(accountLogin))
                }
            }
        }.resume()
    }

    private func fetchLikes(completion: (() -> Void)?) {
        guard let token, let uid,
              let url = URL(string: "https://api.music.yandex.net/users/\(uid)/likes/tracks") else {
            completion?()
            return
        }
        var req = URLRequest(url: url)
        req.setValue("OAuth \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        session.dataTask(with: req) { [weak self] data, _, _ in
            guard let self,
                  let data,
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let result = json["result"] as? [String: Any],
                  let library = result["library"] as? [String: Any],
                  let tracks = library["tracks"] as? [[String: Any]] else {
                DispatchQueue.main.async { completion?() }
                return
            }
            var ids = Set<String>()
            for t in tracks {
                if let idStr = t["id"] as? String {
                    ids.insert(idStr)
                } else if let idInt = t["id"] as? Int {
                    ids.insert(String(idInt))
                }
            }
            DispatchQueue.main.async {
                self.likedTrackIDs = ids
                self.lastLikesRefresh = Date()
                self.onStateChanged?()
                completion?()
            }
        }.resume()
    }

    private func resolveTrackID(title: String, artist: String, completion: @escaping (String?) -> Void) {
        let key = Self.cacheKey(title: title, artist: artist)
        if let cached = trackIDCache[key] {
            DispatchQueue.main.async { completion(cached) }
            return
        }
        guard let token, !inFlightSearches.contains(key) else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        let queryText = "\(artist) \(title)"
        guard let encoded = queryText.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://api.music.yandex.net/search?type=track&text=\(encoded)&page=0") else {
            DispatchQueue.main.async { completion(nil) }
            return
        }

        inFlightSearches.insert(key)
        var req = URLRequest(url: url)
        req.setValue("OAuth \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        session.dataTask(with: req) { [weak self] data, _, _ in
            var matchedID: String?
            if let data,
               let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let result = json["result"] as? [String: Any],
               let tracksObj = result["tracks"] as? [String: Any],
               let results = tracksObj["results"] as? [[String: Any]] {
                let normTitle = Self.normalize(title)
                let normArtist = Self.normalize(artist)

                // Prefer exact normalized title + artist match, else first result
                let best = results.first { item in
                    let itemTitle = Self.normalize(item["title"] as? String ?? "")
                    let itemArtists = ((item["artists"] as? [[String: Any]]) ?? [])
                        .compactMap { $0["name"] as? String }
                        .joined(separator: " ")
                    let normItemArtist = Self.normalize(itemArtists)
                    return itemTitle == normTitle && (normArtist.isEmpty || normItemArtist.contains(normArtist) || normArtist.contains(normItemArtist))
                } ?? results.first

                if let best {
                    if let idInt = best["id"] as? Int {
                        matchedID = String(idInt)
                    } else if let idStr = best["id"] as? String {
                        matchedID = idStr
                    }
                }
            }
            DispatchQueue.main.async {
                self?.inFlightSearches.remove(key)
                if let matchedID {
                    self?.trackIDCache[key] = matchedID
                } else {
                    self?.failedSearchKeys.insert(key)
                }
                completion(matchedID)
            }
        }.resume()
    }

    private static func cacheKey(title: String, artist: String) -> String {
        "\(normalize(artist))::\(normalize(title))"
    }

    private static func normalize(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: "ё", with: "е")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Media Player Controller

final class Player: ObservableObject {
    @Published var title = "Yandex Music"
    @Published var artist = "Play some music"
    @Published var playing = false {
        didSet { updateSpectrumLifecycle() }
    }
    @Published var isLiked = false
    @Published var outputDevice = AudioOutputInfo()
    @Published var spectrumBands: [CGFloat] = Array(repeating: 0, count: 6)
    @Published var hasLiveSpectrum = false
    @Published var artwork: NSImage?
    @Published var accentColor = Color(red: 0.86, green: 0.66, blue: 0.78)
    @Published var elapsed: Double = 0
    @Published var duration: Double = 0
    @Published var connected = false
    @Published var expanded = false
    @Published var islandVisible = true {
        didSet { updateSpectrumLifecycle() }
    }
    @Published var trackChangeCounter: Int = 0
    @Published var trackSwitchDirection: Double = 1
    @Published var metrics = NotchMetrics()
    @Published var yandexOnly: Bool {
        didSet {
            UserDefaults.standard.set(yandexOnly, forKey: Self.yandexOnlyKey)
            update()
        }
    }
    @Published var autoExpandOnYandexLaunch: Bool {
        didSet {
            UserDefaults.standard.set(autoExpandOnYandexLaunch, forKey: Self.autoExpandKey)
        }
    }
    @Published var autoHideOnYandexQuit: Bool {
        didSet {
            UserDefaults.standard.set(autoHideOnYandexQuit, forKey: Self.autoHideKey)
        }
    }

    private static let yandexOnlyKey = "island.music.yandexOnly"
    private static let autoExpandKey = "island.music.autoExpandOnYandexLaunch"
    private static let autoHideKey = "island.music.autoHideOnYandexQuit"
    private static let likedTracksKey = "island.music.likedTracks"
    static let yandexBundleID = "ru.yandex.desktop.music"
    private static let defaultAccent = Color(red: 0.86, green: 0.66, blue: 0.78)

    private var state: [String: Any] = [:]
    private var buffer = Data()
    private var streamProcess: Process?
    private var streamPipe: Pipe?
    private var progressTimer: Timer?
    private var audioMonitor: AudioOutputMonitor?
    private var audioSpectrum: RealTimeAudioSpectrum?
    private var activeCommandProcesses: [Process] = []
    let yandexLikes = YandexMusicLikesClient()
    private var likedTrackKeys: Set<String> = []
    private var lastTick = Date()
    private var playbackRate: Double = 0
    private var lastArtworkHash: Int = 0
    private var isShuttingDown = false
    private var isScrubbing = false
    private var optimisticPlayLockUntil = Date.distantPast
    private var optimisticSeekLockUntil = Date.distantPast

    private lazy var isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private lazy var isoStandard: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    init(previewMode: Bool = false) {
        if UserDefaults.standard.object(forKey: Self.yandexOnlyKey) == nil {
            self.yandexOnly = true
        } else {
            self.yandexOnly = UserDefaults.standard.bool(forKey: Self.yandexOnlyKey)
        }
        if UserDefaults.standard.object(forKey: Self.autoExpandKey) == nil {
            self.autoExpandOnYandexLaunch = false
        } else {
            self.autoExpandOnYandexLaunch = UserDefaults.standard.bool(forKey: Self.autoExpandKey)
        }
        if UserDefaults.standard.object(forKey: Self.autoHideKey) == nil {
            self.autoHideOnYandexQuit = true
        } else {
            self.autoHideOnYandexQuit = UserDefaults.standard.bool(forKey: Self.autoHideKey)
        }
        if let savedLikes = UserDefaults.standard.array(forKey: Self.likedTracksKey) as? [String] {
            self.likedTrackKeys = Set(savedLikes)
        }
        guard !previewMode else { return }
        audioMonitor = AudioOutputMonitor { [weak self] info in
            guard let self else { return }
            let changed = self.outputDevice.name != info.name
            self.outputDevice = info
            if changed {
                self.audioSpectrum?.restart()
            }
        }
        audioSpectrum = RealTimeAudioSpectrum { [weak self] bands, live in
            guard let self else { return }
            self.spectrumBands = bands
            if self.hasLiveSpectrum != live {
                self.hasLiveSpectrum = live
            }
        }
        yandexLikes.onStateChanged = { [weak self] in
            self?.syncLikeState()
        }
        startStream()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self, self.connected, self.playing, !self.isScrubbing else { return }
            let now = Date()
            let delta = now.timeIntervalSince(self.lastTick)
            self.lastTick = now
            guard delta > 0 else { return }
            let rate = self.playbackRate > 0 ? self.playbackRate : 1.0
            let limit = self.duration > 0 ? self.duration : .greatestFiniteMagnitude
            self.elapsed = min(limit, self.elapsed + delta * rate)
        }
    }

    deinit {
        stop()
    }

    // MARK: Adapter Stream

    private func startStream() {
        guard !isShuttingDown, let resources = Bundle.main.resourceURL else { return }
        terminateStreamProcess()

        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        task.arguments = [
            resources.appendingPathComponent("mediaremote-adapter.pl").path,
            resources.appendingPathComponent("MediaRemoteAdapter.framework").path,
            "stream", "--debounce=120"
        ]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        pipe.fileHandleForReading.readabilityHandler = { [weak self, weak task] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            DispatchQueue.main.async {
                guard let self, let task, self.streamProcess === task else { return }
                self.consume(data)
            }
        }

        task.terminationHandler = { [weak self, weak task, weak pipe] _ in
            pipe?.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async {
                guard let self, !self.isShuttingDown, let task, self.streamProcess === task else { return }
                self.streamProcess = nil
                self.streamPipe = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    guard let self, !self.isShuttingDown, self.streamProcess == nil else { return }
                    self.startStream()
                }
            }
        }

        do {
            try task.run()
            streamProcess = task
            streamPipe = pipe
        } catch {
            artist = "Could not connect to the player"
        }
    }

    func restartStreamAfterWake(force: Bool = false) {
        guard !isShuttingDown else { return }
        if force || streamProcess?.isRunning != true {
            buffer.removeAll(keepingCapacity: true)
            startStream()
        }
    }

    func ensureStreamAlive() {
        guard !isShuttingDown else { return }
        if streamProcess?.isRunning != true {
            startStream()
        } else if yandexOnly && !connected {
            fetchYandexSnapshot()
        }
    }

    func fetchYandexSnapshot(force: Bool = false) {
        guard !isShuttingDown, let resources = Bundle.main.resourceURL else { return }
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        task.arguments = [
            resources.appendingPathComponent("mediaremote-adapter.pl").path,
            resources.appendingPathComponent("MediaRemoteAdapter.framework").path,
            "get", "--bundle-id=\(Self.yandexBundleID)"
        ]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        task.terminationHandler = { [weak self] _ in
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            guard !data.isEmpty,
                  let array = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]],
                  let first = array.first else { return }
            DispatchQueue.main.async {
                guard let self, self.yandexOnly, (force || !self.connected) else { return }
                self.state = first
                self.update()
            }
        }
        try? task.run()
    }

    private func consume(_ data: Data) {
        buffer.append(data)
        while let newlineIndex = buffer.firstIndex(of: 10) {
            let line = Data(buffer[..<newlineIndex])
            buffer.removeSubrange(...newlineIndex)
            guard !line.isEmpty,
                  let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let payload = object["payload"] as? [String: Any] else { continue }
            if (object["diff"] as? Bool) != true {
                state = [:]
            }
            for (key, value) in payload {
                if value is NSNull {
                    state.removeValue(forKey: key)
                } else {
                    state[key] = value
                }
            }
            update()
        }
    }

    private func parseTimestamp(_ raw: String) -> Date? {
        isoFractional.date(from: raw) ?? isoStandard.date(from: raw)
    }

    private func update() {
        let source = state["bundleIdentifier"] as? String ?? ""
        let parent = state["parentApplicationBundleIdentifier"] as? String ?? ""
        let hasAnySource = !source.isEmpty || !parent.isEmpty || (state["title"] as? String)?.isEmpty == false
        let isYandex = source == Self.yandexBundleID || parent == Self.yandexBundleID

        let wasConnected = connected
        connected = yandexOnly ? isYandex : hasAnySource

        guard connected else {
            title = yandexOnly ? "Yandex Music" : "Nothing playing"
            artist = "Play some music"
            artwork = nil
            lastArtworkHash = 0
            accentColor = Self.defaultAccent
            playing = false
            isLiked = false
            elapsed = 0
            duration = 0
            playbackRate = 0
            return
        }

        let prevTrackKey = currentTrackKey
        title = (state["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Untitled"
        artist = (state["artist"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? (isYandex ? "Yandex Music" : "Unknown artist")
        if currentTrackKey != prevTrackKey {
            if wasConnected && prevTrackKey != "play some music::yandex music" {
                trackChangeCounter += 1
            }
            yandexLikes.refreshLikesIfNeeded(force: false)
        }
        syncLikeState()

        let reportedPlaying = state["playing"] as? Bool ?? false
        if Date() >= optimisticPlayLockUntil {
            playing = reportedPlaying
        }

        let newDuration = max(0, state["duration"] as? Double ?? 0)
        duration = newDuration
        playbackRate = state["playbackRate"] as? Double ?? (playing ? 1 : 0)

        if !isScrubbing && Date() >= optimisticSeekLockUntil {
            var computedElapsed = max(0, state["elapsedTime"] as? Double ?? 0)
            if let timestamp = state["timestamp"] as? String,
               let date = parseTimestamp(timestamp),
               reportedPlaying {
                let rate = playbackRate > 0 ? playbackRate : 1.0
                computedElapsed += max(0, Date().timeIntervalSince(date)) * rate
            }
            if newDuration > 0 {
                computedElapsed = min(newDuration, computedElapsed)
            }
            elapsed = computedElapsed
            lastTick = Date()
        }

        if let base64 = state["artworkData"] as? String {
            let hash = base64.hashValue
            if hash != lastArtworkHash {
                lastArtworkHash = hash
                if let data = Data(base64Encoded: base64), let image = NSImage(data: data) {
                    artwork = image
                    accentColor = Self.extractAccentColor(from: image) ?? Self.defaultAccent
                } else {
                    artwork = nil
                    accentColor = Self.defaultAccent
                }
            }
        } else if lastArtworkHash != 0 {
            lastArtworkHash = 0
            artwork = nil
            accentColor = Self.defaultAccent
        }
    }

    // MARK: Controls

    private var currentTrackKey: String {
        "\(artist.lowercased())::\(title.lowercased())"
    }

    func syncLikeState() {
        guard connected else {
            isLiked = false
            return
        }
        if let remoteLiked = state["isLiked"] as? Bool {
            isLiked = remoteLiked
            return
        }
        if yandexLikes.isAuthorized {
            if let apiLiked = yandexLikes.cachedLikeState(title: title, artist: artist) {
                isLiked = apiLiked
                return
            }
        }
        isLiked = likedTrackKeys.contains(currentTrackKey)
    }

    func toggleLike() {
        guard connected else { return }
        let targetLiked = !isLiked
        isLiked = targetLiked

        if yandexLikes.isAuthorized {
            yandexLikes.setLiked(targetLiked, title: title, artist: artist) { [weak self] ok in
                if !ok {
                    // Revert if API call failed
                    self?.syncLikeState()
                }
            }
            return
        }

        let key = currentTrackKey
        if targetLiked {
            likedTrackKeys.insert(key)
            if supportsCommand(21) {
                sendCommand(21)
            }
        } else {
            likedTrackKeys.remove(key)
        }
        UserDefaults.standard.set(Array(likedTrackKeys), forKey: Self.likedTracksKey)
    }

    private func supportsCommand(_ id: Int) -> Bool {
        guard let list = state["supportedCommands"] as? [[String: Any]] else { return false }
        return list.contains { ($0["id"] as? Int) == id && ($0["enabled"] as? Bool) != false }
    }

    func openSoundSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    func refreshAudioOutput() {
        outputDevice = AudioOutputMonitor.currentOutput()
        if playing && islandVisible {
            audioSpectrum?.restart()
        }
    }

    private func updateSpectrumLifecycle() {
        guard !isShuttingDown else { return }
        if playing && islandVisible {
            audioSpectrum?.start()
        } else {
            audioSpectrum?.stop()
            hasLiveSpectrum = false
            spectrumBands = Array(repeating: 0, count: 6)
        }
    }

    func togglePlayPause() {
        guard connected else {
            openMusic()
            return
        }
        let targetPlaying = !playing
        playing = targetPlaying
        lastTick = Date()
        optimisticPlayLockUntil = Date().addingTimeInterval(0.45)
        // Explicit Play (0) / Pause (1) with --force avoids flaky command-validation drops
        sendCommand(targetPlaying ? 0 : 1)
    }

    func nextTrack() {
        guard connected else { return }
        trackSwitchDirection = 1
        elapsed = 0
        lastTick = Date()
        optimisticSeekLockUntil = Date().addingTimeInterval(0.45)
        sendCommand(4)
    }

    func previousTrack() {
        guard connected else { return }
        trackSwitchDirection = -1
        elapsed = 0
        lastTick = Date()
        optimisticSeekLockUntil = Date().addingTimeInterval(0.45)
        sendCommand(5)
    }

    func beginScrubbing() {
        isScrubbing = true
    }

    func scrub(to seconds: Double) {
        let clamped = max(0, min(duration > 0 ? duration : seconds, seconds))
        elapsed = clamped
        lastTick = Date()
    }

    func commitScrub(to seconds: Double) {
        let clamped = max(0, min(duration > 0 ? duration : seconds, seconds))
        elapsed = clamped
        lastTick = Date()
        isScrubbing = false
        optimisticSeekLockUntil = Date().addingTimeInterval(0.65)
        seek(to: clamped)
    }

    private func sendCommand(_ command: Int) {
        runAdapter(arguments: ["send", String(command), "--force"])
    }

    private func seek(to seconds: Double) {
        guard connected else { return }
        let micros = Int64(max(0, seconds) * 1_000_000)
        runAdapter(arguments: ["seek", String(micros)])
    }

    private func runAdapter(arguments extra: [String]) {
        guard let resources = Bundle.main.resourceURL else { return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        task.arguments = [
            resources.appendingPathComponent("mediaremote-adapter.pl").path,
            resources.appendingPathComponent("MediaRemoteAdapter.framework").path
        ] + extra
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        activeCommandProcesses.append(task)
        task.terminationHandler = { [weak self, weak task] _ in
            DispatchQueue.main.async {
                guard let self, let task else { return }
                self.activeCommandProcesses.removeAll { $0 === task }
            }
        }
        do {
            try task.run()
        } catch {
            activeCommandProcesses.removeAll { $0 === task }
        }
    }

    func openMusic() {
        if let activeBundle = (state["bundleIdentifier"] as? String)?.nilIfEmpty,
           !yandexOnly,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: activeBundle) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            return
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.yandexBundleID) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            return
        }
        let fallbackURL = URL(fileURLWithPath: "/Applications/Яндекс Музыка.app")
        if FileManager.default.fileExists(atPath: fallbackURL.path) {
            NSWorkspace.shared.openApplication(at: fallbackURL, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    func stop() {
        isShuttingDown = true
        audioSpectrum?.stop()
        progressTimer?.invalidate()
        progressTimer = nil
        terminateStreamProcess()
    }

    private func terminateStreamProcess() {
        streamPipe?.fileHandleForReading.readabilityHandler = nil
        streamPipe = nil
        guard let process = streamProcess else { return }
        streamProcess = nil
        process.terminationHandler = nil
        if process.isRunning {
            process.terminate()
            let pid = process.processIdentifier
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.15) {
                if process.isRunning && pid > 0 {
                    kill(pid, SIGKILL)
                }
            }
        }
    }

    // MARK: Dominant Vibrant Artwork Color

    private static func extractAccentColor(from image: NSImage) -> Color? {
        let size = NSSize(width: 24, height: 24)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width),
            pixelsHigh: Int(size.height),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .low
        image.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()

        var weightedR: CGFloat = 0
        var weightedG: CGFloat = 0
        var weightedB: CGFloat = 0
        var totalWeight: CGFloat = 0

        for y in 0..<Int(size.height) {
            for x in 0..<Int(size.width) {
                guard let c = rep.colorAt(x: x, y: y) else { continue }
                let r = c.redComponent
                let g = c.greenComponent
                let b = c.blueComponent
                let maxC = max(r, max(g, b))
                let minC = min(r, min(g, b))
                let sat = maxC > 0 ? (maxC - minC) / maxC : 0
                let lum = 0.299 * r + 0.587 * g + 0.114 * b
                if lum < 0.10 || lum > 0.94 { continue }
                let weight = 0.15 + sat * sat * 3.0
                weightedR += r * weight
                weightedG += g * weight
                weightedB += b * weight
                totalWeight += weight
            }
        }

        guard totalWeight > 0 else { return nil }
        let avgR = weightedR / totalWeight
        let avgG = weightedG / totalWeight
        let avgB = weightedB / totalWeight

        var h: CGFloat = 0, s: CGFloat = 0, br: CGFloat = 0, a: CGFloat = 0
        NSColor(deviceRed: avgR, green: avgG, blue: avgB, alpha: 1).getHue(&h, saturation: &s, brightness: &br, alpha: &a)
        // Soft luminous pastel boost so bars pop cleanly on dark glass like the reference
        let tunedSat = min(0.58, max(0.18, s * 0.85))
        let tunedBri = max(0.76, min(0.95, br * 1.15))
        return Color(hue: Double(h), saturation: Double(tunedSat), brightness: Double(tunedBri))
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Shapes & Frosted Glass

struct NotchShape: Shape {
    var shoulder: CGFloat = 10
    var bottomRadius: CGFloat = 12

    func path(in rect: CGRect) -> Path {
        let s = min(shoulder, rect.width / 6, rect.height / 2)
        let b = min(bottomRadius, rect.height / 2, (rect.width - 2 * s) / 2)
        var path = Path()
        path.move(to: CGPoint(x: 0, y: 0))
        path.addLine(to: CGPoint(x: rect.maxX, y: 0))
        path.addCurve(
            to: CGPoint(x: rect.maxX - s, y: s),
            control1: CGPoint(x: rect.maxX - s * 0.65, y: 0),
            control2: CGPoint(x: rect.maxX - s, y: s * 0.32)
        )
        path.addLine(to: CGPoint(x: rect.maxX - s, y: rect.maxY - b))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX - s - b, y: rect.maxY),
            control: CGPoint(x: rect.maxX - s, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: s + b, y: rect.maxY))
        path.addQuadCurve(
            to: CGPoint(x: s, y: rect.maxY - b),
            control: CGPoint(x: s, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: s, y: s))
        path.addCurve(
            to: CGPoint(x: 0, y: 0),
            control1: CGPoint(x: s, y: s * 0.32),
            control2: CGPoint(x: s * 0.65, y: 0)
        )
        path.closeSubpath()
        return path
    }
}

struct LiquidGlassView: NSViewRepresentable {
    var cornerRadius: CGFloat
    var tint: NSColor? = nil
    var fallbackMaterial: NSVisualEffectView.Material = .hudWindow

    func makeNSView(context: Context) -> NSView {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.style = .clear
            glass.cornerRadius = cornerRadius
            glass.tintColor = tint
            glass.appearance = NSAppearance(named: .darkAqua)
            return glass
        } else {
            let view = NSVisualEffectView()
            view.material = fallbackMaterial
            view.blendingMode = .behindWindow
            view.state = .active
            view.appearance = NSAppearance(named: .darkAqua)
            return view
        }
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if #available(macOS 26.0, *), let glass = nsView as? NSGlassEffectView {
            glass.style = .clear
            glass.cornerRadius = cornerRadius
            glass.tintColor = tint
            glass.appearance = NSAppearance(named: .darkAqua)
        } else if let view = nsView as? NSVisualEffectView {
            view.material = fallbackMaterial
            view.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

struct IslandMorphModifier: ViewModifier {
    var scaleX: CGFloat
    var scaleY: CGFloat
    var offsetY: CGFloat
    var blurRadius: CGFloat
    var opacity: Double

    func body(content: Content) -> some View {
        content
            .scaleEffect(x: scaleX, y: scaleY, anchor: .top)
            .offset(y: offsetY)
            .blur(radius: blurRadius)
            .opacity(opacity)
    }
}

private extension AnyTransition {
    static var blurryBloomIn: AnyTransition {
        .modifier(
            active: IslandMorphModifier(
                scaleX: 0.76,
                scaleY: 0.64,
                offsetY: -24,
                blurRadius: 16,
                opacity: 0
            ),
            identity: IslandMorphModifier(
                scaleX: 1,
                scaleY: 1,
                offsetY: 0,
                blurRadius: 0,
                opacity: 1
            )
        )
    }

    static var notchSuctionOut: AnyTransition {
        .modifier(
            active: IslandMorphModifier(
                scaleX: 0.22,
                scaleY: 0.08,
                offsetY: -62,
                blurRadius: 20,
                opacity: 0
            ),
            identity: IslandMorphModifier(
                scaleX: 1,
                scaleY: 1,
                offsetY: 0,
                blurRadius: 0,
                opacity: 1
            )
        )
    }
}

// MARK: - Subviews

struct WaveformView: View {
    let isPlaying: Bool
    let color: Color
    let barCount: Int
    let barWidth: CGFloat
    let barSpacing: CGFloat
    let maxHeight: CGFloat
    var liveLevels: [CGFloat] = []
    var hasLiveSignal: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let restPattern: [CGFloat] = [0.28, 0.42, 0.34, 0.48, 0.30, 0.38]

    var body: some View {
        Group {
            if isPlaying && hasLiveSignal && !reduceMotion {
                liveBars
            } else if isPlaying && !reduceMotion {
                TimelineView(.periodic(from: .now, by: 0.08)) { timeline in
                    let t = timeline.date.timeIntervalSinceReferenceDate
                    bars(phase: t)
                }
            } else {
                bars(phase: nil)
            }
        }
        .frame(height: maxHeight)
    }

    private var liveBars: some View {
        HStack(alignment: .center, spacing: barSpacing) {
            ForEach(0..<barCount, id: \.self) { index in
                let level = liveLevel(for: index)
                let height = max(3.5, maxHeight * (0.18 + 0.82 * level))
                Capsule(style: .continuous)
                    .fill(color)
                    .frame(width: barWidth, height: height)
                    .animation(.easeOut(duration: 0.07), value: height)
            }
        }
    }

    private func liveLevel(for index: Int) -> CGFloat {
        guard !liveLevels.isEmpty else { return 0.2 }
        if barCount == liveLevels.count {
            return liveLevels[index]
        }
        // Map 6 FFT bands cleanly into 4 compact notch bars (bass, low-mid, high-mid, treble)
        let mapped = min(liveLevels.count - 1, Int(round(Double(index) * Double(liveLevels.count - 1) / Double(max(1, barCount - 1)))))
        return liveLevels[mapped]
    }

    private func bars(phase: Double?) -> some View {
        HStack(alignment: .center, spacing: barSpacing) {
            ForEach(0..<barCount, id: \.self) { index in
                let height = barHeight(for: index, phase: phase)
                Capsule(style: .continuous)
                    .fill(isPlaying ? color : color.opacity(0.42))
                    .frame(width: barWidth, height: height)
                    .animation(.easeInOut(duration: 0.14), value: height)
            }
        }
    }

    private func barHeight(for index: Int, phase: Double?) -> CGFloat {
        guard isPlaying else {
            return max(3.5, maxHeight * 0.22)
        }
        guard let phase else {
            let factor = restPattern[index % restPattern.count]
            return max(4, maxHeight * (0.35 + factor))
        }
        let speed = 3.2 + Double(index % 3) * 0.9
        let offset = Double(index) * 1.15
        let wave1 = abs(sin(phase * speed + offset))
        let wave2 = abs(cos(phase * (speed * 0.63) - offset * 0.7))
        let level = 0.22 + 0.78 * (0.62 * wave1 + 0.38 * wave2)
        return max(3.5, maxHeight * CGFloat(level))
    }
}

final class MarqueeState: ObservableObject {
    @Published var containerWidth: CGFloat = 0
    @Published var textWidth: CGFloat = 0
    @Published var offset: CGFloat = 0
    var animationToken = UUID()
}

struct MarqueeTitle: View {
    let text: String
    let font: NSFont
    let color: Color
    @ObservedObject var state: MarqueeState

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var needsScroll: Bool {
        !reduceMotion && state.containerWidth > 10 && state.textWidth > state.containerWidth + 4
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                if needsScroll {
                    HStack(spacing: 36) {
                        titleLabel
                        titleLabel
                    }
                    .offset(x: state.offset)
                } else {
                    titleLabel
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(width: geo.size.width, alignment: .leading)
            .clipped()
            .mask {
                if needsScroll {
                    HStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                            .frame(width: 8)
                        Rectangle().fill(.black)
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: 14)
                    }
                } else {
                    Rectangle().fill(.black)
                }
            }
            .onAppear {
                state.containerWidth = geo.size.width
                recalculate()
            }
            .onValueChange(of: geo.size.width) { newWidth in
                state.containerWidth = newWidth
                recalculate()
            }
            .onValueChange(of: text) { _ in
                recalculate()
            }
        }
        .frame(height: ceil(font.ascender - font.descender + 2))
    }

    private var titleLabel: some View {
        Text(text)
            .font(Font(font))
            .foregroundStyle(color)
            .fixedSize(horizontal: true, vertical: false)
    }

    private func recalculate() {
        let measured = (text as NSString).size(withAttributes: [.font: font]).width
        state.textWidth = ceil(measured)
        state.offset = 0
        let token = UUID()
        state.animationToken = token

        guard needsScroll else { return }
        let distance = state.textWidth + 36
        let duration = max(4.0, Double(distance) / 28.0)

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            guard state.animationToken == token else { return }
            withAnimation(.linear(duration: duration).repeatForever(autoreverses: false)) {
                state.offset = -distance
            }
        }
    }
}

private extension View {
    @ViewBuilder
    func onValueChange<V: Equatable>(of value: V, perform action: @escaping (V) -> Void) -> some View {
        if #available(macOS 14.0, *) {
            self.onChange(of: value) { _, newValue in
                action(newValue)
            }
        } else {
            self.onChange(of: value, perform: action)
        }
    }
}

final class IslandUIState: ObservableObject {
    @Published var compactHovered = false
    @Published var pillHovered = false
    @Published var closeHovered = false
    @Published var scrubHovering = false
    @Published var scrubDragging = false
    @Published var hoveredTransportID: String? = nil
    @Published var visualProgress: CGFloat = 0
    @Published var displayedArtwork: NSImage? = nil
    @Published var artworkFlipAngle: Double = 0
    @Published var artworkFlipScale: CGFloat = 1.0
    let marquee = MarqueeState()

    private var flipToken = UUID()
    private var isMidFlip = false
    private var latestArtwork: NSImage? = nil

    func resetHoverStates() {
        compactHovered = false
        pillHovered = false
        closeHovered = false
        scrubHovering = false
        hoveredTransportID = nil
    }

    func syncArtwork(_ image: NSImage?) {
        latestArtwork = image
        if !isMidFlip {
            displayedArtwork = image
        }
    }

    func triggerArtworkFlip(to image: NSImage?, direction: Double, reduceMotion: Bool) {
        latestArtwork = image
        if reduceMotion {
            displayedArtwork = image
            artworkFlipAngle = 0
            artworkFlipScale = 1.0
            isMidFlip = false
            return
        }

        let token = UUID()
        flipToken = token
        isMidFlip = true
        let dir = direction >= 0 ? 1.0 : -1.0

        withAnimation(.easeIn(duration: 0.20)) {
            artworkFlipAngle = dir * 90
            artworkFlipScale = 0.88
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) { [weak self] in
            guard let self, self.flipToken == token else { return }
            self.displayedArtwork = self.latestArtwork
            self.isMidFlip = false
            // Snap to opposite edge while invisible (edge-on at 90°), then spring to 0°
            var noAnim = Transaction()
            noAnim.disablesAnimations = true
            withTransaction(noAnim) {
                self.artworkFlipAngle = -dir * 90
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.flipToken == token else { return }
                withAnimation(.spring(response: 0.44, dampingFraction: 0.72)) {
                    self.artworkFlipAngle = 0
                    self.artworkFlipScale = 1.0
                }
            }
        }
    }
}

struct InteractiveProgressBar: View {
    let elapsed: Double
    let duration: Double
    let enabled: Bool
    @ObservedObject var ui: IslandUIState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var onBegin: () -> Void
    var onChange: (Double) -> Void
    var onCommit: (Double) -> Void

    private var progress: CGFloat {
        guard duration > 0 else { return 0 }
        return CGFloat(min(1, max(0, elapsed / duration)))
    }

    private var isActive: Bool {
        enabled && (ui.scrubHovering || ui.scrubDragging)
    }

    var body: some View {
        GeometryReader { geo in
            let trackHeight: CGFloat = isActive ? 9.5 : 7.5
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(isActive ? 0.24 : 0.17))
                    .frame(height: trackHeight)

                Rectangle()
                    .fill(Color.white.opacity(isActive ? 0.88 : 0.54))
                    .frame(width: max(0, geo.size.width * ui.visualProgress), height: trackHeight)
            }
            .frame(height: trackHeight)
            .clipShape(Capsule(style: .continuous))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .contentShape(Rectangle())
            .animation(.spring(response: 0.22, dampingFraction: 0.82), value: isActive)
            .onAppear {
                ui.visualProgress = progress
            }
            .onValueChange(of: progress) { newValue in
                if ui.scrubDragging || reduceMotion {
                    ui.visualProgress = newValue
                } else if newValue < ui.visualProgress - 0.035 {
                    // Smooth, tactile rewind glide back to start on track switch
                    withAnimation(.spring(response: 0.62, dampingFraction: 0.88)) {
                        ui.visualProgress = newValue
                    }
                } else {
                    withAnimation(.linear(duration: 0.24)) {
                        ui.visualProgress = newValue
                    }
                }
            }
            .onHover { hovering in
                ui.scrubHovering = hovering
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard enabled, duration > 0, geo.size.width > 0 else { return }
                        if !ui.scrubDragging {
                            ui.scrubDragging = true
                            onBegin()
                        }
                        let ratio = max(0, min(1, value.location.x / geo.size.width))
                        ui.visualProgress = ratio
                        onChange(Double(ratio) * duration)
                    }
                    .onEnded { value in
                        guard enabled, duration > 0, geo.size.width > 0 else {
                            ui.scrubDragging = false
                            return
                        }
                        let ratio = max(0, min(1, value.location.x / geo.size.width))
                        ui.scrubDragging = false
                        ui.visualProgress = ratio
                        onCommit(Double(ratio) * duration)
                    }
            )
        }
        .frame(height: 18)
    }
}

struct TransportButtonStyle: ButtonStyle {
    let id: String
    @ObservedObject var ui: IslandUIState
    var hoverSize: CGSize = CGSize(width: 44, height: 40)

    private var isHovering: Bool {
        ui.hoveredTransportID == id
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: hoverSize.width, height: hoverSize.height)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white.opacity(configuration.isPressed ? 0.16 : (isHovering ? 0.10 : 0)))
            }
            .scaleEffect(configuration.isPressed ? 0.85 : (isHovering ? 1.06 : 1.0))
            .animation(.spring(response: 0.22, dampingFraction: 0.72), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.14), value: isHovering)
            .contentShape(Rectangle())
            .onHover { hovering in
                if hovering {
                    ui.hoveredTransportID = id
                } else if ui.hoveredTransportID == id {
                    ui.hoveredTransportID = nil
                }
            }
    }
}

// MARK: - Main Island View

struct IslandView: View {
    @ObservedObject var player: Player
    @ObservedObject var ui: IslandUIState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var setExpanded: (Bool) -> Void
    var dismiss: () -> Void
    var quit: () -> Void

    static let cardWidth: CGFloat = 364
    static let cardHeight: CGFloat = 160
    static let pillWidth: CGFloat = 68
    static let pillHeight: CGFloat = 24
    static let pillCardGap: CGFloat = 10

    var body: some View {
        ZStack(alignment: .top) {
            if player.islandVisible {
                if player.expanded {
                    expandedStack
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .asymmetric(
                                    insertion: .blurryBloomIn,
                                    removal: .notchSuctionOut
                                )
                        )
                } else {
                    compactIsland
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .opacity.combined(with: .scale(scale: 0.72, anchor: .top))
                        )
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .preferredColorScheme(.dark)
    }

    // MARK: Compact State

    @ViewBuilder
    private var compactIsland: some View {
        if player.metrics.hasNotch {
            Button { setExpanded(true) } label: {
                HStack(spacing: 0) {
                    // Left ear: mini album artwork
                    ZStack {
                        compactArtwork(size: 19, radius: 5)
                    }
                    .frame(width: 34)
                    .padding(.leading, 14)

                    Spacer(minLength: player.metrics.notchWidth)

                    // Right ear: compact animated waveform
                    WaveformView(
                        isPlaying: player.playing,
                        color: player.accentColor,
                        barCount: 4,
                        barWidth: 2.3,
                        barSpacing: 2.0,
                        maxHeight: 13,
                        liveLevels: player.spectrumBands,
                        hasLiveSignal: player.hasLiveSpectrum
                    )
                    .frame(width: 34)
                    .padding(.trailing, 14)
                }
                .frame(
                    width: player.metrics.compactWidth,
                    height: player.metrics.compactHeight
                )
                .background(Color.black)
                .clipShape(NotchShape(shoulder: 10, bottomRadius: 11))
                .scaleEffect(ui.compactHovered ? 1.04 : 1.0, anchor: .top)
                .animation(.easeOut(duration: 0.16), value: ui.compactHovered)
            }
            .buttonStyle(.plain)
            // Static outer hover frame prevents edge-bounce jitter during scale
            .frame(width: player.metrics.compactWidth + 16, height: player.metrics.compactHeight + 2, alignment: .top)
            .contentShape(Rectangle())
            .onHover { ui.compactHovered = $0 }
            .contextMenu { sharedContextMenu }
            .help("Open player")
        } else {
            Button { setExpanded(true) } label: {
                HStack(spacing: 8) {
                    compactArtwork(size: 18, radius: 5)
                    Text(player.connected ? player.title : "Music")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    WaveformView(
                        isPlaying: player.playing,
                        color: player.accentColor,
                        barCount: 4,
                        barWidth: 2.0,
                        barSpacing: 1.8,
                        maxHeight: 12,
                        liveLevels: player.spectrumBands,
                        hasLiveSignal: player.hasLiveSpectrum
                    )
                }
                .padding(.horizontal, 10)
                .frame(
                    width: player.metrics.compactWidth,
                    height: player.metrics.compactHeight
                )
                .background {
                    LiquidGlassView(
                        cornerRadius: player.metrics.compactHeight / 2,
                        tint: NSColor(red: 0.03, green: 0.05, blue: 0.10, alpha: 0.20),
                        fallbackMaterial: .hudWindow
                    )
                }
                .clipShape(Capsule(style: .continuous))
                .overlay {
                    Capsule(style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(0.32), .white.opacity(0.10)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.85
                        )
                }
                .shadow(color: .black.opacity(0.30), radius: 10, x: 0, y: 4)
                .scaleEffect(ui.compactHovered ? 1.04 : 1.0, anchor: .top)
                .animation(.easeOut(duration: 0.16), value: ui.compactHovered)
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
            .frame(width: player.metrics.compactWidth + 14, height: player.metrics.compactHeight + 8, alignment: .top)
            .contentShape(Rectangle())
            .onHover { ui.compactHovered = $0 }
            .contextMenu { sharedContextMenu }
            .help("Open player")
        }
    }

    @ViewBuilder
    private func compactArtwork(size: CGFloat, radius: CGFloat) -> some View {
        Group {
            if let image = player.artwork {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    Color.white.opacity(0.14)
                    Image(systemName: "music.note")
                        .font(.system(size: size * 0.52, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.75))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    // MARK: Expanded State (Matching Reference)

    private var expandedStack: some View {
        VStack(spacing: Self.pillCardGap) {
            topControlPill
            musicCard
        }
        .padding(.top, player.metrics.topPillTopPadding)
    }

    private var topControlPill: some View {
        ZStack {
            // Centered MEGA Liquid Glass pill with chevron.up
            Button { setExpanded(false) } label: {
                ZStack {
                    LiquidGlassView(
                        cornerRadius: Self.pillHeight / 2,
                        tint: NSColor(red: 0.03, green: 0.05, blue: 0.11, alpha: ui.pillHovered ? 0.08 : 0.14),
                        fallbackMaterial: .popover
                    )
                    LinearGradient(
                        colors: [.white.opacity(ui.pillHovered ? 0.24 : 0.16), .white.opacity(0.03), .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.95))
                        .shadow(color: .black.opacity(0.30), radius: 2, x: 0, y: 1)
                }
                .frame(width: Self.pillWidth, height: Self.pillHeight)
                .clipShape(Capsule(style: .continuous))
                .overlay {
                    Capsule(style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    .white.opacity(ui.pillHovered ? 0.54 : 0.42),
                                    .white.opacity(0.12),
                                    .white.opacity(0.20)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.95
                        )
                }
                .shadow(color: .black.opacity(0.24), radius: 12, x: 0, y: 5)
                .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(.plain)
            .help("Collapse player")

            // Subtle hover-only dismiss circle to the right of the pill (hides island while keeping listener alive)
            HStack(spacing: 0) {
                Color.clear.frame(width: Self.pillWidth + 10, height: Self.pillHeight)
                Button { dismiss() } label: {
                    ZStack {
                        LiquidGlassView(
                            cornerRadius: Self.pillHeight / 2,
                            tint: ui.closeHovered ? NSColor(white: 1.0, alpha: 0.14) : nil,
                            fallbackMaterial: .popover
                        )
                        LinearGradient(
                            colors: [.white.opacity(0.26), .clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.white.opacity(ui.closeHovered ? 0.98 : 0.88))
                            .shadow(color: .black.opacity(0.35), radius: 2, x: 0, y: 1)
                    }
                    .frame(width: Self.pillHeight, height: Self.pillHeight)
                    .clipShape(Circle())
                    .overlay {
                        Circle()
                            .strokeBorder(
                                LinearGradient(
                                    colors: [.white.opacity(0.60), .white.opacity(0.14), .white.opacity(0.28)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 1.0
                            )
                    }
                    .shadow(color: .black.opacity(0.22), radius: 10, x: 0, y: 4)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .opacity(ui.pillHovered || ui.closeHovered ? 1 : 0)
                .scaleEffect(ui.pillHovered || ui.closeHovered ? 1 : 0.82)
                .allowsHitTesting(ui.pillHovered || ui.closeHovered)
                .onHover { ui.closeHovered = $0 }
                .help("Hide the island until Yandex Music is relaunched")
            }
            .offset(x: (Self.pillHeight + 10) / 2)
        }
        .frame(height: Self.pillHeight)
        .padding(.horizontal, 36)
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.18)) {
                ui.pillHovered = hovering
            }
        }
        .contextMenu { sharedContextMenu }
    }

    private var musicCard: some View {
        VStack(spacing: 0) {
            // Row 1: Artwork + Track/Artist + 6-bar Waveform
            HStack(alignment: .center, spacing: 12) {
                Button { player.openMusic() } label: {
                    Group {
                        if let image = ui.displayedArtwork ?? player.artwork {
                            Image(nsImage: image)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        } else {
                            ZStack {
                                LinearGradient(
                                    colors: [Color.white.opacity(0.16), Color.white.opacity(0.06)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                                Image(systemName: "music.note")
                                    .font(.system(size: 22, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.68))
                            }
                        }
                    }
                    .frame(width: 54, height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                    }
                    .shadow(color: .black.opacity(0.26), radius: 8, x: 0, y: 3)
                    .scaleEffect((player.playing || !player.connected ? 1.0 : 0.94) * ui.artworkFlipScale)
                    .rotation3DEffect(
                        .degrees(ui.artworkFlipAngle),
                        axis: (x: 0, y: 1, z: 0),
                        perspective: 0.48
                    )
                    .animation(.spring(response: 0.35, dampingFraction: 0.78), value: player.playing)
                }
                .buttonStyle(.plain)
                .onAppear {
                    ui.syncArtwork(player.artwork)
                }
                .onValueChange(of: player.artwork) { newArt in
                    ui.syncArtwork(newArt)
                }
                .onValueChange(of: player.trackChangeCounter) { _ in
                    ui.triggerArtworkFlip(
                        to: player.artwork,
                        direction: player.trackSwitchDirection,
                        reduceMotion: reduceMotion
                    )
                }
                .help("Open player")

                Button { player.openMusic() } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        MarqueeTitle(
                            text: player.title,
                            font: .systemFont(ofSize: 15.5, weight: .semibold),
                            color: .white,
                            state: ui.marquee
                        )
                        Text(player.artist)
                            .font(.system(size: 13.5, weight: .regular))
                            .foregroundStyle(.white.opacity(0.62))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                WaveformView(
                    isPlaying: player.playing,
                    color: player.accentColor,
                    barCount: 6,
                    barWidth: 2.2,
                    barSpacing: 1.9,
                    maxHeight: 15,
                    liveLevels: player.spectrumBands,
                    hasLiveSignal: player.hasLiveSpectrum
                )
                .padding(.leading, 4)
                .padding(.trailing, 2)
            }

            // Row 2: Timestamps + Interactive Scrub Bar
            HStack(spacing: 10) {
                Text(formatTime(player.elapsed))
                    .frame(minWidth: 34, alignment: .leading)

                InteractiveProgressBar(
                    elapsed: player.elapsed,
                    duration: player.duration,
                    enabled: player.connected && player.duration > 0,
                    ui: ui,
                    onBegin: { player.beginScrubbing() },
                    onChange: { player.scrub(to: $0) },
                    onCommit: { player.commitScrub(to: $0) }
                )

                Text(remainingTimeText)
                    .frame(minWidth: 38, alignment: .trailing)
            }
            .font(.system(size: 11, weight: .medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.64))
            .padding(.top, 13)

            // Row 3: Dynamic Island 5-Button Controls (Like | Prev | Play/Pause | Next | Audio Output)
            HStack(spacing: 0) {
                Button { player.toggleLike() } label: {
                    likeIcon
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(player.isLiked ? Color(red: 1.0, green: 0.30, blue: 0.42) : .white.opacity(0.55))
                }
                .buttonStyle(TransportButtonStyle(id: "like", ui: ui, hoverSize: CGSize(width: 40, height: 38)))
                .disabled(!player.connected)
                .opacity(player.connected ? 1 : 0.30)
                .help(player.isLiked ? "In favorites" : "Add to favorites")

                Spacer()

                Button { player.previousTrack() } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 21, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .buttonStyle(TransportButtonStyle(id: "prev", ui: ui))
                .disabled(!player.connected)
                .opacity(player.connected ? 1 : 0.35)
                .help("Previous track")

                Spacer()

                Button { player.togglePlayPause() } label: {
                    playPauseIcon
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(.white)
                }
                .buttonStyle(TransportButtonStyle(id: "play", ui: ui, hoverSize: CGSize(width: 48, height: 42)))
                .opacity(player.connected ? 1 : 0.72)
                .help(player.playing ? "Pause" : "Play")

                Spacer()

                Button { player.nextTrack() } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 21, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .buttonStyle(TransportButtonStyle(id: "next", ui: ui))
                .disabled(!player.connected)
                .opacity(player.connected ? 1 : 0.35)
                .help("Next track")

                Spacer()

                Button { player.openSoundSettings() } label: {
                    audioOutputIcon
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.white.opacity(0.76))
                }
                .buttonStyle(TransportButtonStyle(id: "output", ui: ui, hoverSize: CGSize(width: 40, height: 38)))
                .help("Audio output: \(player.outputDevice.name)")
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 9)
        }
        .shadow(color: .black.opacity(0.32), radius: 3, x: 0, y: 1)
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 14)
        .frame(width: Self.cardWidth, height: Self.cardHeight)
        .background {
            ZStack {
                // Balanced Liquid Glass (clear optical refraction with gentle dark glass depth)
                LiquidGlassView(
                    cornerRadius: 24,
                    tint: NSColor(red: 0.03, green: 0.05, blue: 0.11, alpha: 0.14),
                    fallbackMaterial: .hudWindow
                )
                // Refined top glass sheen + subtle bottom bounce refraction
                LinearGradient(
                    colors: [
                        .white.opacity(0.16),
                        .white.opacity(0.03),
                        .clear,
                        .white.opacity(0.03)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                if player.artwork != nil {
                    RadialGradient(
                        colors: [player.accentColor.opacity(0.10), .clear],
                        center: .topLeading,
                        startRadius: 6,
                        endRadius: 210
                    )
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay {
            ZStack {
                // Subtle inner glass thickness ring
                RoundedRectangle(cornerRadius: 23, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.06), lineWidth: 0.9)
                    .padding(1)
                // Balanced diagonal specular rim
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                .white.opacity(0.46),
                                .white.opacity(0.15),
                                .white.opacity(0.05),
                                .white.opacity(0.20)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1.0
                    )
            }
        }
        .shadow(color: .black.opacity(0.34), radius: 26, x: 0, y: 12)
        .contextMenu { sharedContextMenu }
    }

    @ViewBuilder
    private var likeIcon: some View {
        let name = player.isLiked ? "heart.fill" : "heart"
        if #available(macOS 14.0, *) {
            Image(systemName: name)
                .contentTransition(.symbolEffect(.replace))
        } else {
            Image(systemName: name)
        }
    }

    @ViewBuilder
    private var audioOutputIcon: some View {
        let name = player.outputDevice.symbolName
        if #available(macOS 14.0, *) {
            Image(systemName: name)
                .contentTransition(.symbolEffect(.replace))
        } else {
            Image(systemName: name)
        }
    }

    @ViewBuilder
    private var playPauseIcon: some View {
        let name = player.playing ? "pause.fill" : "play.fill"
        if #available(macOS 14.0, *) {
            Image(systemName: name)
                .contentTransition(.symbolEffect(.replace))
        } else {
            Image(systemName: name)
        }
    }

    private var remainingTimeText: String {
        guard player.duration > 0 else { return "−0:00" }
        return "−" + formatTime(max(0, player.duration - player.elapsed))
    }

    private func formatTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.isFinite ? seconds : 0))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    @ViewBuilder
    private var sharedContextMenu: some View {
        Button(player.expanded ? "Collapse player" : "Expand player") {
            setExpanded(!player.expanded)
        }
        Button("Hide island") {
            dismiss()
        }
        Button("Open Yandex Music") {
            player.openMusic()
        }
        Divider()
        Toggle("Yandex Music only", isOn: $player.yandexOnly)
        Toggle("Expand when Yandex Music opens", isOn: $player.autoExpandOnYandexLaunch)
        Toggle("Hide when Yandex Music quits", isOn: $player.autoHideOnYandexQuit)
        Divider()
        Button("Quit Music Notch") {
            quit()
        }
    }
}

// MARK: - Window & Hosting View (First-Mouse + Non-Activating)

final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Auto-Start LaunchAgent Manager

enum AutoStartManager {
    private static let label = "io.github.sodik4647.musicnotch"
    private static let prefKey = "island.music.launchAtLogin"

    private static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var isEnabled: Bool {
        if UserDefaults.standard.object(forKey: prefKey) == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: prefKey)
    }

    static func syncOnLaunch() {
        if isEnabled {
            install()
        }
    }

    static func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: prefKey)
        if enabled {
            install()
        } else {
            remove()
        }
    }

    private static func install() {
        guard let execPath = Bundle.main.executablePath,
              Bundle.main.bundlePath.hasSuffix(".app") else { return }
        let dir = plistURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dict: [String: Any] = [
            "Label": label,
            "ProgramArguments": [execPath],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ProcessType": "Interactive"
        ]
        if let data = try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0) {
            try? data.write(to: plistURL, options: .atomic)
        }
    }

    private static func remove() {
        try? FileManager.default.removeItem(at: plistURL)
    }
}

// MARK: - App Delegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let player = Player()
    let ui = IslandUIState()
    var panel: IslandPanel!
    var statusItem: NSStatusItem!
    private var yandexOnlyMenuItem: NSMenuItem?
    private var autoExpandMenuItem: NSMenuItem?
    private var autoHideMenuItem: NSMenuItem?
    private var launchAtLoginMenuItem: NSMenuItem?
    private var yandexAccountMenuItem: NSMenuItem?
    private var collapseFrameWorkItem: DispatchWorkItem?
    private var hidePanelWorkItem: DispatchWorkItem?
    private var watchdogTimer: Timer?
    private var lastKnownYandexRunning = false
    private var userDismissedForCurrentSession = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Prevent duplicate instances from fighting over the notch
        if let bundleID = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            if !others.isEmpty {
                exit(0)
            }
        }

        NSApp.setActivationPolicy(.accessory)
        AutoStartManager.syncOnLaunch()

        panel = IslandPanel(
            contentRect: NSRect(x: 0, y: 0, width: 280, height: 32),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = false

        let rootView = IslandView(
            player: player,
            ui: ui,
            setExpanded: { [weak self] expanded in self?.setExpanded(expanded, animated: true) },
            dismiss: { [weak self] in self?.dismissIsland() },
            quit: { [weak self] in self?.quitApp() }
        )
        let hostingView = FirstMouseHostingView(rootView: rootView)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = hostingView

        setupStatusBar()
        observeSystemEvents()

        lastKnownYandexRunning = isYandexRunning()
        let shouldStartHidden = player.autoHideOnYandexQuit && player.yandexOnly && !lastKnownYandexRunning
        setExpanded(false, animated: false)
        if shouldStartHidden {
            player.islandVisible = false
            panel.orderOut(nil)
        } else {
            player.islandVisible = true
            panel.orderFrontRegardless()
            if lastKnownYandexRunning {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                    self?.player.fetchYandexSnapshot(force: false)
                }
            }
        }

        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.reconcileYandexPresence()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        userDismissedForCurrentSession = false
        showIsland(expand: true, animated: true)
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        player.stop()
    }

    private func isYandexRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: Player.yandexBundleID).isEmpty
    }

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "music.note", accessibilityDescription: "Music Notch")

        let menu = NSMenu()
        menu.delegate = self
        let toggleItem = NSMenuItem(title: "Show / hide player", action: #selector(togglePlayer), keyEquivalent: "")
        let openItem = NSMenuItem(title: "Open Yandex Music", action: #selector(openMusic), keyEquivalent: "")
        let yandexFilterItem = NSMenuItem(title: "Yandex Music only", action: #selector(toggleYandexOnly), keyEquivalent: "")
        yandexFilterItem.state = player.yandexOnly ? .on : .off
        yandexOnlyMenuItem = yandexFilterItem

        let autoExpandItem = NSMenuItem(title: "Expand when Yandex Music opens", action: #selector(toggleAutoExpand), keyEquivalent: "")
        autoExpandItem.state = player.autoExpandOnYandexLaunch ? .on : .off
        autoExpandMenuItem = autoExpandItem

        let autoHideItem = NSMenuItem(title: "Hide when Yandex Music quits", action: #selector(toggleAutoHide), keyEquivalent: "")
        autoHideItem.state = player.autoHideOnYandexQuit ? .on : .off
        autoHideMenuItem = autoHideItem

        let loginItem = NSMenuItem(title: "Launch at login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginItem.state = AutoStartManager.isEnabled ? .on : .off
        launchAtLoginMenuItem = loginItem

        let accountItem = NSMenuItem(title: "Connect Yandex Music (likes)…", action: #selector(configureYandexAccount), keyEquivalent: "")
        yandexAccountMenuItem = accountItem

        let quitItem = NSMenuItem(title: "Quit Music Notch", action: #selector(quitApp), keyEquivalent: "")

        for item in [toggleItem, openItem, yandexFilterItem, autoExpandItem, autoHideItem, loginItem, accountItem, quitItem] {
            item.target = self
        }

        menu.addItem(toggleItem)
        menu.addItem(openItem)
        menu.addItem(.separator())
        menu.addItem(accountItem)
        menu.addItem(.separator())
        menu.addItem(yandexFilterItem)
        menu.addItem(autoExpandItem)
        menu.addItem(autoHideItem)
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)
        statusItem.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        yandexOnlyMenuItem?.state = player.yandexOnly ? .on : .off
        autoExpandMenuItem?.state = player.autoExpandOnYandexLaunch ? .on : .off
        autoHideMenuItem?.state = player.autoHideOnYandexQuit ? .on : .off
        launchAtLoginMenuItem?.state = AutoStartManager.isEnabled ? .on : .off
        if let login = player.yandexLikes.login {
            yandexAccountMenuItem?.title = "Yandex Music: \(login) ✓"
        } else if player.yandexLikes.hasToken {
            yandexAccountMenuItem?.title = "Yandex Music: connecting…"
        } else {
            yandexAccountMenuItem?.title = "Connect Yandex Music (likes)…"
        }
    }

    private func observeSystemEvents() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(
            self,
            selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        ws.addObserver(
            self,
            selector: #selector(systemDidWake),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )
        ws.addObserver(
            self,
            selector: #selector(systemDidWake),
            name: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil
        )
        ws.addObserver(
            self,
            selector: #selector(workspaceDidLaunchApplication(_:)),
            name: NSWorkspace.didLaunchApplicationNotification,
            object: nil
        )
        ws.addObserver(
            self,
            selector: #selector(workspaceDidTerminateApplication(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )
    }

    private func handleYandexLaunched() {
        lastKnownYandexRunning = true
        userDismissedForCurrentSession = false
        player.ensureStreamAlive()
        showIsland(expand: player.autoExpandOnYandexLaunch, animated: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.player.fetchYandexSnapshot(force: false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            self?.player.fetchYandexSnapshot(force: false)
        }
    }

    private func handleYandexTerminated() {
        lastKnownYandexRunning = false
        userDismissedForCurrentSession = false
        if player.autoHideOnYandexQuit {
            hideIsland(animated: true)
        }
    }

    @objc private func workspaceDidLaunchApplication(_ notification: Notification) {
        guard let launched = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              launched.bundleIdentifier == Player.yandexBundleID else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { [weak self] in
            self?.handleYandexLaunched()
        }
    }

    @objc private func workspaceDidTerminateApplication(_ notification: Notification) {
        guard let terminated = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              terminated.bundleIdentifier == Player.yandexBundleID else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, !self.isYandexRunning() else { return }
            self.handleYandexTerminated()
        }
    }

    private func reconcileYandexPresence() {
        player.ensureStreamAlive()
        let running = isYandexRunning()
        if running {
            player.yandexLikes.refreshLikesIfNeeded(force: false)
        }
        if running != lastKnownYandexRunning {
            if running {
                handleYandexLaunched()
            } else {
                handleYandexTerminated()
            }
        } else if player.islandVisible && !panel.isVisible {
            updatePanelFrame(forExpanded: player.expanded)
            panel.orderFrontRegardless()
        }
    }

    @objc private func screenChanged() {
        updatePanelFrame(forExpanded: player.expanded)
        if player.islandVisible {
            panel.orderFrontRegardless()
        }
    }

    @objc private func systemDidWake() {
        // Delay slightly so macOS finishes restoring display geometry and MediaRemote XPC after sleep
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self else { return }
            self.player.refreshAudioOutput()
            self.player.restartStreamAfterWake(force: true)
            let running = self.isYandexRunning()
            self.lastKnownYandexRunning = running
            if running {
                if !self.userDismissedForCurrentSession {
                    if !self.player.islandVisible {
                        self.showIsland(expand: self.player.autoExpandOnYandexLaunch, animated: true)
                    } else {
                        self.updatePanelFrame(forExpanded: self.player.expanded)
                        self.panel.orderFrontRegardless()
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                        self?.player.fetchYandexSnapshot(force: false)
                    }
                }
            } else {
                self.userDismissedForCurrentSession = false
                if self.player.autoHideOnYandexQuit && self.player.yandexOnly {
                    if self.player.islandVisible {
                        self.hideIsland(animated: false)
                    }
                } else {
                    self.updatePanelFrame(forExpanded: self.player.expanded)
                    if self.player.islandVisible {
                        self.panel.orderFrontRegardless()
                    }
                }
            }
        }
    }

    @objc private func togglePlayer() {
        if !player.islandVisible {
            userDismissedForCurrentSession = false
            showIsland(expand: true, animated: true)
        } else {
            setExpanded(!player.expanded, animated: true)
            panel.orderFrontRegardless()
        }
    }

    func dismissIsland() {
        userDismissedForCurrentSession = true
        hideIsland(animated: true)
    }

    @objc private func openMusic() {
        player.openMusic()
    }

    @objc private func toggleYandexOnly() {
        player.yandexOnly.toggle()
        yandexOnlyMenuItem?.state = player.yandexOnly ? .on : .off
        if !player.yandexOnly && !player.islandVisible {
            showIsland(expand: false, animated: true)
        }
    }

    @objc private func toggleAutoExpand() {
        player.autoExpandOnYandexLaunch.toggle()
        autoExpandMenuItem?.state = player.autoExpandOnYandexLaunch ? .on : .off
    }

    @objc private func toggleAutoHide() {
        player.autoHideOnYandexQuit.toggle()
        autoHideMenuItem?.state = player.autoHideOnYandexQuit ? .on : .off
        if !player.autoHideOnYandexQuit && !player.islandVisible {
            showIsland(expand: false, animated: true)
        }
    }

    @objc private func toggleLaunchAtLogin() {
        let next = !AutoStartManager.isEnabled
        AutoStartManager.setEnabled(next)
        launchAtLoginMenuItem?.state = next ? .on : .off
    }

    @objc private func configureYandexAccount() {
        NSApp.activate(ignoringOtherApps: true)
        if let login = player.yandexLikes.login {
            let alert = NSAlert()
            alert.messageText = "Yandex Music connected"
            alert.informativeText = "Account: \(login).\nThe heart in the island syncs with your Yandex Music likes."
            alert.addButton(withTitle: "Refresh likes")
            alert.addButton(withTitle: "Disconnect account")
            alert.addButton(withTitle: "Close")
            let response = alert.runModal()
            if response == .alertFirstButtonReturn {
                player.yandexLikes.refreshLikesIfNeeded(force: true)
            } else if response == .alertSecondButtonReturn {
                player.yandexLikes.disconnect()
            }
            return
        }

        let alert = NSAlert()
        alert.messageText = "Connect Yandex Music likes"
        alert.informativeText = "1. Select Get token to open Yandex sign-in in your browser.\n2. After signing in, paste the complete redirect URL or access token below.\n\nThe token is stored locally in a file accessible to your user account."

        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
        field.placeholderString = "Paste the URL containing access_token=... or the token"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Get token")
        alert.addButton(withTitle: "Cancel")

        let response = alert.runModal()
        if response == .alertSecondButtonReturn {
            NSWorkspace.shared.open(YandexMusicLikesClient.oauthURL)
            // Re-open the input prompt after browser opens so user can paste right away
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.configureYandexAccount()
            }
            return
        }
        guard response == .alertFirstButtonReturn else { return }

        let raw = field.stringValue
        player.yandexLikes.connect(rawToken: raw) { [weak self] result in
            guard let self else { return }
            NSApp.activate(ignoringOtherApps: true)
            let resultAlert = NSAlert()
            switch result {
            case .success(let login):
                resultAlert.messageText = "Account connected"
                resultAlert.informativeText = "Yandex Music (\(login)) is connected. Likes now sync automatically."
                self.player.syncLikeState()
            case .failure(let error):
                resultAlert.alertStyle = .warning
                resultAlert.messageText = "Could not connect"
                resultAlert.informativeText = error.localizedDescription
            }
            resultAlert.addButton(withTitle: "OK")
            resultAlert.runModal()
        }
    }

    @objc func quitApp() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        collapseFrameWorkItem?.cancel()
        hidePanelWorkItem?.cancel()
        player.stop()
        panel?.orderOut(nil)
        NSApp.terminate(nil)
        // Ensure accessory app exits immediately even if modal/tracking loop defers terminate
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            exit(0)
        }
    }

    private func showIsland(expand: Bool, animated: Bool) {
        hidePanelWorkItem?.cancel()
        hidePanelWorkItem = nil
        collapseFrameWorkItem?.cancel()
        collapseFrameWorkItem = nil

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let shouldAnimate = animated && !reduceMotion

        if expand {
            guard let screen = targetScreen() else { return }
            let measured = NotchMetrics.measure(for: screen)
            if player.metrics != measured { player.metrics = measured }
            let expandedRect = frame(forExpanded: true, on: screen, metrics: measured)
            panel.setFrame(expandedRect, display: false, animate: false)
            panel.orderFrontRegardless()
            if shouldAnimate {
                withAnimation(.spring(response: 0.48, dampingFraction: 0.80)) {
                    player.islandVisible = true
                    player.expanded = true
                }
            } else {
                player.islandVisible = true
                player.expanded = true
            }
        } else {
            updatePanelFrame(forExpanded: false)
            panel.orderFrontRegardless()
            if shouldAnimate {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                    player.islandVisible = true
                    player.expanded = false
                }
            } else {
                player.islandVisible = true
                player.expanded = false
            }
        }
    }

    private func hideIsland(animated: Bool) {
        hidePanelWorkItem?.cancel()
        hidePanelWorkItem = nil
        collapseFrameWorkItem?.cancel()
        collapseFrameWorkItem = nil
        ui.resetHoverStates()

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let shouldAnimate = animated && !reduceMotion

        guard shouldAnimate else {
            player.expanded = false
            player.islandVisible = false
            panel.orderOut(nil)
            return
        }

        if player.expanded {
            // Suck expanded player straight into the notch and retract the island completely
            withAnimation(.timingCurve(0.42, 0.0, 0.86, 0.14, duration: 0.34)) {
                player.expanded = false
                player.islandVisible = false
            }
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.player.islandVisible else { return }
                self.panel.orderOut(nil)
            }
            hidePanelWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.38, execute: work)
        } else {
            withAnimation(.timingCurve(0.42, 0.0, 0.86, 0.14, duration: 0.24)) {
                player.islandVisible = false
            }
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.player.islandVisible else { return }
                self.panel.orderOut(nil)
            }
            hidePanelWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: work)
        }
    }

    // MARK: Smooth Zero-Jitter Expand / Collapse

    private func targetScreen() -> NSScreen? {
        NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main ?? NSScreen.screens.first
    }

    private func frame(forExpanded expanded: Bool, on screen: NSScreen, metrics: NotchMetrics) -> NSRect {
        let center: CGFloat
        if metrics.hasNotch,
           let left = screen.auxiliaryTopLeftArea,
           let right = screen.auxiliaryTopRightArea {
            center = (left.maxX + right.minX) / 2
        } else {
            center = screen.frame.midX
        }

        let width: CGFloat
        let height: CGFloat
        if expanded {
            width = IslandView.cardWidth + 72 // Room for ambient shadow without clipping
            height = metrics.topPillTopPadding + IslandView.pillHeight + IslandView.pillCardGap + IslandView.cardHeight + 48
        } else {
            width = metrics.compactHoverWidth + 24
            height = metrics.hasNotch ? metrics.compactHeight + 4 : metrics.compactHeight + 16
        }

        return NSRect(
            x: round(center - width / 2),
            y: round(screen.frame.maxY - height),
            width: round(width),
            height: round(height)
        )
    }

    private func updatePanelFrame(forExpanded expanded: Bool) {
        guard let screen = targetScreen() else { return }
        let measured = NotchMetrics.measure(for: screen)
        if player.metrics != measured {
            player.metrics = measured
        }
        let rect = frame(forExpanded: expanded, on: screen, metrics: measured)
        panel.setFrame(rect, display: true, animate: false)
    }

    func setExpanded(_ expanded: Bool, animated: Bool) {
        guard let screen = targetScreen() else { return }
        let measured = NotchMetrics.measure(for: screen)
        if player.metrics != measured {
            player.metrics = measured
        }

        collapseFrameWorkItem?.cancel()
        collapseFrameWorkItem = nil
        ui.resetHoverStates()

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let shouldAnimate = animated && !reduceMotion

        if expanded {
            // Expand transparent panel frame FIRST so SwiftUI bloom animation has full room with zero window-resize jitter
            let expandedRect = frame(forExpanded: true, on: screen, metrics: measured)
            panel.setFrame(expandedRect, display: false, animate: false)
            panel.orderFrontRegardless()
            if shouldAnimate {
                withAnimation(.spring(response: 0.48, dampingFraction: 0.80)) {
                    player.expanded = true
                }
            } else {
                player.expanded = true
            }
        } else {
            let compactRect = frame(forExpanded: false, on: screen, metrics: measured)
            if shouldAnimate {
                withAnimation(.timingCurve(0.42, 0.0, 0.86, 0.14, duration: 0.34)) {
                    player.expanded = false
                }
                let work = DispatchWorkItem { [weak self] in
                    guard let self, !self.player.expanded else { return }
                    self.panel.setFrame(compactRect, display: false, animate: false)
                }
                collapseFrameWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.38, execute: work)
            } else {
                player.expanded = false
                panel.setFrame(compactRect, display: true, animate: false)
            }
        }
    }
}

// MARK: - Entry Point

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
