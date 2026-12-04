import Darwin
import Foundation

// MARK: - ProcessMemorySnapshot

struct ProcessMemorySnapshot: Sendable, Equatable {

    // MARK: Computed Properties

    var breadcrumbData: [String: Int] {
        var data = [String: Int]()
        if let availableBytes {
            data["available_mb"] = Int(availableBytes / 1_048_576)
        }
        if let footprintBytes {
            data["footprint_mb"] = Int(footprintBytes / 1_048_576)
        }
        return data
    }

    // MARK: Properties

    let footprintBytes: UInt64? // task_vm_info.phys_footprint, the value jetsam kills on
    let availableBytes: UInt64? // os_proc_available_memory(); nil on macOS, which has no per-process limit

    // MARK: Static Functions

    /// The highest `phys_footprint` this process has reached so far.
    static func peakFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.ledger_phys_footprint_peak) : 0
    }

    /// Bytes allocated through malloc and still live, over every zone. Unlike the footprint it drops as soon as a
    /// buffer is freed, so a before/after pair around one step measures what that step holds.
    static func mallocBytesInUse() -> UInt64 {
        var statistics = malloc_statistics_t()
        malloc_zone_statistics(nil, &statistics)
        return UInt64(statistics.size_in_use)
    }

    static func current() -> ProcessMemorySnapshot {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        let footprintBytes = result == KERN_SUCCESS ? info.phys_footprint : nil
        #if os(macOS)
        let availableBytes: UInt64? = nil
        #else
        let availableBytes: UInt64? = UInt64(os_proc_available_memory())
        #endif
        return ProcessMemorySnapshot(
            footprintBytes: footprintBytes,
            availableBytes: availableBytes,
        )
    }

}
