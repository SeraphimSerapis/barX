import Darwin
import Foundation

enum AtomicFileStore {
    static func writeIfChanged(
        _ data: Data,
        to url: URL,
        enforceExistingDirectoryPermissions: Bool
    ) throws {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()

        if isRegularFile(atPath: url.path),
           let existing = try? Data(contentsOf: url),
           existing == data {
            if enforceExistingDirectoryPermissions {
                ensurePermissions(path: directory.path, mode: 0o700)
            }
            ensurePermissions(path: url.path, mode: 0o600)
            return
        }

        let dirExisted = fm.fileExists(atPath: directory.path)
        if !dirExisted {
            try fm.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
            ensurePermissions(path: directory.path, mode: 0o700)
        } else if enforceExistingDirectoryPermissions {
            ensurePermissions(path: directory.path, mode: 0o700)
        }

        let tmpURL = directory.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        var closed = false
        do {
            _ = fchmod(fd, 0o600)
            try data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var written = 0
                while written < rawBuffer.count {
                    let rc = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                    if rc < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    if rc == 0 {
                        throw POSIXError(.EIO)
                    }
                    written += rc
                }
            }
            if close(fd) != 0 {
                closed = true
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            closed = true

            if Darwin.rename(tmpURL.path, url.path) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            ensurePermissions(path: url.path, mode: 0o600)
        } catch {
            if !closed {
                _ = close(fd)
            }
            _ = unlink(tmpURL.path)
            throw error
        }
    }

    private static func isRegularFile(atPath path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFREG
    }

    private static func ensurePermissions(path: String, mode: mode_t) {
        var st = stat()
        if lstat(path, &st) == 0, (st.st_mode & 0o7777) == mode {
            return
        }
        _ = chmod(path, mode)
    }
}
