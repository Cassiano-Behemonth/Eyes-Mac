import Foundation
import os

/// O que acontece no bloqueio, em ~/Library/Logs/Eye.log e no Console (subsystem com.cassbehe.eye).
/// O arquivo é gravado na hora: se o Mac for reiniciado à força, o Console perde os últimos minutos.
enum Log {
    private static let logger = Logger(subsystem: "com.cassbehe.eye", category: "bloqueio")
    private static let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Eye.log")
    private static let queue = DispatchQueue(label: "eye.log")
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func write(_ message: String) {
        logger.notice("\(message, privacy: .public)")
        let date = Date()
        queue.async {
            let line = "\(formatter.string(from: date)) \(message)\n"
            let fm = FileManager.default
            // Passou de 1 MB: começa de novo.
            if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 1_000_000 {
                try? fm.removeItem(at: url)
            }
            if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
            try? handle.synchronize()
        }
    }
}
