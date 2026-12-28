import CoreVideo
import Foundation
import IOSurface

/// The service's side: accepts connections and runs a pipeline for each.
public final class DecodingHost: NSObject, NSXPCListenerDelegate {
    private let listener: NSXPCListener
    private let lock = NSLock()
    private var players = 0

    /// Called when the last player has closed, or did not manage to within a second and a half.
    /// The service ends itself here: a file that has taken it over must not see the next one.
    public var onIdle: () -> Void = {}

    fileprivate func playerOpened() { lock.withLock { players += 1 } }
    fileprivate func playerClosed() { if lock.withLock({ players -= 1; return players == 0 }) { onIdle() } }
    /// Only previews had been here.
    fileprivate func previewsClosed() { if lock.withLock({ players == 0 }) { onIdle() } }

    /// `NSXPCListener.service()` in the service itself; an anonymous one for tests.
    public init(_ listener: NSXPCListener) {
        self.listener = listener
        super.init()
        listener.delegate = self
    }

    /// Does not return for a service.
    public func run() { listener.resume() }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let session = Session(connection, self)
        connection.exportedInterface = Wire.service
        connection.remoteObjectInterface = Wire.client
        connection.exportedObject = session
        connection.invalidationHandler = { [weak session] in session?.shutDown() }
        connection.interruptionHandler = { [weak session] in session?.shutDown() }
        connection.resume()
        return true
    }
}

/// Keeps a few messages on their way, so that a round trip costs no time, but not more.
private final class Gate: @unchecked Sendable {
    private let condition = NSCondition()
    private let limit: Int
    private var waiting = 0, refused = -1, isOpen = true

    init(_ limit: Int) { self.limit = limit }

    /// Blocks until there is room. False when the app wants nothing more of this generation.
    func enter(_ generation: Int) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while isOpen, refused < generation, waiting >= limit { condition.wait() }
        guard isOpen, refused < generation else { return false }
        waiting += 1
        return true
    }
    func leave(_ generation: Int, wanted: Bool) {
        condition.withLock {
            waiting -= 1
            if !wanted { refused = max(refused, generation) }
            condition.broadcast()
        }
    }
    func shut() { condition.withLock { isOpen = false; condition.broadcast() } }
}

private final class Session: NSObject, DecodingService, PipelineClient, @unchecked Sendable {
    private weak var connection: NSXPCConnection?
    private let lock = NSLock()
    private var pipeline: LocalPipeline?
    private var isShut = false
    private let subtitles = SubtitleStore()
    private let drawing = DispatchQueue(label: "xmc.service.subtitles", qos: .userInteractive)
    private let previewing = DispatchQueue(label: "xmc.service.previews", qos: .userInitiated)
    private let pictures = Gate(2), sound = Gate(8)
    private var grabber: FrameGrabber? // on `previewing`, like the next
    private var recent: [VideoFrame] = []
    private var sent: [(id: Int, image: SubtitleImage)] = [] // on `drawing`
    private var lastID = 0
    private var reporter: StatusReporter?
    private var awake: (() -> Void)?
    private var batch = (generation: -1, sent: 0, count: 0, samples: Data()) // under `lock`

    private weak var host: DecodingHost?
    private var isCounted = false, hasPreviews = false // under `lock`

    init(_ connection: NSXPCConnection, _ host: DecodingHost) { (self.connection, self.host) = (connection, host) }

    private var app: DecodingClient? {
        connection?.remoteObjectProxyWithErrorHandler { [weak self] _ in self?.shutDown() } as? DecodingClient
    }
    private func send(_ event: PipelineEvent) { app?.event(Wire.encode(event)) }

    // MARK: DecodingService

    func stayAwake(reply: @escaping () -> Void) { lock.withLock { awake = reply } }

