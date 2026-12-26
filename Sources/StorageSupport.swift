import Foundation
import CoreFoundation
import Darwin

enum CodexNumber {
    static func finite(_ value: Any?) -> Double? {
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let number = Double(trimmed), number.isFinite else { return nil }
            return number
        }
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let result = number.doubleValue
        return result.isFinite ? result : nil
    }

    static func nonnegativeInteger(_ value: Any?) -> Int? {
        guard let number = finite(value), number >= 0,
              number.rounded(.towardZero) == number else { return nil }
        return Int(exactly: number)
    }
}

enum AtomicJSONFile {
    private static func tightenDirectoryPermissions(_ directory: String) {
        guard directory != ".", directory != "/", directory != NSHomeDirectory() else { return }
        var st = stat()
        guard stat(directory, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == geteuid(),
              (st.st_mode & S_ISVTX) == 0,
              (st.st_mode & 0o077) != 0 else { return }
        _ = chmod(directory, 0o700)
    }

    static func replace(_ data: Data, at path: String) throws {
        let rawDir = (path as NSString).deletingLastPathComponent
        let directory = rawDir.isEmpty ? "." : rawDir
        // 目录缺失时显式收权到仅所有者（凭据与状态文件都不应给其他用户留读面）
        if directory != "." {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            tightenDirectoryPermissions(directory)
        }
        // 统一归一化为仅所有者读写（0o600），避免继承只读(0o400)或只写(0o200)残权
        let safeMode: mode_t = 0o600
        let temp = (directory as NSString).appendingPathComponent(
            "." + (path as NSString).lastPathComponent + "." + UUID().uuidString + ".tmp")
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL, safeMode)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var fdOpen = true
        var shouldRemove = true
        defer {
            if fdOpen { _ = close(fd) }
            if shouldRemove { _ = unlink(temp) }
        }
        var offset = 0
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset < data.count {
                let count = write(fd, base.advanced(by: offset), data.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                guard count > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
                offset += count
            }
        }
        guard fchmod(fd, safeMode) == 0, fsync(fd) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard close(fd) == 0 else {
            fdOpen = false
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        fdOpen = false
        guard rename(temp, path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        shouldRemove = false
    }
}
