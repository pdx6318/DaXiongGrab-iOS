import AVFoundation
import CoreLocation
import HealthKit
import UIKit

/// 多通道后台保活（不依赖 VPN / Network Extension）：
/// 1) 低音量白噪音（UIBackgroundModes=audio）保持音频会话活跃；
/// 2) 后台定位（UIBackgroundModes=location，需「始终允许」）持续位置更新让进程一直获得后台运行时间，
///    并注册显著位置变化，进程被系统回收后还能被重新拉起；
/// 3) HealthKit 体能训练会话（HKWorkoutSession，需 com.apple.developer.healthkit 权限）在 iPhone 上
///    提供持续后台运行时间，锁屏后仍可执行进程内的定时任务。
///
/// 三条通道同时开启，任意一条被系统打断（来电占用音频、定位权限仅使用期间、健康权限未授权等）时，
/// 其余通道仍能让 App 保持运行；看门狗每 2 秒检查并自动修复。
///
/// 注意：从多任务界面上划「强制退出」仍会终止普通 App 进程（这是 Apple 对非 VPN 扩展 App 的系统限制），
/// 此时依靠开抢前 3 秒的定时提醒点击补抢 / 重新打开 App 后 30 秒内补抢。
@MainActor
final class DXKeepAlive: NSObject, AVAudioPlayerDelegate {
    static let shared = DXKeepAlive()

    private var player: AVAudioPlayer?
    private var audioFile: URL?
    private var observers: [NSObjectProtocol] = []
    private var watchdog: Timer?
    private var restartCount = 0
    private(set) var isActive = false

    /// 后台定位通道
    let location = DXLocationKeeper()
    /// HealthKit 体能训练会话通道
    let workout = DXWorkoutKeeper()

    var isPlaying: Bool { player?.isPlaying == true }

    /// 音频通道状态文案
    var audioStateText: String {
        if !isActive { return "未启用" }
        return isPlaying ? "运行中" : "重启中"
    }

    /// 所有通道的简要状态（写日志用）
    var channelSummary: String {
        "音频:\(audioStateText)（\(statusText)）· 定位:\(location.statusText) · 体能:\(workout.statusText)"
    }

    /// 状态文案（写入日志用）
    var statusText: String {
        if !isActive { return "未启用" }
        return isPlaying ? "播放中" : "未播放"
    }