    func open(_ request: Data, files: [FileHandle], reply: @escaping (Data?, String?) -> Void) {
        guard let request = Wire.decode(OpenRequest.self, request) else { return reply(nil, "Bad request") }
        var source = MediaSource(url: request.url)
        if !files.isEmpty {
            var left = files
            let lock = NSLock()
            source.handles = { lock.withLock { left.isEmpty ? nil : left.removeFirst() } }
        } else if request.url.isFileURL {
            return reply(nil, "No file")
        }
        let pipeline = LocalPipeline(source: source, subtitles: subtitles, client: self)
        guard lock.withLock({ if isShut || self.pipeline != nil { return false }; self.pipeline = pipeline; isCounted = true; return true }) else { return reply(nil, "Closed") }
        host?.playerOpened()
        // Elsewhere, so that `cancel` can still come in.
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                let opened = try pipeline.open(request.options)
                let reporter = StatusReporter(pipeline) { [weak self] in self?.send(.status($0)) }
                lock.withLock { self.reporter = reporter }
                reply(Wire.encode(OpenReply(info: opened.info, hasVideo: opened.hasVideo, audioStream: opened.audioStream, tracks: subtitles.tracks)), nil)
            } catch { reply(nil, error.localizedDescription) }
        }
    }

    func restart(_ request: Data) {
        guard let request = Wire.decode(Restart.self, request) else { return }
        lock.withLock { pipeline }?.restart(request)
        lock.withLock { reporter }?.wake()
    }

    func cancel() { lock.withLock { pipeline }?.cancel() }

    func close(reply: @escaping () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { self.shutDown(); reply() }
    }

    func shutDown() {
        let pipeline = lock.withLock { () -> LocalPipeline? in
            isShut = true
            defer { self.pipeline = nil }
            return self.pipeline
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1.5) { self.leave() } // it hangs
        pictures.shut()
        sound.shut()
        lock.withLock { reporter }?.stop()
        pipeline?.cancel()
        pipeline?.close()
        lock.withLock { () -> (() -> Void)? in defer { awake = nil }; return awake }?()
        if pipeline != nil { leave() } else if lock.withLock({ hasPreviews }) { host?.previewsClosed() }
    }

    private func leave() {
        if lock.withLock({ defer { isCounted = false }; return isCounted }) { host?.playerClosed() }
    }

    func selectSubtitle(_ track: Int32) { subtitles.select(track < 0 ? nil : track) }
    func setSubtitleStyle(_ style: Data) { if let style = Wire.decode(SubtitleStyle.self, style) { subtitles.style = style } }

    func loadSubtitles(names: [String], contents: [Data], language: String?, reply: @escaping (Data?, String?) -> Void) {
        // Formats made of two files find the second one by its name, so both go to a folder.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let files = names.map { folder.appendingPathComponent(($0 as NSString).lastPathComponent) }
            for (file, data) in zip(files, contents) { try data.write(to: file) }
            guard let first = files.first else { return reply(nil, "No file") }
            _ = try subtitles.load(file: first, language: language)
            reply(Wire.encode(subtitles.tracks), nil)
        } catch { reply(nil, error.localizedDescription) }
    }

    func subtitle(at time: Double, geometry: Data, known: [Int], reply: @escaping (Int, Data?, Data?) -> Void) {
        drawing.async { [self] in
            guard let geometry = Wire.decode(SubtitleGeometry.self, geometry), let image = subtitles.image(at: time, geometry) else { return reply(0, nil, nil) }
            if let old = sent.first(where: { $0.image === image }), known.contains(old.id) { return reply(old.id, nil, nil) }
            lastID += 1
            sent.append((lastID, image))
            if sent.count > 4 { sent.removeFirst() }
            let shape = SubtitleShape(width: image.width, height: image.height, x: image.x, y: image.y, displayWidth: image.displayWidth, displayHeight: image.displayHeight)
            reply(lastID, Wire.encode(shape), Data(image.pixels))
        }
    }

    func openPreviews(_ url: URL, file: FileHandle) {
        var source = MediaSource(url: url), left: FileHandle? = file
        source.handles = { defer { left = nil }; return left }
        lock.withLock { hasPreviews = true }
        previewing.async { self.grabber = FrameGrabber(source) }
    }

    func preview(near time: Double, reply: @escaping (IOSurface?, Data?) -> Void) {
        previewing.async { [self] in
            guard let frame = grabber?.grab(time), let surface = Self.surface(frame) else { return reply(nil, nil) }
            // Its memory must not be used for another picture before the app has taken hold of it.
            recent = recent.suffix(2) + [frame]
            reply(surface, Wire.encode(FrameDescription(frame)))
        }
    }

    private static func surface(_ frame: VideoFrame) -> IOSurface? {
        CVPixelBufferGetIOSurface(frame.pixelBuffer).map { unsafeBitCast($0.takeUnretainedValue(), to: IOSurface.self) }
    }

    // MARK: PipelineClient

    func video(_ frame: VideoFrame, decodeSeconds: Double, generation: Int) -> Bool {
        guard pictures.enter(generation) else { return false }
        guard let surface = Self.surface(frame), let app else { pictures.leave(generation, wanted: false); return false }
        app.video(surface, Wire.encode(FrameDescription(frame, decodeSeconds: decodeSeconds, generation: generation))) { [pictures] wanted in
            // Holding on to the frame until now keeps its memory from being used for the next one.
            withExtendedLifetime(frame) { pictures.leave(generation, wanted: wanted) }
        }
        lock.withLock { reporter }?.wake()
        return true
    }

    func videoEnded(generation: Int, error: MediaError?) { send(.videoEnded(generation: generation, problem: error?.message)) }
    func needsEarlierStart(generation: Int) { send(.needsEarlierStart(generation: generation)) }
    func audioRestarted(_ request: Restart, silent: Bool) { send(.audioRestarted(request, silent: silent)) }

    func audio(_ samples: UnsafePointer<Float>, _ count: Int, generation: Int) -> Bool {
        // Many small messages cost more than the decoding. The first ones go at once, for a quick start.
        let isDue = lock.withLock { () -> Bool in
            if batch.generation != generation { batch = (generation, 0, 0, Data()) }
            batch.samples.append(UnsafeRawPointer(samples).assumingMemoryBound(to: UInt8.self), count: count * (pipeline?.channels ?? 0) * 4)
            batch.count += count
            return batch.sent < 8 || batch.count >= 4096
        }
        return isDue ? sendBatch(generation) : true
    }

    private func sendBatch(_ generation: Int) -> Bool {
        let (samples, count) = lock.withLock { () -> (Data, Int) in
            guard batch.generation == generation else { return (Data(), 0) }
            defer { (batch.samples, batch.count) = (Data(), 0); batch.sent += 1 }
            return (batch.samples, batch.count)
        }
        guard count > 0 else { return true }
        guard sound.enter(generation) else { return false }
        guard let app, !samples.isEmpty else { sound.leave(generation, wanted: false); return false }
        app.audio(samples, count: count, generation: generation) { [sound] in sound.leave(generation, wanted: $0) }
        lock.withLock { reporter }?.wake()
        return true
    }

    func audioEnded(generation: Int) {
        guard sendBatch(generation) else { return }
        send(.audioEnded(generation: generation))
    }
    func subtitlesChanged() { send(.subtitlesChanged) }
}

