import Foundation

/// 5 并发抢购引擎，逐条对齐安卓 GrabEngine：
/// POST /t/receive?t_id=ID，空 body，持续请求 8 秒；
/// 优先判 errno 431 → usermsg success（先停止请求再查订单）→ 停止关键词。
enum DXGrabEngine {
    /// 用户手动停止时按账号取消正在飞行的抢购
    private static let cancelLock = NSLock()
    private static var cancelledAccounts: Set<UUID> = []

    static func cancel(accountID: UUID) {
        cancelLock.lock(); cancelledAccounts.insert(accountID); cancelLock.unlock()
    }

    static func clearCancel(accountID: UUID) {
        cancelLock.lock(); cancelledAccounts.remove(accountID); cancelLock.unlock()
    }

    static func isCancelled(accountID: UUID) -> Bool {
        cancelLock.lock(); defer { cancelLock.unlock() }
        return cancelledAccounts.contains(accountID)
    }

    private final class Coordinator: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        private var tasks: [Task<Void, Never>] = []
        private var lastErrorLogAt: Int64 = 0
        var result: GrabResult?
        var needOrderCheck = false

        func register(_ tasks: [Task<Void, Never>]) {
            lock.lock()
            self.tasks = tasks
            let shouldCancel = stopped
            lock.unlock()
            if shouldCancel { tasks.forEach { $0.cancel() } }
        }

        var isStopped: Bool {
            lock.lock(); defer { lock.unlock() }
            return stopped
        }

        func stop(with result: GrabResult, checkOrder: Bool = false) {
            lock.lock()
            guard !stopped else { lock.unlock(); return }
            stopped = true
            self.result = result
            needOrderCheck = checkOrder
            let toCancel = tasks
            lock.unlock()
            toCancel.forEach { $0.cancel() }
        }

        func shouldLogError() -> Bool {
            lock.lock(); defer { lock.unlock() }
            let now = Int64(Date().timeIntervalSince1970 * 1000.0)
            guard now - lastErrorLogAt >= 1000 else { return false }
            lastErrorLogAt = now
            return true
        }
    }

    static func run(accountID: UUID, productID: String, session: String, accountName: String,
                    durationSec: Int = DXConfig.durationSec,
                    startAtMs: Int64 = 0,
                    log: @escaping @Sendable (String) -> Void) async -> GrabResult {
        clearCancel(accountID: accountID)
        let coordinator = Coordinator()
        let endServerMs = DXClock.shared.nowServerMs() + Int64(durationSec * 1000)
        let stamp: @Sendable () -> String = { DXClock.shared.stamp() }

        var workers: [Task<Void, Never>] = []
        for index in 0..<DXConfig.concurrency {
            let task = Task.detached(priority: .userInitiated) {
                while !coordinator.isStopped && !Task.isCancelled
                        && !isCancelled(accountID: accountID)
                        && DXClock.shared.nowServerMs() < endServerMs {
                    do {
                        let body = try await DXAPI.grabOnce(session: session, productID: productID)
                        if body.isEmpty { continue }
                        let usermsg = DXAPI.extractUsermsg(body)
                        if let usermsg = usermsg, !usermsg.isEmpty {
                            log("\(stamp()) \(usermsg)")
                        }
                        if DXAPI.isSessionInvalid(body) {
                            log("\(stamp()) Cookie 已失效，已停止抢购")
                            coordinator.stop(with: .sessionInvalid)
                            return
                        }
                        if let limit = DXConfig.parseGrabLimit(usermsg: usermsg, body: body,
                                                               now: DXClock.shared.nowServerMs()) {
                            log("\(stamp()) ⛔ \(limit.message)（\(limit.untilDateText) 前该账号不参与抢购活动）")
                            coordinator.stop(with: .accountLimit(limit))
                            return
                        }
                        if let sold = DXAPI.matchSoldOut(body, usermsg: usermsg) {
                            log("\(stamp()) \(sold)，本次未抢到，任务已结束")
                            coordinator.stop(with: .soldOut(sold))
                            return
                        }
                        if DXAPI.isSuccess(body, usermsg: usermsg) {
                            log("\(stamp()) 收到 success，已停止抢购，正在查询订单…")
                            coordinator.stop(with: .orderUnknown("抢单接口返回成功，但订单未生成，请手动确认是否抢到"),
                                             checkOrder: true)
                            return
                        }
                        if let keyword = DXAPI.matchStopKeyword(body, usermsg: usermsg) {
                            // 提前启动时站点可能还会提示「活动暂未上线，敬请期待!」，
                            // 未到开抢时刻前不结束任务，继续等到点再抢，避免提前启动被误判为终止
                            if startAtMs > 0 && DXClock.shared.nowServerMs() < startAtMs {
                                continue
                            }
                            log("\(stamp()) 命中「\(keyword)」，已停止抢购")
                            coordinator.stop(with: .stopKeyword(keyword))
                            return
                        }
                    } catch {
                        if Task.isCancelled || coordinator.isStopped { return }
                        if coordinator.shouldLogError() {
                            log("\(stamp()) 请求出错: \(error.localizedDescription)")
                        }
                    }
                }
            }
            workers.append(task)
        }
        coordinator.register(workers)
        for worker in workers { await worker.value }

        if isCancelled(accountID: accountID) {
            return .cancelled
        }
        if coordinator.needOrderCheck {
            if let order = await DXAPI.checkOrder(session: session) {
                log("\(stamp()) 恭喜🎉抢到了\(order.title)")
                return .success(title: order.title, imageURL: order.imageURL)
            }
            log("\(stamp()) ❌ 订单列表中未找到记录，可能未抢到")
            return .orderUnknown("抢单接口返回成功，但订单列表未找到记录，点击打开任务中心核对")
        }
        return coordinator.result ?? .timeout
    }
}
