import Darwin
import Foundation

// MARK: - ProcessMemorySnapshot

package struct ProcessMemorySnapshot: Sendable, Equatable {

    // MARK: Properties

    package let footprintBytes: UInt64? // task_vm_info.phys_footprint, the value jetsam kills on

    // MARK: Static Functions

    /// The highest `phys_footprint` this process has reached so far.
    package static func peakFootprintBytes() -> UInt64 {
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
    package static func mallocBytesInUse() -> UInt64 {
        var statistics = malloc_statistics_t()
        malloc_zone_statistics(nil, &statistics)
        return UInt64(statistics.size_in_use)
    }

    package static func current() -> ProcessMemorySnapshot {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        return ProcessMemorySnapshot(footprintBytes: result == KERN_SUCCESS ? info.phys_footprint : nil)
    }

}
