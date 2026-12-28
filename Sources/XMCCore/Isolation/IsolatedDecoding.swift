import CoreVideo
import Foundation
import IOSurface
import QuartzCore

/// Reading, decoding and subtitles in a sandboxed service, so that a malicious or damaged file
/// can neither reach the user's data nor take the app down.
///
/// Every film gets a process of its own, so that a file that has taken one over never sees the
/// next. macOS starts a service again only 10 seconds after its last start, so the app has several
/// copies of it and takes them in turns.
public final class IsolatedDecoding: @unchecked Sendable {
    /// One copy of the service.
    final class Slot {
        fileprivate let connect: () -> NSXPCConnection
        fileprivate var started = -Double.infinity, users = 0 // under `lock`
        fileprivate init(_ connect: @escaping () -> NSXPCConnection) { self.connect = connect }
    }
    private let lock = NSLock()
    private let files: [Slot], network: [Slot]
    private var latest: Slot?

    /// The services inside this app, or nil when it was built without them.
    public static let bundled: IsolatedDecoding? = {
        guard let id = Bundle.main.bundleIdentifier, let folder = Bundle.main.builtInPlugInsURL?.deletingLastPathComponent().appendingPathComponent("XPCServices"),
              let services = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
        func slots(_ kind: String) -> [Slot] {
            services.filter { $0.hasPrefix("\(id).\(kind)-") && $0.hasSuffix(".xpc") }.sorted().map { file in
                Slot { NSXPCConnection(serviceName: String(file.dropLast(4))) }
            }
        }
        let files = slots("decoder"), network = slots("network-decoder")
        return files.isEmpty || network.isEmpty ? nil : IsolatedDecoding(files, network)
    }()

    /// What new options begin with. Tests change it to send everything through a service.
    static var standard: IsolatedDecoding?

    /// For tests: a host in this process, so without a sandbox.
    init(_ endpoint: NSXPCListenerEndpoint) {
        files = [Slot { NSXPCConnection(listenerEndpoint: endpoint) }]
        network = files
    }
    private init(_ files: [Slot], _ network: [Slot]) { (self.files, self.network) = (files, network) }

    /// The copy for the next film: an unused one, and of these the one that started longest ago.
    fileprivate func take(for url: URL) -> Slot {
        lock.withLock {
            let slot = (url.isFileURL ? files : network).min { ($0.users, $0.started) < ($1.users, $1.started) }!
            slot.users += 1
            slot.started = CACurrentMediaTime()
            if url.isFileURL { latest = slot }
            return slot
        }
    }
    fileprivate func giveBack(_ slot: Slot) { lock.withLock { slot.users -= 1 } }

    /// Previews come from the process that plays the film.
    fileprivate var slotForPreviews: Slot { lock.withLock { latest ?? files[0] } }

    fileprivate func connection(to slot: Slot) -> NSXPCConnection {
        let connection = slot.connect()
        connection.remoteObjectInterface = Wire.service
        return connection
    }
}

/// The service crashed or was stopped.
struct ServiceLost: LocalizedError { var errorDescription: String? { "The decoder stopped unexpectedly" } }

/// A value that one thread waits for and another delivers.
final class Answer<T>: @unchecked Sendable {
    private let condition = NSCondition()
    private var value: T?
    /// Only the first one counts.
    func give(_ new: T) { condition.withLock { if value == nil { value = new }; condition.broadcast() } }
    func wait(_ seconds: Double = .infinity) -> T? {
        condition.lock()
        defer { condition.unlock() }
        let end = seconds.isFinite ? Date(timeIntervalSinceNow: seconds) : .distantFuture
        while value == nil, condition.wait(until: end) {}
        return value
    }
}

/// Opens a file here, where that is allowed, for a process where it is not.
private func openForReading(_ url: URL) throws -> FileHandle {
    let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else { throw MediaError("Could not open \(url.lastPathComponent): \(String(cString: strerror(errno)))") }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
}

