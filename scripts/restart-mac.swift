import AppKit

private struct RestartError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
private func restart(_ bundleURL: URL) async throws {
    guard let identifier = Bundle(url: bundleURL)?.bundleIdentifier else {
        throw RestartError(message: "无法读取开发版应用的 Bundle ID。")
    }
    let previous = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).filter {
        !$0.isTerminated && $0.bundleURL?.resolvingSymlinksInPath().path == bundleURL.path
    }
    let previousPIDs = previous.map { String($0.processIdentifier) }
    for app in previous where !app.isTerminated {
        print("正在关闭旧版 Ipple Music（PID \(app.processIdentifier)）。")
        guard app.terminate() || app.isTerminated else {
            throw RestartError(message: "无法请求 Ipple Music 正常退出（PID \(app.processIdentifier)）。")
        }
    }
    let quitDeadline = ContinuousClock.now + .seconds(35)
    while previous.contains(where: { kill($0.processIdentifier, 0) == 0 }) {
        guard ContinuousClock.now < quitDeadline else {
            throw RestartError(message: "等待旧版 Ipple Music 正常退出超时。")
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    if !previousPIDs.isEmpty {
        print("Ipple Music 旧进程已退出（PID \(previousPIDs.joined(separator: ", "))）。")
    }

    let configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    configuration.allowsRunningApplicationSubstitution = false
    let app = try await NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration)
    let launchDeadline = ContinuousClock.now + .seconds(15)
    while !app.isFinishedLaunching, !app.isTerminated, ContinuousClock.now < launchDeadline {
        try await Task.sleep(for: .milliseconds(100))
    }
    guard app.isFinishedLaunching, !app.isTerminated, app.bundleURL?.resolvingSymlinksInPath().path == bundleURL.path
    else {
        throw RestartError(message: "无法确认新编译的 Ipple Music 已启动。")
    }
    print("Ipple Music 已启动（PID \(app.processIdentifier)）。")
}

do {
    guard CommandLine.arguments.count == 2 else {
        throw RestartError(message: "请指定要重启的开发版应用路径。")
    }
    let bundleURL = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).resolvingSymlinksInPath()
    try await restart(bundleURL)
} catch {
    FileHandle.standardError.write(Data("重启失败：\(error.localizedDescription)\n".utf8))
    exit(EXIT_FAILURE)
}
