import SwiftUI
import AppKit
import Combine
import Darwin
import IOKit
import ServiceManagement

// MARK: - Models & Enums

enum RAMDisplayMode: String, CaseIterable, Identifiable {
    case percent = "percent"
    case gigabytes = "gb"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .percent: return "Percentage (%)"
        case .gigabytes: return "Gigabytes (GB)"
        }
    }
}

enum FanMode: String, CaseIterable, Identifiable {
    case auto = "auto"
    case customCurve = "curve"
    case fullBlast = "full"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "Auto (macOS)"
        case .customCurve: return "Custom Curve"
        case .fullBlast: return "Full Blast"
        }
    }
}

enum FanWriteResult: Equatable {
    case success
    case needsHelper
    case noFans
    case failed
}

struct FanInfo: Identifiable, Equatable {
    let id: Int
    let currentRPM: Double
    let minRPM: Double
    let maxRPM: Double

    var percent: Double {
        guard maxRPM > minRPM else { return 0 }
        return min(100, max(0, ((currentRPM - minRPM) / (maxRPM - minRPM)) * 100))
    }
}

struct FanCurvePoint: Identifiable, Codable, Equatable {
    let id: Int
    var tempC: Double
    var percent: Double

    static let aggressivePreset: [FanCurvePoint] = [
        FanCurvePoint(id: 0, tempC: 40, percent: 30),
        FanCurvePoint(id: 1, tempC: 55, percent: 55),
        FanCurvePoint(id: 2, tempC: 70, percent: 85),
        FanCurvePoint(id: 3, tempC: 82, percent: 100)
    ]

    static let balancedPreset: [FanCurvePoint] = [
        FanCurvePoint(id: 0, tempC: 50, percent: 20),
        FanCurvePoint(id: 1, tempC: 65, percent: 45),
        FanCurvePoint(id: 2, tempC: 80, percent: 75),
        FanCurvePoint(id: 3, tempC: 90, percent: 100)
    ]

    static let silentPreset: [FanCurvePoint] = [
        FanCurvePoint(id: 0, tempC: 55, percent: 0),
        FanCurvePoint(id: 1, tempC: 70, percent: 30),
        FanCurvePoint(id: 2, tempC: 82, percent: 65),
        FanCurvePoint(id: 3, tempC: 92, percent: 100)
    ]
}

// MARK: - Privileged Fan Helper Bridge (0 MB idle RAM)

enum FanHelperManager {
    nonisolated static let installDir = "/Library/Application Support/ChipPower"
    nonisolated static let installedPath = "/Library/Application Support/ChipPower/chippower-fan"

    nonisolated static func bundledHelperURL() -> URL? {
        Bundle.main.url(forAuxiliaryExecutable: "chippower-fan")
    }

    nonisolated static func isInstalled() -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: installedPath),
              let attrs = try? fm.attributesOfItem(atPath: installedPath),
              let owner = attrs[.ownerAccountID] as? NSNumber,
              let perms = attrs[.posixPermissions] as? NSNumber else {
            return false
        }
        return owner.intValue == 0 && (perms.intValue & 0o4000) != 0
    }

    nonisolated private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    nonisolated private static func runAdminShell(_ shellCmd: String) -> (ok: Bool, error: String?) {
        let escaped = shellCmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]

        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = Pipe()

        do {
            try proc.run()
            proc.waitUntilExit()
            if proc.terminationStatus == 0 {
                return (true, nil)
            }
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (false, errText)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    nonisolated static func installHelper() -> (ok: Bool, error: String?) {
        guard let bundled = bundledHelperURL() else {
            return (false, "Bundled chippower-fan binary not found. Check the Copy Files build phase in Xcode.")
        }
        let cmd = "/bin/mkdir -p \(shellQuote(installDir)) && " +
                  "/bin/cp -f \(shellQuote(bundled.path)) \(shellQuote(installedPath)) && " +
                  "/usr/sbin/chown root:wheel \(shellQuote(installedPath)) && " +
                  "/bin/chmod 4755 \(shellQuote(installedPath))"
        return runAdminShell(cmd)
    }

    nonisolated static func uninstallHelper() -> (ok: Bool, error: String?) {
        if isInstalled() {
            _ = runHelper(arguments: ["auto"])
        }
        let cmd = "/bin/rm -rf \(shellQuote(installDir))"
        return runAdminShell(cmd)
    }

    nonisolated static func runHelper(arguments: [String]) -> FanWriteResult {
        guard isInstalled() else { return .needsHelper }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: installedPath)
        proc.arguments = arguments
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()

        do {
            try proc.run()
            proc.waitUntilExit()
            switch proc.terminationStatus {
            case 0: return .success
            case 2: return .noFans
            case 3: return .needsHelper
            default: return .failed
            }
        } catch {
            return .failed
        }
    }

    nonisolated static func setFanPercent(_ percent: Double) -> FanWriteResult {
        let formatted = String(format: "%.1f", min(100, max(0, percent)))
        return runHelper(arguments: ["set", formatted])
    }

    nonisolated static func restoreAuto() -> FanWriteResult {
        runHelper(arguments: ["auto"])
    }
}

// MARK: - Direct AppleSMC Reader (Power + Chip Temp + Fan RPM, no sudo)

final class SMCReader {
    nonisolated(unsafe) private var conn: io_connect_t = 0
    private var cpuTempKeys: [String] = []

    private struct SMCVersion {
        var major: UInt8 = 0
        var minor: UInt8 = 0
        var build: UInt8 = 0
        var reserved: UInt8 = 0
        var release: UInt16 = 0
    }

    private struct SMCPLimitData {
        var version: UInt16 = 0
        var length: UInt16 = 0
        var cpuPLimit: UInt32 = 0
        var gpuPLimit: UInt32 = 0
        var memPLimit: UInt32 = 0
    }

