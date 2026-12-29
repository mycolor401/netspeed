import SwiftUI
import UIKit

final class PiPHostUIView: UIView {
    var controller: PiPController?
    override func layoutSubviews() {
        super.layoutSubviews()
        controller?.attach(to: self)
    }
}

struct PiPHostView: UIViewRepresentable {
    let controller: PiPController
    func makeUIView(context: Context) -> PiPHostUIView {
        let view = PiPHostUIView()
        view.backgroundColor = .black
        view.controller = controller
        view.layer.cornerRadius = 20
        view.clipsToBounds = true
        return view
    }
    func updateUIView(_ uiView: PiPHostUIView, context: Context) {
        // Called on every SwiftUI update (monitor publishes ~1x/s).
        // Attaching/rendering here caused layout-pass churn; layoutSubviews
        // handles geometry, this only keeps the controller reference fresh.
        uiView.controller = controller
    }
}

/// Liquid Glass card on iOS 26+ (incl. 27.3.1), material fallback below.
struct GlassCard: ViewModifier {
    var cornerRadius: CGFloat = 28
    var tint: Color? = nil

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if let tint {
                content.glassEffect(.regular.tint(tint.opacity(0.25)),
                                    in: .rect(cornerRadius: cornerRadius))
            } else {
                content.glassEffect(.regular,
                                    in: .rect(cornerRadius: cornerRadius))
            }
        } else {
            content
                .background(.ultraThinMaterial,
                            in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(.white.opacity(0.18), lineWidth: 1)
                )
        }
    }
}

extension View {
    func glassCard(cornerRadius: CGFloat = 28, tint: Color? = nil) -> some View {
        modifier(GlassCard(cornerRadius: cornerRadius, tint: tint))
    }

    /// Staggered fade-and-rise entrance for the glass cards.
    func entrance(_ appeared: Bool, delay: Double) -> some View {
        opacity(appeared ? 1 : 0)
            .offset(y: appeared ? 0 : 26)
            .scaleEffect(appeared ? 1 : 0.97)
            .animation(.spring(response: 0.55, dampingFraction: 0.82).delay(delay),
                       value: appeared)
    }
}

struct ContentView: View {
    @EnvironmentObject var monitor: NetworkMonitor
    @StateObject private var pip = PiPController()
    @State private var dragOffset: CGSize = .zero
    @State private var lastDragOffset: CGSize = .zero
    @State private var isDraggingPreview = false
    @State private var appeared = false
    @State private var modePulse = false
    @State private var lastDragEndedAt = Date.distantPast