/// The app's side of a pipeline that runs in the service.
final class RemotePipeline: NSObject, MediaPipeline, DecodingClient, @unchecked Sendable {
    private let url: URL
    private let connection: NSXPCConnection
    private let isolation: IsolatedDecoding
    private let slot: IsolatedDecoding.Slot
    private let subtitles: RemoteSubtitles
    private let client: PipelineClient
    private let onLost: (RemotePipeline) -> Void
    // Handing over a picture or sound can block, and must not hold up the other.
    private let pictures = DispatchQueue(label: "xmc.remote.video", qos: .userInteractive)
    private let sound = DispatchQueue(label: "xmc.remote.audio", qos: .userInteractive)
    private let lock = NSLock()
    private var known = PipelineStatus()
    private var isClosed = false, isLost = false
    private var channels = 0
    private let opened = Answer<Result<OpenReply, Error>>()
    private let closing = Answer<Void>()

    init(url: URL, isolation: IsolatedDecoding, subtitles: RemoteSubtitles, client: PipelineClient, onLost: @escaping (RemotePipeline) -> Void) {
        self.url = url
        self.subtitles = subtitles
        self.client = client
        self.onLost = onLost
        self.isolation = isolation
        slot = isolation.take(for: url)
        connection = isolation.connection(to: slot)
        super.init()
        connection.exportedInterface = Wire.client
        connection.exportedObject = Unretained(self)
        connection.interruptionHandler = { [weak self] in self?.lost() }
        connection.invalidationHandler = { [weak self] in self?.lost() }
        connection.resume()
        service?.stayAwake {}
    }

    deinit {
        connection.invalidate()
        isolation.giveBack(slot)
    }

    /// For tests.
    static var didOpen: () -> Void = {}

    /// For tests: which process does the work.
    var processIdentifier: pid_t { connection.processIdentifier }

    private var service: DecodingService? {
        connection.remoteObjectProxyWithErrorHandler { [weak self] _ in self?.lost() } as? DecodingService
    }

    private func lost() {
        let isNews = lock.withLock { () -> Bool in
            guard !isClosed, !isLost else { return false }
            isLost = true
            return true
        }
        opened.give(.failure(ServiceLost()))
        closing.give(())
        if isNews { onLost(self) }
    }

    func open(_ options: PipelineOptions) throws -> PipelineOpened {
        channels = options.channels
        let isPlaylist = url.isFileURL && ["m3u8", "m3u", "mpd"].contains(url.pathExtension.lowercased())
        let files = url.isFileURL ? try [openForReading(url), openForReading(url)] : []
        service?.open(Wire.encode(OpenRequest(url: url, options: options)), files: files) { [opened] reply, problem in
            if let reply = Wire.decode(OpenReply.self, reply) { opened.give(.success(reply)) }
            else { opened.give(.failure(MediaError(isPlaylist ? "Playlists saved on this Mac can't be opened: they point to other files, and xmc's decoder may only see the one you open. Open the address of the stream instead." : problem ?? "The decoder sent something unusable"))) }
        }
        let reply = try opened.wait()!.get()
        guard let service else { throw ServiceLost() }
        subtitles.attach(service, reply.tracks) { [weak self] in self?.client.subtitlesChanged() }
        Self.didOpen()
        return PipelineOpened(info: reply.info, hasVideo: reply.hasVideo, audioStream: reply.audioStream)
    }

    func restart(_ request: Restart) { service?.restart(Wire.encode(request)) }
    var status: PipelineStatus { lock.withLock { known } }
    /// Set before `onLost` is called.
    var wasLost: Bool { lock.withLock { isLost } }
    func cancel() {
        opened.give(.failure(ServiceLost())) // without relying on the service
        service?.cancel()
    }

