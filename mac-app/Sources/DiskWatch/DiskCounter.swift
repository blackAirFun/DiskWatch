import Foundation
import IOKit

/// 读 macOS 内核的内置磁盘累计计数器(IOBlockStorageDriver 的 Statistics)。
/// 和 iostat / 活动监视器同源,普通用户权限即可,不需要管理员密码。
/// 计数器是"开机以来累计",两次采样相减就是这段时间的写入量。
enum DiskCounter {
    struct Reading {
        var read: UInt64
        var written: UInt64
    }

    static func read() -> Reading? {
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOBlockStorageDriver"),
            &iterator
        ) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var total = Reading(read: 0, written: 0)
        var found = false

        while true {
            let driver = IOIteratorNext(iterator)
            guard driver != IO_OBJECT_NULL else { break }

            let shouldCount = isInternalWholeDiskDriver(driver)
            if shouldCount,
               let statsProp = IORegistryEntryCreateCFProperty(
                   driver, "Statistics" as CFString, kCFAllocatorDefault, 0
               ),
               let stats = statsProp.takeRetainedValue() as? [String: Any] {
                found = true
                total.read += (stats["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
                total.written += (stats["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
            }

            IOObjectRelease(driver)
        }

        return found ? total : nil
    }

    /// 只统计内置物理整盘,排除外置盘、U 盘和挂载的 DMG 镜像。
    /// 注意: BSD Name 挂在子节点 IOMedia 上,不在 IOBlockStorageDriver 本身。
    private static func isInternalWholeDiskDriver(_ driver: io_registry_entry_t) -> Bool {
        guard let mediaInfo = findWholeChildMedia(driver) else {
            return false
        }
        if mediaInfo.removable || mediaInfo.ejectable {
            return false
        }

        // 优先沿父链读取 Protocol Characteristics.Physical Interconnect Location
        if let protoRef = IORegistryEntrySearchCFProperty(
            driver,
            kIOServicePlane,
            "Protocol Characteristics" as CFString,
            kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        ),
           let proto = protoRef as? [String: Any],
           let location = proto["Physical Interconnect Location"] as? String {
            return location == "Internal"
        }

        // 兼容回退: 拿不到 Protocol Characteristics 时仅接受非可移除的 disk0
        return mediaInfo.bsdName == "disk0"
    }

    private struct MediaInfo {
        var bsdName: String?
        var removable: Bool
        var ejectable: Bool
    }

    private static func findWholeChildMedia(_ driver: io_registry_entry_t) -> MediaInfo? {
        var childIterator = io_iterator_t()
        guard IORegistryEntryGetChildIterator(driver, kIOServicePlane, &childIterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(childIterator) }

        while true {
            let child = IOIteratorNext(childIterator)
            guard child != IO_OBJECT_NULL else { break }

            let isMedia = IOObjectConformsTo(child, "IOMedia") != 0
            var result: MediaInfo?
            if isMedia {
                let whole = boolProperty(child, key: "Whole") ?? false
                if whole {
                    let bsdName = stringProperty(child, key: "BSD Name")
                    let removable = boolProperty(child, key: "Removable") ?? false
                    let ejectable = boolProperty(child, key: "Ejectable") ?? false
                    result = MediaInfo(bsdName: bsdName, removable: removable, ejectable: ejectable)
                }
            }

            IOObjectRelease(child)
            if let result {
                return result
            }
        }
        return nil
    }

    private static func stringProperty(_ entry: io_registry_entry_t, key: String) -> String? {
        guard let prop = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0) else {
            return nil
        }
        return prop.takeRetainedValue() as? String
    }

    private static func boolProperty(_ entry: io_registry_entry_t, key: String) -> Bool? {
        guard let prop = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0) else {
            return nil
        }
        return (prop.takeRetainedValue() as? NSNumber)?.boolValue
    }
}