    private struct SMCKeyInfo {
        var dataSize: UInt32 = 0
        var dataType: UInt32 = 0
        var dataAttributes: UInt8 = 0
        var padding0: UInt8 = 0
        var padding1: UInt8 = 0
        var padding2: UInt8 = 0
    }

    private typealias SMCBytes = (
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
    )

    private struct SMCKeyData {
        var key: UInt32 = 0
        var vers = SMCVersion()
        var pLimitData = SMCPLimitData()
        var keyInfo = SMCKeyInfo()
        var result: UInt8 = 0
        var status: UInt8 = 0
        var data8: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: SMCBytes = (
            0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,
            0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0
        )
    }

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &conn) == kIOReturnSuccess else {
            return nil
        }
        self.cpuTempKeys = discoverCPUTempKeys()
    }

    deinit {
        if conn != 0 { IOServiceClose(conn) }
    }

    private func fourCC(_ s: String) -> UInt32 {
        s.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private func call(_ input: inout SMCKeyData) -> (kr: kern_return_t, out: SMCKeyData) {
        var output = SMCKeyData()
        var outputSize = MemoryLayout<SMCKeyData>.stride
        let kr = IOConnectCallStructMethod(
            conn, 2, &input, MemoryLayout<SMCKeyData>.stride, &output, &outputSize
        )
        return (kr, output)
    }

    private func readKeyInfo(key: String) -> SMCKeyInfo? {
        var infoIn = SMCKeyData()
        infoIn.key = fourCC(key)
        infoIn.data8 = 9 // kSMCGetKeyInfo
        let res = call(&infoIn)
        guard res.kr == kIOReturnSuccess, res.out.result == 0, res.out.keyInfo.dataSize > 0 else {
            return nil
        }
        return res.out.keyInfo
    }

    private func readRaw(key: String) -> (dataType: UInt32, dataSize: UInt32, bytes: SMCBytes)? {
        guard let info = readKeyInfo(key: key) else { return nil }
        var readIn = SMCKeyData()
        readIn.key = fourCC(key)
        readIn.keyInfo.dataSize = info.dataSize
        readIn.data8 = 5 // kSMCReadKey
        let res = call(&readIn)
        guard res.kr == kIOReturnSuccess, res.out.result == 0 else { return nil }
        return (info.dataType, info.dataSize, res.out.bytes)
    }

    func readValue(key: String) -> Double? {
        guard let raw = readRaw(key: key) else { return nil }
        let b = raw.bytes

        if raw.dataType == fourCC("flt ") && raw.dataSize == 4 {
            let bits = UInt32(b.0) | (UInt32(b.1) << 8) | (UInt32(b.2) << 16) | (UInt32(b.3) << 24)
            let val = Double(Float(bitPattern: bits))
            return val.isFinite && val >= 0 ? val : nil
        }
        if raw.dataType == fourCC("sp78") && raw.dataSize == 2 {
            let signed = Int16(bitPattern: (UInt16(b.0) << 8) | UInt16(b.1))
            return Double(signed) / 256.0
        }
        if raw.dataType == fourCC("fpe2") && raw.dataSize == 2 {
            let rawInt = (UInt16(b.0) << 8) | UInt16(b.1)
            return Double(rawInt) / 4.0
        }
        if raw.dataType == fourCC("ui8 ") && raw.dataSize == 1 {
            return Double(b.0)
        }
        return nil
    }

    private func readKeyCount() -> UInt32 {
        guard let raw = readRaw(key: "#KEY"), raw.dataSize == 4 else { return 0 }
        let b = raw.bytes
        return (UInt32(b.0) << 24) | (UInt32(b.1) << 16) | (UInt32(b.2) << 8) | UInt32(b.3)
    }

    private func keyName(at index: UInt32) -> String? {
        var input = SMCKeyData()
        input.data8 = 8 // kSMCGetKeyFromIndex
        input.data32 = index
        let res = call(&input)
        guard res.kr == kIOReturnSuccess, res.out.result == 0 else { return nil }
        let k = res.out.key
        let chars: [UInt8] = [
            UInt8((k >> 24) & 0xFF),
            UInt8((k >> 16) & 0xFF),
            UInt8((k >> 8) & 0xFF),
            UInt8(k & 0xFF)
        ]
        return String(bytes: chars, encoding: .ascii)
    }

    private func discoverCPUTempKeys() -> [String] {
        var found: [String] = []
        let count = min(readKeyCount(), 4096)

        if count > 0 {
            for i in 0..<count {
                guard let name = keyName(at: i) else { continue }
                if name.hasPrefix("Tp") || name.hasPrefix("Te") || name.hasPrefix("Tf") {
                    if let temp = readValue(key: name), temp >= 15.0, temp <= 115.0 {
                        found.append(name)
                    }
                }
            }
        }

        if found.isEmpty {
            let fallback = ["Tp09", "Tp0T", "Tp01", "Tp05", "Tp1h", "Tp1t", "Te05", "Te0S", "Tf04", "TC0P"]
            found = fallback.filter {
                guard let t = readValue(key: $0) else { return false }
                return t >= 15.0 && t <= 115.0
            }
        }
        return found
    }

    func readSystemWatts() -> Double? {
        readValue(key: "PSTR") ?? readValue(key: "PDTR")
    }

    func readChipTempCelsius() -> Double? {
        let temps = cpuTempKeys.compactMap { key -> Double? in
            guard let t = readValue(key: key), t >= 15.0, t <= 115.0 else { return nil }
            return t
        }
        guard !temps.isEmpty else { return nil }
        return temps.reduce(0, +) / Double(temps.count)
    }

    func readFans() -> [FanInfo] {
        guard let countVal = readValue(key: "FNum") else { return [] }
        let count = min(max(0, Int(countVal)), 4)
        guard count > 0 else { return [] }

        var results: [FanInfo] = []
        for i in 0..<count {
            let current = readValue(key: "F\(i)Ac") ?? 0
            let minRPM = readValue(key: "F\(i)Mn") ?? 0
            let maxRPM = readValue(key: "F\(i)Mx") ?? 6000
            results.append(FanInfo(id: i, currentRPM: current, minRPM: minRPM, maxRPM: maxRPM))
        }
        return results
    }
}