    override init() {
        super.init()
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: session, queue: .main
        ) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            let raw = AVAudioSession.InterruptionType(rawValue: type ?? 0)
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if raw == .began {
                    self.keepLog("音频被系统打断（来电 / 其他 App 占用音频）")
                } else if raw == .ended {
                    self.keepLog("音频打断结束，准备恢复保活")
                    self.restartIfNeeded(reason: "打断结束")
                    // 打断结束后系统偶尔延迟释放音频资源，稍后再补一次
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    self.restartIfNeeded(reason: "打断结束后复检")
                }
            }
        })

        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: session, queue: .main
        ) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.keepLog("音频路由变化（reason=\(reason ?? 0)），确认保活")
                self.restartIfNeeded(reason: "路由变化")
            }
        })

        observers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.keepLog("系统媒体服务重置，重建保活音频")
                self.hardRestart(reason: "媒体服务重置")
            }
        })

        observers.append(center.addObserver(
            forName: UIApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.keepLog("收到应用即将终止通知")
            }
        })
    }

    // MARK: - 生命周期

    func start() {
        let wasActive = isActive
        isActive = true
        restartCount = 0
        if !wasActive {
            keepLog("启动多通道后台保活（音频 + 后台定位 + 体能训练会话）")
        }
        startInternal(reason: "start")
        location.start()
        applyWorkoutPreference()
        startWatchdog()
        UIApplication.shared.isIdleTimerDisabled = true
        if !wasActive {
            keepLog("保活通道状态：\(channelSummary)")
        }
    }

    func stop() {
        guard isActive || player != nil || location.isWanted || workout.isWanted else { return }
        isActive = false
        watchdog?.invalidate()
        watchdog = nil
        player?.stop()
        player?.delegate = nil
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        location.stop()
        workout.stop()
        UIApplication.shared.isIdleTimerDisabled = false
        keepLog("停止后台保活（音频 / 定位 / 体能训练会话）")
    }

    /// 请求后台保活所需权限：定位「始终允许」+ HealthKit「体能训练」写入（不改变保活开启状态）
    func requestPermissions() {
        location.requestAuthorization()
        if workoutEnabled { workout.requestAuthorization() }
    }

    private var workoutEnabled: Bool { DXStore.shared.workoutKeepAliveEnabled }

    private func applyWorkoutPreference() {
        if workoutEnabled { workout.start() } else { workout.setUserEnabled(false) }
    }

    /// 后台保活总开关：关闭立即停止全部通道，重新开启时若有任务会按需恢复
    func setUserEnabled(_ enabled: Bool) {
        DXStore.shared.keepAliveUserEnabled = enabled
        DXStore.shared.save()
        DXScheduler.shared.syncKeepAlive()
        keepLog(enabled ? "用户开启后台保活总开关" : "用户关闭后台保活总开关（多通道保活已停止）")
    }

    /// HealthKit 体能训练保活通道开关：关闭后立即结束会话并停止自动重试
    func setWorkoutEnabled(_ enabled: Bool) {
        DXStore.shared.workoutKeepAliveEnabled = enabled
        DXStore.shared.save()
        if enabled {
            if isActive { workout.start() }
        } else {
            workout.setUserEnabled(false)
        }
        keepLog(enabled ? "用户开启 HealthKit 体能训练保活通道" : "用户关闭 HealthKit 体能训练保活通道")
    }

    /// 进入后台 / 回到前台时确认各通道仍在运行（定时任务等待期才需要）
    func ensureRunning() {
        guard isActive else { return }
        if player?.isPlaying != true {
            restartIfNeeded(reason: "ensureRunning")
        }
        location.ensureRunning()
        if workoutEnabled {
            workout.ensureRunning()
        } else {
            workout.setUserEnabled(false)
        }
    }

    /// 进入后台后立即复检，并在 1.5 秒 / 6 秒后再补检两次，避免刚切后台通道被系统停掉无人重启
    func reassertAfterBackground() {
        guard isActive else { return }
        if player?.isPlaying != true {
            restartIfNeeded(reason: "进入后台确认")
        }
        location.ensureRunning()
        if workoutEnabled { workout.ensureRunning() } else { workout.setUserEnabled(false) }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self = self, self.isActive else { return }
            self.restartIfNeeded(reason: "进后台 1.5 秒复检")
            self.location.ensureRunning()
            if self.workoutEnabled { self.workout.ensureRunning() }
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard let self = self, self.isActive else { return }
            self.restartIfNeeded(reason: "进后台 6 秒复检")
            self.location.ensureRunning()
            if self.workoutEnabled { self.workout.ensureRunning() }
            self.keepLog("进后台 6 秒复检 · \(self.channelSummary)")
        }
    }

    private func startWatchdog() {
        watchdog?.invalidate()
        // 每 2 秒检查一次：音频 / 定位 / 体能训练会话任一异常就立刻重启
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, self.isActive else { return }
                if self.player?.isPlaying != true {
                    self.restartIfNeeded(reason: "watchdog 检测到未播放")
                }
                self.location.checkAlive()
                if self.workoutEnabled { self.workout.checkAlive() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    private func restartIfNeeded(reason: String) {
        guard isActive else { return }
        if player?.isPlaying == true { return }
        restartCount += 1
        if restartCount <= 5 || restartCount % 30 == 0 {
            keepLog("音频未在播放，自动重启（第 \(restartCount) 次，\(reason)）")
        }
        startInternal(reason: reason, throttleFailureLog: restartCount > 5)
    }

    private func hardRestart(reason: String) {
        guard isActive else { return }
        player?.stop()
        player?.delegate = nil
        player = nil
        startInternal(reason: reason)
    }

    private func startInternal(reason: String, throttleFailureLog: Bool = false) {
        guard isActive else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let url = try lowLevelNoiseWAV()
            if let p = player, p.url == url, p.isPlaying { return }
            player?.stop()
            player?.delegate = nil
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.numberOfLoops = -1
            // 文件本身是低振幅白噪音（约 -22dBFS），0.01 音量后输出约 -60dB，几乎不可闻
            p.volume = 0.01
            p.prepareToPlay()
            let ok = p.play()
            player = p
            if !ok {
                if !throttleFailureLog {
                    keepLog("保活音频 play() 返回失败（\(reason)）")
                }
            } else if restartCount > 0 {
                keepLog("保活音频已恢复播放（\(reason)）")
            } else {
                keepLog("保活音频开始播放（\(reason)，音量 \(p.volume)，时长 \(String(format: "%.1f", p.duration)) 秒）")
            }
        } catch {
            player = nil
            if !throttleFailureLog {
                keepLog("保活音频启动失败（\(reason)）：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - AVAudioPlayerDelegate

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            self?.restartIfNeeded(reason: "播放结束回调")
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let msg = error?.localizedDescription ?? "未知错误"
        Task { @MainActor [weak self] in
            self?.keepLog("音频解码错误（\(msg)），重建播放器")
            self?.hardRestart(reason: "解码错误")
        }
    }

    nonisolated func audioPlayerBeginInterruption(_ player: AVAudioPlayer) {
        Task { @MainActor [weak self] in
            self?.keepLog("播放器回调：音频被中断")
        }
    }

    nonisolated func audioPlayerEndInterruption(_ player: AVAudioPlayer, withOptions flags: Int) {
        Task { @MainActor [weak self] in
            self?.restartIfNeeded(reason: "播放器中断结束回调")
        }
    }

    // MARK: - 低振幅白噪音

    /// 生成 1 秒 44.1kHz 16bit 单声道 PCM 白噪声（幅度约 ±2500，≈ -22dBFS）。
    /// 必须是真实的非零音频数据，否则系统会判定为「无音频输出」而挂起进程。
    private func lowLevelNoiseWAV() throws -> URL {
        if let audioFile = audioFile, FileManager.default.fileExists(atPath: audioFile.path) {
            return audioFile
        }
        let sampleRate: UInt32 = 44100
        let sampleCount: UInt32 = 44100
        let dataBytes = sampleCount * 2
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dx_keepalive_noise.wav")
        if FileManager.default.fileExists(atPath: url.path) {
            audioFile = url
            return url
        }
        var data = Data()
        data.append(contentsOf: "RIFF".utf8)
        data.append(le32(36 + dataBytes))
        data.append(contentsOf: "WAVEfmt ".utf8)
        data.append(le32(16))
        data.append(le16(1))
        data.append(le16(1))
        data.append(le32(sampleRate))
        data.append(le32(sampleRate * 2))
        data.append(le16(2))
        data.append(le16(16))
        data.append(contentsOf: "data".utf8)
        data.append(le32(dataBytes))
        var samples = [Int16](repeating: 0, count: Int(sampleCount))
        var seed: UInt32 = 0x9E3779B9
        for i in 0..<Int(sampleCount) {
            seed = seed &* 1664525 &+ 1013904223
            let raw = Int32((seed >> 16) & 0xFFFF) - 32768
            samples[i] = Int16(raw / 13)
        }
        samples.withUnsafeBytes { raw in
            data.append(contentsOf: raw)
        }
        try data.write(to: url, options: .atomic)
        audioFile = url
        return url
    }

    // MARK: - 日志

    private func keepLog(_ text: String) {
        DXStore.shared.logSystem("保活", text)
        // 后台随时可能被系统终止，保活日志立即落盘
        DXStore.shared.save()
    }

    private func le16(_ v: UInt16) -> Data {
        Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)])
    }

    private func le32(_ v: UInt32) -> Data {
        Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)])
    }
}

