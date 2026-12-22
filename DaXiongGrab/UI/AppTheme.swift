import SwiftUI

/// 与安卓 colors.xml 完全一致的品牌色与状态色
enum AppTheme {
    static let brand = Color(hex: 0xFF6B2C)
    static let brandDark = Color(hex: 0xE85A1F)
    static let brandSoft = Color(hex: 0xFFF1EA)
    static let bg = Color(hex: 0xF4F5F7)
    static let card = Color.white
    static let logBG = Color(hex: 0xF8F9FB)
    static let logText = Color(hex: 0x374151)
    static let inputStroke = Color(hex: 0xE5E7EB)
    static let textPrimary = Color(hex: 0x111827)
    static let textSecondary = Color(hex: 0x6B7280)
    static let textHint = Color(hex: 0x9CA3AF)
    static let bannerBG = Color(hex: 0xFFF7E8)
    static let bannerText = Color(hex: 0xB45309)

    static func state(_ name: String) -> Color {
        switch name {
        case "info": return Color(hex: 0x2563EB)
        case "running": return brand
        case "success": return Color(hex: 0x16A34A)
        case "warn": return Color(hex: 0xD97706)
        case "error": return Color(hex: 0xDC2626)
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
    func body(content: Content) -> some View {
        content
            .padding(16)
            .background(AppTheme.card)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .shadow(color: Color.black.opacity(0.04), radius: 6, y: 2)
    }
}

extension View {
    func dxCard() -> some View { modifier(CardBackground()) }
}

/// 商品图加载：带 Referer / Origin 绕过图床防盗链
struct RemoteImageView: View {
    let url: URL?
    @State private var image: UIImage?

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
                            .foregroundStyle(AppTheme.brand.opacity(0.5))
                    }
            }
        }
        .task(id: url) {
            guard let url = url else { image = nil; return }
            var req = URLRequest(url: url)
            req.setValue(DXConfig.referer, forHTTPHeaderField: "Referer")
            req.setValue(DXConfig.origin, forHTTPHeaderField: "Origin")
            req.setValue(DXConfig.userAgent, forHTTPHeaderField: "User-Agent")
            do {
                let (data, _) = try await URLSession.shared.data(for: req)
                image = UIImage(data: data)
            } catch {
                image = nil
            }
        }
    }
}