    func close() {
        let wasLost = lock.withLock { () -> Bool in isClosed = true; return isLost }
        subtitles.detach()
        opened.give(.failure(ServiceLost()))
        if !wasLost {
            service?.close { [closing] in closing.give(()) }
            // It ends itself, also when it hangs. If not even that works, nothing in it runs any more.
            if closing.wait(2) == nil, case let process = processIdentifier, process > 0, process != getpid() { kill(process, SIGKILL) }
        }
        connection.invalidate()
        pictures.sync {}
        sound.sync {}
    }

    // MARK: DecodingClient. Whatever arrives here may come from a file that has taken over the service.

    private var isOver: Bool { lock.withLock { isClosed || isLost } }

    func video(_ surface: IOSurface, _ description: Data, reply: @escaping (Bool) -> Void) {
        // At once, so that this process counts as a user of the surface.
        let description = Wire.decode(FrameDescription.self, description), frame = description?.frame(surface)
        pictures.async { [self] in
            guard !isOver, let description, let frame else { return reply(false) }
            reply(client.video(frame, decodeSeconds: description.decodeSeconds, generation: description.generation))
        }
    }

    func audio(_ samples: Data, count: Int, generation: Int, reply: @escaping (Bool) -> Void) {
        sound.async { [self] in
            guard !isOver, count > 0, count <= samples.count, channels > 0, samples.count == count * channels * 4 else { return reply(false) }
            reply(samples.withUnsafeBytes { client.audio($0.bindMemory(to: Float.self).baseAddress!, count, generation: generation) })
        }
    }

    func event(_ event: Data) {
        guard let event = Wire.decode(PipelineEvent.self, event) else { return }
        switch event {
        case .status(let status): lock.withLock { known = status }
        case .subtitlesChanged:
            subtitles.forget()
            if !isOver { client.subtitlesChanged() }
        // The rest belongs after the pictures or the sound sent before it.
        case .videoEnded(let generation, let problem):
            pictures.async { [self] in if !isOver { client.videoEnded(generation: generation, error: problem.map { MediaError($0) }) } }
        case .needsEarlierStart(let generation):
            pictures.async { [self] in if !isOver { client.needsEarlierStart(generation: generation) } }
        case .audioRestarted(let request, let silent):
            guard request.target.isFinite, Player.speedRange.contains(request.speed) else { return }
            sound.async { [self] in if !isOver { client.audioRestarted(request, silent: silent) } }
        case .audioEnded(let generation):
            sound.async { [self] in if !isOver { client.audioEnded(generation: generation) } }
        }
    }
}

/// NSXPCConnection keeps its exported object, which would keep the pipeline and its player for ever.
private final class Unretained: NSObject, DecodingClient {
    private weak var target: RemotePipeline?
    init(_ target: RemotePipeline) { self.target = target }
    func video(_ surface: IOSurface, _ description: Data, reply: @escaping (Bool) -> Void) {
        if let target { target.video(surface, description, reply: reply) } else { reply(false) }
    }
    func audio(_ samples: Data, count: Int, generation: Int, reply: @escaping (Bool) -> Void) {
        if let target { target.audio(samples, count: count, generation: generation, reply: reply) } else { reply(false) }
    }
    func event(_ event: Data) { target?.event(event) }
}

/// Subtitles that the service reads and draws. Survives the service: after a crash everything
/// is set up again in the next one.
final class RemoteSubtitles: @unchecked Sendable {
    private struct Key: Equatable { var time: Double; var geometry: SubtitleGeometry }
    private let lock = NSLock()
    private var service: DecodingService?
    private var allTracks: [SubtitleTrack] = []
    private var chosen: Int32?
    private var currentStyle = SubtitleStyle()
    private var files: [(url: URL, language: String?)] = []
    private var origins: [Int32: URL] = [:]
    private var onLate: () -> Void = {}

    private var revision = 0
    private var cache: [(key: Key, image: SubtitleImage?)] = []
    private var pictures: [(id: Int, image: SubtitleImage)] = []
    private var last: SubtitleImage?

    // MARK: The service