/// Tells the app how much is queued, often while that changes and not at all once it cannot.
private final class StatusReporter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "xmc.service.status")
    private let pipeline: LocalPipeline
    private let send: (PipelineStatus) -> Void
    private var timer: DispatchSourceTimer?
    private var last: PipelineStatus?
    private var isStopped = false
    private var sentAt = DispatchTime(uptimeNanoseconds: 0)

    init(_ pipeline: LocalPipeline, _ send: @escaping (PipelineStatus) -> Void) {
        self.pipeline = pipeline
        self.send = send
    }

    func wake() { queue.async { self.start(); self.tick() } }
    func stop() { queue.sync { isStopped = true; timer?.cancel(); timer = nil } }

    private func start() {
        guard timer == nil, !isStopped else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.05, repeating: .milliseconds(50), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    private func tick() {
        guard !isStopped else { return }
        let now = pipeline.status
        // With plenty queued only the display of statistics cares, and nothing changes until the
        // next picture is taken. A slow server is not that.
        let isCalm = now.hasEnded || now.secondsQueued >= 1.5
        let wasCalm = last.map { $0.hasEnded || $0.secondsQueued >= 1.5 } ?? false
        if isCalm { timer?.cancel(); timer = nil }
        let isSameKind = now.generation == last?.generation && now.hasEnded == last?.hasEnded && now.isGrowing == last?.isGrowing
        guard now != last, !(isCalm && wasCalm && isSameKind && DispatchTime.now() < sentAt + 0.5) else { return }
        (last, sentAt) = (now, .now())
        send(now)
    }
}
