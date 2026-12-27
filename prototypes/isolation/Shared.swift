import Foundation
import IOSurface

/// What the player would ask a decoding process for (plan E8.6).
@objc protocol DecodeService {
    /// Reads from a file the app opened. The service cannot open files itself.
    func open(_ file: FileHandle, alsoTry path: String, reply: @escaping (_ firstBytes: Data, _ canReadOtherFiles: Bool) -> Void)
    /// One "decoded" 4K 10-bit picture, passed without copying.
    func frame(_ number: Int, reply: @escaping (IOSurface?) -> Void)
    func crash()
}
