import Darwin
import Foundation

/// Native Darwin memory telemetry using `proc_pid_rusage` (zero subprocess overhead).
enum ProcessMemory {
    static func measure(pid: Int32) -> ProcessMem {
        guard pid > 0 else {
            return ProcessMem(rss_mb: nil, footprint_mb: nil)
        }
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { ptr -> Int32 in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rusagePtr in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, rusagePtr)
            }
        }
        guard result == 0 else {
            return ProcessMem(rss_mb: nil, footprint_mb: nil)
        }
        let rssMB = (Double(info.ri_resident_size) / (1024.0 * 1024.0) * 10).rounded() / 10
        let footprintMB = (Double(info.ri_phys_footprint) / (1024.0 * 1024.0) * 10).rounded() / 10
        return ProcessMem(rss_mb: rssMB, footprint_mb: footprintMB)
    }
}
