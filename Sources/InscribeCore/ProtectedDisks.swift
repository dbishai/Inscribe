import Foundation

/// Finds the physical whole disks behind a path: the disk it lives on and, for APFS,
/// every physical store of its container. Writing to any of them would destroy the
/// startup disk or the image being read.
public enum ProtectedDisks {
    /// Parses `diskutil info -plist <path>` output.
    public static func wholeDisks(fromDiskutilInfo data: Data) -> Set<String> {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
            let info = plist as? [String: Any]
        else { return [] }

        var result: Set<String> = []
        for key in ["ParentWholeDisk", "DeviceIdentifier", "APFSContainerReference"] {
            if let id = info[key] as? String, let whole = BSDName.wholeDisk(containing: id) {
                result.insert(whole.rawValue)
            }
        }
        if let stores = info["APFSPhysicalStores"] as? [[String: Any]] {
            for store in stores {
                if let id = store["APFSPhysicalStore"] as? String, let whole = BSDName.wholeDisk(containing: id) {
                    result.insert(whole.rawValue)
                }
            }
        }
        return result
    }

    /// Runs `diskutil info -plist` for each path and unions the whole disks.
    /// A path whose disk cannot be resolved is reported in `unresolved`; callers should
    /// treat that as a reason not to write.
    public static func resolve(
        paths: [String],
        runner: CommandRunning = ProcessRunner()
    ) -> (disks: Set<String>, unresolved: [String]) {
        var disks: Set<String> = []
        var unresolved: [String] = []
        for path in paths {
            let result = try? runner.run("/usr/sbin/diskutil", ["info", "-plist", path])
            let found = result.map { $0.status == 0 ? wholeDisks(fromDiskutilInfo: $0.stdout) : [] } ?? []
            if found.isEmpty { unresolved.append(path) }
            disks.formUnion(found)
        }
        return (disks, unresolved)
    }
}
