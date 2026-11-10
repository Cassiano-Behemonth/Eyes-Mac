import CoreGraphics
import Foundation

/// A tela de bloqueio do próprio macOS.
enum MacSession {
    /// A tela de bloqueio do macOS está na frente (ou a sessão não está no monitor)? Perguntado
    /// direto à sessão, sem depender só das notificações.
    static var isLocked: Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return info["CGSSessionScreenIsLocked"] as? Bool == true || info[kCGSessionOnConsoleKey] as? Bool == false
    }

    /// Chama a tela de bloqueio do macOS (o mesmo que ⌃⌘Q). false se não achou como.
    static func lock() -> Bool {
        guard let bundle = CFBundleCreate(kCFAllocatorDefault,
                                          URL(fileURLWithPath: "/System/Library/PrivateFrameworks/login.framework") as CFURL),
              let ptr = CFBundleGetFunctionPointerForName(bundle, "SACLockScreenImmediate" as CFString)
        else { return false }
        typealias LockScreen = @convention(c) () -> Int32
        _ = unsafeBitCast(ptr, to: LockScreen.self)()
        return true
    }
}