// MARK: - Native CPU, RAM, and GPU Usage Reader

final class SystemStatsReader {
    private var prevCPU = host_cpu_load_info_data_t()
    private var hasPrevCPU = false

    func readCPUUsage() -> Double? {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        defer {
            prevCPU = info
            hasPrevCPU = true
        }
        guard hasPrevCPU else { return nil }

        let user = Double(info.cpu_ticks.0 &- prevCPU.cpu_ticks.0)
        let sys  = Double(info.cpu_ticks.1 &- prevCPU.cpu_ticks.1)
        let idle = Double(info.cpu_ticks.2 &- prevCPU.cpu_ticks.2)
        let nice = Double(info.cpu_ticks.3 &- prevCPU.cpu_ticks.3)
        let total = user + sys + idle + nice
        guard total > 0 else { return 0 }
        return ((user + sys + nice) / total) * 100.0
    }

    func readRAMUsage() -> (percent: Double, usedGB: Double, totalGB: Double)? {
        var info = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }

        let pageSize = UInt64(getpagesize())
        let appPages = info.internal_page_count > info.purgeable_count
            ? UInt64(info.internal_page_count - info.purgeable_count)
            : 0
        let wiredPages = UInt64(info.wire_count)
        let compressedPages = UInt64(info.compressor_page_count)

        let usedBytes = (appPages + wiredPages + compressedPages) * pageSize
        let totalBytes = ProcessInfo.processInfo.physicalMemory
        guard totalBytes > 0 else { return nil }

        let percent = min(100.0, (Double(usedBytes) / Double(totalBytes)) * 100.0)
        let gb = 1_073_741_824.0
        return (percent, Double(usedBytes) / gb, Double(totalBytes) / gb)
    }

    func readGPUUsage() -> Double? {
        var iterator: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator
        )
        guard kr == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let prop = IORegistryEntryCreateCFProperty(
                service,
                "PerformanceStatistics" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? [String: Any] else { continue }

            if let util = prop["Device Utilization %"] as? NSNumber {
                return util.doubleValue
            }
            if let util = prop["Renderer Utilization %"] as? NSNumber {
                return util.doubleValue
            }
        }
        return nil
    }
}

// MARK: - Live System Monitor

@MainActor
class SystemMonitor: ObservableObject {
    @Published var cpuPercent: Double? = nil
    @Published var ramPercent: Double? = nil
    @Published var ramUsedGB: Double? = nil
    @Published var ramTotalGB: Double? = nil
    @Published var gpuPercent: Double? = nil
    @Published var systemWatts: Double? = nil
    @Published var chipTempC: Double? = nil
    @Published var thermalState: ProcessInfo.ThermalState = .nominal
    @Published var fans: [FanInfo] = []

    @Published var isHelperInstalled: Bool = FanHelperManager.isInstalled()
    @Published var isInstallingHelper: Bool = false
    @Published var helperMessage: String? = nil

    @Published var refreshInterval: Double {
        didSet {
            UserDefaults.standard.set(refreshInterval, forKey: "refreshInterval")
            restartPolling()
        }
    }

    @Published var fanMode: FanMode {
        didSet {
            UserDefaults.standard.set(fanMode.rawValue, forKey: "fanMode")
            applyFanControl(force: true)
        }
    }

    @Published var curvePoints: [FanCurvePoint] {
        didSet {
            if let data = try? JSONEncoder().encode(curvePoints) {
                UserDefaults.standard.set(data, forKey: "fanCurvePoints")
            }
            if fanMode == .customCurve {
                applyFanControl(force: true)
            }
        }
    }

    @Published var fanWriteStatus: FanWriteResult? = nil
    @Published var computedTargetPercent: Double? = nil

    private var pollingTask: Task<Void, Never>?
    private var lifecycleTask: Task<Void, Never>?
    private var fanWriteTask: Task<Void, Never>?
    private var lastSentMode: FanMode = .auto
    private var lastSentPercent: Double? = nil
    private var lastSentDate: Date = .distantPast

    private let smc = SMCReader()
    private let stats = SystemStatsReader()

    init() {
        let savedInterval = UserDefaults.standard.double(forKey: "refreshInterval")
        self.refreshInterval = savedInterval >= 0.5 ? savedInterval : 1.5

        let savedMode = UserDefaults.standard.string(forKey: "fanMode")
        self.fanMode = FanMode(rawValue: savedMode ?? "") ?? .auto

        if let data = UserDefaults.standard.data(forKey: "fanCurvePoints"),
           let decoded = try? JSONDecoder().decode([FanCurvePoint].self, from: data),
           decoded.count == 4 {
            self.curvePoints = decoded
        } else {
            self.curvePoints = FanCurvePoint.aggressivePreset
        }

        _ = stats.readCPUUsage()
        startPolling()
        observeSleepAndQuit()
    }

    deinit {
        pollingTask?.cancel()
        lifecycleTask?.cancel()
        fanWriteTask?.cancel()
    }

    func restartPolling() {
        pollingTask?.cancel()
        startPolling()
    }

