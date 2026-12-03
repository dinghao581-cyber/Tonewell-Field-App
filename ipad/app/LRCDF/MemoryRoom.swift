import Foundation
import CoreImage
#if os(iOS)
import os
#endif

/// How much memory Tonewell lets itself use, read once at start (owner, 2026-11-27: "iPad 内存可以吃满了，尽量用完性能").
/// iPad tiers use the app's available memory. Mac tiers use installed RAM, in 16 and 32 GiB steps.
enum MemoryRoom {
    /// What the system still allows this app at start, in MB (iOS: os_proc_available_memory; -1 on the Mac).
    static let leftMB: Int = {
        #if os(iOS)
        return Int(os_proc_available_memory() / 1_000_000)
        #else
        return -1
        #endif
    }()
    static let tier: Int = {
        #if TESTHOOKS
        if let t = Int(ProcessInfo.processInfo.environment["LRCDF_ROOM"] ?? "") { return t }     // tests, any platform
        #endif
        #if os(iOS)
        return leftMB > 6000 ? 2 : leftMB > 3000 ? 1 : 0
        #else
        let bytes = ProcessInfo.processInfo.physicalMemory
        return bytes > (32 << 30) ? 2 : bytes > (16 << 30) ? 1 : 0
        #endif
    }()
    /// Core Image's working memory per context, in MB (iOS default 256, "conservative": WWDC26 session 305). NOT raised:
    /// any other value changes Core Image's tiling and with it pixels (camera RAW samples DJI / Olympus 16-bit: up to 2
    /// levels on <1 % of pixels at 512 and 1024 MB, 2026-11-27). LRCDF_CI_MB (test builds) tries a value.
    static var ci: [CIContextOption: Any] {
        #if TESTHOOKS
        if let mb = Int(ProcessInfo.processInfo.environment["LRCDF_CI_MB"] ?? ""), mb > 0 { return [.memoryTarget: mb] }
        #endif
        return [:]
    }
    static var smallExport: Bool {
        #if TESTHOOKS
        if ProcessInfo.processInfo.environment["LRCDF_8GB"] == "1" { return true }
        #endif
        #if os(iOS)
        return tier == 0
        #else
        return false
        #endif
    }

    static var availableBytes: Int? {
        #if os(iOS)
        return Int(os_proc_available_memory())
        #else
        return nil
        #endif
    }

    static func exportBand(width: Int, remaining: Int, maxRows: Int) throws -> Int {
        let cap = min(remaining, smallExport ? min(512, maxRows) : maxRows)
        guard smallExport, let bytes = availableBytes else { return cap }
        #if targetEnvironment(simulator)
        // CoreSimulator may report zero because it has no device jetsam limit.
        if bytes == 0 { return cap }
        #endif
        // Allow for 16 half-float surfaces in addition to the output allocated by strips.
        let rows = min(cap, max(0, bytes - 1_000_000_000) / max(1, width * 8 * 16))
        guard rows > 0 else { throw ExportValidation.Failure.memory }
        return rows
    }

    /// The live preview keeps Core Image's intermediates between frames (WWDC26 305: one context per view, cacheIntermediates on).
    static var liveCache: Bool { tier >= 1 }
    /// Roomy export keeps the held models and cached editing pictures.
    static var roomyExport: Bool { tier >= 2 }
}
