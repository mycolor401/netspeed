import AVKit
import AVFoundation
import UIKit
import CoreMedia
import CoreVideo

/// Floating speed window via Picture in Picture.
/// Renders the current up/down speed into a sample-buffer layer once per second.
/// This is the only public-API way to keep a small overlay above other apps
/// without jailbreak; the status bar itself cannot be modified.
final class PiPController: NSObject, ObservableObject {
    @Published var isActive = false
    /// True between tapping start and the system confirming PiP started.
    /// Without it, repeated taps re-enter start() and a failed start
    /// leaves the button looking dead ("pressed it, nothing happens").
    @Published var isStarting = false
    @Published var lastError: String?
    /// Lightweight diagnostics shown under the in-app preview, so a black
    /// window can be told apart from "no frames were ever handed over".
    @Published private(set) var renderState = "未渲染"
    @Published private(set) var enqueuedFrames = 0
    @Published var supported = AVPictureInPictureController.isPictureInPictureSupported()
    /// Floating-window layout. Bar (default) mimics a status-bar readout:
    /// one translucent strip, meant to be dragged to the top of the screen.
    enum Mode: CaseIterable {
        case bar        // ↓ down  ↑ up on one line, ~6:1 strip
        case detailed   // down/up/type/session card
        case simple     // one big download number
        var label: String {
            switch self {
            case .bar: return "细长条"
            case .detailed: return "详细模式"
            case .simple: return "简洁模式"
            }
        }
    }
    @Published var mode: Mode = .bar

    func toggleMode() {
        let all = Mode.allCases
        mode = all[((all.firstIndex(of: mode) ?? 0) + 1) % all.count]
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        lastRenderedText = ""
        renderFrame()
    }

    private let displayLayer = AVSampleBufferDisplayLayer()
    private var pip: AVPictureInPictureController?
    private var renderTimer: Timer?
    weak var monitor: NetworkMonitor?

    /// Render size per mode. A PiP window's on-screen size follows the
    /// video aspect ratio (fixed default width with a floor on height), so
    /// 560x160 (3.5:1) lands near 190x54 pt -- a compact pill about half the
    /// width of the old 640x80 (8:1) canvas, which hit the height floor and
    /// stretched to almost the full screen width.
    private var size: CGSize {
        mode == .bar ? CGSize(width: 560, height: 160) : CGSize(width: 320, height: 160)
    }
    private var lastRenderedText = ""
    private var lastEnqueueAt = Date.distantPast
    private var pendingRetry = false

    /// iOS 17+ routes sample-buffer work through the layer's renderer.
    private var videoRenderer: AVSampleBufferVideoRenderer { displayLayer.sampleBufferRenderer }

    func attach(to view: UIView) {
        if displayLayer.superlayer == nil {
            displayLayer.videoGravity = .resizeAspect
            displayLayer.backgroundColor = UIColor.black.cgColor
            // Live PiP needs a control timebase tied to the host clock,
            // otherwise enqueued frames may never be presented.
            var timebase: CMTimebase?
            CMTimebaseCreateWithSourceClock(
                allocator: kCFAllocatorDefault,
                sourceClock: CMClockGetHostTimeClock(),
                timebaseOut: &timebase
            )
            if let timebase {
                CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
                CMTimebaseSetRate(timebase, rate: 1.0)
                displayLayer.controlTimebase = timebase
            }
            view.layer.addSublayer(displayLayer)
        }
        // The layer must be visibly on screen (not 2x2 / hidden),
        // or startPictureInPicture silently fails.
        // attach() is called from layoutSubviews/updateUIView, which fire
        // constantly (every monitor publish, every animation frame of a
        // mode switch). Only touch the layer when bounds actually change,
        // and never render from inside a layout pass.
        if displayLayer.frame != view.bounds {
            displayLayer.frame = view.bounds
        }
    }

    func toggle() {
        if isActive {
            pip?.stopPictureInPicture()
        } else if !isStarting {
            start()
        }
    }

