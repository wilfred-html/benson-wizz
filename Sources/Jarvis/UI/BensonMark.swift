import AppKit
import Combine
import SwiftUI

/// Benson's mark: flat rings spreading from the tip of a white pointer, cut to a circle. The same
/// drawing as the app icon.
///
/// It is made of Core Animation layers, so its movements run in the window server and cost the app
/// nothing, and a still mark costs nothing at all. Only the listening rings need the app: they read
/// the voice level (about 20 times a second) straight from `VoiceMeterState`, so no SwiftUI view is
/// redrawn for it.
struct BensonMark: NSViewRepresentable {
    enum Palette: CaseIterable {
        /// Resting, listening, thinking and working.
        case blue
        /// Waiting for the user, or paused.
        case amber
        /// An error, or a screen recording.
        case red
        /// The microphone is off.
        case gray

        /// From the outside in.
        fileprivate var colors: [UInt32] {
            switch self {
            case .blue: return [0x0552D6, 0x0F74F5, 0x3A9BFF, 0x7CC2FF]
            case .amber: return [0xD97400, 0xF58F0A, 0xFFA62B, 0xFFC05C]
            case .red: return [0x8C1710, 0xC42C20, 0xEE4D3E, 0xFF8D80]
            case .gray: return [0x34373E, 0x4B4F58, 0x6A6F7A, 0x8F949F]
            }
        }
    }

    enum Motion {
        case still
        /// The rings grow with the voice.
        case voice
        /// The rings grow and shrink slowly.
        case breathing
        /// The pointer makes a small tap.
        case tapping
        /// The rings fade in and out gently.
        case pulsing
    }

    var size: CGFloat = 30
    var palette: Palette = .blue
    var motion: Motion = .still
    var showsPointer = true
    /// Below 1 the mark fades as one picture. SwiftUI's `opacity` would fade each ring by itself, so the
    /// rings would show through the pointer.
    var strength: Float = 1

    /// What the working bar shows for each state.
    static func look(phase: JarvisPhase, isRecording: Bool, isError: Bool, isPaused: Bool) -> (palette: Palette, motion: Motion) {
        if isError { return (.red, .still) }
        if isRecording { return (.red, .breathing) }
        if isPaused { return (.amber, .still) }
        switch phase {
        case .listening: return (.blue, .voice)
        case .thinking: return (.blue, .breathing)
        case .acting: return (.blue, .tapping)
        case .confirming: return (.amber, .pulsing)
        default: return (.blue, .still)
        }
    }

    func makeNSView(context: Context) -> BensonMarkView {
        BensonMarkView(size: size, showsPointer: showsPointer)
    }

    func updateNSView(_ view: BensonMarkView, context: Context) {
        view.show(palette, motion: context.environment.accessibilityReduceMotion ? .still : motion, strength: strength)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: BensonMarkView, context: Context) -> CGSize? {
        CGSize(width: size, height: size)
    }
}

final class BensonMarkView: NSView {
    /// The drawing is laid out on a 26-point square, with the pointer's tip here.
    private static let side: CGFloat = 26
    private static let tip: CGFloat = 8.6
    private static let radii: [CGFloat] = [17.5, 12, 7]

    private let disc = CALayer()
    /// From the outside in.
    private let rings = radii.map { _ in CALayer() }
    private let pointer = CAShapeLayer()
    private var palette: BensonMark.Palette?
    private var motion = BensonMark.Motion.still
    private var voice: AnyCancellable?