    /// Blocks while files are loaded again.
    func attach(_ service: DecodingService, _ tracks: [SubtitleTrack], onLate: @escaping () -> Void) {
        let (files, style, chosen) = lock.withLock { () -> ([(url: URL, language: String?)], SubtitleStyle, Int32?) in
            defer { self.files = [] }
            (self.service, self.onLate) = (service, onLate)
            allTracks = tracks
            pictures = []
            forgetLocked()
            return (self.files, currentStyle, self.chosen)
        }
        service.setSubtitleStyle(Wire.encode(style))
        for file in files { _ = try? load(file.url, file.language) }
        service.selectSubtitle(chosen ?? -1)
    }

    func detach() { lock.withLock { service = nil; forgetLocked() } }

    /// Everything drawn so far may be wrong.
    func forget() { lock.withLock { forgetLocked() } }
    private func forgetLocked() {
        revision += 1
        cache = []
    }

    // MARK: What `SubtitleStore` offers

    var tracks: [SubtitleTrack] { lock.withLock { allTracks } }
    var selectedTrack: SubtitleTrack? { lock.withLock { allTracks.first { $0.id == chosen } } }

    var style: SubtitleStyle {
        get { lock.withLock { currentStyle } }
        set {
            lock.withLock { currentStyle = newValue; forgetLocked(); return service }?.setSubtitleStyle(Wire.encode(newValue))
        }
    }

    func select(_ id: Int32?) {
        lock.withLock { () -> DecodingService? in
            chosen = allTracks.contains { $0.id == id } ? id : nil
            last = nil
            forgetLocked()
            return service
        }?.selectSubtitle(id ?? -1)
    }

    func load(_ url: URL, _ language: String?) throws -> SubtitleTrack {
        guard let service = lock.withLock({ service }) else { throw ServiceLost() }
        // The two halves of a VobSub pair.
        let partner = ["idx": "sub", "sub": "idx"][url.pathExtension.lowercased()].map { url.deletingPathExtension().appendingPathExtension($0) }
        var names: [String] = [], contents: [Data] = []
        for file in [url] + (partner.map { [$0] } ?? []) where file == url || FileManager.default.fileExists(atPath: file.path) {
            guard (try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) < 200 << 20 else { throw MediaError("\(file.lastPathComponent) is too large for subtitles") }
            names.append(file.lastPathComponent)
            contents.append(try Data(contentsOf: file))
        }
        let answer = Answer<Result<[SubtitleTrack], Error>>()
        service.loadSubtitles(names: names, contents: contents, language: language) { tracks, problem in
            answer.give(Wire.decode([SubtitleTrack].self, tracks).map { .success($0) } ?? .failure(MediaError(problem ?? "Could not read \(url.lastPathComponent)")))
        }
        guard let tracks = try answer.wait(20)?.get() else { throw MediaError("Could not read \(url.lastPathComponent)") }
        return try lock.withLock {
            let added = tracks.filter { track in !allTracks.contains { $0.id == track.id } }
            for track in added { origins[track.id] = url }
            allTracks = tracks.map { var track = $0; track.file = origins[track.id]; return track }
            files.append((url, language))
            forgetLocked()
            guard let first = allTracks.first(where: { $0.id == added.map(\.id).min() }) else { throw MediaError("\(url.lastPathComponent) contains no subtitles") }
            return first
        }
    }

    /// Waits only briefly, because the display is waiting too. A picture that comes later is
    /// announced through `onLate`.
    func image(at time: Double, _ geometry: SubtitleGeometry) -> SubtitleImage? {
        guard let request = request(time, geometry) else { return nil }
        switch request {
        case .success(let image): return image
        case .failure(let pending):
            if let image = pending.answer.wait(0.03) { return image }
            return lock.withLock {
                if let image = pending.answer.wait(0) { return image } // just now
                pending.isLate = true
                return last
            }
        }
    }

    func prepare(_ time: Double, _ geometry: SubtitleGeometry) { _ = request(time, geometry) }

