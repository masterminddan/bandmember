import AVFoundation
import AppKit
import AudioToolbox
import Combine
import CoreAudio
import CoreMedia

/// Manages playback using AVAudioEngine for sample-accurate sync of audio files,
/// and AVPlayer for video files.
class PlaybackEngine: ObservableObject {

    // ── Audio engine (shared by all audio cues) ──────────────────────
    private let audioEngine = AVAudioEngine()
    /// Brick-wall safety limiter inserted between mainMixerNode and outputNode.
    /// Each cue limits itself inside its `ChannelGainAU`, so this only acts
    /// when several cues add up past full scale on one output — and then only
    /// on that output channel, so FOH never sees a clipped signal and never
    /// gets pumped by something that's happening in the IEMs.
    private var outputLimiter: AVAudioUnitEffect?

    struct AudioCue {
        let playerNode: AVAudioPlayerNode
        /// Pitch-preserving tempo stage, present only when the cue was
        /// started at a rate other than 1 so the normal path stays untouched.
        let timePitch: AVAudioUnitTimePitch?
        let gainUnit: AVAudioUnitEffect
        let gainAU: ChannelGainAU      // raw reference for setting L/R gain
        let mixerNode: AVAudioMixerNode // unity; ramped down by fadeOutAndStopAll
        let file: AVAudioFile
        let startPosition: Double      // file offset (seconds) where scheduled segment begins
        let loopEndPosition: Double?   // if set & > startPosition, audio loops in [start, end]
    }
    private var audioCues: [UUID: AudioCue] = [:]
    /// Where a cue's playhead was at a wall-clock moment, and the tempo it
    /// has run at since. `currentTime(for:)` extrapolates from this instead
    /// of AVAudioEngine's sample-time accounting, which is unreliable across
    /// engine stop/restart cycles. Re-anchored whenever the tempo changes.
    private struct RateAnchor {
        var date: Date
        var position: Double
        var rate: Double
    }
    private var audioRateAnchors: [UUID: RateAnchor] = [:]

    /// Number of output channels currently being driven (matches the
    /// CoreAudio device chosen via `AudioOutputManager`). Used to format
    /// the multi-channel mainMixer ↔ limiter ↔ outputNode connection chain
    /// and to size each cue's `ChannelGainAU` output.
    private var currentChannelCount: Int = 2

    /// Subscriptions that watch the output device and swap it on the engine
    /// when it changes — either the user's explicit selection (`$currentUID`)
    /// or a hot plug/unplug that flips the *resolved* device underneath an
    /// unchanged selection (`resolvedDeviceChanged`).
    private var deviceCancellable: AnyCancellable?
    private var resolvedDeviceCancellable: AnyCancellable?

    /// Observer for AVAudioEngineConfigurationChange. The engine posts this
    /// (and stops itself) when the audio hardware changes underneath it —
    /// including a device idle-sleeping during a quiet stretch, which is how
    /// the engine silently goes cold between songs. We only log it; the cold
    /// state is already handled at play time by ensureEngineRunningWithLiveClock().
    private var configChangeObserver: NSObjectProtocol?

    /// Last wall-clock second the limiter tap logged its RMS reading. Used
    /// to bucket the 30-100 tap callbacks/sec down to one log line per
    /// second — enough resolution to spot drops while keeping the log tidy.
    private var lastTapLogSecond: Int = -1

    // ── Video (still uses AVPlayer per-cue) ──────────────────────────
    private var videoPlayers: [UUID: AVPlayer] = [:]
    private var videoWindows: [UUID: NSWindow] = [:]
    private var videoEndObservers: [UUID: Any] = [:]
    private var videoLoopObservers: [UUID: Any] = [:]  // boundary-time tokens

    /// Start-up state for a video cue. A video can only be started on an
    /// exact clock time once its player is ready, parked on the start frame
    /// and prerolled, and that takes anywhere from ~50 ms to a few hundred —
    /// so getting ready and being told when to start happen independently,
    /// and the cue starts as soon as both have happened.
    private struct VideoStart {
        /// Position in the file the cue starts from (seconds).
        let itemTime: Double
        /// Tempo multiplier the video plays at (pitch preserved).
        let rate: Double
        var statusObservation: NSKeyValueObservation?
        var preparing = false
        var prepared = false
        /// Host-clock time (seconds) at which `itemTime` belongs on screen.
        /// Nil until the group has been started.
        var anchorHostSeconds: Double?
    }
    private var videoStarts: [UUID: VideoStart] = [:]

    /// Shortest notice a prepared video needs to start on a requested time.
    private static let videoStartLeadSeconds: Double = 0.03
    /// With no audio to line up against, how far out a video group is
    /// started — long enough for the players to get ready first, so the
    /// videos start together and from their first frame.
    private static let videoOnlyStartLeadSeconds: Double = 0.2
    /// How long to wait for a video to get ready before starting it anyway.
    private static let videoPrepareTimeoutSeconds: Double = 2.0

    weak var store: PlaylistStore?

    // ── Init ─────────────────────────────────────────────────────────
    init() {
        // Register the custom audio units once.
        AUAudioUnit.registerSubclass(
            ChannelGainAU.self,
            as: channelGainComponentDescription,
            name: "BandMember Channel Gain",
            version: 1
        )
        AUAudioUnit.registerSubclass(
            SafetyLimiterAU.self,
            as: safetyLimiterComponentDescription,
            name: "BandMember Safety Limiter",
            version: 1
        )
        applySelectedOutputDevice()
        installOutputLimiter()
        warmUpEngine()

        // Watch the user's device choice. Switching devices requires fully
        // tearing down the engine — we stop everything, swap, and let the
        // next play() rebuild cue graphs at the new channel count.
        deviceCancellable = AudioOutputManager.shared.$currentUID
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.handleDeviceChange() }

