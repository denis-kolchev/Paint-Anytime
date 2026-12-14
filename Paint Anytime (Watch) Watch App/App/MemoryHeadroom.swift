import Foundation
import os

/// Logs this process's memory footprint and the room left before its limit. The sum
/// estimates the current limit, which watchOS does not publish and which differs in
/// the background (wrist down, autosave). Read with Console or the Xcode console,
/// category "memory". Nonisolated: called from autosave and transfer work off the main actor.
nonisolated enum MemoryHeadroom {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "PaintAnytime",
                                       category: "memory")

    static func log(_ stage: StaticString) {
        // Debug builds measuring the timelapse keep the console to that.
        guard !TimelapseDebug.isEnabled else { return }
        let headroom = Double(os_proc_available_memory()) / 1_048_576
        let footprint = Double(physicalFootprint()) / 1_048_576
        logger.notice("""
            stage=\(String(describing: stage), privacy: .public) \
            footprint=\(footprint, format: .fixed(precision: 1), privacy: .public)MiB \
            headroom=\(headroom, format: .fixed(precision: 1), privacy: .public)MiB \
            limit≈\(footprint + headroom, format: .fixed(precision: 1), privacy: .public)MiB
            """)
    }

    /// Bytes left before this process's limit; nil where there is no limit to read
    /// (the Simulator reports 0 for that).
    static var available: Int? {
        #if targetEnvironment(simulator)
        return nil
        #else
        return Int(os_proc_available_memory())
        #endif
    }

    /// "mem 85 MB, peak 140, free 210": footprint, its peak since launch and the room
    /// left before the limit. For the gallery's `GAL` lines.
    static func summary() -> String {
        let info = vmInfo()
        let mb = { (bytes: UInt64) in Int((Double(bytes) / 1_048_576).rounded()) }
        let free = available.map { "\(mb(UInt64($0)))" } ?? "?"
        return "mem \(mb(info?.phys_footprint ?? 0)) MB, peak \(mb(UInt64(max(0, info?.ledger_phys_footprint_peak ?? 0)))), free \(free)"
    }

    /// What the system counts against the limit, as Xcode's memory gauge shows it.
    private static func physicalFootprint() -> UInt64 {
        vmInfo()?.phys_footprint ?? 0
    }

    private static func vmInfo() -> task_vm_info_data_t? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info : nil
    }
}
