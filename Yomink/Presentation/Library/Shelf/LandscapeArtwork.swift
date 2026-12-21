import CoreGraphics
import Foundation

/// 配色、场景与天景使用书籍标识中不同的字节，日月不会同框。
struct LandscapeArtwork: Equatable {
    enum Sky: Int, CaseIterable {
        case sun, moon, birds, sunAndBirds, moonAndBirds
    }

    let sceneIndex: Int
    let sky: Sky

    init(bookID: UUID) {
        let bytes = bookID.uuid
        sceneIndex = Int(bytes.1) % Self.scenes.count
        sky = Sky.allCases[Int(bytes.2) % Sky.allCases.count]
    }

    /// 一组同色笔画共用一条路径。坐标以 108 × 144 封面下半部的左上角为原点。
    struct Ink {
        let path: CGPath
        let bounds: CGRect
        let opacity: Float

        init(_ opacity: Float, _ draw: (CGMutablePath) -> Void) {
            let path = CGMutablePath()
            draw(path)
            // 图层会复制可变路径，在定义图案时就冻结为共享的不可变路径。
            guard let immutable = path.copy() else { preconditionFailure("无法生成封面路径") }
            self.path = immutable
            bounds = path.boundingBoxOfPath
            self.opacity = opacity
        }
    }

    struct Scene {
        let layers: [Ink]
        let light: CGPoint
        let flock: CGPoint

        init(_ layers: [Ink], _ x: CGFloat, _ y: CGFloat, _ bx: CGFloat, _ by: CGFloat) {
            self.layers = layers
            light = CGPoint(x: x, y: y)
            flock = CGPoint(x: bx, y: by)
        }
    }

    var scene: Scene { Self.scenes[sceneIndex] }

    var light: Ink? {
        switch sky {
        case .sun, .sunAndBirds: return Self.sun
        case .moon, .moonAndBirds: return Self.moon
        case .birds: return nil
        }
    }

    var hasBirds: Bool { sky == .birds || sky == .sunAndBirds || sky == .moonAndBirds }

    static let seam = Ink(0.07) { $0.rect(5, -72, 1, 144) }
    static let spine = Ink(0.07) { $0.rect(0, -72, 6, 144) }
    static let sun = Ink(0.33) { $0.circle(0, 0, 6.5) }
    static let moon = Ink(0.43) { path in
        path.start(2, -7)
        path.cubic(-10, -7, -9, 10, 3.5, 6)
        path.quad(6, 5, 7, 2)
        path.cubic(-1, 6, -5, -3, 2, -7)
    }
    static let birds = Ink(0.46) { path in
        path.start(0, 1)
        path.quad(4, -1, 7, 1)
        path.quad(9, -2, 13, -3)
        path.quad(9, -1, 7, 3)
        path.quad(4, 1, 0, 1)
        path.start(11, 6)
        path.quad(14, 4, 17, 5)
        path.quad(18, 2, 22, 2)
        path.quad(19, 3, 17, 7)
        path.quad(14, 5, 11, 6)
    }

    // 沿用首版构图，山折的日月放在左侧，避开右侧的山峰。
    static let scenes: [Scene] = [
        Scene(ripples, 78.5, 25.5, 29, 16),  // 平波
        Scene(folds, 29.5, 25.5, 52, 11),    // 山折
        Scene(eaves, 78.5, 25.5, 33, 11),    // 屋檐
    ]

    private static let ripples = [CGFloat(39), 57].map { y in
        Ink(y == 39 ? 0.12 : 0.24) { path in
            path.start(0, y)
            path.cubic(36, y - 17, 61, y + 22, 108, y - 7)
            path.to(108, 72)
            path.to(0, 72)
        }
    }
    private static let folds = [
        Ink(0.12) {
            $0.points((0, 48), (24, 30), (41, 42), (72, 20), (108, 42), (108, 72), (0, 72))
        },
        Ink(0.24) {
            $0.points((0, 54), (35, 35), (67, 54), (91, 42), (108, 52), (108, 72), (0, 72))
        },
    ]
    private static let eaves = [
        Ink(0.12) {
            $0.points(
                (0, 42), (16, 32), (33, 42), (33, 49), (45, 49), (45, 38), (61, 27), (78, 38), (78, 49), (108, 49),
                (108, 72), (0, 72))
        },
        Ink(0.24) {
            $0.points(
                (0, 55), (27, 55), (27, 50), (48, 39), (68, 50), (68, 55), (76, 55), (76, 44), (91, 34), (108, 44),
                (108, 72), (0, 72))
        },
    ]
}

private extension CGMutablePath {
    func start(_ x: CGFloat, _ y: CGFloat) { move(to: CGPoint(x: x, y: y)) }
    func to(_ x: CGFloat, _ y: CGFloat) { addLine(to: CGPoint(x: x, y: y)) }
    func quad(_ a: CGFloat, _ b: CGFloat, _ x: CGFloat, _ y: CGFloat) {
        addQuadCurve(to: CGPoint(x: x, y: y), control: CGPoint(x: a, y: b))
    }
    func cubic(_ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat, _ x: CGFloat, _ y: CGFloat) {
        addCurve(to: CGPoint(x: x, y: y), control1: CGPoint(x: a, y: b), control2: CGPoint(x: c, y: d))
    }
    func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
        addRect(CGRect(x: x, y: y, width: width, height: height))
    }
    func circle(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat) {
        addEllipse(in: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius))
    }
    func points(_ first: (CGFloat, CGFloat), _ rest: (CGFloat, CGFloat)...) {
        start(first.0, first.1)
        for (x, y) in rest { to(x, y) }
    }
}