        // Hot plug/unplug: the resolved device can change without the user's
        // selection moving (unplugging headphones falls back to the built-in
        // speakers). Rebuild the engine on those too, or the output AU stays
        // bound to the vanished device and playback goes silent.
        resolvedDeviceCancellable = AudioOutputManager.shared.resolvedDeviceChanged
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.handleDeviceChange() }

        // Record when the engine is stopped out from under us by a hardware
        // configuration change (device idle-sleep/wake, sample-rate change).
        // This is the event that leaves the engine cold between songs; logging
        // it removes the blind spot that made the dropped-cue bug hard to
        // trace (the engine silently went cold during an idle gap with no log).
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            debugLog("[ENGINE] AVAudioEngineConfigurationChange — engineRunning=\(self.audioEngine.isRunning) activeCues=\(self.audioCues.count) device=\(AudioOutputManager.shared.currentDevice?.name ?? "nil")")
        }
    }

    private func handleDeviceChange() {
        stopAll()
        applySelectedOutputDevice()
        installOutputLimiter()
        warmUpEngine()
    }

    /// Starts the audio engine idle so the first cue doesn't pay device-
    /// acquisition latency (CoreAudio sample-rate / format / clock
    /// negotiation, ~1-2 s on the first cold start with a new device).
    /// Called from init and after device swaps. AVAudioEngine running with
    /// no active sources just pulls silence at the device rate — no
    /// measurable CPU or power impact until a cue actually plays.
    private func warmUpEngine() {
        guard !audioEngine.isRunning else { return }
        do {
            try audioEngine.start()
            debugLog("[ENGINE] warmed up (idle, device acquired)")
        } catch {
            debugLog("[ENGINE] warmup start failed: \(error)")
        }
    }

    /// Guarantees the engine is running with a *live* render clock before we
    /// sync-start cues.
    ///
    /// A freshly cold-started AVAudioEngine reports an output render clock
    /// whose sampleTime hasn't begun advancing yet. Scheduling player nodes
    /// with `play(at:)` against that not-yet-ticking clock intermittently
    /// drops a cue entirely — the node's start sample-time has already passed
    /// by the time the IO proc spins up, and the buffer is silently skipped.
    /// This is the "selected a song, only the lyrics played, no audio" bug:
    /// the engine had gone cold during an idle period (USB device idle-sleep
    /// posts an AVAudioEngineConfigurationChange that stops the engine), so
    /// the next play cold-started and raced its own render clock.
    ///
    /// When the engine is already warm this is a no-op. When we have to start
    /// it, we spin — bounded — until the render clock is valid and has
    /// actually advanced, so the subsequent `play(at:)` lands on a stable
    /// timeline. The IO proc runs on CoreAudio's own thread, so blocking this
    /// (main) thread briefly does not stop the clock from ticking; it just
    /// makes us wait for it. Typical settle is a few ms; the 0.25 s ceiling
    /// only trips if the device is pathologically slow to wake, in which case
    /// we fall through and let the caller's nil-clock path play immediately.
    private func ensureEngineRunningWithLiveClock() {
        guard !audioEngine.isRunning else {
            debugLog("[ENGINE] engine already running (warm), reusing")
            return
        }
        do {
            try audioEngine.start()
        } catch {
            debugLog("[ENGINE] Failed to start audio engine: \(error)")
            return
        }

        let outputNode = audioEngine.outputNode
        var firstSample: AVAudioFramePosition?
        let deadline = Date().addingTimeInterval(0.25)
        while Date() < deadline {
            if let t = outputNode.lastRenderTime, t.isSampleTimeValid {
                if let first = firstSample {
                    if t.sampleTime > first { break }   // clock is ticking
                } else {
                    firstSample = t.sampleTime          // got a baseline
                }
            }
            usleep(2000)  // 2 ms
        }
        let settledStr = firstSample.map { _ in "clock live" } ?? "clock never reported"
        debugLog("[ENGINE] cold-started in play; \(settledStr)")
    }

    /// Pushes the user's currently selected device down to the engine's
    /// output AudioUnit. Safe to call repeatedly; defers to system default
    /// when no choice is set or the chosen device is missing.
    private func applySelectedOutputDevice() {
        let mgr = AudioOutputManager.shared
        let device = mgr.currentDevice
        currentChannelCount = max(1, device?.channelCount ?? 2)

        // If we don't have an explicit device or its CoreAudio ID isn't
        // currently visible, fall back to system default — AVAudioEngine
        // already does this on its own; just make sure we reflect channels.
        guard let dev = device,
              let outputAU = audioEngine.outputNode.audioUnit else { return }

        var deviceID: AudioDeviceID = dev.id
        let status = AudioUnitSetProperty(
            outputAU,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        if status != noErr {
            debugLog("[ENGINE] Failed to set output device \(dev.name) (status=\(status))")
        } else {
            debugLog("[ENGINE] Output device set to \(dev.name) (\(dev.channelCount) ch)")
        }
    }

    /// Inserts a `SafetyLimiterAU` between mainMixerNode and outputNode so
    /// the final bus is brick-walled at 0 dBFS, one independent limiter per
    /// physical channel the chosen device exposes. AVAudioEngine implicitly
    /// connects mainMixerNode → outputNode the first time mainMixerNode is
    /// referenced; we tear that down and splice in the limiter, using a
    /// format that matches the device's channel count.
    private func installOutputLimiter() {
        // Detach the previous limiter (device swap may have changed channels).
        if let prev = outputLimiter {
            prev.removeTap(onBus: 0)
            audioEngine.disconnectNodeOutput(audioEngine.mainMixerNode)
            audioEngine.detach(prev)
            outputLimiter = nil
        }

        let limiter = AVAudioUnitEffect(audioComponentDescription: safetyLimiterComponentDescription)
        let mainMixer = audioEngine.mainMixerNode  // forces implicit attach + connection
        let output    = audioEngine.outputNode

        // Format we want to drive the device with. Float32, non-interleaved,
        // N channels matching the device, at the device's nominal sample
        // rate. Reading the rate from CoreAudio directly avoids a slow /
        // low-pitched playback bug on devices whose rate differs from the
        // stale value AVAudioEngine reports immediately after a device swap.
        var sampleRate = AudioOutputManager.shared.currentSampleRate
        if sampleRate <= 0 {
            let nodeRate = output.outputFormat(forBus: 0).sampleRate
            sampleRate = nodeRate > 0 ? nodeRate : 48000
        }
        let multiFmt = discreteAudioFormat(sampleRate: sampleRate,
                                           channels: currentChannelCount)

        // Size the limiter for the device before it joins the graph.
        if let safetyAU = limiter.auAudioUnit as? SafetyLimiterAU {
            try? safetyAU.configure(channelCount: currentChannelCount, sampleRate: sampleRate)
        }

        audioEngine.disconnectNodeOutput(mainMixer)
        audioEngine.attach(limiter)
        audioEngine.connect(mainMixer, to: limiter, format: multiFmt)
        audioEngine.connect(limiter,   to: output,  format: multiFmt)
        outputLimiter = limiter

        // RMS tap is a developer-only diagnostic — it's the noisiest line in
        // the log (one row/sec during playback) and only earns its keep when
        // chasing a silent-playback regression. Excluded from release builds.
        #if DEBUG
        if let fmt = multiFmt { installLimiterTap(on: limiter, format: fmt) }
        #endif
    }

    #if DEBUG
    /// Once-per-second RMS log on the limiter output. This is what we'd
    /// actually be sending to the device — if a "silent playback" report
    /// coincides with non-trivial RMS here, the audio left the app fine
    /// and the problem is OS/device-side (volume sync, hardware mute).
    /// If RMS is at the noise floor while cues are active, the audio graph
    /// itself is dropping signal somewhere and we need to look upstream.
    private func installLimiterTap(on limiter: AVAudioUnitEffect, format: AVAudioFormat) {
        limiter.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            guard let self = self else { return }
            let frames = Int(buffer.frameLength)
            guard frames > 0, let chData = buffer.floatChannelData else { return }
            let chCount = Int(buffer.format.channelCount)
            var sumSq: Float = 0
            for c in 0..<chCount {
                let ptr = chData[c]
                for i in 0..<frames { sumSq += ptr[i] * ptr[i] }
            }
            let mean = sumSq / Float(frames * chCount)
            let rms  = sqrtf(mean)
            let dbfs: Float = rms > 1e-9 ? 20 * log10f(rms) : -120

            // Hop to main only to decide whether to log + read cue state.
            // Real-time-thread work here is just the RMS math above.
            DispatchQueue.main.async {
                guard !self.audioCues.isEmpty else { return }
                let nowSec = Int(Date().timeIntervalSince1970)
                if nowSec != self.lastTapLogSecond {
                    self.lastTapLogSecond = nowSec
                    debugLog(String(format: "[ENGINE] tap RMS=%.1f dBFS (cues=%d)",
                                    dbfs, self.audioCues.count))
                }
            }
        }
    }
    #endif

    deinit {
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        stopAll()
    }

    // ══════════════════════════════════════════════════════════════════
    // MARK: - Public API
    // ══════════════════════════════════════════════════════════════════

    /// Plays `item` along with everything that belongs with it: triggering
    /// a group header, or any track inside a group, starts the whole group
    /// in sync. The triggered item's start and loop points apply to all of
    /// them. Pass `alone` to audition a single track without its group.
    func play(item: PlaylistItem, alone: Bool = false) {
        let items: [PlaylistItem]
        if !alone, let store = store {
            items = store.playSet(for: item)
        } else {
            items = item.isMedia && item.isEnabled ? [item] : []
        }
        let rate = store?.playbackRate(for: item) ?? item.playbackRate
        let endStr = item.endPosition.map { String(format: "%.2f", $0) } ?? "nil"
        debugLog(String(format: "[ENGINE] play(%@) startPosition=%.2fs endPosition=%@ rate=%.2f",
                        item.name, item.startPosition, endStr, rate))
        playSynchronized(items: items,
                         startTime: item.startPosition,
                         endTime: item.endPosition,
                         rate: rate)

        // If the triggered track — or, failing that, any track started with
        // it — asks for lyrics, find a doc among them and open the presenter
        // on that track's target display.
        let lyricOwner = (item.isMedia && item.showLyrics) ? item : items.first { $0.showLyrics }
        if var owner = lyricOwner, let store = store,
           let hit = LyricsStore.shared.lyricsForChain(triggeredItemID: owner.id, store: store) {
            // The presenter follows the owner's playhead, which started
            // from the triggered item's position.
            owner.startPosition = item.startPosition
            owner.endPosition = item.endPosition
            debugLog("Lyrics: presenting for \(owner.name) (start=\(owner.startPosition)s) from \((hit.item.filePath as NSString).lastPathComponent) — \(hit.doc.segments.count) segments, model=\(hit.doc.modelUsed), created=\(hit.doc.createdAt)")
            LyricsPresenter.show(
                item: owner,
                lyrics: hit.doc,
                screenIndices: owner.lyricsOnAllDisplays
                    ? Array(NSScreen.screens.indices)
                    : [owner.targetDisplayIndex],
                engine: self
            )
        }
    }

    func stop(itemID: UUID) {
        stopAudio(itemID: itemID)
        stopVideo(itemID: itemID)
        LyricsPresenter.hide(itemID: itemID)
        store?.playingItemIDs.remove(itemID)
    }

    func stopAll() {
        for id in Array(audioCues.keys) + Array(videoPlayers.keys) {
            stop(itemID: id)
        }
        LyricsPresenter.hideAll()
        debugLog("[ENGINE] stopAll → audioEngine.stop() (app-initiated)")
        audioEngine.stop()
    }

    /// Fades out all playing audio and video over `duration` seconds, then stops.
    func fadeOutAndStopAll(duration: TimeInterval = 1.0) {
        let allAudioIDs = Array(audioCues.keys)
        let allVideoIDs = Array(videoPlayers.keys)
        guard !allAudioIDs.isEmpty || !allVideoIDs.isEmpty else { return }

        // Snapshot current volumes so we can ramp from them
        var audioStartVolumes: [UUID: Float] = [:]
        for id in allAudioIDs {
            audioStartVolumes[id] = audioCues[id]?.mixerNode.volume ?? 1.0
        }
        var videoStartVolumes: [UUID: Float] = [:]
        for id in allVideoIDs {
            videoStartVolumes[id] = videoPlayers[id]?.volume ?? 1.0
        }

        // Fade video window opacity
        for id in allVideoIDs {
            guard let window = videoWindows[id] else { continue }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = duration
                window.animator().alphaValue = 0.0
            }
        }

        // Animate volume down in steps over the duration
        let steps = 20
        let stepInterval = duration / Double(steps)
        for step in 1...steps {
            let fraction = Float(step) / Float(steps)
            let multiplier = 1.0 - fraction  // 1 → 0

            DispatchQueue.main.asyncAfter(deadline: .now() + stepInterval * Double(step)) { [weak self] in
                guard let self = self else { return }
                for id in allAudioIDs {
                    if let cue = self.audioCues[id] {
                        cue.mixerNode.volume = (audioStartVolumes[id] ?? 1.0) * multiplier
                    }
                }
                for id in allVideoIDs {
                    if let player = self.videoPlayers[id] {
                        player.volume = (videoStartVolumes[id] ?? 1.0) * multiplier
                    }
                }

                // Final step: actually stop everything
                if step == steps {
                    self.stopAll()
                    // Leave the engine warm. stopAll() calls audioEngine.stop();
                    // without re-warming, the *next* play() cold-restarts the
                    // engine and has to sync-start its player nodes against a
                    // freshly restarted render clock whose sampleTime isn't
                    // reset cleanly (see currentTime(for:)). That race can
                    // silently drop one of the synchronized cues — e.g. ESC out
                    // of a song, then hit a click track and its auto-followed
                    // "in music" cue never sounds. Mirrors handleDeviceChange().
                    self.warmUpEngine()
                }
            }
        }
    }

    func updateVolume(for item: PlaylistItem) {
        if let cue = audioCues[item.id] {
            cue.gainAU.masterGain = item.masterVolume
            cue.gainAU.leftGain  = item.leftVolume
            cue.gainAU.rightGain = item.rightVolume
            cue.gainAU.limiterEnabled = item.limiterEnabled
            cue.gainAU.limiterBoost   = item.limiterBoostGain

            // Bus → channel may have changed under the cue (user picked a
            // different bus, or remapped the bus on this device). Update
            // placement live; output channel count is fixed at allocation.
            let busStore = OutputBusStore.shared
            let deviceUID = AudioOutputManager.shared.currentDevice?.uid
            let asn: BusAssignment? = deviceUID.flatMap {
                busStore.assignment(busID: item.outputRouting.busID, deviceUID: $0)
            }
            let placement = asn ?? .stereo(startChannel: 1)
            cue.gainAU.isMonoSum    = placement.isMonoSum
            cue.gainAU.startChannel = Int32(max(0, placement.startChannel - 1))
            cue.gainAU.isMuted      = (asn == nil)
        }
        if let player = videoPlayers[item.id] {
            player.volume = item.masterVolume
        }
    }

    func isPlaying(itemID: UUID) -> Bool {
        return audioCues[itemID] != nil || videoPlayers[itemID] != nil
    }

    /// Changes the tempo of the playing cues among `items` in place. Returns
    /// false when a playing audio cue has no tempo stage (it was started at
    /// 100%), in which case the caller restarts it to hear the new tempo.
    @discardableResult
    func setPlaybackRate(_ rate: Double, for items: [PlaylistItem]) -> Bool {
        var changedAll = true
        for item in items {
            if let cue = audioCues[item.id] {
                guard let timePitch = cue.timePitch else { changedAll = false; continue }
                let position = currentTime(for: item.id) ?? cue.startPosition
                timePitch.rate = Float(rate)
                audioRateAnchors[item.id] = RateAnchor(date: Date(), position: position, rate: rate)
            }
            // A video that has not been started yet is waiting at rate 0;
            // setting a rate on it would start it early.
            if let player = videoPlayers[item.id], player.rate != 0 {
                player.rate = Float(rate)
            }
        }
        if !changedAll { debugLog("[ENGINE] setPlaybackRate(\(rate)): a cue has no tempo stage, restart needed") }
        return changedAll
    }

    /// Re-triggers `item` from where it is now, keeping its loop end. Used
    /// when the tempo changes while it plays at 100% (no tempo stage in the
    /// graph), so the new tempo is heard after a brief gap.
    func restartForRateChange(item: PlaylistItem) {
        let set = store?.playSet(for: item) ?? [item]
        guard let reference = set.first(where: { audioCues[$0.id] != nil }),
              let cue = audioCues[reference.id],
              let position = currentTime(for: reference.id) else { return }
        var trigger = item
        trigger.startPosition = position
        trigger.endPosition = cue.loopEndPosition
        debugLog(String(format: "[ENGINE] restarting %@ at %.2fs for tempo change", item.name, position))
        play(item: trigger)
    }

    // ══════════════════════════════════════════════════════════════════
    // MARK: - Synchronized playback
    // ══════════════════════════════════════════════════════════════════

    private func playSynchronized(items: [PlaylistItem], startTime: Double = 0, endTime: Double? = nil,
                                  rate: Double = 1) {
        let endStr = endTime.map { "\($0)" } ?? "nil"
        debugLog("[ENGINE] playSynchronized: \(items.map { $0.name }) startTime=\(startTime)s endTime=\(endStr) rate=\(rate)")
        logPreplaySnapshot(items: items)

        var audioItems: [(item: PlaylistItem, cue: AudioCue)] = []
        var videoItems: [(item: PlaylistItem, player: AVPlayer)]  = []

        for item in items {
            guard item.isMedia else { continue }

            if audioCues[item.id] != nil || videoPlayers[item.id] != nil {
                stop(itemID: item.id)
            }
            guard item.fileExists else {
                debugLog("[ENGINE] File not found: \(item.filePath)")
                continue
            }

            if item.mediaType == .audio {
                if let cue = prepareAudioCue(for: item, startTime: startTime, endTime: endTime, rate: rate) {
                    audioItems.append((item: item, cue: cue))
                }
            } else {
                if let player = prepareVideoPlayer(for: item, startTime: startTime, endTime: endTime, rate: rate) {
                    videoItems.append((item: item, player: player))
                }
            }
        }

        // Make sure the engine is up with a stable render clock before we
        // sync-start cues. Cold-starting it and immediately scheduling against
        // the fresh clock intermittently drops a cue — silent playback. See
        // ensureEngineRunningWithLiveClock().
        if !audioItems.isEmpty {
            ensureEngineRunningWithLiveClock()
        }

        // Mark all as playing
        for (item, _) in audioItems { store?.playingItemIDs.insert(item.id) }
        for (item, _) in videoItems { store?.playingItemIDs.insert(item.id) }

        // Start all audio nodes at the exact same sample time
        let preRoll: TimeInterval = 0.1
        // Host-clock time at which the group's first audio sample is heard;
        // videos are started against it. Without audio there's nothing to
        // match, so the videos just get a common start a moment from now.
        var startHostSeconds = Self.hostSecondsNow() + Self.videoOnlyStartLeadSeconds
        if !audioItems.isEmpty {
            let outputNode = audioEngine.outputNode
            let wallStart = Date().addingTimeInterval(preRoll)
            // Scheduled samples reach the listener late by the two limiter
            // look-aheads plus whatever the device itself adds.
            let outputDelay = (audioItems.first?.cue.gainAU.latency ?? 0)
                + (audioItems.first?.cue.timePitch?.latency ?? 0)
                + (outputLimiter?.auAudioUnit.latency ?? 0)
                + outputNode.presentationLatency
            startHostSeconds = Self.hostSecondsNow() + outputDelay
            if let nodeTime = outputNode.lastRenderTime, nodeTime.isSampleTimeValid {
                if nodeTime.isHostTimeValid {
                    startHostSeconds = CMClockMakeHostTimeFromSystemUnits(nodeTime.hostTime).seconds
                        + preRoll + outputDelay
                } else {
                    startHostSeconds += preRoll
                }
                let offsetSamples = AVAudioFramePosition(nodeTime.sampleRate * preRoll)
                let syncTime = AVAudioTime(sampleTime: nodeTime.sampleTime + offsetSamples,
                                           atRate: nodeTime.sampleRate)
                debugLog("[ENGINE] Sync-starting \(audioItems.count) audio nodes")
                for (item, cue) in audioItems {
                    cue.playerNode.play(at: syncTime)
                    audioRateAnchors[item.id] = RateAnchor(date: wallStart, position: startTime, rate: rate)
                }
            } else {
                debugLog("[ENGINE] No render time, starting immediately")
                for (item, cue) in audioItems {
                    cue.playerNode.play()
                    // No pre-roll in this path.
                    audioRateAnchors[item.id] = RateAnchor(date: Date(), position: startTime, rate: rate)
                }
            }
        }

        // Start video players, locked to the moment the audio is heard.
        // Any that aren't ready yet start when they are, at the position
        // the audio has reached by then.
        for (item, player) in videoItems {
            videoStarts[item.id]?.anchorHostSeconds = startHostSeconds
            startVideoIfReady(itemID: item.id, player: player)
        }

        debugLog("[ENGINE] All players started")
    }

    // ══════════════════════════════════════════════════════════════════
    // MARK: - Audio cue setup
    // ══════════════════════════════════════════════════════════════════

    /// Builds the audio graph:  PlayerNode → [TimePitch] → ChannelGainAU → MixerNode → MainMixer
    /// All of the cue's volume and limiting happens inside the ChannelGainAU;
    /// the mixer node stays at unity and exists for fade-outs. The time-pitch
    /// stage is only inserted for a rate other than 1.
    /// If startTime > 0, schedules from that offset. Skips if file is shorter than startTime.
    private func prepareAudioCue(for item: PlaylistItem, startTime: Double = 0, endTime: Double? = nil,
                                 rate: Double = 1) -> AudioCue? {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: item.fileURL)
        } catch {
            debugLog("[ENGINE] Can't open audio file \(item.name): \(error)")
            return nil
        }

        let sampleRate = file.processingFormat.sampleRate
        let startFrame = AVAudioFramePosition(startTime * sampleRate)

        // AVAudioFile.length underreports for MP3 / AAC (decoder priming +
        // padding ignored), losing up to ~1s at the tail. AVURLAsset.duration
        // reads the format-level metadata and matches what AVAudioPlayer
        // would play. We use it as the authoritative end-of-cue marker.
        let asset = AVURLAsset(url: item.fileURL)
        let assetDuration = CMTimeGetSeconds(asset.duration)
        let fileLengthSeconds = Double(file.length) / sampleRate
        let needsFullDecode = assetDuration.isFinite
            && assetDuration > fileLengthSeconds + 0.02

        // For skip-check, use whichever length is larger so we don't reject a
        // legitimate start time that's within the asset but past file.length.
        let effectiveLengthSeconds = max(assetDuration.isFinite ? assetDuration : 0,
                                         fileLengthSeconds)
        if startTime >= effectiveLengthSeconds {
            debugLog("[ENGINE] \(item.name) is shorter than start time \(startTime)s, skipping")
            return nil
        }

        let playerNode = AVAudioPlayerNode()
        var timePitch: AVAudioUnitTimePitch? = nil
        if rate != 1 {
            let unit = AVAudioUnitTimePitch()
            unit.rate = Float(rate)
            unit.pitch = 0
            // More overlapping grains than the default 8: cleaner on
            // sustained material at the cost of a little CPU.
            unit.overlap = 16
            timePitch = unit
        }
        let gainUnit   = AVAudioUnitEffect(audioComponentDescription: channelGainComponentDescription)
        let gainAU     = gainUnit.auAudioUnit as! ChannelGainAU
        let mixer      = AVAudioMixerNode()

        // Resolve the cue's bus → physical channel(s) on the active device.
        // No assignment on this device == intentionally silent: the chain
        // still runs (autoFollow / lyrics / timer all proceed) but no
        // audio reaches the output. This lets users mute, say, a click
        // bus on the rehearsal rig without changing per-cue routing.
        let busStore = OutputBusStore.shared
        let deviceUID = AudioOutputManager.shared.currentDevice?.uid
        let asn: BusAssignment? = deviceUID.flatMap {
            busStore.assignment(busID: item.outputRouting.busID, deviceUID: $0)
        }
        let placement = asn ?? .stereo(startChannel: 1)

        gainAU.masterGain = item.masterVolume
        gainAU.leftGain   = item.leftVolume
        gainAU.rightGain  = item.rightVolume
        gainAU.limiterEnabled = item.limiterEnabled
        gainAU.limiterBoost   = item.limiterBoostGain
        gainAU.isMonoSum  = placement.isMonoSum
        gainAU.startChannel = Int32(max(0, placement.startChannel - 1))
        gainAU.isMuted    = (asn == nil)
        try? gainAU.setOutputChannelCount(currentChannelCount,
                                          sampleRate: file.processingFormat.sampleRate)
        mixer.volume     = 1.0

        audioEngine.attach(playerNode)
        if let timePitch = timePitch { audioEngine.attach(timePitch) }
        audioEngine.attach(gainUnit)
        audioEngine.attach(mixer)

        let inFmt  = file.processingFormat
        let outFmt = discreteAudioFormat(sampleRate: inFmt.sampleRate,
                                         channels: currentChannelCount)
        if let timePitch = timePitch {
            audioEngine.connect(playerNode, to: timePitch, format: inFmt)
            audioEngine.connect(timePitch,  to: gainUnit,  format: inFmt)
        } else {
            audioEngine.connect(playerNode, to: gainUnit, format: inFmt)
        }
        audioEngine.connect(gainUnit,   to: mixer,    format: outFmt)
        audioEngine.connect(mixer, to: audioEngine.mainMixerNode, format: outFmt)

        let flushExtra = TimeInterval(timePitch?.latency ?? 0)

        // If a loop end point is set after the start, schedule the segment as a
        // looping buffer (start → end → start → end …). Otherwise play to EOF once.
        // The end point comes from the triggered item and applies to all chained items.
        if let endPos = endTime,
           endPos > startTime,
           let loopBuffer = readBuffer(from: file,
                                       startFrame: startFrame,
                                       endTime: endPos,
                                       sampleRate: sampleRate) {
            playerNode.scheduleBuffer(loopBuffer, at: nil, options: .loops, completionHandler: nil)
        } else if needsFullDecode,
                  let segmentBuffer = decodeAssetSlice(url: item.fileURL,
                                                       processingFormat: inFmt,
                                                       startTime: startTime,
                                                       assetDuration: assetDuration) {
            // MP3 / AAC path: AVAssetReader sees the full asset, so we
            // schedule a buffer holding every decoded frame. AVAudioFile-only
            // scheduling would truncate the tail by encoder priming + padding.
            debugLog(String(format: "[ENGINE] \(item.name) full-decode buffer: %d frames (%.2fs at %.0f Hz); fileLen=%.2fs assetDur=%.2fs",
                            segmentBuffer.frameLength,
                            Double(segmentBuffer.frameLength) / sampleRate,
                            sampleRate, fileLengthSeconds, assetDuration))
            playerNode.scheduleBuffer(segmentBuffer, at: nil, options: [],
                                      completionCallbackType: .dataPlayedBack) { [weak self, weak playerNode] _ in
                // .dataPlayedBack (not the default .dataConsumed): fire only
                // after the frames have actually been rendered out, so we don't
                // stop the node while the sample-rate converter / hardware
                // buffers still hold the tail (which chops the last fraction of
                // a second when file SR != device SR — e.g. 44.1k file on 48k).
                guard let playerNode = playerNode else { return }
                self?.cueDidPlayBack(itemID: item.id, playerNode: playerNode, extraFlush: flushExtra)
            }
        } else {
            // PCM / WAV / AIFF path (and fallback if full decode failed):
            // AVAudioFile.length matches the asset exactly.
            let remainingFrames = AVAudioFrameCount(file.length - startFrame)
            playerNode.scheduleSegment(file, startingFrame: startFrame,
                                       frameCount: remainingFrames, at: nil,
                                       completionCallbackType: .dataPlayedBack) { [weak self, weak playerNode] _ in
                // .dataPlayedBack (not the default .dataConsumed): fire only
                // after the frames have actually been rendered out, so we don't
                // stop the node while the sample-rate converter / hardware
                // buffers still hold the tail (which chops the last fraction of
                // a second when file SR != device SR — e.g. 44.1k file on 48k).
                guard let playerNode = playerNode else { return }
                self?.cueDidPlayBack(itemID: item.id, playerNode: playerNode, extraFlush: flushExtra)
            }
        }

        let loopEnd: Double? = {
            guard let endPos = endTime, endPos > startTime else { return nil }
            return endPos
        }()
        let cue = AudioCue(playerNode: playerNode, timePitch: timePitch, gainUnit: gainUnit,
                           gainAU: gainAU, mixerNode: mixer, file: file,
                           startPosition: startTime,
                           loopEndPosition: loopEnd)
        audioCues[item.id] = cue

        let busName = OutputBusStore.shared.bus(id: item.outputRouting.busID)?.name ?? "?"
        let placementStr: String = {
            switch placement {
            case .stereo(let c):  return "stereo@\(c)"
            case .monoSum(let c): return "monoSum@\(c)"
            }
        }()
        let mutedStr = (asn == nil) ? " MUTED(no asn for device)" : ""
        debugLog("[ENGINE] cue \(item.name): bus=\(busName) placement=\(placementStr) startCh0b=\(gainAU.startChannel) isMonoSum=\(gainAU.isMonoSum) isMuted=\(gainAU.isMuted) masterVol=\(item.masterVolume) L=\(item.leftVolume) R=\(item.rightVolume) limiter=\(item.limiterEnabled ? "+\(item.limiterBoostDB)dB" : "off") rate=\(rate) outChans=\(currentChannelCount)\(mutedStr)")
        return cue
    }

    // ══════════════════════════════════════════════════════════════════
    // MARK: - Diagnostics
    // ══════════════════════════════════════════════════════════════════

    /// Logs a full snapshot of engine + device state right before a play.
    /// Tuning aid for the intermittent silent-playback bug: comparing a
    /// silent attempt's snapshot against a working one lets us narrow down
    /// what actually differs (which device, which sample rate, whether the
    /// output AU is pointing where we think it is).
    private func logPreplaySnapshot(items: [PlaylistItem]) {
        let mgr = AudioOutputManager.shared
        let dev = mgr.currentDevice
        let devStr = dev.map { "\($0.name) (id=\($0.id), uid=\($0.uid), \($0.channelCount) ch)" } ?? "nil"
        debugLog("[ENGINE] snapshot: currentDevice=\(devStr) persistedUID=\(mgr.currentUID ?? "nil")")

        // What the output AU is actually targeting (not necessarily what
        // currentDevice says it *should* be — that's the whole question).
        if let outputAU = audioEngine.outputNode.audioUnit {
            var auDeviceID: AudioDeviceID = 0
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            let status = AudioUnitGetProperty(
                outputAU,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global, 0,
                &auDeviceID, &size
            )
            if status == noErr {
                let match = (dev?.id == auDeviceID) ? " (matches currentDevice)" : " (MISMATCH with currentDevice)"
                debugLog("[ENGINE] snapshot: output AU device id=\(auDeviceID)\(match)")
            } else {
                debugLog("[ENGINE] snapshot: output AU device query failed (status=\(status))")
            }
        } else {
            debugLog("[ENGINE] snapshot: output AU is nil")
        }

        let outFmt = audioEngine.outputNode.outputFormat(forBus: 0)
        debugLog("[ENGINE] snapshot: outputNode format sr=\(outFmt.sampleRate) ch=\(outFmt.channelCount); currentChannelCount=\(currentChannelCount); engineRunning=\(audioEngine.isRunning)")

        if let nodeTime = audioEngine.outputNode.lastRenderTime {
            debugLog("[ENGINE] snapshot: lastRenderTime sampleTimeValid=\(nodeTime.isSampleTimeValid) sampleTime=\(nodeTime.sampleTime) sampleRate=\(nodeTime.sampleRate) hostTimeValid=\(nodeTime.isHostTimeValid)")
        } else {
            debugLog("[ENGINE] snapshot: lastRenderTime=nil")
        }
    }

    // ══════════════════════════════════════════════════════════════════
    // MARK: - Current playback time (for lyrics sync etc.)
    // ══════════════════════════════════════════════════════════════════

    /// Returns the current playhead position (in seconds, absolute from file start)
    /// for the given item, or nil if it isn't currently playing.
    func currentTime(for itemID: UUID) -> Double? {
        if let cue = audioCues[itemID] {
            // Derive elapsed from wall-clock rather than playerNode's sample
            // time. sampleTime is not reset cleanly across audioEngine
            // stop/restart, which caused subsequent plays to report the wrong
            // offset. Wall-clock is plenty accurate for a 30 Hz lyric timer.
            // File time advances `rate` times as fast as the clock.
            guard let anchor = audioRateAnchors[itemID] else {
                return cue.startPosition
            }
            let elapsed = max(0, Date().timeIntervalSince(anchor.date)) * anchor.rate
            let position = anchor.position + elapsed
            if let loopEnd = cue.loopEndPosition {
                let loopLen = loopEnd - cue.startPosition
                guard loopLen > 0 else { return position }
                let inLoop = max(0, position - cue.startPosition).truncatingRemainder(dividingBy: loopLen)
                return cue.startPosition + inLoop
            }
            return position
        }
        if let player = videoPlayers[itemID] {
            let t = player.currentTime().seconds
            return t.isFinite ? t : nil
        }
        return nil
    }

    /// Wrapper around `decodeFullAssetBuffer` + `sliceBufferFromFrame` that
    /// returns the [startTime, end] slice ready to schedule on a player node.
    private func decodeAssetSlice(url: URL,
                                  processingFormat: AVAudioFormat,
                                  startTime: Double,
                                  assetDuration: Double) -> AVAudioPCMBuffer? {
        guard let full = decodeFullAssetBuffer(url: url,
                                               processingFormat: processingFormat) else {
            return nil
        }
        let startFrame = Int(startTime * processingFormat.sampleRate)
        return sliceBufferFromFrame(full, startFrame: startFrame)
    }

    /// Reads a [startFrame, endTime] segment from `file` into a PCM buffer for loop scheduling.
    private func readBuffer(from file: AVAudioFile,
                            startFrame: AVAudioFramePosition,
                            endTime: Double,
                            sampleRate: Double) -> AVAudioPCMBuffer? {
        let endFrame = min(AVAudioFramePosition(endTime * sampleRate), file.length)
        guard endFrame > startFrame else { return nil }
        let frameCount = AVAudioFrameCount(endFrame - startFrame)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: frameCount) else { return nil }
        do {
            file.framePosition = startFrame
            try file.read(into: buffer, frameCount: frameCount)
        } catch {
            debugLog("[ENGINE] Loop buffer read failed: \(error)")
            return nil
        }
        return buffer.frameLength > 0 ? buffer : nil
    }

    /// How long a finished cue's nodes are kept alive so the end of the file
    /// can drain out of the limiters' look-ahead delays (5 ms in the cue's
    /// own limiter, 5 ms in the output limiter) plus a render cycle of slack.
    private static let tailFlushSeconds: TimeInterval = 0.05

    /// Completion callback for a cue's scheduled audio; called on an
    /// AVFoundation thread once the player's last frames have been rendered.
    private func cueDidPlayBack(itemID: UUID, playerNode: AVAudioPlayerNode, extraFlush: TimeInterval = 0) {
        // `extraFlush`: the tempo stage, when present, holds more of the tail.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.tailFlushSeconds + extraFlush) { [weak self, weak playerNode] in
            guard let self = self, let playerNode = playerNode else { return }
            // Only tear down the cue this callback belongs to. If the item
            // was stopped or re-triggered in the meantime, `audioCues` holds
            // a different player (or none) and there's nothing to do.
            guard self.audioCues[itemID]?.playerNode === playerNode else { return }
            self.audioDidFinishNaturally(itemID: itemID)
        }
    }

    /// Called when an audio cue's scheduled segment finishes rendering on
    /// its own (vs. an explicit user stop). Drops the cue from the engine
    /// but intentionally leaves any open lyric presenter running — see the
    /// scheduleSegment call-site comment for why.
    private func audioDidFinishNaturally(itemID: UUID) {
        stopAudio(itemID: itemID)
        store?.playingItemIDs.remove(itemID)
    }

    private func stopAudio(itemID: UUID) {
        audioRateAnchors.removeValue(forKey: itemID)
        guard let cue = audioCues.removeValue(forKey: itemID) else { return }
        cue.playerNode.stop()
        audioEngine.disconnectNodeOutput(cue.playerNode)
        if let timePitch = cue.timePitch { audioEngine.disconnectNodeOutput(timePitch) }
        audioEngine.disconnectNodeOutput(cue.gainUnit)
        audioEngine.disconnectNodeOutput(cue.mixerNode)
        audioEngine.detach(cue.playerNode)
        if let timePitch = cue.timePitch { audioEngine.detach(timePitch) }
        audioEngine.detach(cue.gainUnit)
        audioEngine.detach(cue.mixerNode)
    }

    // ══════════════════════════════════════════════════════════════════
    // MARK: - Video player setup
    // ══════════════════════════════════════════════════════════════════

    private func prepareVideoPlayer(for item: PlaylistItem, startTime: Double = 0, endTime: Double? = nil,
                                    rate: Double = 1) -> AVPlayer? {
        let player = AVPlayer(url: item.fileURL)
        player.automaticallyWaitsToMinimizeStalling = false
        player.volume = item.masterVolume
        // Keep pitch when the tempo is changed; spectral is the cleanest.
        player.currentItem?.audioTimePitchAlgorithm = .spectral

        // Check duration — skip if video is shorter than start time
        if startTime > 0 {
            let cmTime = CMTime(seconds: startTime, preferredTimescale: 600)
            let duration = player.currentItem?.asset.duration ?? .zero
            if duration != .zero && CMTimeCompare(cmTime, duration) >= 0 {
                debugLog("[ENGINE] \(item.name) video shorter than start time, skipping")
                return nil
            }
        }

        videoPlayers[item.id] = player
        setupVideoWindow(for: item, player: player)

        // Get the player ready to start on cue: once it reports ready, park
        // it on the start frame and preroll. See `prepareVideoStart`.
        videoStarts[item.id] = VideoStart(itemTime: startTime, rate: rate)
        let itemID = item.id
        videoStarts[itemID]?.statusObservation = player.observe(\.status, options: [.initial, .new]) { [weak self] player, _ in
            guard player.status != .unknown else { return }
            DispatchQueue.main.async { self?.prepareVideoStart(itemID: itemID, player: player) }
        }
        // Never leave a video waiting on preparation that isn't going to
        // finish — after this long, start it with whatever state it's in.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.videoPrepareTimeoutSeconds) { [weak self, weak player] in
            guard let self = self, let player = player,
                  self.videoPlayers[itemID] === player,
                  self.videoStarts[itemID]?.prepared == false else { return }
            debugLog("[ENGINE] \(item.name) video still not prepared, starting anyway")
            self.videoStarts[itemID]?.prepared = true
            self.startVideoIfReady(itemID: itemID, player: player)
        }

        // If looping, install a boundary observer that seeks back to startTime
        // when the playhead reaches endTime. Otherwise stop on natural EOF.
        if let endPos = endTime, endPos > startTime {
            let endCM = CMTime(seconds: endPos, preferredTimescale: 600)
            let token = player.addBoundaryTimeObserver(forTimes: [NSValue(time: endCM)],
                                                       queue: .main) { [weak player] in
                let backTo = CMTime(seconds: startTime, preferredTimescale: 600)
                player?.seek(to: backTo, toleranceBefore: .zero, toleranceAfter: .zero)
            }
            videoLoopObservers[item.id] = token
        } else {
            let observer = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: player.currentItem,
                queue: .main
            ) { [weak self] _ in
                self?.stop(itemID: item.id)
            }
            videoEndObservers[item.id] = observer
        }

        return player
    }

    private static func hostSecondsNow() -> Double {
        CMClockGetTime(CMClockGetHostTimeClock()).seconds
    }

    /// Parks a ready player on its start frame and prerolls it, after which
    /// it can be started on an exact host-clock time.
    private func prepareVideoStart(itemID: UUID, player: AVPlayer) {
        guard videoPlayers[itemID] === player,
              let state = videoStarts[itemID], !state.preparing else { return }
        videoStarts[itemID]?.preparing = true

        guard player.status == .readyToPlay else {
            // Failed to load. Nothing to line up; let AVPlayer do what it can.
            debugLog("[ENGINE] video player not ready (status=\(player.status.rawValue)), starting unsynchronized")
            videoStarts[itemID]?.prepared = true
            startVideoIfReady(itemID: itemID, player: player)
            return
        }

        let start = CMTime(seconds: state.itemTime, preferredTimescale: 600)
        player.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player] _ in
            DispatchQueue.main.async {
                guard let self = self, let player = player,
                      self.videoPlayers[itemID] === player,
                      player.status == .readyToPlay else { return }
                player.preroll(atRate: Float(state.rate)) { [weak self, weak player] _ in
                    DispatchQueue.main.async {
                        guard let self = self, let player = player,
                              self.videoPlayers[itemID] === player else { return }
                        self.videoStarts[itemID]?.prepared = true
                        self.startVideoIfReady(itemID: itemID, player: player)
                    }
                }
            }
        }
    }

    /// Starts a video once it is both prepared and has been given its start
    /// time. If that time is already too close (or past), the video starts
    /// as soon as it can, from wherever the audio will be by then — it comes
    /// in a few frames late but in step, rather than on its first frame and
    /// behind for the whole cue.
    private func startVideoIfReady(itemID: UUID, player: AVPlayer) {
        guard videoPlayers[itemID] === player,
              let state = videoStarts[itemID], state.prepared,
              let anchor = state.anchorHostSeconds else { return }
        videoStarts[itemID]?.anchorHostSeconds = nil   // start once

        // A synchronized start is only legal on a ready player.
        guard player.status == .readyToPlay else {
            player.rate = Float(state.rate)
            return
        }
        let hostStart = max(anchor, Self.hostSecondsNow() + Self.videoStartLeadSeconds)
        let itemTime = state.itemTime + (hostStart - anchor) * state.rate
        if hostStart > anchor {
            debugLog(String(format: "[ENGINE] video ready %.0f ms late; joining at %.2fs",
                            (hostStart - anchor) * 1000, itemTime))
        }
        player.setRate(Float(state.rate),
                       time: CMTime(seconds: itemTime, preferredTimescale: 1_000_000),
                       atHostTime: CMTime(seconds: hostStart, preferredTimescale: 1_000_000_000))
    }

    private func stopVideo(itemID: UUID) {
        videoStarts.removeValue(forKey: itemID)?.statusObservation?.invalidate()
        let player = videoPlayers[itemID]
        if let token = videoLoopObservers.removeValue(forKey: itemID) {
            player?.removeTimeObserver(token)
        }
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        videoPlayers.removeValue(forKey: itemID)

        if let window = videoWindows.removeValue(forKey: itemID) {
            window.orderOut(nil)
            window.close()
        }
        if let obs = videoEndObservers.removeValue(forKey: itemID) {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    /// Tracks the next window level to assign so newer videos stack on top.
    private static var nextVideoLevel: Int = NSWindow.Level.screenSaver.rawValue

    private func setupVideoWindow(for item: PlaylistItem, player: AVPlayer) {
        let screens = NSScreen.screens
        guard item.targetDisplayIndex < screens.count else {
            debugLog("[ENGINE] Display \(item.targetDisplayIndex) not available for \(item.name), skipping video")
            return
        }
        let screen = screens[item.targetDisplayIndex]

        // Each new video window gets a higher level so it stacks on top of existing ones.
        PlaybackEngine.nextVideoLevel += 1
        let level = NSWindow.Level(rawValue: PlaybackEngine.nextVideoLevel)

        let window = NSWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        window.level = level
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        window.hasShadow = false

        let playerLayer = AVPlayerLayer(player: player)
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = CGColor.black

        let contentView = VideoLayerView(frame: CGRect(origin: .zero, size: screen.frame.size))
        contentView.playerLayer = playerLayer
        contentView.wantsLayer = true
        contentView.layer = CALayer()
        contentView.layer?.addSublayer(playerLayer)
        playerLayer.frame = contentView.bounds

        // Overlay that hides the mouse pointer while it's over the video.
        let cursorHider = CursorHidingView(frame: contentView.bounds)
        cursorHider.autoresizingMask = [.width, .height]
        contentView.addSubview(cursorHider)

        window.contentView = contentView
        window.setFrame(screen.frame, display: true)
        window.orderFrontRegardless()
        videoWindows[item.id] = window
    }
}

// MARK: - Video Layer View

private class VideoLayerView: NSView {
    var playerLayer: AVPlayerLayer?
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer?.frame = bounds
        CATransaction.commit()
    }
}
