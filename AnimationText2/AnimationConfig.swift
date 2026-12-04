import UIKit

/// 每个 MetalAnimationView 独立使用的排版与动画配置；未指定的参数沿用默认值。
struct AnimationConfig {
    /// 文本颜色。
    var textColor: UIColor
    /// 文本字体。
    var font: UIFont
    /// 文本段落对齐方式；默认左对齐。
    var textAlignment: NSTextAlignment
    /// 普通文本行的固定行高覆盖（pt）；nil 表示按当前语言和 font 计算行高。外部请读取 resolvedLineHeight。
    private var lineHeight: CGFloat?
    /// 字符间距（pt）。
    var letterSpacing: CGFloat
    /// 相邻文本行之间的额外间距覆盖（pt）；nil 表示按当前语言和 font 计算。外部请读取 resolvedLineSpacing。
    private var lineSpacing: CGFloat?
    /// 是否绘制随机行背景色；颜色生成后保持不变，透明度为 0.5。
    var showsRandomLineColors: Bool
    /// 单个动画单元的入场时长（秒）；0 跳过入场效果，负数按 0 处理，非有限值使用默认值。
    var duration: Float
    /// 相邻动画单元开始动画的时间间隔（秒）。
    var stagger: Float
    /// 动画开始前的延迟时间（秒）。
    var startDelay: TimeInterval
    /// 动画单元在开始时的垂直偏移距离（pt）。
    var travelDistance: Float
    /// 最大模糊半径（pt）；0 表示无模糊。
    var maxBlur: Float
    /// 是否通过快照播放自定义 view 的模糊入场，再切换为原始 view；关闭时直接移动原始 view。
    var blursCustomViews: Bool

    init(
        textColor: UIColor = UIColor.black.alpha(0.6),
        font: UIFont = Font.animationFont,
        textAlignment: NSTextAlignment = .left,
        lineHeight: CGFloat? = nil,
        letterSpacing: CGFloat = 0,
        lineSpacing: CGFloat? = 0,
        showsRandomLineColors: Bool = false,
        duration: Float = 2,
        stagger: Float = 0.5,
        startDelay: TimeInterval = 0,
        travelDistance: Float = 10,
        maxBlur: Float = 8,
        blursCustomViews: Bool = true
    ) {
        self.textColor = textColor
        self.font = font
        self.textAlignment = textAlignment
        self.lineHeight = lineHeight
        self.letterSpacing = letterSpacing
        self.lineSpacing = lineSpacing
        self.showsRandomLineColors = showsRandomLineColors
        self.duration = duration
        self.stagger = stagger
        self.startDelay = startDelay
        self.travelDistance = travelDistance
        self.maxBlur = maxBlur
        self.blursCustomViews = blursCustomViews
    }

    /// 运行时语言：优先使用 App 内选定语言，未设置时回退到系统首选语言。
    static var isEnglish: Bool {
        let langCode = UserDefaults.standard.string(forKey: "app_language")
            ?? Bundle.main.preferredLocalizations.first ?? ""
        return langCode.lowercased().hasPrefix("en")
    }

    /// 根据字体计算默认行高（pt）：英文为字号的 1.55 倍向上取整，其他语言使用字体行高。
    /// 每次调用时计算，以跟随运行时语言变化。
    static func lineHeight(for font: UIFont) -> CGFloat {
        isEnglish ? ceil(font.pointSize * 1.55) : font.lineHeight
    }

    /// 排版实际使用的行高（pt）：英文为字号的 1.55 倍向上取整，其他语言使用字体行高。
    /// 显式指定的 lineHeight 优先；每次读取时计算，以跟随运行时语言变化。
    var resolvedLineHeight: CGFloat {
        lineHeight ?? Self.lineHeight(for: font)
    }

    /// 英文行距固定为 5pt；其他语言按字体行高的 0.45 倍取整。
    /// 显式指定的 lineSpacing 优先；每次读取时计算，以跟随运行时语言变化。
    var resolvedLineSpacing: CGFloat {
        lineSpacing ?? (Self.isEnglish ? 5 : (font.lineHeight * 0.45).rounded())
    }

    /// 动画实际使用的时长（秒）：正常值直接使用，负数按 0 处理，NaN 或无穷大回退到默认时长。
    /// 每次读取时计算，仅提供处理后的值，不修改原始 duration。
    var resolvedDuration: Float {
        duration.isFinite ? max(0, duration) : AnimationConfig().duration
    }
}
