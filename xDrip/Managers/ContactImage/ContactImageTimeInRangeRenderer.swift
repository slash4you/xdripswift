//
//  ContactImageTimeInRangeRenderer.swift
//  xdrip
//
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import Foundation
import SwiftUI

/// renders the contact image showing the time in range of the last 24 hours
struct ContactImageTimeInRangeRenderer: View {

    // public vars that need to be initialized when creating an instance of the view

    /// percentage of readings in range over the last 24 hours, nil if there is no data
    var timeInRangePercentage: Double?
    var useHighContrastContactImage: Bool
    var disableContactImage: Bool

    private var valueColor: Color {
        if disableContactImage {
            return useHighContrastContactImage ? .white : .cyan
        }

        guard let timeInRangePercentage else { return ConstantsContactImage.unknownColor }

        // return white as this will render nicely on watchfaces with a color tint applied
        if useHighContrastContactImage { return .white }

        switch timeInRangePercentage {
        case ConstantsContactImage.timeInRangeGoodThreshold...:
            return ConstantsContactImage.inRangeColor
        case ConstantsContactImage.timeInRangeWarningThreshold...:
            return ConstantsContactImage.notUrgentColor
        default:
            return ConstantsContactImage.urgentColor
        }
    }

    private var valueString: String {
        if disableContactImage { return "OFF" }
        guard let timeInRangePercentage else { return "--%" }
        return "\(Int(timeInRangePercentage.rounded()))%"
    }

    var body: some View {
        let valueString = valueString
        let valueColor = valueColor

        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black))

            let value = context.resolve(
                Text(valueString)
                    .font(.system(size: 95, weight: .bold))
                    .foregroundColor(valueColor)
                    .tracking(-0.025)
            )
            context.draw(value, at: CGPoint(x: size.width / 2, y: size.height * 0.42), anchor: .center)

            let label = context.resolve(
                Text("TIR 24h")
                    .font(.system(size: 40, weight: .semibold))
                    .foregroundColor(valueColor)
            )
            context.draw(label, at: CGPoint(x: size.width / 2, y: size.height * 0.74), anchor: .center)
        }
        .frame(width: 256, height: 256)
    }
}
