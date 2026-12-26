import AVFoundation
import SwiftUI
import UIKit

enum SingleFingerMode: Equatable {
    case drag
    case scroll
    case trackpad

    var next: SingleFingerMode {
        switch self {
        case .drag: return .trackpad
        case .trackpad: return .scroll
        case .scroll: return .drag
        }
    }

    var label: String {
        switch self {
        case .drag: return "直触"
        case .trackpad: return "触控板"
        case .scroll: return "单指滚屏"
        }
    }

    var icon: String {
        switch self {
        case .drag: return "hand.point.up.left.fill"
        case .trackpad: return "rectangle.and.hand.point.up.left.filled"
        case .scroll: return "arrow.up.arrow.down"
        }
    }

    var toastDesc: String {
        switch self {
        case .drag: return "直触模式：指哪点哪 · 拖选文件"
        case .trackpad: return "触控板模式：相对滑动精准控制光标"
        case .scroll: return "单指滚屏模式：单指上下流畅浏览"
        }
    }
}

struct NativeDesktopSurface: UIViewRepresentable {
    let transport: UDPTransport
    let singleFingerMode: SingleFingerMode
    let naturalScroll: Bool
    let scrollSensitivity: CGFloat
    let onToggleDock: () -> Void
    let onToast: (String) -> Void
    let onZoomChanged: (CGFloat) -> Void
    let resetZoomTrigger: Int

    func makeUIView(context: Context) -> DesktopTouchHostView {
        let view = DesktopTouchHostView(transport: transport)
        view.onToggleDock = onToggleDock
        view.onToast = onToast
        view.onZoomChanged = onZoomChanged
        return view
    }

    func updateUIView(_ uiView: DesktopTouchHostView, context: Context) {
        uiView.singleFingerMode = singleFingerMode
        uiView.naturalScroll = naturalScroll
        uiView.scrollSensitivity = scrollSensitivity
        uiView.onToggleDock = onToggleDock
        uiView.onToast = onToast
        uiView.onZoomChanged = onZoomChanged
        if context.coordinator.lastResetTrigger != resetZoomTrigger {
            context.coordinator.lastResetTrigger = resetZoomTrigger
            uiView.resetZoom()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var lastResetTrigger = 0
    }
}

/// Pure UIKit full-screen hardware video surface + native iPadOS multi-touch & Magic Keyboard engine.
final class DesktopTouchHostView: UIView {
    let transport: UDPTransport
    var singleFingerMode: SingleFingerMode = .drag
    var naturalScroll: Bool = true
    var scrollSensitivity: CGFloat = 1.6
    var onToggleDock: (() -> Void)?
    var onToast: ((String) -> Void)?
    var onZoomChanged: ((CGFloat) -> Void)?

    private let videoContainer = UIView()
    private var videoAspectSize = CGSize(width: 2880, height: 1800)
    private var proMotionLink: CADisplayLink?

    // Zoom & pan state
    private var zoomScale: CGFloat = 1.0
    private var panOffset: CGPoint = .zero

    // Active touch tracking
    private var activeTouches: [UITouch] = []
    private var maxFingers = 0
    private var gestureStartTime: CFAbsoluteTime = 0
    private var oneStartPt: CGPoint = .zero
    private var oneLastPt: CGPoint = .zero
    private var oneMoved = false
    private var draggingLeft = false
    private var scrollingOneFinger = false
    private var longPressFired = false
    private var longPressWorkItem: DispatchWorkItem?

    // Double-tap exact pixel snapping (Windows SM_CXDOUBLECLK = 4x4 px)
    private var lastTapTime: CFAbsoluteTime = 0
    private var lastTapPt: CGPoint = .zero
    private var lastTapNorm: CGPoint?
    private var snappedDoubleTap = false

    // Two-finger scroll / pinch intent locking
    private var twoStartMid: CGPoint = .zero
    private var twoLastMid: CGPoint = .zero
    private var twoStartDist: CGFloat = 0
    private var twoLastDist: CGFloat = 0
    private var twoMoved = false
    private var isPinchZooming = false
    private var isTwoFingerScrolling = false

