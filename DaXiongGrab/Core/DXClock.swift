import Foundation

/// 服务器校时：服务器时钟 - 本机时钟（毫秒），平滑更新并持久化。
/// 所有界面时间、定时目标与日志戳统一使用服务器时钟域，避免手机时间不准导致错过开抢。
final class DXClock: @unchecked Sendable {
    static let shared = DXClock()
    private static let offsetKey = "dx_clock_offset_ms"
    private static let lock = NSLock()

    private var offsetMs: Int64

    init() {
        DXShared.migrateIfNeeded()
        let saved = Int64(DXShared.defaults.integer(forKey: Self.offsetKey))
        offsetMs = abs(saved) <= 12 * 3600 * 1000 ? saved : 0
    }

    var offset: Int64 {
        Self.lock.lock(); defer { Self.lock.unlock() }
        return offsetMs
    }

    /// 用一次请求的中点与响应头 Date 估算新偏差，平滑写入
    func update(serverDateMs: Int64?, localMidMs: Int64) -> Int64 {
        guard let serverDateMs = serverDateMs else { return offset }
        let newOffset = serverDateMs - localMidMs
        guard abs(newOffset) <= 12 * 3600 * 1000 else { return offset }

        Self.lock.lock()
        let old = offsetMs
        let merged: Int64 = abs(newOffset - old) > 3000
            ? newOffset
            : Int64((Double(old) * 0.6 + Double(newOffset) * 0.4).rounded())
        offsetMs = merged
        Self.lock.unlock()
        DXShared.defaults.set(Int(merged), forKey: Self.offsetKey)
        return merged
    }

    /// 强制采用一次校准结果（定时前 5 分钟重新校准）
    func forceUpdate(_ newOffset: Int64) {
        guard abs(newOffset) <= 12 * 3600 * 1000 else { return }
        Self.lock.lock()
        offsetMs = newOffset
        Self.lock.unlock()
        DXShared.defaults.set(Int(newOffset), forKey: Self.offsetKey)
    }

    /// 当前服务器时钟（epoch 毫秒）
    func nowServerMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000.0) + offset
    }

    /// 便捷静态入口（与 shared.nowServerMs() 等价）
    static func nowServerMs() -> Int64 { shared.nowServerMs() }

    /// 服务器 epoch 毫秒 → 本机 Date
    func localDate(fromServerMs serverMs: Int64) -> Date {
        Date(timeIntervalSince1970: Double(serverMs - offset) / 1000.0)
    }

    /// 当前服务器时间的日志戳 HH:mm:ss.SSS
    func stamp() -> String { DXConfig.formatStamp(nowServerMs()) }
    func clock(_ serverMs: Int64) -> String { DXConfig.formatClock(serverMs) }
}
