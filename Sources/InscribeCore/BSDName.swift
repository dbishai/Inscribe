import Foundation

/// The BSD name of a *whole* disk, such as `disk4`.
///
/// This is the only way a device path is ever built, so a partition (`disk4s1`), a path
/// (`/dev/disk4`) or anything containing shell or path characters can never reach `authopen`.
public struct BSDName: Hashable, Sendable, Comparable, CustomStringConvertible {
    public let rawValue: String
    public let number: Int

    public init?(_ rawValue: String) {
        guard rawValue.hasPrefix("disk") else { return nil }
        let digits = rawValue.dropFirst(4)
        guard (1...5).contains(digits.count),
            digits.allSatisfy({ $0.isASCII && $0.isNumber }),
            digits == "0" || digits.first != "0",
            let number = Int(digits)
        else { return nil }
        self.rawValue = rawValue
        self.number = number
    }

    /// The whole disk that contains `identifier`: `disk5s2` → `disk5`, `disk3s1s1` → `disk3`,
    /// `/dev/rdisk7` → `disk7`. Nil when `identifier` is not a disk identifier.
    public static func wholeDisk(containing identifier: String) -> BSDName? {
        var name = Substring(identifier)
        if name.hasPrefix("/dev/") { name = name.dropFirst(5) }
        if name.hasPrefix("rdisk") { name = name.dropFirst() }
        guard name.hasPrefix("disk") else { return nil }
        let digits = name.dropFirst(4).prefix { $0.isASCII && $0.isNumber }
        let rest = name.dropFirst(4 + digits.count)
        guard rest.isEmpty || rest.first == "s" else { return nil }
        return BSDName("disk" + digits)
    }

    public var blockDevicePath: String { "/dev/\(rawValue)" }
    public var rawDevicePath: String { "/dev/r\(rawValue)" }
    public var description: String { rawValue }

    public static func < (lhs: BSDName, rhs: BSDName) -> Bool { lhs.number < rhs.number }
}
