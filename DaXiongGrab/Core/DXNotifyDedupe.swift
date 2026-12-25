@preconcurrency import Foundation
import Darwin

/// 主 App 与 VPN 隧道扩展共享的「通知去重闸门」。
/// 同一逻辑事件在两个进程里可能同时触发（扩展接管 / 主 App 恢复 / 回前台补检），
/// 这里用 App Group 共享目录下的 flock 文件锁做原子认领，保证同一事件在窗口期内只弹一次。
enum DXNotifyDedupe {
    private struct Record: Codable {
        var at: [String: TimeInterval] = [:]
    }

    private static let url = DXShared.stateDirectory.appendingPathComponent("notify_dedupe.json")
    private static let lockURL = DXShared.stateDirectory.appendingPathComponent(".notify_dedupe.json.lock")

    /// 返回 true 表示本次由当前进程认领，可以发通知；false 表示窗口期内已发过，直接跳过。
    static func claim(key: String, window: TimeInterval = 120) -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o644)
        if fd >= 0 { flock(fd, LOCK_EX) }
        defer {
            if fd >= 0 { flock(fd, LOCK_UN); close(fd) }
        }

        let now = Date().timeIntervalSince1970
        var record = (DXShared.readData(url).flatMap { try? JSONDecoder().decode(Record.self, from: $0) }) ?? Record()
        // 清理过期记录，避免文件无限增长
        let cutoff = now - max(window, 600)
        record.at = record.at.filter { $0.value >= cutoff }
        if let last = record.at[key], now - last < window {
            return false
        }
        record.at[key] = now
        if let data = try? JSONEncoder().encode(record) {
            // 已在自己的 flock 临界区内，直接原子替换，避免再次进入 DXShared.writeData 的同一把锁造成死锁
            let tmp = url.deletingLastPathComponent().appendingPathComponent(".notify_dedupe.tmp")
            do {
                try data.write(to: tmp, options: .atomic)
                if fm.fileExists(atPath: url.path) {
                    _ = try fm.replaceItemAt(url, withItemAt: tmp)
                } else {
                    try fm.moveItem(at: tmp, to: url)
                }
            } catch {
                try? data.write(to: url, options: .atomic)
                try? fm.removeItem(at: tmp)
            }
        }
        return true
    }
}
