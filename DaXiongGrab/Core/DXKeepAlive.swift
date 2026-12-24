import AVFoundation
import UIKit

/// 静音音频保活：声明 UIBackgroundModes=audio，循环播放一段「低振幅白噪音」，
/// 让 iOS 在锁屏 / 后台时继续保持进程存活，从而由进程内单调时钟准点发起抢购。
///
/// 注意：不能用全零或 ±1 LSB 的数字静音——iOS 会判定为「无音频输出 / 无效媒体会话」
/// 而挂起进程，导致定时到点不执行。这里用约 -22dBFS 的白噪声文件，再把播放器音量压到 0.01
/// （最终输出约 -60dB，人耳基本不可闻），既有真实音频输出又能保持后台存活。
@MainActor
final class DXKeepAlive: NSObject, AVAudioPlayerDelegate {
    static let shared = DXKeepAlive()

    private var player: AVAudioPlayer?
    private var audioFile: URL?
    private var observers: [NSObjectProtocol] = []
    private var watchdog: Timer?
    private var restartCount = 0
    private(set) var isActive = false

    var isPlaying: Bool { player?.isPlaying == true }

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
        isActive = true
        restartCount = 0
        keepLog("启动保活音频（定时任务 / 抢购进行中 / 关键词提醒）")
        startInternal(reason: "start")
        startWatchdog()
        UIApplication.shared.isIdleTimerDisabled = true
    }

    func stop() {
        guard isActive || player != nil else { return }
        isActive = false
        watchdog?.invalidate()
        watchdog = nil
        player?.stop()
        player?.delegate = nil
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        UIApplication.shared.isIdleTimerDisabled = false
        keepLog("停止保活音频")
    }

    /// 进入后台 / 回到前台时确认音频仍在播放（定时任务等待期才需要）
    func ensureRunning() {
        guard isActive else { return }
        if player?.isPlaying != true {
            restartIfNeeded(reason: "ensureRunning")
        }
    }

    /// 进入后台后立即复检，并在 1.5 秒 / 6 秒后再补检两次，避免刚切后台音频被系统停掉无人重启
    func reassertAfterBackground() {
        guard isActive else { return }
        if player?.isPlaying != true {
            restartIfNeeded(reason: "进入后台确认")
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self = self, self.isActive else { return }
            self.restartIfNeeded(reason: "进后台 1.5 秒复检")
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard let self = self, self.isActive else { return }
            self.restartIfNeeded(reason: "进后台 6 秒复检")
        }
    }

    private func startWatchdog() {
        watchdog?.invalidate()
        // 每 2 秒检查一次：只要音频被系统或来电打断停止，就立刻重启
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, self.isActive else { return }
                if self.player?.isPlaying != true {
                    self.restartIfNeeded(reason: "watchdog 检测到未播放")
                }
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