// MARK: - 后台定位保活通道

/// 使用 UIBackgroundModes=location + allowsBackgroundLocationUpdates 持续获取位置更新，
/// 使 App 在锁屏 / 后台期间保持运行（类似导航 App）。需用户授权「始终允许」。
/// 同时开启显著位置变化监听，App 被系统回收后仍可能被位置变化重新拉起。
@MainActor
final class DXLocationKeeper: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private(set) var isWanted = false
    private(set) var startedUpdating = false
    private var didRequestWhenInUse = false
    private var didRequestAlways = false
    private var loggedDenied = false
    private var receivedFirstFix = false
    private(set) var lastUpdateAt: TimeInterval = 0
    private var kickCount = 0
    private var lastKickLogAt: TimeInterval = 0
    private var lastFailLogAt: TimeInterval = 0

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        // 不做距离过滤：静止时也持续收到定位回调，保证后台运行时间
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
        manager.activityType = .otherNavigation
        if let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String],
           modes.contains("location") {
            manager.allowsBackgroundLocationUpdates = true
        }
        manager.showsBackgroundLocationIndicator = false
    }

    private var authStatus: CLAuthorizationStatus { manager.authorizationStatus }

    private var hasAuth: Bool {
        authStatus == .authorizedAlways || authStatus == .authorizedWhenInUse
    }

    private var authText: String {
        switch authStatus {
        case .authorizedAlways: return "始终允许"
        case .authorizedWhenInUse: return "仅使用期间"
        case .notDetermined: return "等待授权"
        case .denied, .restricted: return "未授权"
        @unknown default: return "未知"
        }
    }

    var isRunning: Bool {
        isWanted && startedUpdating && authStatus == .authorizedAlways
    }

    var statusText: String {
        if !isWanted { return "未启用" }
        switch authStatus {
        case .authorizedAlways:
            return startedUpdating ? "运行中（始终允许）" : "启动中"
        case .authorizedWhenInUse:
            return "仅使用期间（需改为始终允许）"
        case .notDetermined:
            return "等待授权"
        case .denied, .restricted:
            return "未授权"
        @unknown default:
            return "未知"
        }
    }

    func start() {
        isWanted = true
        loggedDenied = false
        apply()
    }

    func stop() {
        guard isWanted || startedUpdating else { return }
        isWanted = false
        startedUpdating = false
        manager.stopUpdatingLocation()
        manager.stopMonitoringSignificantLocationChanges()
        log("已停止后台定位保活")
    }

    /// 仅请求定位权限（不改动保活开关）
    func requestAuthorization() {
        switch authStatus {
        case .notDetermined:
            didRequestWhenInUse = true
            log("请求定位权限：请先选择「使用App时允许」，随后在弹窗中选择「始终允许」")
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            requestAlwaysIfNeeded()
        case .authorizedAlways:
            if isWanted { ensureRunning() }
        case .denied, .restricted:
            log("定位权限已被拒绝，请到 系统设置 → 隐私与安全性 → 定位服务 中将本 App 设为「始终」")
        @unknown default:
            break
        }
    }

    func ensureRunning() {
        guard isWanted else { return }
        apply()
    }

    /// 看门狗每 2 秒调用：确认仍在持续定位；超过 60 秒没有回调则重启定位
    func checkAlive() {
        guard isWanted else { return }
        guard hasAuth else { return }
        if !startedUpdating {
            beginUpdates()
            return
        }
        let now = Date().timeIntervalSince1970
        if now - lastUpdateAt > 60 {
            kickCount += 1
            lastUpdateAt = now
            manager.stopUpdatingLocation()
            manager.startUpdatingLocation()
            if kickCount <= 5 || now - lastKickLogAt >= 300 {
                lastKickLogAt = now
                log("超过 60 秒未收到位置更新，重启后台定位（第 \(kickCount) 次）")
            }
        }
    }

    private func apply() {
        switch authStatus {
        case .authorizedAlways:
            beginUpdates()
        case .authorizedWhenInUse:
            if isWanted {
                beginUpdates()
                requestAlwaysIfNeeded()
            }
        case .notDetermined:
            if isWanted, !didRequestWhenInUse {
                didRequestWhenInUse = true
                log("启动后台定位：请求定位权限（请选择「始终允许」）")
                manager.requestWhenInUseAuthorization()
            }
        case .denied, .restricted:
            startedUpdating = false
            if !loggedDenied {
                loggedDenied = true
                log("定位权限未授权（需「始终允许」），后台定位保活不可用；可点「授权保活权限」或在系统设置中开启")
            }
        @unknown default:
            break
        }
    }

    private func requestAlwaysIfNeeded() {
        guard !didRequestAlways else { return }
        didRequestAlways = true
        log("定位权限当前为「使用App期间」，正在申请升级为「始终允许」")
        manager.requestAlwaysAuthorization()
    }

    private func beginUpdates() {
        guard isWanted else { return }
        if let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String],
           modes.contains("location"),
           manager.allowsBackgroundLocationUpdates == false {
            manager.allowsBackgroundLocationUpdates = true
        }
        manager.startUpdatingLocation()
        manager.startMonitoringSignificantLocationChanges()
        let now = Date().timeIntervalSince1970
        if !startedUpdating {
            startedUpdating = true
            receivedFirstFix = false
            lastUpdateAt = now
            log("后台定位保活已启动（权限：\(authText)）")
        }
    }

    // MARK: - CLLocationManagerDelegate

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let before = self.statusText
            self.apply()
            let after = self.statusText
            if self.isWanted && before != after {
                self.log("定位权限状态变化：\(after)")
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let now = Date().timeIntervalSince1970
            self.lastUpdateAt = now
            if !self.receivedFirstFix {
                self.receivedFirstFix = true
                self.log("后台定位保活收到位置更新，定位通道正常")
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let msg = error.localizedDescription
        let code = (error as NSError).code
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            // locationUnknown 是暂时定位失败，系统会继续回调，不打扰日志
            if code == CLError.locationUnknown.rawValue { return }
            let now = Date().timeIntervalSince1970
            if now - self.lastFailLogAt >= 60 {
                self.lastFailLogAt = now
                self.log("定位更新失败（code=\(code)）：\(msg)")
            }
        }
    }

    private func log(_ text: String) {
        DXStore.shared.logSystem("保活", text)
        DXStore.shared.save()
    }
}

