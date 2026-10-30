import Darwin
import Foundation

final class SingleInstanceLock {
    enum Acquisition {
        case acquired(SingleInstanceLock)
        case alreadyRunning
    }

    private let descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        close(descriptor)
    }

    static func acquire() throws -> Acquisition {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MacTranslator", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )

        let path = directory.appendingPathComponent("running.lock").path
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
            return .acquired(SingleInstanceLock(descriptor: descriptor))
        }

        let errorCode = errno
        close(descriptor)
        if errorCode == EWOULDBLOCK || errorCode == EAGAIN {
            return .alreadyRunning
        }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errorCode))
    }
}
