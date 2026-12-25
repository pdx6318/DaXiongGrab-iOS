import Foundation

/// 主 App 侧共享日志同步：轮询 3 个独立共享日志文件（大熊运行 / 石榴运行 / 系统），
/// 发现隧道扩展写入了新日志就回填到对应 Store 的日志数组；本进程刚写过的日志不重复解析。
@MainActor
final class SharedLogHub {
    static let shared = SharedLogHub()

    private var lastSeen: [SharedLogChannel: String] = [:]
    private var task: Task<Void, Never>?
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        for ch in SharedLogChannel.allCases {
            lastSeen[ch] = SharedLog.shared.stamp(ch)
        }
        task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 700_000_000)
                self?.poll()
            }
        }
    }

    func poll() {
        for ch in SharedLogChannel.allCases {
            let stamp = SharedLog.shared.stamp(ch)
            guard !stamp.isEmpty, stamp != lastSeen[ch] else { continue }
            lastSeen[ch] = stamp
            // 本进程刚追加的日志：内存数组已同步更新，只需跳过文件回读
            if SharedLog.shared.localStamp(ch) == stamp { continue }
            let entries = SharedLog.shared.load(ch)
            switch ch {
            case .dxRun:
                DXStore.shared.logs = entries.map { LogLine(account: $0.account, text: $0.text, stamp: $0.stamp) }
            case .system:
                DXStore.shared.systemLogs = entries.map { LogLine(account: $0.account, text: $0.text, stamp: $0.stamp) }
            case .slRun:
                SLStore.shared.logs = entries.map { SLLogLine(account: $0.account, text: $0.text, stamp: $0.stamp) }
            }
        }
    }

    /// 主动刷新全部三个日志（清空 / 回到前台时调用）
    func reloadAll() {
        for ch in SharedLogChannel.allCases {
            let stamp = SharedLog.shared.stamp(ch)
            lastSeen[ch] = stamp
            let entries = SharedLog.shared.load(ch)
            switch ch {
            case .dxRun:
                DXStore.shared.logs = entries.map { LogLine(account: $0.account, text: $0.text, stamp: $0.stamp) }
            case .system:
                DXStore.shared.systemLogs = entries.map { LogLine(account: $0.account, text: $0.text, stamp: $0.stamp) }
            case .slRun:
                SLStore.shared.logs = entries.map { SLLogLine(account: $0.account, text: $0.text, stamp: $0.stamp) }
            }
        }
    }
}