    private final class Pending: Error, @unchecked Sendable {
        let answer: Answer<SubtitleImage?>
        var isLate = false
        init(_ answer: Answer<SubtitleImage?>) { self.answer = answer }
    }

    private var pending: [(key: Key, revision: Int, request: Pending)] = []

    private func request(_ time: Double, _ geometry: SubtitleGeometry) -> Result<SubtitleImage?, Pending>? {
        let key = Key(time: (time * 1000).rounded() / 1000, geometry: geometry)
        lock.lock()
        guard chosen != nil, let service, time.isFinite, geometry.viewWidth > 0, geometry.viewHeight > 0 else { lock.unlock(); return nil }
        if let hit = cache.first(where: { $0.key == key }) { lock.unlock(); return .success(hit.image) }
        if let same = pending.first(where: { $0.key == key && $0.revision == revision }) { lock.unlock(); return .failure(same.request) }
        let request = Pending(Answer()), now = revision, known = pictures.map(\.id)
        pending.append((key, now, request))
        if pending.count > 8 { pending.removeFirst() } // their service is gone
        lock.unlock()
        service.subtitle(at: time, geometry: Wire.encode(geometry), known: known) { [weak self] id, shape, pixels in
            self?.received(key, now, request, id, shape, pixels)
        }
        return .failure(request)
    }

    private func received(_ key: Key, _ asked: Int, _ request: Pending, _ id: Int, _ shape: Data?, _ pixels: Data?) {
        // The answer is given under the lock, so that whoever stops waiting knows whether to be told.
        let announce = lock.withLock { () -> (() -> Void)? in
            pending.removeAll { $0.request === request }
            var image = pictures.first { $0.id == id }?.image
            if image == nil, id != 0, let shape = Wire.decode(SubtitleShape.self, shape), let pixels {
                image = SubtitleImage(shape, pixels)
                if let image { pictures = pictures.suffix(3) + [(id, image)] }
            }
            request.answer.give(image)
            guard asked == revision else { return onLate }
            cache = cache.suffix(3) + [(key, image)]
            last = image
            return request.isLate ? onLate : nil
        }
        announce?()
    }
}

private extension SubtitleImage {
    convenience init?(_ shape: SubtitleShape, _ pixels: Data) {
        guard (1...16_384).contains(shape.width), (1...16_384).contains(shape.height), pixels.count == shape.width * shape.height * 4,
              [shape.x, shape.y, shape.displayWidth, shape.displayHeight].allSatisfy({ abs($0) < 1e6 }) else { return nil }
        self.init(pixels: [UInt8](pixels), width: shape.width, height: shape.height, x: shape.x, y: shape.y,
                  displayWidth: shape.displayWidth, displayHeight: shape.displayHeight)
    }
}

/// Scrubber previews from the service.
final class RemotePreviews: @unchecked Sendable {
    private let url: URL
    private let isolation: IsolatedDecoding
    private var connection: NSXPCConnection? // only on the grabber's queue

    init(_ url: URL, _ isolation: IsolatedDecoding) { (self.url, self.isolation) = (url, isolation) }
    deinit { connection?.invalidate() }

    func grab(_ time: Double) -> VideoFrame? {
        if connection == nil {
            guard let file = try? openForReading(url) else { return nil }
            let new = isolation.connection(to: isolation.slotForPreviews)
            new.exportedInterface = Wire.client
            new.resume()
            (new.remoteObjectProxy as? DecodingService)?.openPreviews(url, file: file)
            connection = new
        }
        let answer = Answer<VideoFrame?>()
        (connection?.remoteObjectProxyWithErrorHandler { _ in answer.give(nil) } as? DecodingService)?.preview(near: time) { surface, description in
            answer.give(surface.flatMap { surface in Wire.decode(FrameDescription.self, description)?.frame(surface) })
        }
        let result = answer.wait(10) ?? nil
        if result == nil { // it may have crashed: begin again next time
            connection?.invalidate()
            connection = nil
        }
        return result
    }
}