    private func startPolling() {
        pollingTask = Task {
            while !Task.isCancelled {
                self.cpuPercent = stats.readCPUUsage()
                if let ram = stats.readRAMUsage() {
                    self.ramPercent = ram.percent
                    self.ramUsedGB = ram.usedGB
                    self.ramTotalGB = ram.totalGB
                }
                self.gpuPercent = stats.readGPUUsage()
                self.systemWatts = smc?.readSystemWatts()
                self.chipTempC = smc?.readChipTempCelsius()
                self.thermalState = ProcessInfo.processInfo.thermalState
                self.fans = smc?.readFans() ?? []

                applyFanControl(force: false)

                let interval = max(0.5, self.refreshInterval)
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    private func observeSleepAndQuit() {
        lifecycleTask = Task {
            async let sleepWatch: Void = {
                for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.willSleepNotification) {
                    if await self.fanMode != .auto && FanHelperManager.isInstalled() {
                        _ = FanHelperManager.restoreAuto()
                    }
                }
            }()
            async let quitWatch: Void = {
                for await _ in NotificationCenter.default.notifications(named: NSApplication.willTerminateNotification) {
                    if await self.fanMode != .auto && FanHelperManager.isInstalled() {
                        _ = FanHelperManager.restoreAuto()
                    }
                }
            }()
            _ = await (sleepWatch, quitWatch)
        }
    }

    func installFanHelper() {
        guard !isInstallingHelper else { return }
        isInstallingHelper = true
        helperMessage = nil

        Task {
            let result = await Task.detached(priority: .userInitiated) {
                FanHelperManager.installHelper()
            }.value

            self.isInstallingHelper = false
            self.isHelperInstalled = FanHelperManager.isInstalled()

            if result.ok && self.isHelperInstalled {
                self.helperMessage = nil
                self.applyFanControl(force: true)
            } else if let err = result.error, !err.localizedCaseInsensitiveContains("cancel") {
                self.helperMessage = err
            }
        }
    }

    func uninstallFanHelper() {
        guard !isInstallingHelper else { return }
        isInstallingHelper = true
        helperMessage = nil

        Task {
            let result = await Task.detached(priority: .userInitiated) {
                FanHelperManager.uninstallHelper()
            }.value

            self.isInstallingHelper = false
            self.isHelperInstalled = FanHelperManager.isInstalled()
            if result.ok {
                self.fanMode = .auto
                self.fanWriteStatus = nil
                self.helperMessage = nil
            } else if let err = result.error, !err.localizedCaseInsensitiveContains("cancel") {
                self.helperMessage = err
            }
        }
    }

    func evaluateCurvePercent(for tempC: Double) -> Double {
        let sorted = curvePoints.sorted { $0.tempC < $1.tempC }
        guard let first = sorted.first, let last = sorted.last else { return 50 }
        if tempC >= 92 { return 100 } // Built-in thermal safety floor
        if tempC <= first.tempC { return first.percent }
        if tempC >= last.tempC { return last.percent }

        for i in 0..<(sorted.count - 1) {
            let p1 = sorted[i]
            let p2 = sorted[i + 1]
            if tempC >= p1.tempC && tempC <= p2.tempC {
                let span = max(0.1, p2.tempC - p1.tempC)
                let t = (tempC - p1.tempC) / span
                return p1.percent + t * (p2.percent - p1.percent)
            }
        }
        return last.percent
    }

    func applyFanControl(force: Bool) {
        if fans.isEmpty {
            fanWriteStatus = fanMode == .auto ? nil : .noFans
            computedTargetPercent = nil
            return
        }

        switch fanMode {
        case .auto:
            computedTargetPercent = nil
            fanWriteStatus = nil
            if (force || lastSentMode != .auto) && isHelperInstalled {
                lastSentMode = .auto
                lastSentPercent = nil
                lastSentDate = Date()
                fanWriteTask?.cancel()
                fanWriteTask = Task {
                    _ = await Task.detached(priority: .utility) {
                        FanHelperManager.restoreAuto()
                    }.value
                }
            }

        case .fullBlast, .customCurve:
            let targetPct: Double = (fanMode == .fullBlast)
                ? 100.0
                : evaluateCurvePercent(for: chipTempC ?? 50.0)
            computedTargetPercent = targetPct

            guard isHelperInstalled else {
                fanWriteStatus = .needsHelper
                return
            }

            let changed = lastSentMode != fanMode
                || lastSentPercent == nil
                || abs(targetPct - (lastSentPercent ?? -100)) >= 1.0
                || Date().timeIntervalSince(lastSentDate) >= 10.0

            guard force || changed else { return }

            lastSentMode = fanMode
            lastSentPercent = targetPct
            lastSentDate = Date()

            fanWriteTask?.cancel()
            fanWriteTask = Task {
                let status = await Task.detached(priority: .utility) {
                    FanHelperManager.setFanPercent(targetPct)
                }.value
                if !Task.isCancelled {
                    self.fanWriteStatus = status
                    if status == .needsHelper {
                        self.isHelperInstalled = FanHelperManager.isInstalled()
                    }
                }
            }
        }
    }

    func formatTemp(_ celsius: Double?, useFahrenheit: Bool, decimals: Int = 0) -> String {
        guard let c = celsius else { return useFahrenheit ? "--°F" : "--°C" }
        let value = useFahrenheit ? (c * 9.0 / 5.0 + 32.0) : c
        let unit = useFahrenheit ? "°F" : "°C"
        return String(format: "%.\(decimals)f%@", value, unit)
    }

    func formatRPMShort(_ rpm: Double) -> String {
        if rpm >= 1000 {
            return String(format: "%.1fk", rpm / 1000.0)
        }
        return String(format: "%.0f", rpm)
    }
}

// MARK: - App Entry Point

@main
struct ChipPowerApp: App {
    @StateObject private var monitor = SystemMonitor()

    @AppStorage("showCPU") private var showCPU = true
    @AppStorage("showRAM") private var showRAM = true
    @AppStorage("showGPU") private var showGPU = true
    @AppStorage("showPower") private var showPower = true
    @AppStorage("showTemp") private var showTemp = true
    @AppStorage("showFan") private var showFan = false
    @AppStorage("useFahrenheit") private var useFahrenheit = false
    @AppStorage("ramDisplayMode") private var ramDisplayModeRaw = RAMDisplayMode.percent.rawValue

    private var ramDisplayMode: RAMDisplayMode {
        RAMDisplayMode(rawValue: ramDisplayModeRaw) ?? .percent
    }

    var body: some Scene {
        MenuBarExtra {
            ChipPowerPopover(
                monitor: monitor,
                useFahrenheit: useFahrenheit
            )
        } label: {
            let items = activeMenuBarItems()
            let tempText = showTemp
                ? monitor.formatTemp(monitor.chipTempC, useFahrenheit: useFahrenheit, decimals: 0)
                : nil

            if items.isEmpty && tempText == nil {
                Image(systemName: "bolt.fill")
            } else {
                Image(nsImage: renderMenuBarStrip(items: items, tempText: tempText))
            }
        }
        .menuBarExtraStyle(.window)

        Window("ChipPower", id: "dashboard") {
            DashboardView(
                monitor: monitor,
                showCPU: $showCPU,
                showRAM: $showRAM,
                showGPU: $showGPU,
                showPower: $showPower,
                showTemp: $showTemp,
                showFan: $showFan,
                useFahrenheit: $useFahrenheit,
                ramDisplayModeRaw: $ramDisplayModeRaw
            )
        }
        .defaultLaunchBehavior(.suppressed)
        .windowResizability(.contentSize)
    }

    private func activeMenuBarItems() -> [(title: String, value: String)] {
        var items: [(title: String, value: String)] = []
        if showCPU {
            items.append(("CPU", monitor.cpuPercent.map { String(format: "%.0f%%", $0) } ?? "--"))
        }
        if showRAM {
            let ramText: String
            switch ramDisplayMode {
            case .percent:
                ramText = monitor.ramPercent.map { String(format: "%.0f%%", $0) } ?? "--"
            case .gigabytes:
                ramText = monitor.ramUsedGB.map { String(format: "%.1fG", $0) } ?? "--"
            }
            items.append(("RAM", ramText))
        }
        if showGPU {
            items.append(("GPU", monitor.gpuPercent.map { String(format: "%.0f%%", $0) } ?? "--"))
        }
        if showPower {
            items.append(("PWR", monitor.systemWatts.map { String(format: "%.1fW", $0) } ?? "--"))
        }
        if showFan, let primaryFan = monitor.fans.first {
            items.append(("FAN", monitor.formatRPMShort(primaryFan.currentRPM)))
        }
        return items
    }

    func renderMenuBarStrip(items: [(title: String, value: String)], tempText: String?) -> NSImage {
        let colWidth: CGFloat = 42
        let spacing: CGFloat = 6

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 8, weight: .medium),
            .foregroundColor: NSColor.labelColor
        ]
        let valueAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .bold),
            .foregroundColor: NSColor.labelColor
        ]
        let tempAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: NSColor.labelColor
        ]

        let tempWidth: CGFloat = tempText.map {
            ceil(NSString(string: $0).size(withAttributes: tempAttrs).width) + 2
        } ?? 0

        let itemsWidth: CGFloat = items.isEmpty
            ? 0
            : CGFloat(items.count) * colWidth + CGFloat(items.count - 1) * spacing
        let gapBeforeTemp: CGFloat = (!items.isEmpty && tempText != nil) ? spacing : 0
        let totalWidth = itemsWidth + gapBeforeTemp + tempWidth
        let size = NSSize(width: max(1, totalWidth), height: 22)

        let image = NSImage(size: size, flipped: false) { _ in
            for (index, item) in items.enumerated() {
                let x = CGFloat(index) * (colWidth + spacing)
                NSString(string: item.title).draw(at: NSPoint(x: x, y: 11), withAttributes: titleAttrs)
                NSString(string: item.value).draw(at: NSPoint(x: x, y: 0), withAttributes: valueAttrs)
            }

            if let tempText {
                let tempX = itemsWidth + gapBeforeTemp
                NSString(string: tempText).draw(at: NSPoint(x: tempX, y: 4), withAttributes: tempAttrs)
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}

// MARK: - Traffic-Light Thermal Indicator

struct ThermalTrafficLight: View {
    let state: ProcessInfo.ThermalState

    private var tooltipText: String {
        switch state {
        case .nominal: return "Thermal Status: Cool"
        case .fair: return "Thermal Status: Warm"
        case .serious: return "Thermal Status: Hot (Throttling)"
        case .critical: return "Thermal Status: Critical"
        @unknown default: return "Thermal Status"
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(state == .nominal ? Color.green : Color.green.opacity(0.18))
                .frame(width: 8, height: 8)
                .shadow(color: state == .nominal ? .green.opacity(0.6) : .clear, radius: 3)

            Circle()
                .fill(state == .fair ? Color.yellow : Color.yellow.opacity(0.18))
                .frame(width: 8, height: 8)
                .shadow(color: state == .fair ? .yellow.opacity(0.6) : .clear, radius: 3)

            Circle()
                .fill((state == .serious || state == .critical) ? Color.red : Color.red.opacity(0.18))
                .frame(width: 8, height: 8)
                .shadow(color: (state == .serious || state == .critical) ? .red.opacity(0.75) : .clear, radius: state == .critical ? 5 : 3)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(Capsule().fill(Color.primary.opacity(0.08)))
        .help(tooltipText)
    }
}

// MARK: - Clean Menu Bar Popover

struct ChipPowerPopover: View {
    @ObservedObject var monitor: SystemMonitor
    let useFahrenheit: Bool

    @Environment(\.openWindow) private var openWindow
    @State private var isHoveringDashboard = false
    @State private var isHoveringQuit = false

    private var ramSummary: String {
        if let used = monitor.ramUsedGB, let total = monitor.ramTotalGB, let pct = monitor.ramPercent {
            return String(format: "%.1f / %.0f GB (%.0f%%)", used, total, pct)
        }
        return "--"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("ChipPower")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                ThermalTrafficLight(state: monitor.thermalState)
            }

            Divider()

            VStack(spacing: 6) {
                statRow("CPU", monitor.cpuPercent.map { String(format: "%.0f%%", $0) } ?? "--")
                statRow("RAM", ramSummary)
                statRow("GPU", monitor.gpuPercent.map { String(format: "%.0f%%", $0) } ?? "--")
                statRow("Power", monitor.systemWatts.map { String(format: "%.1f W", $0) } ?? "--")
                statRow("Chip Temp", monitor.formatTemp(monitor.chipTempC, useFahrenheit: useFahrenheit, decimals: 1))

                if !monitor.fans.isEmpty {
                    ForEach(monitor.fans) { fan in
                        let label = monitor.fans.count == 1 ? "Fan" : "Fan \(fan.id + 1)"
                        statRow(label, String(format: "%.0f RPM", fan.currentRPM))
                    }
                }
            }

            Divider()

            VStack(spacing: 2) {
                Button {
                    openWindow(id: "dashboard")
                    NSApp.activate()
                } label: {
                    HStack {
                        Image(systemName: "slider.horizontal.3")
                        Text("Open Dashboard…")
                        Spacer()
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(isHoveringDashboard ? Color.primary.opacity(0.1) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { isHoveringDashboard = $0 }

                Button {
                    NSApplication.shared.terminate(nil)
                } label: {
                    HStack {
                        Image(systemName: "power")
                        Text("Quit ChipPower")
                        Spacer()
                        Text("⌘Q")
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(isHoveringQuit ? Color.primary.opacity(0.1) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut("q")
                .onHover { isHoveringQuit = $0 }
            }
        }
        .padding(14)
        .frame(width: 245)
    }

    private func statRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .monospacedDigit()
                .fontWeight(.medium)
        }
        .font(.system(size: 13))
    }
}

// MARK: - Dedicated Dashboard App Window

enum DashboardTab: String, CaseIterable, Identifiable {
    case menuBar = "Menu Bar"
    case fans = "Fans"
    case settings = "Settings"
    var id: String { rawValue }
}

struct DashboardView: View {
    @ObservedObject var monitor: SystemMonitor

    @Binding var showCPU: Bool
    @Binding var showRAM: Bool
    @Binding var showGPU: Bool
    @Binding var showPower: Bool
    @Binding var showTemp: Bool
    @Binding var showFan: Bool
    @Binding var useFahrenheit: Bool
    @Binding var ramDisplayModeRaw: String

    @State private var selectedTab: DashboardTab = .menuBar
    @State private var launchAtLogin = (SMAppService.mainApp.status == .enabled)
    @State private var loginStatusMessage: String? = nil

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("ChipPower")
                        .font(.title3)
                        .fontWeight(.bold)
                    Text("Native Apple Silicon Telemetry")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                ThermalTrafficLight(state: monitor.thermalState)
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 12)

            Picker("", selection: $selectedTab) {
                ForEach(DashboardTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 18)
            .padding(.bottom, 12)

            Divider()

            Group {
                switch selectedTab {
                case .menuBar:
                    menuBarTab
                case .fans:
                    fansTab
                case .settings:
                    settingsTab
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(width: 470, height: 505)
    }

    // MARK: Tab 1 - Menu Bar & Display

    private var menuBarTab: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                metricTile("CPU", monitor.cpuPercent.map { String(format: "%.0f%%", $0) } ?? "--")
                metricTile("RAM", monitor.ramPercent.map { String(format: "%.0f%%", $0) } ?? "--")
                metricTile("GPU", monitor.gpuPercent.map { String(format: "%.0f%%", $0) } ?? "--")
                metricTile("PWR", monitor.systemWatts.map { String(format: "%.1fW", $0) } ?? "--")
                metricTile("TEMP", monitor.formatTemp(monitor.chipTempC, useFahrenheit: useFahrenheit, decimals: 0))
            }

            GroupBox("Visible in Menu Bar") {
                VStack(spacing: 8) {
                    toggleRow("CPU Usage", isOn: $showCPU)
                    toggleRow("RAM Usage", isOn: $showRAM)
                    toggleRow("GPU Usage", isOn: $showGPU)
                    toggleRow("System Power (W)", isOn: $showPower)
                    toggleRow("Chip Temperature", isOn: $showTemp)
                    toggleRow(
                        monitor.fans.isEmpty ? "Fan Speed (No fans on this Mac)" : "Fan Speed (RPM)",
                        isOn: $showFan
                    )
                    .disabled(monitor.fans.isEmpty)
                    .opacity(monitor.fans.isEmpty ? 0.5 : 1.0)
                }
                .padding(6)
            }

            GroupBox("Display Format") {
                VStack(spacing: 10) {
                    HStack {
                        Text("RAM Display Mode")
                        Spacer()
                        Picker("", selection: $ramDisplayModeRaw) {
                            ForEach(RAMDisplayMode.allCases) { mode in
                                Text(mode.label).tag(mode.rawValue)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 165)
                    }

                    HStack {
                        Text("Temperature Unit")
                        Spacer()
                        Picker("", selection: $useFahrenheit) {
                            Text("°C (Celsius)").tag(false)
                            Text("°F (Fahrenheit)").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 190)
                    }
                }
                .padding(6)
            }
        }
    }

    // MARK: Tab 2 - Fan Speed & Custom Curve

    private var fansTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            if monitor.fans.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "wind")
                        .foregroundStyle(.secondary)
                    Text("No internal fans detected on this Mac. You can still configure your fan curve—it will activate automatically on Macs with fans.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
            } else {
                HStack(spacing: 10) {
                    ForEach(monitor.fans) { fan in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(monitor.fans.count == 1 ? "Internal Fan" : "Fan \(fan.id + 1)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            HStack(alignment: .firstTextBaseline) {
                                Text(String(format: "%.0f RPM", fan.currentRPM))
                                    .font(.headline)
                                    .monospacedDigit()
                                Spacer()
                                Text(String(format: "%.0f%%", fan.percent))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                            Text(String(format: "Range: %.0f – %.0f RPM", fan.minRPM, fan.maxRPM))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
                    }
                }
            }

            HStack(spacing: 10) {
                Image(systemName: monitor.isHelperInstalled ? "checkmark.shield.fill" : "lock.shield.fill")
                    .foregroundStyle(monitor.isHelperInstalled ? .green : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(monitor.isHelperInstalled ? "Fan Control Helper Installed" : "Fan Control Helper Required")
                        .font(.caption)
                        .fontWeight(.semibold)
                    Text(monitor.isHelperInstalled
                         ? "Custom Curve & Full Blast can write directly to AppleSMC (0 MB idle RAM)."
                         : "One-time admin install to unlock Custom Curve & Full Blast fan speeds.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if monitor.isHelperInstalled {
                    Button("Uninstall") {
                        monitor.uninstallFanHelper()
                    }
                    .controlSize(.small)
                    .disabled(monitor.isInstallingHelper)
                } else {
                    Button(monitor.isInstallingHelper ? "Installing…" : "Enable Fan Control") {
                        monitor.installFanHelper()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(monitor.isInstallingHelper)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill((monitor.isHelperInstalled ? Color.green : Color.orange).opacity(0.1))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke((monitor.isHelperInstalled ? Color.green : Color.orange).opacity(0.3), lineWidth: 1)
                    )
            )

            if let msg = monitor.helperMessage {
                Text(msg)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }

            HStack {
                Text("Control Mode")
                    .font(.subheadline)
                    .fontWeight(.medium)
                Spacer()
                Picker("", selection: $monitor.fanMode) {
                    ForEach(FanMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 295)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    if let target = monitor.computedTargetPercent, monitor.fanMode != .auto {
                        Text(String(format: "Fan Curve (Target: %.0f%%)", target))
                            .font(.caption)
                            .fontWeight(.semibold)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    } else {
                        Text("Custom Fan Curve (Drag points to edit)")
                            .font(.caption)
                            .fontWeight(.semibold)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Aggressive") { monitor.curvePoints = FanCurvePoint.aggressivePreset }
                        .controlSize(.mini)
                    Button("Balanced") { monitor.curvePoints = FanCurvePoint.balancedPreset }
                        .controlSize(.mini)
                    Button("Silent") { monitor.curvePoints = FanCurvePoint.silentPreset }
                        .controlSize(.mini)
                }

                FanCurveGraphView(
                    points: $monitor.curvePoints,
                    currentTempC: monitor.chipTempC,
                    useFahrenheit: useFahrenheit,
                    isFullBlast: monitor.fanMode == .fullBlast
                )
                .frame(height: 170)
            }
        }
        .onAppear {
            monitor.isHelperInstalled = FanHelperManager.isInstalled()
        }
    }

    // MARK: Tab 3 - Settings & Refresh Rate

    private var settingsTab: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox("Polling & Performance") {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Refresh Rate")
                            .fontWeight(.medium)
                        Spacer()
                        Picker("", selection: $monitor.refreshInterval) {
                            Text("0.5s").tag(0.5)
                            Text("1.0s").tag(1.0)
                            Text("1.5s").tag(1.5)
                            Text("3.0s").tag(3.0)
                            Text("5.0s").tag(5.0)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 260)
                    }

                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(monitor.refreshInterval <= 0.5 ? .orange : .yellow)
                            .font(.system(size: 15))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Resource Usage Notice")
                                .font(.caption)
                                .fontWeight(.semibold)
                            Text("Lower refresh times (especially 0.5s) wake the CPU more frequently to poll hardware sensors and redraw the menu bar, which increases CPU and battery usage. 1.5s–3.0s is recommended for everyday efficiency.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.orange.opacity(monitor.refreshInterval <= 0.5 ? 0.14 : 0.08))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(Color.orange.opacity(0.35), lineWidth: 1)
                            )
                    )
                }
                .padding(8)
            }

            GroupBox("Startup") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Launch at Login")
                                .fontWeight(.medium)
                            Text("Automatically start ChipPower in the menu bar when you log in.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { launchAtLogin },
                            set: { newValue in updateLoginItem(enabled: newValue) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                    }

                    if let msg = loginStatusMessage {
                        Text(msg)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                .padding(8)
            }

            Spacer()
        }
        .onAppear {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        }
    }

    private func updateLoginItem(enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            loginStatusMessage = nil
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            loginStatusMessage = "Move ChipPower.app to /Applications to enable Launch at Login."
        }
    }

    private func metricTile(_ title: String, _ value: String) -> some View {
        VStack(spacing: 3) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 14, weight: .bold))
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
    }

    private func toggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 13))
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}

