import Foundation
import Darwin

/// 圈X 风格共享日志：3 个日志各自独立文件，放在 App Group 共享容器里，主 App 与 VPN 隧道扩展都可读写。
/// - 大熊运行日志（dx_run.log）
/// - 石榴运行日志（sl_run.log）
/// - 系统日志（system.log）
/// 行格式：`时间戳\t账号\t内容`（换行 / 制表符会被替换为空格）。
/// 写并发采用参考工程实测的 NSFileCoordinator(.forMerging) + FileHandle seekToEndOfFile 追加；
/// 已有文件绝不用 atomically 整文件覆盖（否则会吞掉另一进程刚追加的日志），只有文件不存在时才原子创建。
enum SharedLogChannel: String, CaseIterable {
    case dxRun = "dx_run"
    case slRun = "sl_run"
    case system = "system"

    var fileName: String { rawValue + ".log" }
    /// 每个日志独立容量上限
    var maxBytes: Int {
        switch self {
        case .dxRun, .slRun: return 2 * 1024 * 1024
        case .system: return 1 * 1024 * 1024
        }
    }
    var keepBytes: Int {
        switch self {
        case .dxRun, .slRun: return 1536 * 1024
        case .system: return 768 * 1024
        }
    }
    /// 界面最多回显的条数
    var memoryLimit: Int {
        switch self {
        case .dxRun, .slRun: return 5000
        case .system: return 3000
        }
    }
    var title: String {
        switch self {
        case .dxRun: return "大熊运行日志"
        case .slRun: return "石榴运行日志"
        case .system: return "系统日志"
        }
    }
}

struct SharedLogEntry {
    let stamp: String
    let account: String
    let text: String
}

/// 共享日志存储（NSFileCoordinator 跨进程协调追加 + 自动裁剪）
final class SharedLog: @unchecked Sendable {
    static let shared = SharedLog()

    private let ioQueue = DispatchQueue(label: "com.qianggou.sharedlog.io")
    private let fm = FileManager.default
    /// 本进程最近一次写入后的文件指纹（避免界面回读自己刚写的日志造成卡顿）
    private var localWriteStamps: [SharedLogChannel: String] = [:]
    private let stampLock = NSLock()

    var directoryURL: URL { DXShared.logsDirectory }

    func fileURL(_ channel: SharedLogChannel) -> URL {
        directoryURL.appendingPathComponent(channel.fileName)
    }

    private func ensureDirectory() {
        if !fm.fileExists(atPath: directoryURL.path) {
            try? fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        }
    }

    /// 与主 App / 扩展另一个进程协调写同一个共享日志文件；
    /// 协调失败（极少见）退化为直接追加，保证不丢日志。
    private func coordinatedWrite(to url: URL, _ body: (URL) -> Void) {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordError: NSError?
        coordinator.coordinate(writingItemAt: url, options: [.forMerging], error: &coordError) { absURL in
            body(absURL)
        }
        if coordError != nil {
            body(url)
        }
    }

    /// 仅当文件不存在时原子创建；已存在时用 FileHandle 定位到末尾追加（不覆盖已有内容）
    private func appendRaw(_ data: Data, to target: URL) {
        if !fm.fileExists(atPath: target.path) {
            try? data.write(to: target, options: .atomic)
            return
        }
        if let handle = try? FileHandle(forWritingTo: target) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else if let old = try? Data(contentsOf: target) {
            try? (old + data).write(to: target, options: .atomic)
        }
    }

    static func sanitize(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
    }

    func localStamp(_ channel: SharedLogChannel) -> String? {
        stampLock.lock()
        defer { stampLock.unlock() }
        return localWriteStamps[channel]
    }

    private func setLocalStamp(_ channel: SharedLogChannel, _ stamp: String) {
        stampLock.lock()
        localWriteStamps[channel] = stamp
        stampLock.unlock()
    }

    /// 追加一行（进程内串行队列 + 跨进程 NSFileCoordinator 协调追加）
    func append(_ channel: SharedLogChannel, account: String, text: String, stamp: String) {
        let line = "\(Self.sanitize(stamp))\t\(Self.sanitize(account))\t\(Self.sanitize(text))\n"
        guard let data = line.data(using: .utf8) else { return }
        ioQueue.sync {
            ensureDirectory()
            let url = fileURL(channel)
            coordinatedWrite(to: url) { target in
                appendRaw(data, to: target)
                trimIfNeeded(channel, url: target)
            }
            setLocalStamp(channel, DXShared.fileStamp(url))
        }
    }