// MARK: - HealthKit 体能训练会话保活通道

/// 使用 HKWorkoutSession 在 iPhone 上获取持续后台运行时间（锁屏 / 后台不断）。
/// 需要签名包含 com.apple.developer.healthkit 权限，且用户允许「体能训练」写入。
/// 不保存任何体能训练记录，只借用活跃的会话维持进程存活，停止保活时立即结束会话。
@MainActor
final class DXWorkoutKeeper: NSObject, HKWorkoutSessionDelegate {
    private let store = HKHealthStore()
    private var session: HKWorkoutSession?
    private(set) var isWanted = false
    private(set) var userDisabled = false
    private(set) var running = false
    private(set) var stateText = "未启用"
    private var authInFlight = false
    private var restartScheduled = false
    private var restartCount = 0
    private var lastStartAttemptAt: TimeInterval = 0
    private var lastStartFailLogAt: TimeInterval = 0

    /// HKWorkoutSession 只允许在 App 前台启动；后台启动会被系统拒绝并报错
    private var isForeground: Bool {
        UIApplication.shared.applicationState == .active
    }

    private var available: Bool { HKHealthStore.isHealthDataAvailable() }
    private var workoutType: HKSampleType { HKObjectType.workoutType() }

    private var authorized: Bool {
        store.authorizationStatus(for: workoutType) == .sharingAuthorized
    }

