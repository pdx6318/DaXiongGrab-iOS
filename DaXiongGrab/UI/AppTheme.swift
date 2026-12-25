import SwiftUI

/// 品牌色与状态色，深浅模式双套配色自动跟随系统。
enum AppTheme {
    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: Double((hex >> 16) & 0xFF) / 255.0,
                           green: Double((hex >> 8) & 0xFF) / 255.0,
                           blue: Double(hex & 0xFF) / 255.0,
                           alpha: 1)
        })
    }

    static let brand = dynamic(light: 0xFF6B2C, dark: 0xFF834D)
    static let brandDark = dynamic(light: 0xE85A1F, dark: 0xE96A32)
    static let brandSoft = dynamic(light: 0xFFF1EA, dark: 0x3A2418)
    static let bg = dynamic(light: 0xF4F5F7, dark: 0x000000)
    static let card = dynamic(light: 0xFFFFFF, dark: 0x1C1C1E)
    static let inputBG = dynamic(light: 0xFFFFFF, dark: 0x2C2C2E)
    static let inputStroke = dynamic(light: 0xE5E7EB, dark: 0x3A3A3C)
    static let secondaryButtonBG = dynamic(light: 0xF4F5F7, dark: 0x2C2C2E)
    static let logBG = dynamic(light: 0xF8F9FB, dark: 0x161618)
    static let logText = dynamic(light: 0x374151, dark: 0xD1D5DB)
    static let textPrimary = dynamic(light: 0x111827, dark: 0xF5F5F7)
    static let textSecondary = dynamic(light: 0x6B7280, dark: 0xA1A1AA)
    static let textHint = dynamic(light: 0x9CA3AF, dark: 0x71717A)
    static let bannerBG = dynamic(light: 0xFFF7E8, dark: 0x3A2B12)
    static let bannerText = dynamic(light: 0xB45309, dark: 0xFBBF24)
    static let cardShadow = dynamic(light: 0x000000, dark: 0x000000)

    static func state(_ name: String) -> Color {
        switch name {
        case "info": return dynamic(light: 0x2563EB, dark: 0x60A5FA)
        case "running": return brand
        case "success": return dynamic(light: 0x16A34A, dark: 0x4ADE80)
        case "warn": return dynamic(light: 0xD97706, dark: 0xFBBF24)
        case "error": return dynamic(light: 0xDC2626, dark: 0xF87171)
        default: return textHint
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255.0,
                  green: Double((hex >> 8) & 0xFF) / 255.0,
                  blue: Double(hex & 0xFF) / 255.0,
                  opacity: 1)
    }
}

struct CardBackground: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .padding(14)
            .background(AppTheme.card)
            .clipShape(RoundedRectangle(cornerRadius: 15))
            .shadow(color: AppTheme.cardShadow.opacity(colorScheme == .dark ? 0.28 : 0.04),
                    radius: colorScheme == .dark ? 8 : 6, y: 2)
    }
}

extension View {
    func dxCard() -> some View { modifier(CardBackground()) }

    /// 深浅模式一致的输入框样式（避免系统 roundedBorder 在深色下变纯黑底）
    func dxInput(height: CGFloat = 36, monospaced: Bool = false) -> some View {
        self
            .font(monospaced ? .subheadline.monospacedDigit() : .subheadline)
            .foregroundStyle(AppTheme.textPrimary)
            .padding(.horizontal, 10)
            .frame(height: height)
            .background(AppTheme.inputBG)
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .stroke(AppTheme.inputStroke, lineWidth: 1)
            }
    }
}

/// 商品图加载：带 Referer / Origin 绕过图床防盗链；共享内存 + 磁盘缓存，后台降采样解码
struct RemoteImageView: View {
    let url: URL?
    var referer: String = DXConfig.referer
    var origin: String = DXConfig.origin
    var userAgent: String = DXConfig.userAgent
    /// 目标解码最长边像素（按实际像素传入，行内小图 240，详情大图 720）
    var maxPixelSize: CGFloat = 240
    @State private var image: UIImage?

    init(url: URL?, referer: String = DXConfig.referer, origin: String = DXConfig.origin,
         userAgent: String = DXConfig.userAgent, maxPixelSize: CGFloat = 240) {
        self.url = url
        self.referer = referer
        self.origin = origin
        self.userAgent = userAgent
        self.maxPixelSize = maxPixelSize
        if let url = url {
            _image = State(initialValue: DXImageLoader.shared.memoryHit(url: url, maxPixelSize: maxPixelSize))
        }
    }

    var body: some View {
        Group {
            if let image = image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle()
                    .fill(AppTheme.brandSoft)
                    .overlay {
                        Image(systemName: "photo")
                            .foregroundStyle(AppTheme.brand.opacity(0.6))
                    }
            }
        }
        .task(id: url) {
            guard let url = url else { image = nil; return }
            if let hit = DXImageLoader.shared.memoryHit(url: url, maxPixelSize: maxPixelSize) {
                if image == nil { image = hit }
                return
            }
            let loaded = await DXImageLoader.shared.load(
                url: url, referer: referer, origin: origin, userAgent: userAgent, maxPixelSize: maxPixelSize
            )
            guard !Task.isCancelled else { return }
            image = loaded
        }
    }
}
