import Foundation
import IOSurface

final class Service: NSObject, DecodeService, NSXPCListenerDelegate {
    private var pool: [IOSurface] = []

    func open(_ file: FileHandle, alsoTry path: String, reply: @escaping (Data, Bool) -> Void) {
        let other = FileManager.default.contents(atPath: path) != nil
        reply((try? file.read(upToCount: 16)) ?? Data(), other)
    }

    func frame(_ number: Int, reply: @escaping (IOSurface?) -> Void) {
        if pool.isEmpty {
            for _ in 0..<8 {
                pool.append(IOSurface(properties: [.width: 3840, .height: 3240, .bytesPerElement: 2, .bytesPerRow: 7680, .pixelFormat: 0x4C303136])!)
            }
        }
        let surface = pool[number % pool.count]
        surface.lock(options: [], seed: nil)
        surface.baseAddress.storeBytes(of: number, as: Int.self)
        surface.unlock(options: [], seed: nil)
        reply(surface)
    }

    func crash() { fatalError("on purpose") }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: DecodeService.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }
}

@main struct Main {
    static func main() {
        let service = Service(), listener = NSXPCListener.service()
        listener.delegate = service
        listener.resume()
    }
}
