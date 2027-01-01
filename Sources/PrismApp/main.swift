import AppKit
import Darwin

// 忽略 SIGPIPE，防止向已退出的子进程管道（stdin/PTY）写入时导致进程直接崩溃
signal(SIGPIPE, SIG_IGN)

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
