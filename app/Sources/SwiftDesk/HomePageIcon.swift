import SwiftUI

struct HomePageIcon: View {
    let page: HomePage

    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 20, y: size.height / 16)
            let path = page == .connect ? Self.laptop : Self.paperPlane
            context.stroke(path, with: .foreground, style: StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round))
        }
        .aspectRatio(20.0 / 16.0, contentMode: .fit)
        .accessibilityHidden(true)
    }

    // Redraw each WorkspaceSketch as one stroke, keeping the loop open at sidebar size.
    private static let laptop = Path { path in
        path.move(to: CGPoint(x: 0.8, y: 13.2))
        path.addCurve(to: CGPoint(x: 2.8, y: 7.95),
                      control1: CGPoint(x: 4.8, y: 13.2), control2: CGPoint(x: 6.05, y: 7.35))
        path.addCurve(to: CGPoint(x: 7.45, y: 11.7),
                      control1: CGPoint(x: -0.2, y: 8.65), control2: CGPoint(x: 2.15, y: 13.55))

        path.addLine(to: CGPoint(x: 6.45, y: 4.8))
        path.addQuadCurve(to: CGPoint(x: 7.85, y: 2.95), control: CGPoint(x: 6.2, y: 3.15))
        path.addLine(to: CGPoint(x: 15.55, y: 1.85))
        path.addQuadCurve(to: CGPoint(x: 17.25, y: 3.25), control: CGPoint(x: 17.1, y: 1.55))
        path.addLine(to: CGPoint(x: 18.05, y: 10.3))
        path.addLine(to: CGPoint(x: 5.65, y: 12))
        path.addQuadCurve(to: CGPoint(x: 8.55, y: 14.2), control: CGPoint(x: 6.1, y: 14.6))
        path.addLine(to: CGPoint(x: 16.7, y: 13.15))
        path.addQuadCurve(to: CGPoint(x: 19.2, y: 10.15), control: CGPoint(x: 19.15, y: 12.75))
        path.addLine(to: CGPoint(x: 18.05, y: 10.3))
    }

    private static let paperPlane = Path { path in
        path.move(to: CGPoint(x: 0.75, y: 13.25))
        path.addCurve(to: CGPoint(x: 3.45, y: 8.65),
                      control1: CGPoint(x: 5.55, y: 15.4), control2: CGPoint(x: 7.1, y: 8.05))
        path.addCurve(to: CGPoint(x: 10.8, y: 9.95),
                      control1: CGPoint(x: -0.1, y: 9.4), control2: CGPoint(x: 4.6, y: 18.85))

        path.addLine(to: CGPoint(x: 5.75, y: 6.85))
        path.addQuadCurve(to: CGPoint(x: 18.95, y: 1.65), control: CGPoint(x: 13, y: 3.7))
        path.addQuadCurve(to: CGPoint(x: 15.25, y: 14.45), control: CGPoint(x: 17.55, y: 8.8))
        path.addLine(to: CGPoint(x: 10.8, y: 9.95))
        path.addLine(to: CGPoint(x: 18.95, y: 1.65))
    }
}
