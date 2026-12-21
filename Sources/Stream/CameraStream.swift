import AppKit
import AVFoundation
import AVKit
import Combine
import os

private let videoLog = Logger(subsystem: "fr.teos.AventMonitor", category: "video")

/// One live camera: RTSP from the embedded bridge, through a `MediaPipeline`, to a
/// display layer shown in a native window or in system Picture in Picture.
@MainActor
final class CameraStream: NSObject, ObservableObject {
    enum Status: Equatable {
        case idle, waitingForBridge, connecting, live
        /// `detail` is the raw error (RTSP status, network message), shown only on hover.
        case failed(String, detail: String? = nil)

        var label: String {
            switch self {
            case .idle: return "Arrêté"
            case .waitingForBridge: return "Démarrage du pont…"
            case .connecting: return "Connexion à la caméra…"
            case .live: return "En direct"
            case .failed(let message, _): return message
            }
        }

        var detail: String? {
            if case .failed(_, let detail) = self { return detail }
            return nil
        }
    }

    let cameraID: String
    @Published var name: String
    @Published private(set) var status: Status = .idle {
        didSet {
            guard status != oldValue else { return }
            videoLog.notice("\(self.name, privacy: .public): \(self.status.label, privacy: .public)")
            // Down while running: keep the last picture on screen, dimmed, with a loader in PiP.
            let interrupted = running && status != .live
            onPipeline { $0.interrupted = interrupted }
        }
    }
    @Published private(set) var videoSize = CGSize(width: 16, height: 9) {
        didSet {
            guard videoSize != oldValue else { return }
            applyAspectRatio()
            rememberHeight(videoSize.height, of: quality)
        }
    }
    @Published private(set) var pipActive = false {
        didSet {
            // PiP shows only the video layer, so the sound bars go into the picture itself.
            let active = pipActive
            onPipeline { $0.drawsOverlays = active }
            guard pipActive != oldValue else { return }
            updateQuality()
            // Leaving PiP, the window comes back a moment later: judge its size then.
            if !pipActive { scheduleQualityCheck(after: 0.5) }
        }
    }
    @Published private(set) var pipPossible = false
    /// Room sound level 0…3, nil until the camera sends audio.
    @Published private(set) var soundLevel: Int?
    @Published var muted = UserDefaults.standard.bool(forKey: DefaultsKey.muted) {
        didSet {
            applyMute()
            UserDefaults.standard.set(muted, forKey: DefaultsKey.muted)
        }
    }
    /// Sound plays only where the user asked for the camera (window or PiP),
    /// not for the menu's live preview.
    var audible = true {
        didSet { if audible != oldValue { applyMute() } }
    }
    /// Feeds `previewLayer` too, while the menu shows this camera live.
    var previewing = false {
        didSet {
            guard previewing != oldValue else { return }
            let previewing = previewing
            let targets = targets
            ioQueue.async { targets.previewEnabled = previewing }
            if !previewing { previewLayer.clear() }
        }
    }

    /// Talking through the camera: `preparing` while the bridge reopens the stream with a
    /// return channel, `ready` once it can carry our voice, `talking` while the mic is open.
    enum TalkState: Equatable {
        case off, preparing, ready, talking
        case failed(String)

        var isActive: Bool { self == .preparing || self == .ready || self == .talking }
    }

    /// The camera's two streams, served by the bridge at `<camera path>/hd` and `/sd`:
    /// its highest and its lowest resolution.
    enum Quality: String, CaseIterable {
        case hd, sd

        var label: String { self == .hd ? "HD" : "SD" }
    }

    /// How `quality` is chosen: by the app, or forced by the user. Kept per camera.
    enum QualityMode: String, CaseIterable {
        /// SD while in PiP, or while the window is too small on screen to show more than
        /// SD's pixels; HD otherwise.
        case auto, hd, sd
    }

