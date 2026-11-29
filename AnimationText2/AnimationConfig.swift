import UIKit

/// 每个 MetalAnimationView 独立使用的排版与动画配置；未指定的参数沿用默认值。
public struct AnimationConfig {
    /// 文本颜色。
    public var textColor: UIColor
    /// 文本字体。
    public var font: UIFont
    /// 普通文本行的固定行高（pt）；nil 表示使用当前 font.lineHeight 向上取整的值。
    public var lineHeight: CGFloat?
    /// 字符间距（pt）。
    public var letterSpacing: CGFloat
    /// 相邻文本行之间的额外间距（pt）。
    public var lineSpacing: CGFloat
    /// 是否绘制随机行背景色；颜色生成后保持不变，透明度为 0.5。
    public var showsRandomLineColors: Bool
    /// 单个动画单元的入场时长（秒）；0 跳过入场效果，负数按 0 处理，非有限值使用默认值。
    public var duration: Float
    /// 相邻动画单元开始动画的时间间隔（秒）。
    public var stagger: Float
    /// 动画开始前的延迟时间（秒）。
    public var startDelay: TimeInterval
    /// 动画单元在开始时的垂直偏移距离（pt）。
    public var travelDistance: Float
    /// 最大模糊半径（pt）；0 表示无模糊。
    public var maxBlur: Float

    public init(
        textColor: UIColor = UIColor(red: 0.09, green: 0.10, blue: 0.11, alpha: 1),
        font: UIFont = .systemFont(ofSize: 17, weight: .regular),
        lineHeight: CGFloat? = nil,
        letterSpacing: CGFloat = 0,
        lineSpacing: CGFloat = 0,
        showsRandomLineColors: Bool = false,
        duration: Float = 0.5,
        stagger: Float = 0.2,
        startDelay: TimeInterval = 0,
        travelDistance: Float = 10,
        maxBlur: Float = 8
    ) {
        self.textColor = textColor
        self.font = font
        self.lineHeight = lineHeight
        self.letterSpacing = letterSpacing
        self.lineSpacing = lineSpacing
        self.showsRandomLineColors = showsRandomLineColors
        self.duration = duration
        self.stagger = stagger
        self.startDelay = startDelay
        self.travelDistance = travelDistance
        self.maxBlur = maxBlur
    }

    /// 排版实际使用的行高（pt）：优先使用指定的 lineHeight；为 nil 时取当前字体行高向上取整。
    /// 每次读取时计算，因此未指定固定行高时会随 font 变化，不修改原始配置。
    var resolvedLineHeight: CGFloat { lineHeight ?? ceil(font.lineHeight) }

    /// 动画实际使用的时长（秒）：正常值直接使用，负数按 0 处理，NaN 或无穷大回退到默认时长。
    /// 每次读取时计算，仅提供处理后的值，不修改原始 duration。
    var resolvedDuration: Float {
        duration.isFinite ? max(0, duration) : AnimationConfig().duration
    }
}