    var isRunning: Bool { isWanted && running }

    /// 状态文案（供保活总览 / 界面展示）
    var statusText: String { stateText }

    func start() {
        userDisabled = false
        isWanted = true
        guard available else {
            stateText = "设备不支持"
            log("HealthKit 不可用，体能训练保活未启用")
            return
        }
        guard #available(iOS 26.0, *) else {
            stateText = "需 iOS 26+"
            log("当前系统低于 iOS 26，iPhone 端不支持体能训练会话保活，已使用音频 + 后台定位通道")
            return
        }
        guard authorized else {
            if store.authorizationStatus(for: workoutType) == .sharingDenied {
                stateText = "未授权"
                log("HealthKit 体能训练写入权限未授权，体能训练保活不可用；可在 设置→健康→数据访问权限与设备 中允许")
            } else {
                stateText = "等待授权"
                requestAuthorization()
            }
            return
        }
        startSession()
    }

    /// 用户开关：关闭时结束会话并停止一切自动重启；开启时重新开始
    func setUserEnabled(_ enabled: Bool) {
        if enabled {
            userDisabled = false
            start()
            return
        }
        let changed = !userDisabled || stateText != "已关闭" || session != nil || isWanted
        userDisabled = true
        isWanted = false
        restartScheduled = false
        running = false
        if let s = session {
            session = nil
            s.delegate = nil
            s.end()
        }
        stateText = "已关闭"
        if changed {
            log("HealthKit 体能训练保活通道已关闭（不再自动重试）")
        }
    }

    func stop() {
        let had = isWanted || session != nil
        isWanted = false
        restartScheduled = false
        running = false
        if let s = session {
            session = nil
            s.delegate = nil
            s.end()
        }
        stateText = userDisabled ? "已关闭" : "未启用"
        if had {
            log("已停止体能训练后台会话")
        }
    }

    /// 仅请求 HealthKit 权限（不改动保活开关）
    func requestAuthorization() {
        guard available else {
            stateText = "设备不支持"
            return
        }
        guard #available(iOS 26.0, *) else {
            stateText = "需 iOS 26+"
            return
        }
        if authorized {
            stateText = running ? "运行中" : "已授权"
            if isWanted { startSession() }
            return
        }
        if authInFlight { return }
        if store.authorizationStatus(for: workoutType) == .sharingDenied {
            stateText = "未授权"
            log("HealthKit 体能训练写入权限此前已被拒绝，请到 设置→健康→数据访问权限与设备 中开启")
            return
        }
        authInFlight = true
        stateText = "等待授权"
        log("请求 HealthKit 权限：请在弹窗中打开「体能训练」并允许写入")
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            defer { self.authInFlight = false }
            do {
                let writeTypes: Set<HKSampleType> = [self.workoutType]
                let readTypes: Set<HKObjectType> = [self.workoutType]
                _ = try await self.store.requestAuthorization(toShare: writeTypes, read: readTypes)
                if self.store.authorizationStatus(for: self.workoutType) == .sharingAuthorized {
                    self.stateText = "已授权"
                    self.log("HealthKit 体能训练写入权限已授权")
                    if self.isWanted { self.startSession() }
                } else {
                    self.stateText = "未授权"
                    self.log("HealthKit 体能训练写入权限未开启（需打开「体能训练」写入），体能训练保活不可用")
                }
            } catch {
                self.stateText = "授权失败"
                self.log("HealthKit 授权失败：\(error.localizedDescription)")
            }
        }
    }

    func ensureRunning() {
        guard isWanted, !userDisabled else { return }
        guard available else { return }
        guard #available(iOS 26.0, *) else { return }
        guard authorized else {
            if !authInFlight { start() }
            return
        }
        if session == nil && !running {
            if isForeground {
                // 回到前台：重置退避，立即恢复会话
                restartScheduled = false
                restartCount = 0
                startSession()
            } else {
                markWaitingForeground()
            }
        }
    }

    /// 看门狗每 2 秒调用：仅在 App 前台且会话缺失时按退避间隔尝试启动；
    /// 后台不重试（系统不允许后台启动体能训练会话，否则会无限报错重启）
    func checkAlive() {
        guard isWanted, !userDisabled, available else { return }
        guard #available(iOS 26.0, *) else { return }
        guard isForeground else {
            if session == nil { markWaitingForeground() }
            return
        }
        guard session == nil, authorized, !authInFlight, !restartScheduled else { return }
        let now = Date().timeIntervalSince1970
        if now - lastStartAttemptAt >= retryDelay() {
            startSession()
        }
    }

    /// 后台时仅记录一次状态，不发起启动也不安排重启
    private func markWaitingForeground() {
        if stateText != "等待回前台" {
            stateText = "等待回前台"
            log("当前在后台，系统不允许启动体能训练会话；已暂停重试，回到前台后自动恢复")
        }
    }

    /// 指数退避：失败次数越多间隔越长（1、2、4… 最长 60 秒）
    private func retryDelay() -> TimeInterval {
        min(60, pow(2, Double(min(max(restartCount - 1, 0), 6))))
    }

    private func startSession() {
        guard isWanted, !userDisabled, available, authorized else { return }
        guard session == nil else { return }
        guard #available(iOS 26.0, *) else {
            stateText = "需 iOS 26+"
            return
        }
        guard isForeground else {
            // 关键：后台启动会被系统拒绝（Client application cannot start a workout session while in the background）
            markWaitingForeground()
            return
        }
        let now = Date().timeIntervalSince1970
        lastStartAttemptAt = now
        do {
            let config = HKWorkoutConfiguration()
            config.activityType = .other
            config.locationType = .unknown
            let s = try HKWorkoutSession(healthStore: store, configuration: config)
            s.delegate = self
            session = s
            stateText = "启动中"
            running = false
            restartScheduled = false
            s.startActivity(with: Date())
            log("启动 HealthKit 体能训练会话（后台保活通道）")
        } catch {
            session = nil
            running = false
            restartCount += 1
            stateText = "启动失败"
            log("HealthKit 体能训练会话创建失败：\(error.localizedDescription)")
            scheduleRestart()
        }
    }

    private func scheduleRestart() {
        guard isWanted, !userDisabled else { return }
        // 后台无法启动会话：不安排重启，等回到前台后由 ensureRunning / 看门狗恢复
        guard isForeground else {
            markWaitingForeground()
            return
        }
        guard !restartScheduled else { return }
        restartScheduled = true
        let delay = retryDelay()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self = self else { return }
            self.restartScheduled = false
            guard self.isWanted, !self.userDisabled, self.session == nil, self.isForeground else { return }
            self.log("重新启动体能训练保活会话（第 \(self.restartCount) 次，间隔 \(Int(delay)) 秒）")
            self.startSession()
        }
    }

    // MARK: - HKWorkoutSessionDelegate

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession,
                                    didChangeTo toState: HKWorkoutSessionState,
                                    from fromState: HKWorkoutSessionState,
                                    date: Date) {
        let raw = toState.rawValue
        Task { @MainActor [weak self] in
            self?.handleState(raw)
        }
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: Error) {
        let msg = error.localizedDescription
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.running = false
            self.session = nil
            guard self.isWanted, !self.userDisabled else { return }
            self.restartCount += 1
            // 后台启动被系统拒绝（cannot start a workout session while in the background）：不重试，等回前台
            if !self.isForeground || msg.localizedCaseInsensitiveContains("background") {
                self.markWaitingForeground()
                return
            }
            self.stateText = "异常重试中"
            let now = Date().timeIntervalSince1970
            if self.restartCount <= 3 || now - self.lastStartFailLogAt >= 60 {
                self.lastStartFailLogAt = now
                self.log("体能训练会话出错：\(msg)，\(Int(self.retryDelay())) 秒后重试（第 \(self.restartCount) 次）")
            }
            self.scheduleRestart()
        }
    }

    private func handleState(_ raw: Int) {
        let state = HKWorkoutSessionState(rawValue: raw) ?? .notStarted
        if !isWanted {
            running = false
            return
        }
        switch state {
        case .running:
            running = true
            restartScheduled = false
            restartCount = 0
            stateText = "运行中"
            log("体能训练会话运行中，后台保活通道生效")
        case .prepared:
            stateText = "准备中"
        case .paused:
            stateText = "已暂停"
        case .stopped, .ended:
            running = false
            session = nil
            if userDisabled {
                stateText = "已关闭"
            } else if !isWanted {
                stateText = "未启用"
            } else if isForeground {
                if !restartScheduled {
                    stateText = "已结束，准备恢复"
                    log("体能训练会话已结束，准备重新启动")
                    scheduleRestart()
                }
            } else {
                // 后台被系统结束：不重启，等回到前台恢复
                markWaitingForeground()
            }
        case .notStarted:
            break
        @unknown default:
            break
        }
    }

    private func log(_ text: String) {
        DXStore.shared.logSystem("保活", text)
        DXStore.shared.save()
    }
}