    @Published var qualityMode: QualityMode {
        didSet {
            guard qualityMode != oldValue else { return }
            UserDefaults.standard.set(qualityMode.rawValue, forKey: DefaultsKey.qualityMode(cameraID))
            updateQuality()
        }
    }

    /// The stream being shown. Changing it reconnects to the other stream, with the last
    /// picture on screen meanwhile (and PiP kept alive on it).
    @Published private(set) var quality: Quality

    /// Picture height of each stream, as last seen from this camera. Until SD has been
    /// seen, it is assumed to be 360 lines.
    private var knownHeights: [Quality: CGFloat]

    @Published private(set) var talk: TalkState = .off
    @Published var pinned = UserDefaults.standard.bool(forKey: DefaultsKey.pinned) {
        didSet {
            applyPin()
            UserDefaults.standard.set(pinned, forKey: DefaultsKey.pinned)
        }
    }

    /// The window's picture. A plain layer, not a video renderer, so it never stays black
    /// while frames arrive: not after PiP, a display change or hours hidden behind PiP.
    /// Transparent where it has no picture, which lets `pipLayer` show through when
    /// VideoToolbox cannot decode the stream and only compressed frames are left.
    let videoLayer = PictureLayer(gravity: .resizeAspect)
    /// The same frames again, for PiP: AVKit takes this layer into the PiP window. It sits
    /// under `videoLayer` in the window. Replaced each time PiP ends (see `renewPiPLayer`).
    @Published private(set) var pipLayer: AVSampleBufferDisplayLayer
    /// Second display of the same pictures, for the menu's tile (a layer has a single parent).
    let previewLayer = PictureLayer(gravity: .resizeAspectFill)
    var urlProvider: () -> URL? = { nil }
    /// Called when the user closes PiP without asking to restore the window.
    var onPiPDismissed: (() -> Void)?
    /// Asks the app to open a window for this camera: leaving PiP when the window was
    /// closed during it.
    var onWindowWanted: (() -> Void)?
    /// Called when sound or movement is detected, at most once a second per kind.
    var onActivity: ((ActivityCenter.Kind) -> Void)?
    /// Called with an occasional still, for the panel's thumbnail.
    var onThumbnail: ((CGImage) -> Void)?
    /// Asks the app to serve this camera with a return audio channel, or to stop.
    var onTalkbackWanted: ((Bool) -> Void)?
    /// Whether the bridge currently offers return channels.
    var talkbackActive: () -> Bool = { false }

    /// Time since the last video frame, for display.
    var secondsSinceLastFrame: TimeInterval { pipeline.secondsSinceLastFrame }

    private enum DefaultsKey {
        static let muted = "muted"
        static let pinned = "pinned"
        static func qualityMode(_ cameraID: String) -> String { "qualityMode.\(cameraID)" }
        static func streamHeights(_ cameraID: String) -> String { "streamHeights.\(cameraID)" }
    }

    private weak var window: NSWindow?
    private var wantsPiP = false
    /// When PiP was asked for, for the log.
    private var pipRequestedAt = Date.distantPast
    private var restoringFromPiP = false
    private var running = false
    private var client: RTSPClient?
    private let pipeline: MediaPipeline
    private let ioQueue: DispatchQueue
    /// Where the I/O queue sends frames. Confined to the I/O queue.
    private final class DisplayTargets: @unchecked Sendable {
        var pip: AVSampleBufferVideoRenderer
        /// Whether frames also go to `previewLayer`.
        var previewEnabled = false
        init(pip: AVSampleBufferVideoRenderer) {
            self.pip = pip
        }
    }
    private let targets: DisplayTargets
    private var pip: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    private var watchdog: Timer?
    private var retryWork: DispatchWorkItem?
    private var retryDelay: TimeInterval = 1
    private var connectStarted = Date()
    private var appNapGuard: NSObjectProtocol?
    private var backchannel: G711.Law?
    private var microphone: MicrophoneCapture?
    private var talkTimeout: DispatchWorkItem?