    // Three-finger Windows gestures
    private var threeStartMid: CGPoint = .zero
    private var threeFired = false

    // Wheel accumulator
    private var wheelAccX: CGFloat = 0
    private var wheelAccY: CGFloat = 0

    override var canBecomeFirstResponder: Bool { true }

    init(transport: UDPTransport) {
        self.transport = transport
        super.init(frame: .zero)

        backgroundColor = .black
        isMultipleTouchEnabled = true
        clipsToBounds = true

        videoContainer.backgroundColor = .black
        videoContainer.isUserInteractionEnabled = false
        videoContainer.layer.addSublayer(transport.renderer.displayLayer)
        addSubview(videoContainer)

        transport.renderer.onVideoSizeChanged = { [weak self] sz in
            self?.videoAspectSize = sz
            self?.setNeedsLayout()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            becomeFirstResponder()
            startProMotion120HzLock()
        } else {
            stopProMotion120HzLock()
        }
    }

    private func startProMotion120HzLock() {
        stopProMotion120HzLock()
        let link = CADisplayLink(target: self, selector: #selector(onDisplayLinkTick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        proMotionLink = link
    }

    private func stopProMotion120HzLock() {
        proMotionLink?.invalidate()
        proMotionLink = nil
    }

    @objc private func onDisplayLinkTick() {
        // Keeps iPadOS ProMotion display scheduler locked at 120Hz during active remote streaming.
    }

    private func showTouchRipple(at pt: CGPoint, color: UIColor, doubleRing: Bool = false) {
        let size: CGFloat = 34
        let ring = CAShapeLayer()
        ring.path = UIBezierPath(ovalIn: CGRect(x: 0, y: 0, width: size, height: size)).cgPath
        ring.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        ring.position = pt
        ring.fillColor = color.withAlphaComponent(0.16).cgColor
        ring.strokeColor = color.withAlphaComponent(0.9).cgColor
        ring.lineWidth = doubleRing ? 2.6 : 1.8
        layer.addSublayer(ring)

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.45
        scale.toValue = doubleRing ? 1.85 : 1.45
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1.0
        fade.toValue = 0.0
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 0.24
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = false
        group.fillMode = .forwards
        ring.add(group, forKey: "ripple")

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) {
            ring.removeFromSuperlayer()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoContainer.bounds = bounds
        videoContainer.center = CGPoint(x: bounds.midX, y: bounds.midY)
        transport.renderer.displayLayer.frame = videoContainer.bounds
        applyTransform()
        CATransaction.commit()
    }

    func resetZoom() {
        zoomScale = 1.0
        panOffset = .zero
        applyTransform()
        onZoomChanged?(1.0)
    }

    private func applyTransform() {
        videoContainer.transform = CGAffineTransform(translationX: panOffset.x, y: panOffset.y)
            .scaledBy(x: zoomScale, y: zoomScale)
    }

    private func clampPan(_ pt: CGPoint, for scale: CGFloat) -> CGPoint {
        guard scale > 1.01 else { return .zero }
        let maxX = (bounds.width * (scale - 1)) / 2 + 80
        let maxY = (bounds.height * (scale - 1)) / 2 + 80
        return CGPoint(
            x: max(-maxX, min(maxX, pt.x)),
            y: max(-maxY, min(maxY, pt.y))
        )
    }

    /// Maps a point in self's coordinate space to exact [0...1] Windows monitor coordinates.
    private func pointToNormalized(_ pt: CGPoint) -> CGPoint? {
        let localInContainer = convert(pt, to: videoContainer)
        let videoRect = AVMakeRect(aspectRatio: videoAspectSize, insideRect: videoContainer.bounds)
        guard videoRect.width > 1, videoRect.height > 1 else { return nil }
        let nx = max(0, min(1, (localInContainer.x - videoRect.minX) / videoRect.width))
        let ny = max(0, min(1, (localInContainer.y - videoRect.minY) / videoRect.height))
        return CGPoint(x: nx, y: ny)
    }

    private func cancelLongPress() {
        longPressWorkItem?.cancel()
        longPressWorkItem = nil
    }

    private func emitWheel(dx: CGFloat, dy: CGFloat) {
        wheelAccX += dx
        wheelAccY += dy
        let sx = abs(wheelAccX) >= 3 ? Float(wheelAccX.rounded(.towardZero)) : 0
        let sy = abs(wheelAccY) >= 3 ? Float(wheelAccY.rounded(.towardZero)) : 0
        if sx != 0 || sy != 0 {
            wheelAccX -= CGFloat(sx)
            wheelAccY -= CGFloat(sy)
            transport.sendMouseWheel(dx: sx, dy: sy)
        }
    }

    // MARK: - Native Multi-Touch Handling

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        cancelLongPress()
        for t in touches where !activeTouches.contains(t) {
            activeTouches.append(t)
        }
        let count = activeTouches.count
        maxFingers = max(maxFingers, count)
        let now = CFAbsoluteTimeGetCurrent()

        if count == 1 {
            let pt = activeTouches[0].location(in: self)
            maxFingers = 1
            gestureStartTime = now
            oneStartPt = pt
            oneLastPt = pt
            oneMoved = false
            draggingLeft = false
            scrollingOneFinger = false
            longPressFired = false
            isPinchZooming = false
            isTwoFingerScrolling = false
            twoMoved = false
            threeFired = false

            let isDoubleCandidate = lastTapNorm != nil
                && (now - lastTapTime) <= 0.42
                && hypot(pt.x - lastTapPt.x, pt.y - lastTapPt.y) <= 44
            snappedDoubleTap = isDoubleCandidate

            if singleFingerMode != .trackpad {
                if isDoubleCandidate, let snap = lastTapNorm {
                    transport.sendMouseAbs(nx: Float(snap.x), ny: Float(snap.y))
                } else if let norm = pointToNormalized(pt) {
                    transport.sendMouseAbs(nx: Float(norm.x), ny: Float(norm.y))
                }
            }

            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.oneMoved, self.activeTouches.count == 1, !self.draggingLeft else { return }
                self.longPressFired = true
                if self.singleFingerMode == .trackpad {
                    self.transport.sendMouseButton(.right, action: .click)
                    self.showTouchRipple(at: self.oneStartPt, color: .systemOrange)
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                } else if let norm = self.pointToNormalized(self.oneStartPt) {
                    self.transport.sendMouseButton(.right, action: .click, nx: Float(norm.x), ny: Float(norm.y))
                    self.showTouchRipple(at: self.oneStartPt, color: .systemOrange)
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                }
            }
            longPressWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.36, execute: work)
        } else if count == 2 {
            if draggingLeft {
                transport.sendMouseButton(.left, action: .up)
                draggingLeft = false
            }
            let p0 = activeTouches[0].location(in: self)
            let p1 = activeTouches[1].location(in: self)
            let mid = CGPoint(x: (p0.x + p1.x) / 2, y: (p0.y + p1.y) / 2)
            let dist = hypot(p1.x - p0.x, p1.y - p0.y)
            gestureStartTime = now
            twoStartMid = mid
            twoLastMid = mid
            twoStartDist = dist
            twoLastDist = dist
            twoMoved = false
            isPinchZooming = false
            isTwoFingerScrolling = false

            if let norm = pointToNormalized(mid) {
                transport.sendMouseAbs(nx: Float(norm.x), ny: Float(norm.y))
            }
        } else if count >= 3 {
            if draggingLeft {
                transport.sendMouseButton(.left, action: .up)
                draggingLeft = false
            }
            let p0 = activeTouches[0].location(in: self)
            let p1 = activeTouches[1].location(in: self)
            let p2 = activeTouches[2].location(in: self)
            gestureStartTime = now
            threeStartMid = CGPoint(x: (p0.x + p1.x + p2.x) / 3, y: (p0.y + p1.y + p2.y) / 3)
            threeFired = false
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let count = activeTouches.count

        if count == 1 && maxFingers == 1 {
            let pt = activeTouches[0].location(in: self)
            let dx = pt.x - oneLastPt.x
            let dy = pt.y - oneLastPt.y
            oneLastPt = pt

            if singleFingerMode == .trackpad {
                if hypot(pt.x - oneStartPt.x, pt.y - oneStartPt.y) > 4 {
                    if !oneMoved {
                        oneMoved = true
                        cancelLongPress()
                    }
                    // Precision accelerated relative pointer movement (like MacBook trackpad)
                    let speed = hypot(dx, dy)
                    let accel: CGFloat = speed > 14 ? 2.3 : (speed > 6 ? 1.65 : 1.15)
                    transport.sendMouseRel(dx: Float(dx * accel), dy: Float(dy * accel))
                }
            } else if hypot(pt.x - oneStartPt.x, pt.y - oneStartPt.y) > 10 {
                if !oneMoved {
                    oneMoved = true
                    cancelLongPress()
                    if !longPressFired {
                        if singleFingerMode == .scroll {
                            scrollingOneFinger = true
                        } else if let norm = pointToNormalized(oneStartPt) {
                            transport.sendMouseButton(.left, action: .down, nx: Float(norm.x), ny: Float(norm.y))
                            draggingLeft = true
                        }
                    }
                }

                if scrollingOneFinger {
                    let dir: CGFloat = naturalScroll ? 1 : -1
                    emitWheel(dx: -dx * 6.5 * scrollSensitivity * dir, dy: dy * 6.5 * scrollSensitivity * dir)
                } else if draggingLeft, let norm = pointToNormalized(pt) {
                    transport.sendMouseAbs(nx: Float(norm.x), ny: Float(norm.y))
                }
            }
        } else if count == 2 && maxFingers == 2 {
            let p0 = activeTouches[0].location(in: self)
            let p1 = activeTouches[1].location(in: self)
            let mid = CGPoint(x: (p0.x + p1.x) / 2, y: (p0.y + p1.y) / 2)
            let dist = hypot(p1.x - p0.x, p1.y - p0.y)
            let dMidX = mid.x - twoLastMid.x
            let dMidY = mid.y - twoLastMid.y
            let stepRatio = dist / max(10, twoLastDist)
            twoLastMid = mid
            twoLastDist = dist

            let totalMidMove = hypot(mid.x - twoStartMid.x, mid.y - twoStartMid.y)
            let totalPinchDelta = abs(dist - twoStartDist)
            if totalMidMove > 10 || totalPinchDelta > 14 { twoMoved = true }

            if !isPinchZooming && !isTwoFingerScrolling {
                if zoomScale <= 1.05 && totalMidMove > 16 && totalPinchDelta < 34 {
                    isTwoFingerScrolling = true
                } else if totalPinchDelta >= 38 {
                    isPinchZooming = true
                }
            }

            if isPinchZooming {
                let prevZ = zoomScale
                let nextZ = max(1.0, min(4.0, prevZ * stepRatio))
                let offsetX = mid.x - bounds.midX
                let offsetY = mid.y - bounds.midY
                let ratio = nextZ / prevZ
                panOffset = clampPan(
                    CGPoint(
                        x: offsetX - (offsetX - panOffset.x) * ratio + dMidX,
                        y: offsetY - (offsetY - panOffset.y) * ratio + dMidY
                    ),
                    for: nextZ
                )
                zoomScale = nextZ
                applyTransform()
                onZoomChanged?(zoomScale)
            } else if zoomScale > 1.05 {
                panOffset = clampPan(CGPoint(x: panOffset.x + dMidX, y: panOffset.y + dMidY), for: zoomScale)
                applyTransform()
            } else {
                let dir: CGFloat = naturalScroll ? 1 : -1
                emitWheel(dx: -dMidX * 6.5 * scrollSensitivity * dir, dy: dMidY * 6.5 * scrollSensitivity * dir)
            }
        } else if count >= 3 && !threeFired {
            let p0 = activeTouches[0].location(in: self)
            let p1 = activeTouches[1].location(in: self)
            let p2 = activeTouches[2].location(in: self)
            let mid = CGPoint(x: (p0.x + p1.x + p2.x) / 3, y: (p0.y + p1.y + p2.y) / 3)
            let dx = mid.x - threeStartMid.x
            let dy = mid.y - threeStartMid.y
            if hypot(dx, dy) > 50 {
                threeFired = true
                if abs(dy) >= abs(dx) {
                    if dy < 0 {
                        transport.sendHotkey([WinVK.lWin, WinVK.tab])
                        onToast?("任务视图 (Win+Tab)")
                    } else {
                        transport.sendHotkey([WinVK.lWin, 0x44]) // D
                        onToast?("显示桌面 (Win+D)")
                    }
                } else {
                    if dx > 0 {
                        transport.sendHotkey([WinVK.alt, WinVK.left])
                        onToast?("后退 (Alt+←)")
                    } else {
                        transport.sendHotkey([WinVK.alt, WinVK.right])
                        onToast?("前进 (Alt+→)")
                    }
                }
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouches(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouches(touches)
    }

    private func finishTouches(_ touches: Set<UITouch>) {
        cancelLongPress()
        activeTouches.removeAll { touches.contains($0) }
        guard activeTouches.isEmpty else { return }

        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - gestureStartTime

        if isPinchZooming && zoomScale < 1.06 {
            resetZoom()
        }

        if draggingLeft {
            transport.sendMouseButton(.left, action: .up)
            draggingLeft = false
        } else if maxFingers >= 3 && !threeFired && elapsed < 0.30 {
            onToggleDock?()
        } else if maxFingers == 2 && !twoMoved && elapsed < 0.28 {
            if singleFingerMode == .trackpad {
                transport.sendMouseButton(.right, action: .click)
                showTouchRipple(at: twoStartMid, color: .systemOrange)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            } else if let norm = pointToNormalized(twoStartMid) {
                transport.sendMouseButton(.right, action: .click, nx: Float(norm.x), ny: Float(norm.y))
                showTouchRipple(at: twoStartMid, color: .systemOrange)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
        } else if maxFingers == 1 && !oneMoved && !longPressFired {
            if singleFingerMode == .trackpad {
                transport.sendMouseButton(.left, action: .click)
                showTouchRipple(at: oneStartPt, color: .systemBlue)
            } else if snappedDoubleTap, let snap = lastTapNorm {
                transport.sendMouseButton(.left, action: .click, nx: Float(snap.x), ny: Float(snap.y))
                showTouchRipple(at: oneStartPt, color: .systemCyan, doubleRing: true)
                lastTapTime = 0
                lastTapNorm = nil
                snappedDoubleTap = false
            } else if let norm = pointToNormalized(oneStartPt) {
                transport.sendMouseButton(.left, action: .click, nx: Float(norm.x), ny: Float(norm.y))
                showTouchRipple(at: oneStartPt, color: .systemBlue)
                lastTapTime = now
                lastTapPt = oneStartPt
                lastTapNorm = norm
            }
        }

        maxFingers = 0
        scrollingOneFinger = false
        isPinchZooming = false
        isTwoFingerScrolling = false
    }

    // MARK: - Native iPad Magic Keyboard / Bluetooth Keyboard Passthrough

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            if let key = press.key, let vk = WinVK.fromHIDUsage(key.keyCode) {
                transport.sendKey(vk: vk, action: .down)
                handled = true
            }
        }
        if !handled { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            if let key = press.key, let vk = WinVK.fromHIDUsage(key.keyCode) {
                transport.sendKey(vk: vk, action: .up)
                handled = true
            }
        }
        if !handled { super.pressesEnded(presses, with: event) }
    }
}
