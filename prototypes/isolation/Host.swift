import Foundation
import IOSurface

@main struct Main {
    static func main() throws {
        let connection = NSXPCConnection(serviceName: "local.xmc.isolation.service")
        connection.remoteObjectInterface = NSXPCInterface(with: DecodeService.self)
        let interrupted = DispatchSemaphore(value: 0)
        connection.interruptionHandler = { interrupted.signal() }
        connection.resume()
        func proxy() -> DecodeService { connection.synchronousRemoteObjectProxyWithErrorHandler { print("  error:", $0.localizedDescription) } as! DecodeService }
        func now() -> Double { ProcessInfo.processInfo.systemUptime }

        var start = now()
        try proxy().open(FileHandle(forReadingFrom: URL(fileURLWithPath: CommandLine.arguments[1])), alsoTry: CommandLine.arguments[2]) { data, others in
            print("service read \(data.count) bytes of the file it was given; can read other files: \(others)")
        }
        print(String(format: "start and open: %.1f ms", (now() - start) * 1000))

        var times = [Double]()
        for i in 0..<2000 {
            let t = now()
            var right = false
            proxy().frame(i) { surface in
                guard let surface else { return }
                surface.lock(options: .readOnly, seed: nil)
                right = surface.baseAddress.load(as: Int.self) == i
                surface.unlock(options: .readOnly, seed: nil)
            }
            precondition(right, "wrong picture")
            times.append((now() - t) * 1000)
        }
        times.sort()
        print(String(format: "4K frame round trip: median %.3f ms, p99 %.3f ms, worst %.3f ms", times[1000], times[1980], times[1999]))

        (connection.remoteObjectProxy as! DecodeService).crash()
        _ = interrupted.wait(timeout: .now() + 10)
        start = now()
        proxy().frame(7) { print("after a crash the app is alive and the service answers again:", $0 != nil) }
        print(String(format: "recovery: %.1f ms", (now() - start) * 1000))
    }
}
