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

    // 每款固定日月中心和飞鸟起点，只随机选择点缀组合，避免与底景和首字相交。
    static let scenes: [Scene] = [
        Scene(ripples, 79, 25, 24, 19),      // 平波
        Scene(folds, 32, 22, 76, 19),        // 山折
        Scene(eaves, 85, 22, 26, 19),        // 屋檐
        Scene(sail, 84, 24, 47, 19),         // 孤帆
        Scene(clouds, 28, 22, 75, 19),       // 云头
        Scene(stream, 31, 22, 55, 19),       // 曲水
        Scene(snow, 81, 22, 14, 19),         // 雪岭
        Scene(lotus, 85, 22, 20, 20),        // 莲瓣
        Scene(bridge, 25, 22, 72, 19),       // 月桥
        Scene(pines, 83, 22, 15, 19),        // 松冈
        Scene(dunes, 81, 22, 16, 19),        // 沙丘
        Scene(pagoda, 24, 22, 38, 19),       // 远塔
        Scene(bamboo, 83, 22, 24, 19),       // 竹叶
        Scene(waves, 76, 22, 24, 19),        // 叠浪
        Scene(boat, 80, 24, 18, 19),         // 篷舟
        Scene(kite, 23, 23, 39, 19),         // 纸鸢
        Scene(lighthouse, 24, 23, 39, 19),   // 灯塔
        Scene(windmill, 91.5, 25, 55.5, 20), // 风车
    ]

    private static let ripples = [CGFloat(39), 57].map { y in
        Ink(y == 39 ? 0.12 : 0.24) { path in
            path.start(0, y)
            path.cubic(36, y - 17, 61, y + 22, 108, y - 7)
            path.closeToBase()
        }
    }
    private static let folds = [
        Ink(0.12) {
            $0.points((0, 49), (23, 34), (40, 44), (64, 23), (108, 46))
            $0.closeToBase()
        },
        Ink(0.24) {
            $0.points((0, 57), (35, 41), (66, 58), (91, 46), (108, 55))
            $0.closeToBase()
        },
    ]
    private static let eaves = [
        Ink(0.12) {
            $0.points((0, 44), (15, 33), (30, 44), (30, 53), (49, 53), (49, 40),
                      (61, 30), (73, 40), (73, 53), (108, 53))
            $0.closeToBase()
        },
        Ink(0.24) {
            $0.points((0, 58), (22, 58), (22, 50), (41, 40), (60, 50), (60, 58),
                      (79, 58), (79, 46), (92, 36), (108, 46))
            $0.closeToBase()
        },
    ]
    private static let sail = [
        Ink(0.12) {
            $0.start(0, 52)
            $0.quad(13, 50, 27, 52)
            $0.to(50, 52)
            $0.cubic(69, 52, 90, 44, 108, 46)
            $0.closeToBase()
        },
        Ink(0.24) {
            $0.start(0, 61)
            $0.quad(25, 56, 57, 60)
            $0.quad(89, 64, 108, 57)
            $0.closeToBase()
            $0.start(20, 46)
            $0.quad(29, 48, 37, 48)
            $0.to(37, 44)
            $0.to(25, 44)
            $0.quad(34, 34, 37, 25)
            $0.to(40, 23)
            $0.to(40, 48)
            $0.quad(48, 48, 57, 45)
            $0.to(50, 52)
            $0.to(27, 52)
            $0.points((44, 29), (54, 43), (44, 43))
        },
    ]
    private static let clouds = [
        Ink(0.12) {
            $0.points((0, 49), (30, 49))
            $0.quad(29, 36, 42, 37)
            $0.cubic(49, 21, 70, 22, 75, 40)
            $0.quad(95, 34, 108, 51)
            $0.closeToBase()
        },
        Ink(0.24) {
            $0.start(0, 51)
            $0.quad(5, 44, 15, 46)
            $0.cubic(21, 31, 43, 33, 46, 49)
            $0.quad(58, 44, 63, 56)
            $0.to(93, 56)
            $0.quad(101, 56, 108, 50)
            $0.closeToBase()
        },
    ]
    private static let stream = [
        Ink(0.12) {
            $0.start(0, 44)
            $0.cubic(22, 44, 38, 29, 55, 36)
            $0.cubic(72, 43, 81, 34, 108, 31)
            $0.closeToBase()
        },
        Ink(0.24) {
            $0.points((0, 47), (52, 47))
            $0.cubic(14, 57, 87, 52, 40, 72)
            $0.to(0, 72)
            $0.points((60, 47), (108, 47), (108, 72), (68, 72))
            $0.cubic(99, 54, 29, 56, 60, 47)
        },
    ]
    private static let snow = [
        Ink(0.12) {
            $0.points((0, 52), (16, 38), (34, 52), (47, 45), (62, 53), (86, 36), (108, 53))
            $0.closeToBase()
        },
        Ink(0.24) {
            $0.points((0, 61), (20, 48), (45, 22), (73, 54), (80, 49), (108, 63))
            $0.closeToBase()
            $0.points((31, 43), (45, 28), (58, 43), (49, 39), (44, 44), (40, 39))
        },
    ]
    private static let lotus = [
        Ink(0.12) {
            $0.start(54, 72)
            $0.cubic(39, 56, 41, 40, 54, 26)
            $0.cubic(67, 40, 69, 56, 54, 72)
            $0.start(54, 72)
            $0.quad(22, 69, 16, 41)
            $0.quad(42, 43, 54, 72)
            $0.start(54, 72)
            $0.quad(86, 69, 92, 41)
            $0.quad(66, 43, 54, 72)
        },
        Ink(0.24) {
            $0.start(54, 72)
            $0.quad(32, 62, 30, 34)
            $0.quad(54, 43, 54, 72)
            $0.start(54, 72)
            $0.quad(76, 62, 78, 34)
            $0.quad(54, 43, 54, 72)
            $0.start(0, 52)
            $0.quad(31, 50, 54, 72)
            $0.to(0, 72)
            $0.start(108, 52)
            $0.quad(77, 50, 54, 72)
            $0.to(108, 72)
        },
    ]
    private static let bridge = [
        Ink(0.12) {
            $0.start(0, 36)
            $0.quad(15, 34, 35, 42)
            $0.quad(49, 47, 66, 47)
            $0.to(108, 47)
            $0.closeToBase()
        },
        Ink(0.24) {
            $0.start(0, 55)
            $0.cubic(24, 54, 38, 31, 64, 31)
            $0.cubic(85, 31, 97, 42, 108, 47)
            $0.closeToBase()
            $0.start(41, 60)
            $0.arch(64, 60, 23, 20)
        },
    ]
    private static let pines = [
        Ink(0.12) {
            $0.start(0, 55)
            $0.quad(22, 47, 45, 50)
            $0.quad(62, 50, 79, 41)
            $0.quad(96, 34, 108, 36)
            $0.closeToBase()
        },
        Ink(0.24) {
            $0.start(0, 47)
            $0.quad(10, 45, 15, 46)
            $0.lines((23, 33), (31, 48), (35, 49), (42, 36), (38, 36), (47, 21),
                     (56, 36), (52, 36), (60, 52), (63, 52), (71, 38), (79, 55))
            $0.quad(93, 59, 108, 54)
            $0.closeToBase()
        },
    ]
    private static let dunes = [
        Ink(0.12) {
            $0.start(0, 52)
            $0.cubic(22, 51, 28, 30, 56, 28)
            $0.cubic(70, 28, 86, 47, 108, 47)
            $0.closeToBase()
        },
        Ink(0.24) {
            $0.start(0, 52)
            $0.cubic(22, 51, 28, 30, 56, 28)
            $0.cubic(44, 34, 43, 49, 25, 56)
            $0.cubic(61, 60, 83, 38, 108, 38)
            $0.closeToBase()
        },
    ]
    private static let pagoda = [
        Ink(0.12) {
            $0.start(0, 36)
            $0.quad(21, 42, 37, 41)
            $0.cubic(55, 39, 61, 52, 79, 50)
            $0.to(108, 50)
            $0.closeToBase()
        },
        Ink(0.24) {
            $0.start(0, 62)
            $0.quad(19, 62, 41, 54)
            $0.to(65, 49)
            $0.to(65, 43)
            $0.to(57, 41)
            $0.quad(67, 40, 72, 35)
            $0.to(72, 33)
            $0.to(63, 31)
            $0.quad(72, 30, 77, 22)
            $0.quad(82, 30, 91, 31)
            $0.to(82, 33)
            $0.to(82, 35)
            $0.quad(87, 40, 97, 41)
            $0.to(89, 43)
            $0.to(89, 46)
            $0.quad(98, 43, 108, 45)
            $0.closeToBase()
        },
    ]
    private static let bamboo = [
        Ink(0.12) {
            $0.start(0, 62)
            $0.quad(28, 66, 58, 58)
            $0.quad(88, 50, 108, 50)
            $0.closeToBase()
        },
        Ink(0.24) {
            $0.start(0, 63)
            $0.quad(9, 60, 17, 55)
            $0.quad(12, 41, 24, 33)
            $0.quad(28, 43, 20, 53)
            $0.to(39, 39)
            $0.quad(45, 27, 65, 27)
            $0.quad(57, 37, 41, 42)
            $0.to(37, 46)
            $0.quad(53, 40, 70, 47)
            $0.quad(52, 55, 34, 49)
            $0.to(27, 54)
            $0.quad(41, 51, 54, 61)
            $0.quad(38, 62, 24, 57)
            $0.to(9, 67)
            $0.quad(63, 66, 108, 59)
            $0.closeToBase()
        },
    ]
    private static let waves = [
        Ink(0.12) { path in
            path.start(-18, 53)
            for x in [CGFloat(0), 36, 72, 108] { path.arch(x, 53, 18, 18) }
            path.to(126, 72)
            path.to(-18, 72)
        },
        Ink(0.24) { path in
            let centers: [CGFloat] = [18, 54, 90]
            path.start(0, 65)
            for x in centers { path.arch(x, 65, 18, 18) }
            path.closeToBase()
            for x in centers {
                path.start(x - 12, 65)
                path.arch(x, 65, 12, 12)
                path.to(x + 7, 65)
                path.arch(x, 65, 7, 7, reversed: true)
            }
        },
    ]
    private static let boat = [
        Ink(0.12) {
            $0.start(0, 43)
            $0.quad(17, 45, 30, 52)
            $0.to(55, 52)
            $0.quad(86, 41, 108, 41)
            $0.closeToBase()
        },
        Ink(0.24) {
            $0.start(0, 61)
            $0.quad(18, 58, 50, 61)
            $0.quad(82, 64, 108, 57)
            $0.closeToBase()
            $0.start(17, 43)
            $0.quad(23, 45, 29, 45)
            $0.cubic(30, 28, 53, 28, 54, 45)
            $0.quad(62, 45, 69, 42)
            $0.quad(64, 51, 55, 52)
            $0.to(30, 52)
            $0.quad(22, 51, 17, 43)
        },
    ]
    private static let kite = [
        Ink(0.12) {
            $0.start(0, 37)
            $0.cubic(37, 40, 42, 60, 108, 46)
            $0.closeToBase()
        },
        Ink(0.24) {
            $0.start(0, 60)
            $0.quad(27, 62, 52, 55)
            $0.cubic(66, 51, 71, 46, 74, 39)
            $0.lines((65, 26), (81, 19), (90, 32), (77, 39))
            $0.quad(76, 46, 68, 52)
            $0.quad(91, 43, 108, 41)
            $0.closeToBase()
            $0.points((70, 27), (80, 22), (75, 35))
        },
    ]
    private static let lighthouse = [
        Ink(0.12) {
            $0.start(0, 46)
            $0.quad(20, 43, 57, 47)
            $0.quad(82, 50, 108, 47)
            $0.closeToBase()
        },
        Ink(0.24) {
            $0.start(0, 67)
            $0.quad(24, 67, 46, 58)
            $0.lines((65, 51), (69, 33), (66, 33), (66, 29), (69, 29), (69, 23),
                     (76, 18), (83, 23), (83, 29), (86, 29), (86, 33), (83, 33),
                     (87, 47), (98, 43), (108, 45))
            $0.closeToBase()
            $0.rect(73, 24, 6, 5)
        },
    ]
    private static let windmill = [
        Ink(0.12) {
            $0.start(0, 65)
            $0.cubic(54, 65, 73, 35, 108, 41)
            $0.closeToBase()
        },
        Ink(0.24) {
            // 轮轴 (31, 33)、塔身和拱门共用中轴，四片叶尖关于轮轴对称。
            $0.start(0, 60)
            $0.quad(11, 56, 22.5, 56)
            $0.lines((27.8, 39.5), (21, 48), (16, 43), (28.5, 33), (16, 23), (21, 18),
                     (31, 30.5), (41, 18), (46, 23), (33.5, 33), (46, 43), (41, 48),
                     (34.2, 39.5), (39.5, 56))
            $0.quad(54, 56, 73, 62)
            $0.quad(94, 67, 108, 62)
            $0.closeToBase()
            $0.points((28.5, 56), (28.5, 51))
            $0.arch(31, 51, 2.5, 2.5)
            $0.to(33.5, 56)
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
    func arch(_ x: CGFloat, _ y: CGFloat, _ rx: CGFloat, _ ry: CGFloat, reversed: Bool = false) {
        let transform = CGAffineTransform(translationX: x, y: y).scaledBy(x: rx, y: ry)
        addArc(center: .zero, radius: 1, startAngle: reversed ? 0 : .pi,
               endAngle: reversed ? -.pi : 2 * .pi, clockwise: reversed, transform: transform)
    }
    func closeToBase() {
        to(108, 72)
        to(0, 72)
        closeSubpath()
    }
    func points(_ first: (CGFloat, CGFloat), _ rest: (CGFloat, CGFloat)...) {
        start(first.0, first.1)
        for (x, y) in rest { to(x, y) }
    }
    func lines(_ points: (CGFloat, CGFloat)...) {
        for (x, y) in points { to(x, y) }
    }
}