    /// 旧版本日志迁移：目标文件不存在或为空时写入旧日志（保持时间顺序）
    func seedIfEmpty(_ channel: SharedLogChannel, entries: [SharedLogEntry]) {
        guard !entries.isEmpty else { return }
        ioQueue.sync {
            ensureDirectory()
            let url = fileURL(channel)
            coordinatedWrite(to: url) { target in
                let size = (try? fm.attributesOfItem(atPath: target.path)[.size] as? NSNumber)?.intValue ?? 0
                guard size == 0 else { return }
                var out = ""
                for e in entries {
                    out += "\(Self.sanitize(e.stamp))\t\(Self.sanitize(e.account))\t\(Self.sanitize(e.text))\n"
                }
                if let data = out.data(using: .utf8) {
                    try? data.write(to: target, options: .atomic)
                }
                trimIfNeeded(channel, url: target)
            }
            setLocalStamp(channel, DXShared.fileStamp(url))
        }
    }

    /// 调用方必须已处于 NSFileCoordinator 写协调块内
    private func trimIfNeeded(_ channel: SharedLogChannel, url: URL) {
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.intValue,
              size > channel.maxBytes,
              let data = try? Data(contentsOf: url) else { return }
        let keep = channel.keepBytes
        guard data.count > keep else { return }
        var cut = data.count - keep
        let nl = UInt8(ascii: "\n")
        // 从保留起点向后对齐到下一行行首，避免截断半行
        if let idx = data[cut...].firstIndex(of: nl) {
            cut = idx + 1
        } else {
            cut = data.count
        }
        guard cut < data.count else { return }
        let tail = data.subdata(in: cut..<data.count)
        let tmp = url.appendingPathExtension("trim")
        do {
            try tail.write(to: tmp, options: .atomic)
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: url)
            }
        } catch {
            try? tail.write(to: url, options: .atomic)
            try? fm.removeItem(at: tmp)
        }
    }

    /// 读取指定日志（最多最后 memoryLimit 条）
    func load(_ channel: SharedLogChannel) -> [SharedLogEntry] {
        let url = fileURL(channel)
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return [] }
        // 从文件尾部向前只截取最后 memoryLimit 行，避免大文件时整文件解析拖慢主线程
        let startsAt = tailStartIndex(in: data, maxLines: channel.memoryLimit)
        let slice = data.subdata(in: startsAt..<data.count)
        guard let text = String(data: slice, encoding: .utf8) else { return [] }
        var out: [SharedLogEntry] = []
        out.reserveCapacity(min(channel.memoryLimit, 1024))
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine)
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count >= 3 else { continue }
            out.append(SharedLogEntry(stamp: String(parts[0]), account: String(parts[1]), text: String(parts[2])))
        }
        if out.count > channel.memoryLimit { out.removeFirst(out.count - channel.memoryLimit) }
        return out
    }

    /// 从尾部回溯找到最后 maxLines 行的起始字节偏移（对齐到行首）
    private func tailStartIndex(in data: Data, maxLines: Int) -> Int {
        let nl = UInt8(ascii: "\n")
        var count = 0
        var i = data.count - 1
        // 文件末尾没有换行时第一条也算一行
        if data[i] != nl { count = 1 }
        while i >= 0 {
            if data[i] == nl {
                if count >= maxLines {
                    return min(i + 1, data.count)
                }
                count += 1
            }
            i -= 1
        }
        return 0
    }

    func clear(_ channel: SharedLogChannel) {
        ioQueue.sync {
            ensureDirectory()
            let url = fileURL(channel)
            coordinatedWrite(to: url) { target in
                try? Data().write(to: target, options: .atomic)
            }
            setLocalStamp(channel, DXShared.fileStamp(url))
        }
    }

    /// 仅移除符合条件的日志行（例如批量申请的「批量」日志），其余账号日志保留
    func remove(_ channel: SharedLogChannel, where matches: (SharedLogEntry) -> Bool) {
        ioQueue.sync {
            ensureDirectory()
            let url = fileURL(channel)
            coordinatedWrite(to: url) { target in
                guard let data = try? Data(contentsOf: target), !data.isEmpty,
                      let text = String(data: data, encoding: .utf8) else { return }
                var kept = ""
                for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
                    let line = String(rawLine)
                    let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
                    guard parts.count >= 3 else { continue }
                    let entry = SharedLogEntry(stamp: String(parts[0]), account: String(parts[1]), text: String(parts[2]))
                    if !matches(entry) { kept += line + "\n" }
                }
                try? Data(kept.utf8).write(to: target, options: .atomic)
            }
            setLocalStamp(channel, DXShared.fileStamp(url))
        }
    }

    func stamp(_ channel: SharedLogChannel) -> String {
        DXShared.fileStamp(fileURL(channel))
    }
}
