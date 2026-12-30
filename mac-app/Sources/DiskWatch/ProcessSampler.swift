import Darwin
import Foundation

/// 每个进程的累计写入量: proc_pid_rusage 的 ri_diskio_byteswritten。
/// 只能读自己用户的进程(不需要管理员权限),系统进程读不到,会进"其他"。
/// 同时提供免权限的 swap 使用量与 pageouts 累计字节读取。
enum ProcessSampler {
    struct Reading: Sendable {
        var name: String
        var appName: String
        var path: String
        var written: UInt64
        var startTime: UInt64
    }

    static func snapshot() -> [pid_t: Reading] {
        var result: [pid_t: Reading] = [:]
        for pid in allPIDs() where pid > 0 {
            guard let r = reading(pid) else { continue }
            result[pid] = r
        }
        return result
    }

    static func currentMachTime() -> UInt64 {
        mach_absolute_time()
    }

    /// 免权限读取系统开机时间(Unix 秒),用于区分"App 崩溃"与"系统断电重启"。
    static func bootTimeSeconds() -> Int64 {
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        let rc = sysctlbyname("kern.boottime", &tv, &size, nil, 0)
        guard rc == 0 else { return 0 }
        return Int64(tv.tv_sec)
    }

    /// 免权限读取当前 swap 已用字节数(sysctl vm.swapusage)。
    static func readSwapUsedBytes() -> UInt64 {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        let rc = sysctlbyname("vm.swapusage", &usage, &size, nil, 0)
        guard rc == 0 else { return 0 }
        return usage.xsu_used
    }

    /// 免权限读取开机以来累计 pageouts 字节数(用于估算区间 swap 写盘增量)。
    static func readPageoutsBytes() -> UInt64 {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size
        )
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }

        var pageSize: vm_size_t = 0
        guard host_page_size(host, &pageSize) == KERN_SUCCESS, pageSize > 0 else {
            return 0
        }

        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return UInt64(stats.pageouts) * UInt64(pageSize)
    }

    private static func allPIDs() -> [pid_t] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let returnedCount = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard returnedCount > 0 else { return [] }
        let safeCount = min(Int(returnedCount), pids.count)
        return Array(pids.prefix(safeCount))
    }

    private static func reading(_ pid: pid_t) -> Reading? {
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard rc == 0 else { return nil }

        let fallback = procName(pid)
        let path = procPath(pid)
        let appName = displayName(path: path, fallbackName: fallback)
        return Reading(
            name: fallback,
            appName: appName,
            path: path,
            written: info.ri_diskio_byteswritten,
            startTime: info.ri_proc_start_abstime
        )
    }

    private static func procName(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        let len = proc_name(pid, &buffer, UInt32(buffer.count))
        guard len > 0 else { return "pid \(pid)" }
        return String(cString: buffer)
    }

    private static func procPath(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
        let len = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard len > 0 else { return "" }
        return String(cString: buffer)
    }

    /// 优先提取最外层 .app 名称用于聚合 helper 进程(如 Chrome / Antigravity)。
    static func displayName(path: String, fallbackName: String) -> String {
        if !path.isEmpty {
            if let range = path.range(of: ".app/Contents/") {
                let appBundlePath = String(path[..<range.lowerBound]) + ".app"
                let base = (appBundlePath as NSString).lastPathComponent
                if base.hasSuffix(".app") {
                    let trimmed = String(base.dropLast(4))
                    if !trimmed.isEmpty { return trimmed }
                }
            }
            let exe = (path as NSString).lastPathComponent
            if !exe.isEmpty { return exe }
        }
        return fallbackName
    }
}
