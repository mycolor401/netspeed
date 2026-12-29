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

    /// Render size per mode. Bar is 640x80 (8:1): wider ratios get
    /// letterboxed/clamped by the system PiP window, this stays a strip
    /// while remaining inside what PiP accepts.
    private var size: CGSize {
        mode == .bar ? CGSize(width: 640, height: 80) : CGSize(width: 320, height: 160)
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
            // Faux Liquid Glass: a PiP frame is just a bitmap, it cannot use
            // the real glassEffect material or refract the app underneath.
            // Fake it statically per frame: vertical translucent gradient
            // (lighter at the top, like light catching glass), a bright
            // top highlight line, and a hairline white border.
            let baseAlpha: CGFloat = mode == .bar ? 0.88 : 0.94
            let colors = [
                UIColor(red: 0.22, green: 0.36, blue: 0.52, alpha: baseAlpha).cgColor,
                UIColor(red: 0.10, green: 0.20, blue: 0.32, alpha: baseAlpha).cgColor,
                UIColor(red: 0.05, green: 0.12, blue: 0.20, alpha: baseAlpha).cgColor
            ] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                         colors: colors, locations: [0, 0.45, 1]) {
                ctx.cgContext.drawLinearGradient(
                    gradient,
                    start: .zero,
                    end: CGPoint(x: 0, y: size.height),
                    options: []
                )
            } else {
                UIColor.black.withAlphaComponent(0.9).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
            }
            // Top sheen: soft white wash fading out over the upper third.
            let sheen = [
                UIColor.white.withAlphaComponent(0.20).cgColor,
                UIColor.white.withAlphaComponent(0).cgColor
            ] as CFArray
            if let sheenGradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                              colors: sheen, locations: [0, 1]) {
                ctx.cgContext.saveGState()
                ctx.cgContext.clip(to: CGRect(x: 0, y: 0,
                                              width: size.width,
                                              height: size.height * 0.38))
                ctx.cgContext.drawLinearGradient(
                    sheenGradient,
                    start: .zero,
                    end: CGPoint(x: 0, y: size.height * 0.38),
                    options: []
                )
                ctx.cgContext.restoreGState()
            }
            // Hairline border + crisp top highlight, inset so the system
            // PiP corner rounding doesn't clip them away.
            let cornerRadius: CGFloat = mode == .bar ? 28 : 36
            let borderRect = CGRect(origin: .zero, size: size).insetBy(dx: 1.5, dy: 1.5)
            let border = UIBezierPath(roundedRect: borderRect, cornerRadius: cornerRadius)
            UIColor.white.withAlphaComponent(0.28).setStroke()
            border.lineWidth = 1.5
            border.stroke()
            let highlight = UIBezierPath()
            highlight.move(to: CGPoint(x: cornerRadius, y: 2))
            highlight.addLine(to: CGPoint(x: size.width - cornerRadius, y: 2))
            UIColor.white.withAlphaComponent(0.55).setStroke()
            highlight.lineWidth = 2
            highlight.lineCapStyle = .round
            highlight.stroke()
            let downAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 44, weight: .semibold),
                .foregroundColor: UIColor.systemGreen
            ]
            let upAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 36, weight: .regular),
                .foregroundColor: UIColor.systemOrange
            ]
            if mode == .bar {
                // One line, vertically centred: ↓ green, ↑ orange.
                let barDown: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: 38, weight: .semibold),
                    .foregroundColor: UIColor.systemGreen
                ]
                let barUp: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: 38, weight: .regular),
                    .foregroundColor: UIColor.systemOrange
                ]
                let d = downText as NSString
                let u = upText as NSString
                let gap: CGFloat = 36
                let total = d.size(withAttributes: barDown).width + gap
                    + u.size(withAttributes: barUp).width
                let x = max(16, (size.width - total) / 2)
                let y = (size.height - d.size(withAttributes: barDown).height) / 2
                d.draw(at: CGPoint(x: x, y: y), withAttributes: barDown)
                u.draw(at: CGPoint(x: x + d.size(withAttributes: barDown).width + gap, y: y),
                       withAttributes: barUp)
            } else if mode == .detailed {
                (downText as NSString).draw(at: CGPoint(x: 24, y: 18), withAttributes: downAttrs)
                (upText as NSString).draw(at: CGPoint(x: 24, y: 76), withAttributes: upAttrs)
                let detailAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 20, weight: .medium),
                    .foregroundColor: UIColor.white.withAlphaComponent(0.75)
                ]
                let detail = "\(monitor.connectionType) · 本次 ↓\(NetworkMonitor.formatTotal(monitor.sessionDown))"
                (detail as NSString).draw(at: CGPoint(x: 24, y: 126), withAttributes: detailAttrs)
            } else {
                // Simple mode: one big download number, centred.
                let bigAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: 56, weight: .bold),
                    .foregroundColor: UIColor.systemGreen
                ]
                let text = downText as NSString
                let textSize = text.size(withAttributes: bigAttrs)
                text.draw(at: CGPoint(x: (size.width - textSize.width) / 2,
                                      y: (size.height - textSize.height) / 2),
                          withAttributes: bigAttrs)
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