    var body: some View {
        ZStack {
            background

            ScrollView {
                VStack(spacing: 22) {
                    header.entrance(appeared, delay: 0.00)
                    speedCard.entrance(appeared, delay: 0.07)
                    chartCard.entrance(appeared, delay: 0.14)
                    statsRow.entrance(appeared, delay: 0.21)
                    pipPreview.entrance(appeared, delay: 0.28)
                    toggleButton.entrance(appeared, delay: 0.35)
                    Text("开启后切到其他 App，网速小窗会悬浮显示，可拖动、双指缩放。\n免越狱下状态栏无法改，这是最接近安卓状态栏网速的方案。")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.65))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 28)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            pip.monitor = monitor
            appeared = true
        }
        .onChange(of: pip.mode) { _, _ in
            // Quick spring pulse on the preview when the mode flips.
            modePulse = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                modePulse = false
            }
        }
    }

    // MARK: - Background: colourful blobs so the glass has something to refract

    private var background: some View {
        ZStack {
            Color(red: 0.03, green: 0.04, blue: 0.10).ignoresSafeArea()
            Circle()
                .fill(Color.green.opacity(0.55))
                .frame(width: 340, height: 340)
                .blur(radius: 70)
                .offset(x: -90, y: -260)
            Circle()
                .fill(Color.cyan.opacity(0.50))
                .frame(width: 300, height: 300)
                .blur(radius: 70)
                .offset(x: 150, y: -60)
            Circle()
                .fill(Color.purple.opacity(0.45))
                .frame(width: 320, height: 320)
                .blur(radius: 80)
                .offset(x: -120, y: 330)
            Circle()
                .fill(Color.orange.opacity(0.35))
                .frame(width: 240, height: 240)
                .blur(radius: 70)
                .offset(x: 140, y: 280)
        }
        .ignoresSafeArea()
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: monitor.connectionType == "Wi-Fi" ? "wifi" : "antenna.radiowaves.left.and.right")
            Text(monitor.connectionType)
            Spacer()
            Text("实时网速")
                .foregroundStyle(.white.opacity(0.7))
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .glassCard(cornerRadius: 20)
    }

    private var speedCard: some View {
        VStack(spacing: 14) {
            VStack(spacing: 2) {
                Text("下载")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.green.opacity(0.9))
                Text(NetworkMonitor.format(monitor.download))
                    .font(.system(size: 56, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .contentTransition(.numericText())
                    .animation(.snappy, value: monitor.download)
            }
            Divider().overlay(.white.opacity(0.15))
            HStack {
                Label("上传", systemImage: "arrow.up")
                    .foregroundStyle(.orange)
                Spacer()
                Text(NetworkMonitor.format(monitor.upload))
                    .font(.title2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .contentTransition(.numericText())
                    .animation(.snappy, value: monitor.upload)
            }
            .font(.subheadline.weight(.medium))
        }
        .padding(24)
        .glassCard(cornerRadius: 32, tint: .green)
    }

    private var chartCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("最近 60 秒 · 下载")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.7))
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(Array(monitor.history.enumerated()), id: \.offset) { _, value in
                    let maxValue = max(monitor.history.max() ?? 1, 1)
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(LinearGradient(colors: [.green, .cyan],
                                             startPoint: .bottom, endPoint: .top))
                        .frame(width: 4, height: max(3, 64 * value / maxValue))
                }
            }
            .frame(height: 64)
            .animation(.snappy, value: monitor.history)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(cornerRadius: 28)
    }

    private var statsRow: some View {
        HStack(spacing: 14) {
            statCard(title: "本次下载", value: NetworkMonitor.formatTotal(monitor.sessionDown), color: .green)
            statCard(title: "本次上传", value: NetworkMonitor.formatTotal(monitor.sessionUp), color: .orange)
            statCard(title: "峰值", value: NetworkMonitor.format(monitor.peakDown), color: .cyan)
        }
    }

    private func statCard(title: String, value: String, color: Color) -> some View {
        VStack(spacing: 6) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(color)
            Text(value)
                .font(.footnote.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        .glassCard(cornerRadius: 22, tint: color)
    }

    private var pipPreview: some View {
        VStack(spacing: 10) {
            HStack {
                Text("悬浮窗预览")
                Spacer()
                Text(pip.mode.label)
                    .foregroundStyle(.green)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white.opacity(0.7))

            PiPHostView(controller: pip)
                .frame(width: pip.mode == .bar ? 220 : 260,
                       height: pip.mode == .bar ? 30 : 130)
                .animation(.spring(response: 0.35, dampingFraction: 0.8), value: pip.mode)
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(.white.opacity(isDraggingPreview ? 0.6 : 0.25),
                                      lineWidth: isDraggingPreview ? 2 : 1)
                )
                .shadow(color: .black.opacity(0.35),
                        radius: isDraggingPreview ? 26 : 18,
                        y: isDraggingPreview ? 14 : 8)
                .scaleEffect(isDraggingPreview ? 1.04 : (modePulse ? 0.96 : 1.0))
                .opacity(modePulse ? 0.75 : 1.0)
                .offset(dragOffset)
                .gesture(previewGesture)
                .animation(.spring(response: 0.32, dampingFraction: 0.65),
                           value: isDraggingPreview)
                .animation(.spring(response: 0.30, dampingFraction: 0.60),
                           value: modePulse)

            if let error = pip.lastError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red.opacity(0.9))
            }
            Text("图层：\(pip.renderState) · 已送帧 \(pip.enqueuedFrames)")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.45))
            Text("点按切换细长条 / 详细 / 简洁 · 长按拖动预览")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.55))
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .glassCard(cornerRadius: 28)
        .sensoryFeedback(.impact(weight: .medium), trigger: pip.mode)
        .sensoryFeedback(.impact(weight: .heavy), trigger: isDraggingPreview)
    }

    /// Tap = cycle bar/detailed/simple. Long-press then drag = move the preview,
    /// with haptic feedback the moment the long press engages.
    private var previewGesture: some Gesture {
        let tap = TapGesture().onEnded {
            // A long-press drag also ends with a tap on release; don't
            // cycle the mode right after dragging the preview.
            guard Date().timeIntervalSince(lastDragEndedAt) > 0.3 else { return }
            pip.monitor = monitor
            pip.toggleMode()
        }
        let longDrag = LongPressGesture(minimumDuration: 0.35)
            .sequenced(before: DragGesture())
            .onChanged { value in
                switch value {
                case .first(true):
                    if !isDraggingPreview { isDraggingPreview = true }
                case .second(true, let drag):
                    if let drag {
                        dragOffset = CGSize(
                            width: lastDragOffset.width + drag.translation.width,
                            height: lastDragOffset.height + drag.translation.height
                        )
                    }
                default:
                    break
                }
            }
            .onEnded { _ in
                if isDraggingPreview { lastDragEndedAt = Date() }
                isDraggingPreview = false
                lastDragOffset = dragOffset
            }
        // exclusively(before:) made the long press wait for the tap to
        // fail, which only happens on release/movement — long-press
        // effectively never engaged and the preview felt dead.
        return tap.simultaneously(with: longDrag)
    }

    @ViewBuilder
    private var toggleButton: some View {
        let label = Label(pip.isActive ? "关闭悬浮窗" : (pip.isStarting ? "正在开启…" : "开启悬浮网速窗"),
                          systemImage: pip.isActive ? "pip.exit" : "pip.enter")
            .font(.headline)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

        if #available(iOS 26.0, *) {
            Button {
                pip.monitor = monitor
                pip.toggle()
            } label: { label }
            .buttonStyle(.glassProminent)
            .tint(.green)
            .disabled(!pip.supported || pip.isStarting)
        } else {
            Button {
                pip.monitor = monitor
                pip.toggle()
            } label: { label }
            .buttonStyle(.borderedProminent)
            .tint(.green)
            .clipShape(Capsule())
            .disabled(!pip.supported || pip.isStarting)
        }
    }
}