    /// Talk mode ends by itself after this long without talking, because the return channel
    /// interferes with lullabies (aventproxy #72) and should not stay open by accident.
    static let talkIdleTimeout: TimeInterval = 180
    static let talkPrepareTimeout: TimeInterval = 45

    init(cameraID: String, name: String) {
        self.cameraID = cameraID
        self.name = name
        let mode = UserDefaults.standard.string(forKey: DefaultsKey.qualityMode(cameraID))
            .flatMap(QualityMode.init(rawValue:)) ?? .auto
        _qualityMode = Published(initialValue: mode)
        _quality = Published(initialValue: mode == .sd ? .sd : .hd)
        let heights = UserDefaults.standard.dictionary(forKey: DefaultsKey.streamHeights(cameraID)) as? [String: Double] ?? [:]
        knownHeights = Dictionary(uniqueKeysWithValues: heights.compactMap { key, value in
            Quality(rawValue: key).map { ($0, CGFloat(value)) }
        })
        let queue = DispatchQueue(label: "camera.stream.io", qos: .userInteractive)
        ioQueue = queue
        pipeline = MediaPipeline(queue: queue)
        let pipDisplay = Self.makeDisplayLayer()
        _pipLayer = Published(initialValue: pipDisplay)
        targets = DisplayTargets(pip: pipDisplay.sampleBufferRenderer)
        super.init()
        previewLayer.backgroundColor = NSColor.black.cgColor

        let video = videoLayer
        let preview = previewLayer
        let targets = targets
        let muted = muted
        onPipeline { [weak self] pipeline in
            pipeline.muted = muted
            pipeline.onDisplay = { sample in
                if let picture = CMSampleBufferGetImageBuffer(sample) {
                    video.show(picture)
                    if targets.previewEnabled { preview.show(picture) }
                }
                Self.show(sample, on: targets.pip)
            }
            pipeline.onFirstFrame = { self?.onMain { $0.didReceiveFirstFrame() } }
            pipeline.onDimensions = { dims in
                self?.onMain { $0.videoSize = CGSize(width: CGFloat(dims.width), height: CGFloat(dims.height)) }
            }
            pipeline.onSoundLevel = { level in self?.onMain { $0.soundLevel = level } }
            pipeline.onActivity = { kind in self?.onMain { $0.onActivity?(kind) } }
            pipeline.onThumbnail = { image in self?.onMain { $0.onThumbnail?(image) } }
        }
    }

    /// Off screen (under the window's picture, or with the window hidden) the PiP layer's
    /// renderer may stop draining: drop the backlog so it resumes on a live frame.
    private nonisolated static func show(_ sample: CMSampleBuffer, on renderer: AVSampleBufferVideoRenderer) {
        recoverIfStalled(renderer)
        if !renderer.isReadyForMoreMediaData { renderer.flush() }
        renderer.enqueue(sample)
    }

    private static func makeDisplayLayer() -> AVSampleBufferDisplayLayer {
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        return layer
    }

    /// A display layer that has been through PiP can stay black for good, or for seconds,
    /// once AVKit hands it back. So after each PiP session the PiP layer is replaced, with
    /// a PiP controller bound to the new one.
    private func renewPiPLayer() {
        let old = pipLayer
        let renderer = old.sampleBufferRenderer
        possibleObservation = nil
        pip?.delegate = nil
        pip = nil
        pipPossible = false

        let fresh = Self.makeDisplayLayer()
        nonisolated(unsafe) let freshRenderer = fresh.sampleBufferRenderer
        let targets = targets
        ioQueue.async { targets.pip = freshRenderer }
        pipLayer = fresh
        renderer.flush(removingDisplayedImage: true, completionHandler: nil)
        old.removeFromSuperlayer()
        if window != nil { setUpPiP() }
    }

