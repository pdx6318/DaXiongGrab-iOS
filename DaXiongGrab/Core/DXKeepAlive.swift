import AVFoundation
import UIKit

/// 静音音频保活：声明 UIBackgroundModes=audio，循环播放一段全零 PCM 静音，
/// 让 iOS 在锁屏 / 后台时继续保持进程存活，从而由进程内单调时钟准点发起抢购。
/// 仅适用于全能签等自签名安装，不用于 App Store 上架。
@MainActor
final class DXKeepAlive {
    static let shared = DXKeepAlive()

    private var player: AVAudioPlayer?
    private var audioFile: URL?
    private var interruptionObserver: NSObjectProtocol?
    private(set) var isActive = false

    init() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            guard let self = self else { return }
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            if type == AVAudioSession.InterruptionType.ended.rawValue && self.isActive {
                Task { @MainActor in self.startInternal() }
            }
        }
    }

    func start() {
        isActive = true
        startInternal()
        UIApplication.shared.isIdleTimerDisabled = true
    }

    func stop() {
        isActive = false
        player?.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func startInternal() {
        guard isActive else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let url = try silentWAV()
            if player?.url == url, player?.isPlaying == true { return }
            let p = try AVAudioPlayer(contentsOf: url)
            p.numberOfLoops = -1
            p.volume = 1.0 // 音频样本本身全零，无声音但保持音频管线活跃
            p.prepareToPlay()
            p.play()
            player = p
        } catch {
            // 音频保活失败不影响前台抢购，仍由本地通知兜底提醒
        }
    }

    /// 生成 0.2 秒 44.1kHz 16bit 单声道全零 WAV，写入临时目录
    private func silentWAV() throws -> URL {
        if let audioFile = audioFile, FileManager.default.fileExists(atPath: audioFile.path) {
            return audioFile
        }
        let sampleRate: UInt32 = 44100
        let sampleCount: UInt32 = 8820
        let dataBytes = sampleCount * 2
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dx_silent.wav")
        var data = Data()
        data.append(contentsOf: "RIFF".utf8)
        data.append(le32(36 + dataBytes))
        data.append(contentsOf: "WAVEfmt ".utf8)
        data.append(le32(16))
        data.append(le16(1))            // PCM
        data.append(le16(1))            // mono
        data.append(le32(sampleRate))
        data.append(le32(sampleRate * 2))
        data.append(le16(2))
        data.append(le16(16))
        data.append(contentsOf: "data".utf8)
        data.append(le32(dataBytes))
        data.append(Data(count: Int(dataBytes)))
        try data.write(to: url, options: .atomic)
        audioFile = url
        return url
    }

    private func le16(_ v: UInt16) -> Data {
        Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)])
    }

    private func le32(_ v: UInt32) -> Data {
        Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)])
    }
}
