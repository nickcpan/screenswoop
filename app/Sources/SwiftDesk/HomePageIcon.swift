import SwiftUI

struct HomePageIcon: View {
    let page: HomePage

    var body: some View {
        Canvas { context, size in
            // Keep the screen and its action on the same 18 × 16 grid at both sizes.
            context.scaleBy(x: size.width / 18, y: size.height / 16)
            let stroke = StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
            let top: CGFloat = page == .connect ? 2.25 : 5.75
            let bottom: CGFloat = page == .connect ? 13.25 : 14.75
            let topLeft = CGPoint(x: 1.25, y: top)
            let topRight = CGPoint(x: 16.75, y: top)
            let bottomLeft = CGPoint(x: 1.25, y: bottom)
            let bottomRight = CGPoint(x: 16.75, y: bottom)

            var screen = Path()
            switch page {
            case .connect:
                screen.move(to: CGPoint(x: topRight.x, y: 6.25))
                screen.addArc(tangent1End: topRight, tangent2End: topLeft, radius: 2)
                screen.addArc(tangent1End: topLeft, tangent2End: bottomLeft, radius: 2)
                screen.addArc(tangent1End: bottomLeft, tangent2End: bottomRight, radius: 2)
                screen.addLine(to: CGPoint(x: 9, y: bottom))

                var cursor = Path()
                cursor.addLines([
                    CGPoint(x: 9.5, y: 6.75), CGPoint(x: 12, y: 14.5),
                    CGPoint(x: 13.5, y: 12.25), CGPoint(x: 16, y: 14.75),
                    CGPoint(x: 17.25, y: 13.5), CGPoint(x: 14.75, y: 11),
                    CGPoint(x: 17, y: 9.5)
                ])
                cursor.closeSubpath()
                let edge = cursor.strokedPath(StrokeStyle(lineWidth: 0.5, lineJoin: .round))
                context.fill(cursor.union(edge), with: .foreground)
            case .host:
                screen.move(to: CGPoint(x: 6, y: top))
                screen.addArc(tangent1End: topLeft, tangent2End: bottomLeft, radius: 2)
                screen.addArc(tangent1End: bottomLeft, tangent2End: bottomRight, radius: 2)
                screen.addArc(tangent1End: bottomRight, tangent2End: topRight, radius: 2)
                screen.addArc(tangent1End: topRight, tangent2End: topLeft, radius: 2)
                screen.addLine(to: CGPoint(x: 12, y: top))

                screen.move(to: CGPoint(x: 6.5, y: 3.5))
                screen.addLine(to: CGPoint(x: 9, y: 1))
                screen.addLine(to: CGPoint(x: 11.5, y: 3.5))
                screen.move(to: CGPoint(x: 9, y: 1.5))
                screen.addLine(to: CGPoint(x: 9, y: 10.5))
            }
            context.stroke(screen, with: .foreground, style: stroke)
        }
        .aspectRatio(18.0 / 16.0, contentMode: .fit)
        .accessibilityHidden(true)
    }
}