    init(size: CGFloat, showsPointer: Bool) {
        super.init(frame: CGRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        let scale = size / Self.side
        let tip = CGPoint(x: Self.tip * scale, y: Self.tip * scale)

        disc.frame = bounds
        disc.cornerRadius = size / 2
        disc.masksToBounds = true
        disc.allowsGroupOpacity = true
        layer?.addSublayer(disc)
        for (ring, radius) in zip(rings, Self.radii) {
            ring.bounds = CGRect(x: 0, y: 0, width: radius * 2 * scale, height: radius * 2 * scale)
            ring.cornerRadius = radius * scale
            ring.position = tip
            disc.addSublayer(ring)
        }

        guard showsPointer else { return }
        let length = 11.6 * scale
        let path = CGMutablePath()
        path.addLines(between: [
            .zero,
            CGPoint(x: length, y: 0.36 * length),
            CGPoint(x: 0.555 * length, y: 0.555 * length),
            CGPoint(x: 0.36 * length, y: length)
        ])
        path.closeSubpath()
        pointer.path = path
        pointer.fillColor = .white
        pointer.strokeColor = .white
        pointer.lineWidth = 1.5 * scale
        pointer.lineJoin = .round
        pointer.position = tip
        disc.addSublayer(pointer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    /// Clicks belong to the button or bar around the mark.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        pointer.contentsScale = window?.backingScaleFactor ?? 2
    }

    /// Animations are dropped while a layer is in no window.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        startMotion()
    }

    func show(_ palette: BensonMark.Palette, motion: BensonMark.Motion, strength: Float = 1) {
        if strength != disc.opacity {
            Self.change(seconds: self.palette == nil ? 0 : 0.2) { disc.opacity = strength }
        }
        if palette != self.palette {
            let isFirst = self.palette == nil
            self.palette = palette
            Self.change(seconds: isFirst ? 0 : 0.2) {
                for (layer, hex) in zip([disc] + rings, palette.colors) {
                    layer.backgroundColor = CGColor(
                        srgbRed: CGFloat(hex >> 16 & 0xFF) / 255,
                        green: CGFloat(hex >> 8 & 0xFF) / 255,
                        blue: CGFloat(hex & 0xFF) / 255,
                        alpha: 1
                    )
                }
            }
        }
        if motion != self.motion {
            self.motion = motion
            startMotion()
        }
    }

    private func startMotion() {
        voice = nil
        (rings + [pointer]).forEach { $0.removeAllAnimations() }
        if motion != .voice { setRingScales([1, 1, 1], seconds: 0.2) }
        guard window != nil else { return }

        switch motion {
        case .still:
            break
        case .voice:
            voice = VoiceMeterState.shared.$level.sink { [weak self] level in
                let v = CGFloat(level)
                self?.setRingScales([0.88 + v * 0.22, 0.78 + v * 0.42, 0.65 + v * 0.75], seconds: 0.12)
            }
        case .breathing:
            animateRings("transform.scale", from: 0.76, to: 1.16, seconds: 1.5, stagger: 0.4)
        case .pulsing:
            animateRings("opacity", from: 0.35, to: 1, seconds: 1.3, stagger: 0.3)
        case .tapping:
            let point = bounds.width / Self.side
            let tap = CAKeyframeAnimation(keyPath: "transform")
            tap.keyTimes = [0, 0.46, 0.58, 0.68, 0.8, 1]
            tap.values = [
                CATransform3DIdentity,
                CATransform3DIdentity,
                CATransform3DMakeTranslation(1.4 * point, 1.4 * point, 0),
                CATransform3DScale(CATransform3DMakeTranslation(-1.6 * point, -1.6 * point, 0), 0.93, 0.93, 1),
                CATransform3DIdentity,
                CATransform3DIdentity
            ]
            tap.timingFunctions = Array(repeating: CAMediaTimingFunction(controlPoints: 0.4, 0, 0.2, 1), count: 5)
            tap.duration = 1.7
            tap.repeatCount = .infinity
            pointer.add(tap, forKey: "motion")
        }
    }

    /// The same back-and-forth on every ring, each a little ahead of the one inside it.
    private func animateRings(_ keyPath: String, from: CGFloat, to: CGFloat, seconds: Double, stagger: Double) {
        for (index, ring) in rings.reversed().enumerated() {
            let animation = CABasicAnimation(keyPath: keyPath)
            animation.fromValue = from
            animation.toValue = to
            animation.duration = seconds
            animation.autoreverses = true
            animation.repeatCount = .infinity
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            animation.timeOffset = stagger * Double(index)
            ring.add(animation, forKey: "motion")
        }
    }

    private func setRingScales(_ scales: [CGFloat], seconds: Double) {
        Self.change(seconds: window == nil ? 0 : seconds) {
            for (ring, scale) in zip(rings, scales) { ring.transform = CATransform3DMakeScale(scale, scale, 1) }
        }
    }

    private static func change(seconds: Double, _ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(seconds)
        CATransaction.setDisableActions(seconds == 0)
        body()
        CATransaction.commit()
    }
}

extension BensonMark {
    /// The mark in one color for the menu bar: the pointer, and two rings spreading from its tip.
    static let menuBarImage: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { bounds in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            // Drawn on a 910-point square that starts at (60, 60).
            context.scaleBy(x: bounds.width / 910, y: bounds.height / 910)
            context.translateBy(x: -60, y: -60)
            context.setLineJoin(.round)
            context.setLineCap(.round)

            context.addLines(between: [
                CGPoint(x: 430, y: 430), CGPoint(x: 890, y: 595.6), CGPoint(x: 685.3, y: 685.3), CGPoint(x: 595.6, y: 890)
            ])
            context.closePath()
            context.setLineWidth(60)
            context.drawPath(using: .fillStroke)

            context.setLineWidth(70)
            for radius: CGFloat in [175, 320] {
                context.addArc(center: CGPoint(x: 430, y: 430), radius: radius,
                               startAngle: 166 * .pi / 180, endAngle: 284 * .pi / 180, clockwise: false)
                context.strokePath()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Benson"
        return image
    }()
}
