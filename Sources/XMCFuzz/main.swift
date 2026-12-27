import Foundation
import XMCCore

// XMCFuzz SECONDS CORPUS_FOLDER CRASH_FOLDER: damages clips at random and feeds each to a child
// process. Inputs that crash it or hang it are kept. XMCFuzz --one FILE runs a single input.
let arguments = CommandLine.arguments
if arguments.count == 3, arguments[1] == "--one" {
    exercise(URL(fileURLWithPath: arguments[2]))
    exit(0)
}
guard arguments.count == 4, let seconds = Double(arguments[1]) else {
    print("usage: XMCFuzz SECONDS CORPUS_FOLDER CRASH_FOLDER | --one FILE")
    exit(2)
}
let crashes = URL(fileURLWithPath: arguments[3]), temporary = FileManager.default.temporaryDirectory
try FileManager.default.createDirectory(at: crashes, withIntermediateDirectories: true)
let corpus = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: arguments[2]), includingPropertiesForKeys: nil)
    .filter { !$0.lastPathComponent.hasPrefix(".") }.sorted { $0.path < $1.path }
/// Headers and the first frames are where the interesting parsing happens.
let seeds = corpus.compactMap { url in (try? FileHandle(forReadingFrom: url).read(upToCount: 600_000)).map { (url, $0) } }.filter { !$0.1.isEmpty }
let deadline = Date().addingTimeInterval(seconds), lock = NSLock()
var runs = 0, found = 0

func damage(_ data: Data) -> Data {
    var data = data
    for _ in 0..<Int.random(in: 1...30) {
        // Half of the damage goes into the first 4 KB.
        let at = Int.random(in: 0..<(Bool.random() ? min(4096, data.count) : data.count))
        switch Int.random(in: 0..<4) {
        case 0: data[at] = UInt8.random(in: 0...255)
        case 1: data[at] ^= 1 << UInt8.random(in: 0...7)
        case 2: for i in at..<min(at + 4, data.count) { data[i] = [0, 0xFF, 0x7F, 0x80].randomElement()! }
        default:
            let length = min(Int.random(in: 1...64), data.count - at), from = Int.random(in: 0...(data.count - length))
            data.replaceSubrange(at..<at + length, with: Data(data[from..<from + length]))
        }
    }
    return data
}

DispatchQueue.concurrentPerform(iterations: 4) { worker in
    while Date() < deadline {
        let (url, data) = seeds.randomElement()!
        let input = temporary.appendingPathComponent("xmc-fuzz-\(getpid())-\(worker).\(url.pathExtension)")
        try? damage(data).write(to: input)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--one", input.path]
        child.standardError = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        guard (try? child.run()) != nil else { return }
        let limit = Date().addingTimeInterval(20)
        while child.isRunning && Date() < limit { usleep(5_000) }
        let hung = child.isRunning
        if hung { child.terminate() }
        child.waitUntilExit()
        let bad = hung || child.terminationReason == .uncaughtSignal
        lock.withLock {
            runs += 1
            guard bad else { return }
            found += 1
            let name = "\(hung ? "hang" : "signal\(child.terminationStatus)")-\(runs)-\(url.lastPathComponent)"
            try? FileManager.default.copyItem(at: input, to: crashes.appendingPathComponent(name))
            print("found \(name)")
        }
        try? FileManager.default.removeItem(at: input)
    }
}
print("\(runs) inputs, \(found) crashes or hangs")
exit(found == 0 ? 0 : 1)
