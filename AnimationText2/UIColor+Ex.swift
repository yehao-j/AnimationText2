//
//  UIColor+Ex.swift
//  AtomicOS
//
//  Created by niko on 2026/2/25.
//

import UIKit

extension UIColor {
    func alpha(_ alpha: CGFloat) -> UIColor {
        return self.withAlphaComponent(alpha)
    }
}
