import Foundation
import Network
import Darwin

final class NetworkMonitor: ObservableObject {
    @Published var download: Double = 0   // bytes/s
    @Published var upload: Double = 0
    @Published var connectionType: String = "检测中"
    @Published var history: [Double] = [] // download history, last 60s
    @Published var sessionDown: UInt64 = 0
    @Published var sessionUp: UInt64 = 0
    @Published var peakDown: Double = 0

    private var timer: Timer?
    private var last: (down: UInt64, up: UInt64, time: Date)?
    private let pathMonitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "netspeed.path")

    func start() {
        guard timer == nil else { return }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let type: String
            if path.usesInterfaceType(.wifi) { type = "Wi-Fi" }
            else if path.usesInterfaceType(.cellular) { type = "蜂窝数据" }
            else if path.status == .satisfied { type = "已连接" }
            else { type = "无网络" }
            DispatchQueue.main.async { self?.connectionType = type }
        }
        pathMonitor.start(queue: queue)

        tick()
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 0.25 // let the system coalesce wakeups
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        let now = Date()
        let counters = Self.interfaceCounters()
        defer { last = (counters.down, counters.up, now) }
        guard let prev = last else { return }
        let dt = now.timeIntervalSince(prev.time)
        guard dt > 0.2 else { return }
        // Counters wrap/reset on reboot or interface reset; clamp negatives to 0.
        let dDown = counters.down >= prev.down ? counters.down - prev.down : 0
        let dUp = counters.up >= prev.up ? counters.up - prev.up : 0
        // Interface switches (Wi-Fi <-> cellular) can make counters jump
        // by gigabytes in one tick; clamp implausible rates to 0 rather
        // than flashing an absurd number / poisoning the peak.
        let rawDown = Double(dDown) / dt
        let rawUp = Double(dUp) / dt
        download = rawDown > 10_000_000_000 ? 0 : rawDown
        upload = rawUp > 10_000_000_000 ? 0 : rawUp
        sessionDown += dDown
        sessionUp += dUp
        peakDown = max(peakDown, download)
        history.append(download)
        if history.count > 60 { history.removeFirst(history.count - 60) }
    }

    /// Sum byte counters of physical interfaces (en0 Wi-Fi, pdp_ip* cellular).
    /// Excludes loopback, VPN tunnels (utun) and AirDrop (awdl/llw) to avoid double counting.
    static func interfaceCounters() -> (down: UInt64, up: UInt64) {
        var down: UInt64 = 0
        var up: UInt64 = 0
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return (0, 0) }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let name = String(cString: cur.pointee.ifa_name)
            if name.hasPrefix("en") || name.hasPrefix("pdp_ip") {
                if let data = cur.pointee.ifa_data {
                    let ifData = data.assumingMemoryBound(to: if_data.self).pointee
                    down += UInt64(ifData.ifi_ibytes)
                    up += UInt64(ifData.ifi_obytes)
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return (down, up)
    }

    static func format(_ bytesPerSecond: Double) -> String {
        let units = ["B/s", "KB/s", "MB/s", "GB/s"]
        var value = bytesPerSecond
        var i = 0
        while value >= 1024 && i < units.count - 1 {
            value /= 1024
            i += 1
        }
        if i == 0 { return String(format: "%.0f %@", value, units[i]) }
        return String(format: value >= 100 ? "%.0f %@" : "%.1f %@", value, units[i])
    }

    static func formatTotal(_ bytes: UInt64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(bytes)
        var i = 0
        while value >= 1024 && i < units.count - 1 {
            value /= 1024
            i += 1
        }
        return String(format: "%.2f %@", value, units[i])
    }
}