    /// A renderer that failed, or that needs a flush to resume (after a display or GPU
    /// change, or the screen locking), keeps its last image or goes black while we keep
    /// enqueuing frames. Runs on the I/O queue before each frame.
    private nonisolated static func recoverIfStalled(_ renderer: AVSampleBufferVideoRenderer) {
        let reason: String
        if renderer.status == .failed {
            reason = "failed: \(renderer.error?.localizedDescription ?? "unknown error")"
        } else if renderer.requiresFlushToResumeDecoding {
            reason = "requires flush to resume decoding"
        } else {
            return
        }
        videoLog.notice("Flushing video renderer: \(reason, privacy: .public)")
        renderer.flush()
    }

    /// Runs `body` on the I/O queue, which owns the pipeline.
    private func onPipeline(_ body: @escaping @Sendable (MediaPipeline) -> Void) {
        let pipeline = pipeline
        ioQueue.async { body(pipeline) }
    }

    /// Hops back to the main thread from the I/O queue.
    private nonisolated func onMain(_ body: @escaping @MainActor (CameraStream) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated { body(self) }
        }
    }

    // MARK: Lifecycle

    func start() {
        guard !running else { return }
        running = true
        // In PiP our own windows are hidden, so macOS would App Nap the app after a while
        // and throttle the stream feeding the PiP window.
        appNapGuard = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Live camera stream")
        retryDelay = 1
        connect()
        watchdog = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkHealth() }
        }
    }

    func stop() {
        if talk != .off { endTalk() }
        running = false
        if let appNapGuard { ProcessInfo.processInfo.endActivity(appNapGuard) }
        appNapGuard = nil
        watchdog?.invalidate()
        watchdog = nil
        retryWork?.cancel()
        client?.stop()
        client = nil
        onPipeline { $0.stop() }
        soundLevel = nil
        if pip?.isPictureInPictureActive == true { pip?.stopPictureInPicture() }
        videoLayer.clear()
        pipLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        previewLayer.clear()
        status = .idle
    }

    /// Reconnects, picking up a new bridge URL if the bridge restarted.
    func restart() {
        guard running else { return }
        retryDelay = 1
        connect()
    }

    private func connect() {
        guard running else { return }
        retryWork?.cancel()
        client?.stop()
        client = nil
        quality = wantedQuality()
        guard let url = urlProvider()?.appendingPathComponent(quality.rawValue) else {
            status = .waitingForBridge
            scheduleRetry()
            return
        }
        status = .connecting
        connectStarted = Date()
        onPipeline { $0.reset() }
        soundLevel = nil

        stopMicrophone()
        backchannel = nil
        if talk == .ready || talk == .talking { talk = .preparing }

        let c = RTSPClient(url: url, queue: ioQueue)
        let pipeline = pipeline
        c.onPacket = { media, data in pipeline.push(media, data) }
        c.onPlaying = { [weak self] law in
            DispatchQueue.main.async { self?.didStartPlaying(backchannel: law) }
        }
        c.onClose = { [weak self] error in
            DispatchQueue.main.async { self?.connectionClosed(error) }
        }
        client = c
        c.start()
    }

    private func connectionClosed(_ error: Error?) {
        guard running else { return }
        videoLog.notice("\(self.name, privacy: .public): connection closed: \(error?.localizedDescription ?? "no error", privacy: .public)")
        client = nil
        stopMicrophone()
        backchannel = nil
        if talk == .ready || talk == .talking { talk = .preparing }
        status = .failed("Impossible de joindre la caméra", detail: error?.localizedDescription ?? "Flux interrompu")
        scheduleRetry()
    }

    private func scheduleRetry() {
        guard running else { return }
        let work = DispatchWorkItem { [weak self] in self?.connect() }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay, execute: work)
        retryDelay = min(retryDelay * 2, 15)
    }

    private func didReceiveFirstFrame() {
        guard running else { return }
        status = .live
        retryDelay = 1
        startPiPIfWanted()
        refreshPiPLayout()
    }

    /// Reconnects a stream that stopped delivering frames.
    private func checkHealth() {
        guard running else { return }
        switch status {
        case .live where pipeline.secondsSinceLastFrame > 10:
            status = .failed("Image figée, reconnexion…")
            connect()
        case .connecting where Date().timeIntervalSince(connectStarted) > 60:
            status = .failed("La caméra ne répond pas")
            connect()
        default:
            break
        }
    }

    // MARK: Talk

    /// Enters talk mode: asks for the microphone, then for a stream with a return channel.
    func beginTalk() {
        guard !talk.isActive else { return }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            prepareTalk()
        case .notDetermined:
            talk = .preparing
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.talk == .preparing else { return }
                    if granted { self.prepareTalk() } else { self.failTalk("Accès au micro refusé") }
                }
            }
        default:
            talk = .failed("Autorisez le micro dans Réglages Système › Confidentialité et sécurité › Micro")
        }
    }

    private func prepareTalk() {
        talk = .preparing
        scheduleTalkTimeout(Self.talkPrepareTimeout) { [weak self] in
            self?.failTalk("La caméra n'a pas ouvert le micro à temps")
        }
        if backchannel != nil {
            talkReady()
        } else {
            onTalkbackWanted?(true)
        }
    }

    private func didStartPlaying(backchannel law: G711.Law?) {
        guard running else { return }
        backchannel = law
        guard talk == .preparing else { return }
        if law != nil {
            talkReady()
        } else if talkbackActive() {
            failTalk("Le pont n'a pas proposé de canal retour")
        }
        // Otherwise the bridge is still restarting with talkback; it will reconnect us.
    }

    private func talkReady() {
        talk = .ready
        scheduleTalkTimeout(Self.talkIdleTimeout) { [weak self] in self?.endTalk() }
    }

    /// Opens the microphone, while the button or the space bar is held.
    func startTalking() {
        guard talk == .ready, let law = backchannel, let client else { return }
        talkTimeout?.cancel()
        let mic = MicrophoneCapture(law: law, queue: ioQueue) { frame in client.sendAudio(frame) }
        do {
            try mic.start()
        } catch {
            failTalk(error.localizedDescription)
            return
        }
        microphone = mic
        talk = .talking
        applyMute() // the camera's sound would come back through our microphone
    }

    func stopTalking() {
        guard talk == .talking else { return }
        stopMicrophone()
        client?.endTalkspurt()
        talkReady()
        applyMute()
    }

    /// Leaves talk mode and lets the bridge drop the return channel.
    func endTalk() {
        let wasActive = talk.isActive
        talkTimeout?.cancel()
        stopMicrophone()
        talk = .off
        applyMute()
        if wasActive { onTalkbackWanted?(false) }
    }

    /// Called by the app when the bridge could not be restarted with talkback.
    func talkUnavailable(_ message: String) {
        guard talk.isActive else { return }
        failTalk(message)
    }

    private func failTalk(_ message: String) {
        endTalk()
        talk = .failed(message)
    }

    private func stopMicrophone() {
        microphone?.stop()
        microphone = nil
    }

    private func scheduleTalkTimeout(_ delay: TimeInterval, _ body: @escaping () -> Void) {
        talkTimeout?.cancel()
        let work = DispatchWorkItem(block: body)
        talkTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func applyMute() {
        let silent = muted || !audible || talk == .talking
        onPipeline { $0.muted = silent }
    }

    // MARK: Window

    /// Shows the camera's open window again (bringing it back from PiP), or starts PiP
    /// from it. False if the camera has no window.
    func reveal(pip wantsPiP: Bool) -> Bool {
        guard window != nil || pipActive else { return false }
        if wantsPiP {
            requestPiP()
            return true
        }
        if pipActive {
            restoringFromPiP = true
            pip?.stopPictureInPicture()
        }
        showWindow()
        return true
    }

    /// Brings the window to the front, or opens a new one if it was closed during PiP.
    private func showWindow() {
        if let window {
            window.makeKeyAndOrderFront(nil)
        } else {
            onWindowWanted?()
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The window shows only the "playing in PiP" placeholder while PiP runs, so it is
    /// hidden. AVKit has been seen bringing it back as PiP starts: hide it again.
    private func hideWindowDuringPiP() {
        guard pipActive, let window, window.isVisible else { return }
        window.orderOut(nil)
    }

    private var windowCloseObserver: NSObjectProtocol?
    private var windowSizeObservers: [NSObjectProtocol] = []

    func attach(window: NSWindow) {
        guard self.window !== window else { return }
        self.window = window
        if let windowCloseObserver { NotificationCenter.default.removeObserver(windowCloseObserver) }
        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, self.window === window else { return }
                self.window = nil
                self.windowSizeObservers.forEach(NotificationCenter.default.removeObserver)
                self.windowSizeObservers.removeAll()
            }
        }
        observeSize(of: window)
        window.title = name
        window.isMovableByWindowBackground = true
        applyAspectRatio()
        applyPin()
        setUpPiP()
        updateQuality()
    }

    // MARK: Quality

    /// The stream `qualityMode` asks for now.
    private func wantedQuality() -> Quality {
        switch qualityMode {
        case .hd: return .hd
        case .sd: return .sd
        case .auto: break
        }
        if pipActive { return .sd }
        guard let window, window.isVisible, let content = window.contentView else { return quality }
        let shown = content.bounds.height * window.backingScaleFactor
        let sd = knownHeights[.sd] ?? 360
        // A margin either way, so a window resized around the limit does not flip back and forth.
        if shown <= sd * 1.25 { return .sd }
        if shown >= sd * 1.5 { return .hd }
        return quality
    }

    /// Reconnects to the other stream if `qualityMode` asks for it.
    private func updateQuality() {
        let wanted = wantedQuality()
        guard wanted != quality else { return }
        videoLog.notice("\(self.name, privacy: .public): quality \(wanted.label, privacy: .public) (\(self.qualityMode.rawValue, privacy: .public))")
        quality = wanted
        restart()
    }

    private var qualityCheck: DispatchWorkItem?

    /// Judges the window's size once it has settled, rather than on every step of a resize.
    private func scheduleQualityCheck(after delay: TimeInterval) {
        qualityCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.updateQuality() }
        qualityCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func observeSize(of window: NSWindow) {
        windowSizeObservers.forEach(NotificationCenter.default.removeObserver)
        let center = NotificationCenter.default
        windowSizeObservers = [NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
                               NSWindow.didChangeBackingPropertiesNotification].map { name in
            center.addObserver(forName: name, object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self, self.window === window else { return }
                    self.scheduleQualityCheck(after: window?.inLiveResize == true ? 1 : 0.3)
                }
            }
        }
    }

    private func rememberHeight(_ height: CGFloat, of quality: Quality) {
        guard height > 0, knownHeights[quality] != height else { return }
        knownHeights[quality] = height
        let stored = Dictionary(uniqueKeysWithValues: knownHeights.map { ($0.key.rawValue, Double($0.value)) })
        UserDefaults.standard.set(stored, forKey: DefaultsKey.streamHeights(cameraID))
        if quality == .sd { scheduleQualityCheck(after: 0.3) }
    }

    /// Locks live resizing to the video's proportions and snaps the current frame to them,
    /// so the window never shows black bars around the picture.
    private func applyAspectRatio() {
        guard let window, videoSize.width > 0, videoSize.height > 0 else { return }
        // SwiftUI windows extend their content under the title bar, which would make the
        // ratio apply to video + title bar; keep the content below it so it's the video alone.
        if window.styleMask.contains(.fullSizeContentView), !window.styleMask.contains(.fullScreen) {
            window.styleMask.remove(.fullSizeContentView)
        }
        window.contentAspectRatio = videoSize
        guard !window.styleMask.contains(.fullScreen) else { return }
        let content = window.contentRect(forFrameRect: window.frame)
        let height = (content.width * videoSize.height / videoSize.width).rounded()
        guard abs(height - content.height) >= 1 else { return }
        var target = content
        target.size.height = height
        target.origin.y = content.maxY - height // keep the title bar in place
        window.setFrame(window.frameRect(forContentRect: target), display: true, animate: false)
    }

    private func applyPin() {
        guard let window else { return }
        window.level = pinned ? .floating : .normal
        if pinned {
            window.collectionBehavior.insert([.canJoinAllSpaces, .fullScreenAuxiliary])
        } else {
            window.collectionBehavior.remove([.canJoinAllSpaces, .fullScreenAuxiliary])
        }
    }

    // MARK: Picture in Picture

    func requestPiP() {
        if pipActive { return }
        if !wantsPiP { pipRequestedAt = Date() }
        wantsPiP = true
        videoLog.notice("\(self.name, privacy: .public): PiP requested (live \(self.status == .live, privacy: .public), controller \(self.pip != nil, privacy: .public), possible \(self.pip?.isPictureInPicturePossible ?? false, privacy: .public))")
        startPiPIfWanted()
    }

    func togglePiP() {
        if pipActive {
            pip?.stopPictureInPicture()
        } else {
            requestPiP()
        }
    }

    private func setUpPiP() {
        guard pip == nil, AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: pipLayer, playbackDelegate: self)
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.requiresLinearPlayback = true
        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] c, _ in
            let possible = c.isPictureInPicturePossible
            DispatchQueue.main.async {
                guard let self else { return }
                videoLog.notice("\(self.name, privacy: .public): PiP possible: \(possible, privacy: .public)")
                self.pipPossible = possible
                self.startPiPIfWanted()
            }
        }
        pip = controller
    }

    /// macOS PiP bug: AVKit mirrors our display layer through a CALayerHost,
    /// scales it with its own transform, but sizes its content view only once,
    /// for the starting PiP size. Keep our layer at the PiP window's size (so
    /// AVKit's scale lines up) and make AVKit's views follow the window.
    /// AVKit's internal layers are left alone: touching them crops the picture.
    private func fitLayerToPiP() {
        guard pipActive,
              let panel = NSApp.windows.first(where: { String(describing: type(of: $0)).contains("PIP") }),
              let content = panel.contentView
        else { return }
        observePiPResizes(of: panel)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pipLayer.frame = content.bounds
        CATransaction.commit()
        trackWindowSize(in: content)
    }

    /// After a reconnect PiP has been seen drawing the video off to the side of its window.
    /// Changing the layer's size makes AVKit lay the video out again, as a PiP resize does;
    /// fitLayerToPiP then puts the size back.
    private func refreshPiPLayout() {
        guard pipActive else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pipLayer.frame = pipLayer.frame.insetBy(dx: 1, dy: 1)
        CATransaction.commit()
        DispatchQueue.main.async { self.fitLayerToPiP() }
    }

    private func trackWindowSize(in content: NSView) {
        for view in content.subviews where String(describing: type(of: view)).hasPrefix("AVPictureInPicture") {
            view.autoresizingMask = [.width, .height]
            if view.frame != content.bounds { view.frame = content.bounds }
            view.needsLayout = true
        }
        keepParkedHostViewsOffscreen(in: content, root: content)
    }

    /// AVKit parks an opaque black host view just above the PiP content and
    /// re-parks it during its own layout, so as the window grows it slides
    /// into view as a black band at the top. Push it back above the top edge
    /// whenever AVKit moves it. A host view at origin zero is AVKit's real
    /// one and is left alone.
    private func keepParkedHostViewsOffscreen(in view: NSView, root: NSView) {
        for sub in view.subviews {
            if String(describing: type(of: sub)) == "AVPictureInPictureCALayerHostView" {
                Self.unpark(sub, root: root)
                watchHostView(sub, root: root)
            }
            keepParkedHostViewsOffscreen(in: sub, root: root)
        }
    }

    private static func unpark(_ host: NSView, root: NSView) {
        let offscreen = root.bounds.height + 10
        guard host.frame.minY > 0, host.frame.minY != offscreen else { return }
        host.setFrameOrigin(NSPoint(x: host.frame.minX, y: offscreen))
    }

    private var watchedHostViews: [ObjectIdentifier: NSObjectProtocol] = [:]

    private func watchHostView(_ host: NSView, root: NSView) {
        let id = ObjectIdentifier(host)
        guard watchedHostViews[id] == nil else { return }
        host.postsFrameChangedNotifications = true
        watchedHostViews[id] = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification, object: host, queue: .main
        ) { [weak host, weak root] _ in
            MainActor.assumeIsolated {
                guard let host, let root else { return }
                Self.unpark(host, root: root)
            }
        }
    }

    private var pipResizeObservers: [NSObjectProtocol] = []
    private weak var observedPiPWindow: NSWindow?

    private func observePiPResizes(of pipWindow: NSWindow?) {
        guard let pipWindow, pipWindow !== observedPiPWindow else { return }
        stopObservingPiPResizes()
        observedPiPWindow = pipWindow
        let center = NotificationCenter.default
        for name in [NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification] {
            pipResizeObservers.append(center.addObserver(forName: name, object: pipWindow, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.fitLayerToPiP() }
            })
        }
    }

    private func stopObservingPiPResizes() {
        pipResizeObservers.forEach(NotificationCenter.default.removeObserver)
        pipResizeObservers.removeAll()
        watchedHostViews.values.forEach(NotificationCenter.default.removeObserver)
        watchedHostViews.removeAll()
        observedPiPWindow = nil
    }

    private func startPiPIfWanted() {
        guard wantsPiP, status == .live, let pip, pip.isPictureInPicturePossible, !pip.isPictureInPictureActive else { return }
        wantsPiP = false
        videoLog.notice("\(self.name, privacy: .public): starting PiP, \(Date().timeIntervalSince(self.pipRequestedAt), format: .fixed(precision: 2), privacy: .public) s after the request")
        pip.startPictureInPicture()
    }
}

