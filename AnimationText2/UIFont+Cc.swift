//
//  UIFont+Ex.swift
//  AtomicOS
//
//  Created by niko on 2025/2/26.
//

import UIKit

public extension UIFont {
    /// 创建苹方字体(英文 locale 自动切到 Aspekta)。
    /// Aspekta 字重映射:
    ///   - regular / medium → Aspekta-450(正文)
    ///   - semibold         → Aspekta-550(加粗 / 标题)
    /// 后续要再拉开层次,补更多 Aspekta-xxx.otf 进项目并在 `aspektaFontName` 里加分支即可。
    /// - Parameters:
    ///   - weight: 字体粗细(默认 regular)
    ///   - size: 字体大小
    /// - Returns: UIFont 实例
    private static func pingFang(weight: PingFangWeight = .regular, size: CGFloat) -> UIFont {
        // 运行时语言:优先读 App 选定的语言(UserDefaults "app_language",= AtoManager 写入的 AppLanguage rawValue),
        // 未设置时回退到系统首选语言。这样运行时切语言、各页面重建后字体能跟着切。
        let langCode = (UserDefaults.standard.string(forKey: "app_language")
                        ?? Bundle.main.preferredLocalizations.first ?? "").lowercased()
        if langCode.hasPrefix("en") {
            // 英文 → Aspekta
            if let aspekta = UIFont(name: aspektaFontName(for: weight), size: size) {
                return aspekta
            }
        } else if langCode.hasPrefix("zh-hant") || langCode.hasPrefix("ja") || langCode.hasPrefix("ko") {
            // 繁体中文 / 日语 / 韩语 → 苹果系统字体(系统自动选 PingFang TC / Hiragino Sans / Apple SD Gothic,
            // 字形最正确;PingFang SC 渲染日韩/繁体会走 fallback 不理想)
            return UIFont.systemFont(ofSize: size, weight: weight.uiFontWeight)
        }
        // 简体中文(及兜底)→ PingFang SC
        return UIFont(name: weight.rawValue, size: size) ?? UIFont.systemFont(ofSize: size, weight: weight.uiFontWeight)
    }

    /// PingFang weight → Aspekta PostScript name
    private static func aspektaFontName(for weight: PingFangWeight) -> String {
        switch weight {
        case .semibold:
            return "Aspekta-550"          // 加粗 / 标题
        case .ultralight, .thin, .light, .regular, .medium:
            return "Aspekta-450"          // 正文
        }
    }

    static func pfSemibold(size: CGFloat) -> UIFont {
        return .pingFang(weight: .semibold, size: size)
    }

    static func pfMedium(size: CGFloat) -> UIFont {
        return .pingFang(weight: .medium, size: size)
    }

    static func pfRegular(size: CGFloat) -> UIFont {
        return .pingFang(weight: .regular, size: size)
    }

    /// 在 AppDelegate.didFinishLaunchingWithOptions 末尾调一次,
    /// debug 模式下会把 Aspekta 是否成功注册 print 出来。
    /// 字体厂的 PostScript name 经常跟文件名不一致,装错名字 UIFont(name:) 会静默返回 nil。
    static func cc_logCustomFontStatus() {
        #if DEBUG
        let langCode = Bundle.main.preferredLocalizations.first ?? "?"
        print("=== Font registration ===")
        print("Locale: \(langCode)  isEnglish: \(langCode.lowercased().hasPrefix("en"))")
        for name in ["Aspekta-450", "Aspekta-550"] {
            print(UIFont(name: name, size: 16) != nil ? "  ✅ \(name)" : "  ❌ \(name) NOT registered")
        }
        let aspektaFamilies = UIFont.familyNames.filter { $0.lowercased().contains("aspekta") }
        if aspektaFamilies.isEmpty {
            print("  (no Aspekta family detected — check Info.plist UIAppFonts + target membership)")
        } else {
            for family in aspektaFamilies {
                print("  family: \(family)  PostScript names: \(UIFont.fontNames(forFamilyName: family))")
            }
        }
        print("=========================")
        #endif
    }
}

/// 苹方字体粗细枚举
public enum PingFangWeight: String {
    case ultralight = "PingFangSC-Ultralight"
    case thin = "PingFangSC-Thin"
    case light = "PingFangSC-Light"
    case regular = "PingFangSC-Regular"
    case medium = "PingFangSC-Medium"
    case semibold = "PingFangSC-Semibold"

    var uiFontWeight: UIFont.Weight {
        switch self {
        case .ultralight: return .ultraLight
        case .thin: return .thin
        case .light: return .light
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        }
    }
}
