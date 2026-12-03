//
//  Common.swift
//  AnimationText2
//
//  Created by nick on 2026/12/3.
//

import UIKit

public struct Font {
    public static let animationFont: UIFont = UIFont.pfMedium(size: 20)
    
    /// 带单位 pill 的大号数值字体(如 "5.2 km" 里的 "5.2")。
    static var highlightValueFont: UIFont { .pfSemibold(size: 26) }
    
    /// 行内高亮 / 无单位 pill 的文字:与正文同字号,550 加粗,让高亮内容更突出。
    static var highlightFont: UIFont { .pfSemibold(size: animationFont.pointSize) }
    
    /// 带单位 pill 的单位后缀字体(如 "km")。
    static var highlightUnitFont: UIFont { .pfSemibold(size: 10) }
}
