import CoreVideo
import XCTest
@testable import XMCCore

/// The service's code in this process: everything but the sandbox and the separate memory.
private enum Host {
    static let listener = NSXPCListener.anonymous()
    static let host: DecodingHost = { let host = DecodingHost(listener); host.run(); return host }()
    static let isolation: IsolatedDecoding = { _ = host; return IsolatedDecoding(listener.endpoint) }()
}

// Everything that works in the app has to work through the service as well.
final class IsolatedPlayerTests: PlayerTests {
    override func setUp() { super.setUp(); IsolatedDecoding.standard = Host.isolation }
    override func tearDown() { IsolatedDecoding.standard = nil; super.tearDown() }
}
final class IsolatedConformanceTests: ConformanceTests {
    override func setUp() { super.setUp(); IsolatedDecoding.standard = Host.isolation }
    override func tearDown() { IsolatedDecoding.standard = nil; super.tearDown() }
}
final class IsolatedSubtitleTests: SubtitleTests {
    override func setUp() { super.setUp(); IsolatedDecoding.standard = Host.isolation }
    override func tearDown() { IsolatedDecoding.standard = nil; super.tearDown() }
}