// MARK: - Interactive Fan Curve Graph

struct FanCurveGraphView: View {
    @Binding var points: [FanCurvePoint]
    let currentTempC: Double?
    let useFahrenheit: Bool
    let isFullBlast: Bool

    private let minTempC: Double = 30
    private let maxTempC: Double = 100

    var body: some View {
        GeometryReader { geo in
            let leftPad: CGFloat = 34
            let bottomPad: CGFloat = 22
            let topPad: CGFloat = 10
            let rightPad: CGFloat = 12
            let plotW = max(1, geo.size.width - leftPad - rightPad)
            let plotH = max(1, geo.size.height - topPad - bottomPad)

            let xForTemp: (Double) -> CGFloat = { temp in
                let ratio = (temp - minTempC) / (maxTempC - minTempC)
                return leftPad + CGFloat(min(1, max(0, ratio))) * plotW
            }

            let yForPercent: (Double) -> CGFloat = { pct in
                let ratio = min(1, max(0, pct / 100.0))
                return topPad + plotH * CGFloat(1.0 - ratio)
            }

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.primary.opacity(0.05))

                let safetyX = xForTemp(90)
                Rectangle()
                    .fill(Color.red.opacity(0.08))
                    .frame(width: max(0, (leftPad + plotW) - safetyX), height: plotH)
                    .offset(x: safetyX, y: topPad)

                Path { path in
                    for pct in [0.0, 25.0, 50.0, 75.0, 100.0] {
                        let y = yForPercent(pct)
                        path.move(to: CGPoint(x: leftPad, y: y))
                        path.addLine(to: CGPoint(x: leftPad + plotW, y: y))
                    }
                    for temp in [40.0, 60.0, 80.0, 100.0] {
                        let x = xForTemp(temp)
                        path.move(to: CGPoint(x: x, y: topPad))
                        path.addLine(to: CGPoint(x: x, y: topPad + plotH))
                    }
                }
                .stroke(Color.primary.opacity(0.1), lineWidth: 1)

                ForEach([0, 50, 100], id: \.self) { pct in
                    Text("\(pct)%")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .position(x: 16, y: yForPercent(Double(pct)))
                }

                ForEach([40.0, 60.0, 80.0, 100.0], id: \.self) { temp in
                    let label = useFahrenheit
                        ? String(format: "%.0f°F", temp * 9 / 5 + 32)
                        : String(format: "%.0f°C", temp)
                    Text(label)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .position(x: xForTemp(temp), y: topPad + plotH + 11)
                }

                if isFullBlast {
                    Path { path in
                        let y = yForPercent(100)
                        path.move(to: CGPoint(x: leftPad, y: y))
                        path.addLine(to: CGPoint(x: leftPad + plotW, y: y))
                    }
                    .stroke(Color.orange, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                } else {
                    let sorted = points.sorted { $0.tempC < $1.tempC }
                    if let first = sorted.first, let last = sorted.last {
                        Path { path in
                            path.move(to: CGPoint(x: leftPad, y: topPad + plotH))
                            path.addLine(to: CGPoint(x: leftPad, y: yForPercent(first.percent)))
                            for pt in sorted {
                                path.addLine(to: CGPoint(x: xForTemp(pt.tempC), y: yForPercent(pt.percent)))
                            }
                            path.addLine(to: CGPoint(x: leftPad + plotW, y: yForPercent(last.percent)))
                            path.addLine(to: CGPoint(x: leftPad + plotW, y: topPad + plotH))
                            path.closeSubpath()
                        }
                        .fill(
                            LinearGradient(
                                colors: [Color.cyan.opacity(0.28), Color.cyan.opacity(0.02)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )

                        Path { path in
                            path.move(to: CGPoint(x: leftPad, y: yForPercent(first.percent)))
                            for pt in sorted {
                                path.addLine(to: CGPoint(x: xForTemp(pt.tempC), y: yForPercent(pt.percent)))
                            }
                            path.addLine(to: CGPoint(x: leftPad + plotW, y: yForPercent(last.percent)))
                        }
                        .stroke(Color.cyan, style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                    }
                }

                if let temp = currentTempC {
                    let liveX = xForTemp(temp)
                    Path { path in
                        path.move(to: CGPoint(x: liveX, y: topPad))
                        path.addLine(to: CGPoint(x: liveX, y: topPad + plotH))
                    }
                    .stroke(Color.green.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                }

                if !isFullBlast {
                    ForEach(points.indices, id: \.self) { idx in
                        let pt = points[idx]
                        Circle()
                            .fill(Color.cyan)
                            .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
                            .frame(width: 12, height: 12)
                            .position(x: xForTemp(pt.tempC), y: yForPercent(pt.percent))
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { value in
                                        let normX = (value.location.x - leftPad) / plotW
                                        let rawTemp = minTempC + Double(normX) * (maxTempC - minTempC)
                                        let lowBound = idx > 0 ? points[idx - 1].tempC + 4 : 32
                                        let highBound = idx < points.count - 1 ? points[idx + 1].tempC - 4 : 95
                                        let clampedTemp = min(highBound, max(lowBound, rawTemp)).rounded()

                                        let normY = 1.0 - (value.location.y - topPad) / plotH
                                        let clampedPct = min(100, max(0, Double(normY) * 100)).rounded()

                                        points[idx].tempC = clampedTemp
                                        points[idx].percent = clampedPct
                                    }
                            )
                            .help(
                                useFahrenheit
                                    ? String(format: "%.0f°F → %.0f%%", pt.tempC * 9 / 5 + 32, pt.percent)
                                    : String(format: "%.0f°C → %.0f%%", pt.tempC, pt.percent)
                            )
                    }
                }
            }
        }
    }
}