// MARK: - PiP delegates

extension CameraStream: AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor in
            videoLog.notice("\(self.name, privacy: .public): PiP started (window \(self.window == nil ? "none" : self.window!.isVisible ? "visible" : "hidden", privacy: .public))")
            self.pipActive = true
            self.hideWindowDuringPiP()
            self.fitLayerToPiP()
            for delay in [0.1, 0.5, 1.5] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    self.hideWindowDuringPiP()
                    self.fitLayerToPiP()
                }
            }
        }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor in
            self.pipActive = false
            self.window?.makeKeyAndOrderFront(nil)
        }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        Task { @MainActor in
            self.restoringFromPiP = true
            self.showWindow()
            // The layer is still at the PiP window's size, in the corner of the window,
            // and AVKit animates back to it: give it the whole window first.
            if let host = self.pipLayer.superlayer {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.pipLayer.frame = host.bounds
                CATransaction.commit()
            }
            completionHandler(true)
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor in
            self.pipActive = false
            self.stopObservingPiPResizes()
            self.renewPiPLayer()
            if self.restoringFromPiP {
                self.restoringFromPiP = false
            } else {
                self.onPiPDismissed?()
            }
        }
    }

    // Live stream: no seeking, never paused.
    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {}

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool { false }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        Task { @MainActor in self.fitLayerToPiP() }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                skipByInterval skipInterval: CMTime,
                                                completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}