    private func start() {
        guard supported, !isStarting else { return }
        // PiP silently refuses to start if the source layer is not in a
        // visible window (e.g. preview scrolled off screen). Surface it
        // instead of looking frozen/dead.
        guard displayLayer.superlayer != nil,
              displayLayer.bounds.width > 10, displayLayer.bounds.height > 10 else {
            lastError = "预览窗不在屏幕上，滚回预览处再开启"
            return
        }
        isStarting = true
        lastError = nil
        // If the system neither starts nor reports failure, unstick the UI.
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.isStarting, !self.isActive else { return }
            self.isStarting = false
            self.stopRendering()
            self.lastError = "悬浮窗启动超时，再点一次试试"
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch { /* PiP may still work without audio session */ }

        if pip == nil {
            let source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: displayLayer,
                playbackDelegate: self
            )
            pip = AVPictureInPictureController(contentSource: source)
            pip?.delegate = self
            pip?.canStartPictureInPictureAutomaticallyFromInline = false
        }
        renderFrame()
        startRendering()
        pip?.startPictureInPicture()
    }

    private func startRendering() {
        renderTimer?.invalidate()
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.renderFrame()
        }
        t.tolerance = 0.25
        RunLoop.main.add(t, forMode: .common)
        renderTimer = t
    }

    private func stopRendering() {
        renderTimer?.invalidate()
        renderTimer = nil
    }

    private func renderFrame() {
        guard let monitor else { return }
        let downText = "↓ " + NetworkMonitor.format(monitor.download)
        let upText = "↑ " + NetworkMonitor.format(monitor.upload)
        let frameKey = "\(mode)|\(downText)|\(upText)|\(monitor.connectionType)"
        // Force a frame at least every 5s even if text is unchanged:
        // if the one frame that mattered was dropped (layer not ready
        // during PiP start), dedup must not starve the window forever
        // on a black background while speed sits at 0 B/s.
        let now = Date()
        if frameKey == lastRenderedText,
           now.timeIntervalSince(lastEnqueueAt) < 5 { return }

        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { ctx in
            drawBackground(in: ctx.cgContext, size: size)
            if mode == .bar {
                drawBar(in: ctx.cgContext, monitor: monitor, size: size)
            } else if mode == .detailed {
                drawDetailed(in: ctx.cgContext, monitor: monitor, size: size)
            } else {
                drawSimple(in: ctx.cgContext, monitor: monitor, size: size)
            }
        }
        guard let cgImage = image.cgImage,
              let buffer = Self.pixelBuffer(from: cgImage, size: size),
              let sample = Self.sampleBuffer(from: buffer,
                                             timebase: displayLayer.controlTimebase) else { return }
        if videoRenderer.status == .failed {
            videoRenderer.flush()
            lastRenderedText = ""
            setRenderState("图层失败，已重置")
        }
        // Only mark the frame as rendered AFTER it is actually enqueued.
        // Previously the dedup key was set before this guard: the frame
        // rendered in didStart was dropped (layer not ready yet), the
        // key stuck, and with speed at 0 B/s every later frame was
        // deduped away — PiP stayed pure black with no text.
        guard videoRenderer.isReadyForMoreMediaData else {
            // Checking only once per second can miss the ready window
            // entirely; retry shortly instead of waiting for the next tick.
            setRenderState("等待图层就绪")
            scheduleRetry()
            return
        }
        videoRenderer.enqueue(sample)
        enqueuedFrames += 1
        setRenderState("已送帧 \(enqueuedFrames)")
        lastRenderedText = frameKey
        lastEnqueueAt = Date()
    }


    // MARK: - Modern glass drawing

    private static let accentDown = UIColor(red: 0.33, green: 0.88, blue: 0.58, alpha: 1)
    private static let accentUp = UIColor(red: 1.00, green: 0.66, blue: 0.30, alpha: 1)

    private static func symbol(_ name: String, pointSize: CGFloat, weight: UIImage.SymbolWeight, color: UIColor) -> UIImage? {
        let config = UIImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        return UIImage(systemName: name, withConfiguration: config)?
            .withTintColor(color, renderingMode: .alwaysOriginal)
    }

    /// Neutral graphite "liquid glass" panel. A PiP frame is an opaque video
    /// bitmap, so instead of the old navy gloss it uses a low-saturation dark
    /// gradient with a restrained top light and a hairline rim.
    private func drawBackground(in cg: CGContext, size: CGSize) {
        let rect = CGRect(origin: .zero, size: size)
        let space = CGColorSpaceCreateDeviceRGB()
        let top = UIColor(red: 0.20, green: 0.21, blue: 0.235, alpha: 1).cgColor
        let bottom = UIColor(red: 0.075, green: 0.08, blue: 0.092, alpha: 1).cgColor
        if let gradient = CGGradient(colorsSpace: space, colors: [top, bottom] as CFArray, locations: [0, 1]) {
            cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
        } else {
            cg.setFillColor(bottom)
            cg.fill(rect)
        }
        let radius: CGFloat = mode == .bar ? size.height / 2 : 40
        cg.saveGState()
        cg.addPath(UIBezierPath(roundedRect: rect, cornerRadius: radius).cgPath)
        cg.clip()
        if let sheen = CGGradient(colorsSpace: space,
                                  colors: [UIColor.white.withAlphaComponent(0.12).cgColor,
                                           UIColor.white.withAlphaComponent(0).cgColor] as CFArray,
                                  locations: [0, 1]) {
            cg.drawLinearGradient(sheen, start: .zero, end: CGPoint(x: 0, y: size.height * 0.45), options: [])
        }
        cg.restoreGState()
        let rim = UIBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), cornerRadius: max(0, radius - 1))
        cg.addPath(rim.cgPath)
        cg.setStrokeColor(UIColor.white.withAlphaComponent(0.14).cgColor)
        cg.setLineWidth(1.5)
        cg.strokePath()
    }

    private func drawBar(in cg: CGContext, monitor: NetworkMonitor, size: CGSize) {
        let d = NetworkMonitor.format(monitor.download) as NSString
        let u = NetworkMonitor.format(monitor.upload) as NSString
        let dAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 42, weight: .semibold),
            .foregroundColor: UIColor.white.withAlphaComponent(0.96)
        ]
        let uAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 36, weight: .medium),
            .foregroundColor: UIColor.white.withAlphaComponent(0.66)
        ]
        let downIcon = Self.symbol("arrow.down", pointSize: 33, weight: .bold, color: Self.accentDown)
        let upIcon = Self.symbol("arrow.up", pointSize: 28, weight: .bold, color: Self.accentUp)
        let dIconW = downIcon?.size.width ?? 0
        let uIconW = upIcon?.size.width ?? 0
        let iconGap: CGFloat = 7
        let dividerGap: CGFloat = 22
        let dividerW: CGFloat = 1.5
        let dTextSize = d.size(withAttributes: dAttrs)
        let uTextSize = u.size(withAttributes: uAttrs)
        let total = dIconW + iconGap + dTextSize.width + dividerGap * 2 + dividerW + uIconW + iconGap + uTextSize.width
        var x = max(18, (size.width - total) / 2)
        let midY = size.height / 2
        if let icon = downIcon {
            icon.draw(in: CGRect(x: x, y: midY - icon.size.height / 2, width: icon.size.width, height: icon.size.height))
        }
        x += dIconW + iconGap
        d.draw(at: CGPoint(x: x, y: midY - dTextSize.height / 2), withAttributes: dAttrs)
        x += dTextSize.width + dividerGap
        cg.setFillColor(UIColor.white.withAlphaComponent(0.16).cgColor)
        cg.fill(CGRect(x: x, y: midY - 17, width: dividerW, height: 34))
        x += dividerW + dividerGap
        if let icon = upIcon {
            icon.draw(in: CGRect(x: x, y: midY - icon.size.height / 2, width: icon.size.width, height: icon.size.height))
        }
        x += uIconW + iconGap
        u.draw(at: CGPoint(x: x, y: midY - uTextSize.height / 2), withAttributes: uAttrs)
    }

    private func drawDetailed(in cg: CGContext, monitor: NetworkMonitor, size: CGSize) {
        let d = NetworkMonitor.format(monitor.download) as NSString
        let u = NetworkMonitor.format(monitor.upload) as NSString
        let dAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 32, weight: .semibold),
            .foregroundColor: UIColor.white.withAlphaComponent(0.96)
        ]
        let uAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 24, weight: .medium),
            .foregroundColor: UIColor.white.withAlphaComponent(0.66)
        ]
        if let icon = Self.symbol("arrow.down", pointSize: 24, weight: .bold, color: Self.accentDown) {
            icon.draw(in: CGRect(x: 26, y: 24, width: icon.size.width, height: icon.size.height))
        }
        d.draw(at: CGPoint(x: 56, y: 20), withAttributes: dAttrs)
        let typeAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 16, weight: .medium),
            .foregroundColor: UIColor.white.withAlphaComponent(0.5)
        ]
        let typeStr = monitor.connectionType as NSString
        let typeSize = typeStr.size(withAttributes: typeAttrs)
        typeStr.draw(at: CGPoint(x: size.width - 26 - typeSize.width, y: 28), withAttributes: typeAttrs)
        if let icon = Self.symbol("arrow.up", pointSize: 19, weight: .bold, color: Self.accentUp) {
            icon.draw(in: CGRect(x: 26, y: 78, width: icon.size.width, height: icon.size.height))
        }
        u.draw(at: CGPoint(x: 56, y: 72), withAttributes: uAttrs)
        let totalAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 15, weight: .regular),
            .foregroundColor: UIColor.white.withAlphaComponent(0.42)
        ]
        let totalStr = "本次 ↓ \(NetworkMonitor.formatTotal(monitor.sessionDown))" as NSString
        totalStr.draw(at: CGPoint(x: 26, y: 124), withAttributes: totalAttrs)
    }

    private func drawSimple(in cg: CGContext, monitor: NetworkMonitor, size: CGSize) {
        let d = NetworkMonitor.format(monitor.download) as NSString
        let bigAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 46, weight: .bold),
            .foregroundColor: UIColor.white.withAlphaComponent(0.96)
        ]
        let textSize = d.size(withAttributes: bigAttrs)
        let icon = Self.symbol("arrow.down", pointSize: 30, weight: .bold, color: Self.accentDown)
        let iconW = icon?.size.width ?? 0
        let gap: CGFloat = 6
        let startX = (size.width - (iconW + gap + textSize.width)) / 2
        if let icon {
            icon.draw(in: CGRect(x: startX, y: 54 - icon.size.height / 2, width: icon.size.width, height: icon.size.height))
        }
        d.draw(at: CGPoint(x: startX + iconW + gap, y: 54 - textSize.height / 2), withAttributes: bigAttrs)
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 17, weight: .medium),
            .foregroundColor: UIColor.white.withAlphaComponent(0.5)
        ]
        let sub = "↑ \(NetworkMonitor.format(monitor.upload)) · \(monitor.connectionType)" as NSString
        let subSize = sub.size(withAttributes: subAttrs)
        sub.draw(at: CGPoint(x: (size.width - subSize.width) / 2, y: 112), withAttributes: subAttrs)
    }

    private func setRenderState(_ value: String) {
        if renderState != value { renderState = value }
    }

    private func scheduleRetry() {
        guard !pendingRetry, isStarting || isActive else { return }
        pendingRetry = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            self.pendingRetry = false
            self.renderFrame()
        }
    }

    private static func pixelBuffer(from cgImage: CGImage, size: CGSize) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        // A pixel buffer that is not backed by an IOSurface can be shown
        // in the Simulator but renders as a black/empty frame on a real
        // device in AVSampleBufferDisplayLayer (and therefore in PiP).
        // The IOSurface backing is mandatory on hardware.
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault,
                                  Int(size.width), Int(size.height),
                                  kCVPixelFormatType_32BGRA,
                                  attrs as CFDictionary,
                                  &buffer) == kCVReturnSuccess,
              let pixelBuffer = buffer else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(pixelBuffer),
            width: Int(size.width), height: Int(size.height),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.draw(cgImage, in: CGRect(origin: .zero, size: size))
        return pixelBuffer
    }

    private static func sampleBuffer(from pixelBuffer: CVPixelBuffer,
                                     timebase: CMTimebase?) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &format
        ) == noErr, let format else { return nil }

        // PTS must be in the control timebase's timeline. The timebase
        // starts near zero; stamping frames with host-clock uptime
        // (hundreds of thousands of seconds) schedules them in the far
        // future and the PiP window freezes on a black/stale frame.
        let pts = timebase.map { CMTimebaseGetTime($0) }
            ?? CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 1),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        ) == noErr, let sample else { return nil }
        // Present on enqueue regardless of timebase arithmetic: this is
        // a 1fps status readout, not lip-sync video. Without it a
        // timebase/PTS mismatch leaves the window black.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0),
                                     to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}

extension PiPController: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        isActive = true
        isStarting = false
        lastError = nil
        lastRenderedText = ""
        renderFrame()
        startRendering()
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        isActive = false
        isStarting = false
        stopRendering()
        lastRenderedText = ""
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        isActive = false
        isStarting = false
        stopRendering()
        lastError = "悬浮窗启动失败：\(error.localizedDescription)"
    }
}

extension PiPController: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    setPlaying playing: Bool) {}
    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }
    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool { false }
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    skipByInterval skipInterval: CMTime,
                                    completion: @escaping () -> Void) { completion() }
}
