import DiskArbitration
import Foundation

/// A snapshot of what Disk Arbitration reports about one disk.
///
/// Optional Booleans stay optional on purpose: "unknown" must never be read as "safe".
public struct DiskDescription: Hashable, Sendable, Identifiable {
    public var bsdName: String
    public var isWhole: Bool?
    public var isRemovable: Bool?
    public var isEjectable: Bool?
    public var isInternal: Bool?
    public var isWritable: Bool?
    public var isNetwork: Bool?
    public var busProtocol: String?
    public var deviceVendor: String?
    public var deviceModel: String?
    public var mediaName: String?
    public var mediaKind: String?
    public var mediaPath: String?
    public var mediaSize: UInt64
    public var blockSize: UInt64
    public var bsdMajor: Int32?
    public var bsdMinor: Int32?
    /// Names of mounted or mountable volumes on this disk's partitions.
    public var volumeNames: [String]

    public var id: String { bsdName }

    public init(
        bsdName: String,
        isWhole: Bool? = true,
        isRemovable: Bool? = true,
        isEjectable: Bool? = true,
        isInternal: Bool? = false,
        isWritable: Bool? = true,
        isNetwork: Bool? = false,
        busProtocol: String? = "USB",
        deviceVendor: String? = nil,
        deviceModel: String? = nil,
        mediaName: String? = nil,
        mediaKind: String? = "IOMedia",
        mediaPath: String? = nil,
        mediaSize: UInt64 = 0,
        blockSize: UInt64 = 512,
        bsdMajor: Int32? = nil,
        bsdMinor: Int32? = nil,
        volumeNames: [String] = []
    ) {
        self.bsdName = bsdName
        self.isWhole = isWhole
        self.isRemovable = isRemovable
        self.isEjectable = isEjectable
        self.isInternal = isInternal
        self.isWritable = isWritable
        self.isNetwork = isNetwork
        self.busProtocol = busProtocol
        self.deviceVendor = deviceVendor
        self.deviceModel = deviceModel
        self.mediaName = mediaName
        self.mediaKind = mediaKind
        self.mediaPath = mediaPath
        self.mediaSize = mediaSize
        self.blockSize = blockSize
        self.bsdMajor = bsdMajor
        self.bsdMinor = bsdMinor
        self.volumeNames = volumeNames
    }

    /// Builds a description from a `DADiskCopyDescription` dictionary.
    /// Returns nil when there is no BSD name. Wrongly typed values are treated as missing.
    public init?(diskArbitration d: [String: Any]) {
        guard let name = d[kDADiskDescriptionMediaBSDNameKey as String] as? String, !name.isEmpty else {
            return nil
        }
        func bool(_ key: CFString) -> Bool? {
            guard let value = d[key as String] else { return nil }
            // NSNumber bridges to Bool for any number, so `as? Bool` would read 0 as "false".
            // Only a real CFBoolean counts; anything else is unknown.
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                return nil
            }
            return number.boolValue
        }
        func string(_ key: CFString) -> String? {
            (d[key as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
        func number(_ key: CFString) -> NSNumber? {
            guard let n = d[key as String] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            return n
        }
        self.init(
            bsdName: name,
            isWhole: bool(kDADiskDescriptionMediaWholeKey),
            isRemovable: bool(kDADiskDescriptionMediaRemovableKey),
            isEjectable: bool(kDADiskDescriptionMediaEjectableKey),
            isInternal: bool(kDADiskDescriptionDeviceInternalKey),
            isWritable: bool(kDADiskDescriptionMediaWritableKey),
            isNetwork: bool(kDADiskDescriptionVolumeNetworkKey),
            busProtocol: string(kDADiskDescriptionDeviceProtocolKey),
            deviceVendor: string(kDADiskDescriptionDeviceVendorKey),
            deviceModel: string(kDADiskDescriptionDeviceModelKey),
            mediaName: string(kDADiskDescriptionMediaNameKey),
            mediaKind: string(kDADiskDescriptionMediaKindKey),
            mediaPath: string(kDADiskDescriptionMediaPathKey),
            mediaSize: number(kDADiskDescriptionMediaSizeKey)?.uint64Value ?? 0,
            blockSize: number(kDADiskDescriptionMediaBlockSizeKey)?.uint64Value ?? 0,
            bsdMajor: number(kDADiskDescriptionMediaBSDMajorKey)?.int32Value,
            bsdMinor: number(kDADiskDescriptionMediaBSDMinorKey)?.int32Value,
            volumeNames: []
        )
    }

    /// A human name for the drive: vendor and model, else the media name.
    public var displayName: String {
        let vendor = deviceVendor ?? ""
        let model = deviceModel ?? ""
        switch (vendor.isEmpty, model.isEmpty) {
        case (false, false):
            // Many drives repeat the vendor in the model ("Acme" + "Acme Ultra").
            return model.localizedCaseInsensitiveContains(vendor) ? model : "\(vendor) \(model)"
        case (true, false): return model
        case (false, true): return vendor
        case (true, true): return mediaName ?? "Untitled Drive"
        }
    }

    /// The properties that must not change between the moment the person confirms and
    /// the moment the device is opened. A different stick in the same port changes these.
    public var identity: DiskIdentity {
        DiskIdentity(
            bsdName: bsdName, mediaPath: mediaPath, mediaSize: mediaSize,
            bsdMajor: bsdMajor, bsdMinor: bsdMinor, deviceVendor: deviceVendor, deviceModel: deviceModel
        )
    }
}

public struct DiskIdentity: Hashable, Sendable {
    public var bsdName: String
    public var mediaPath: String?
    public var mediaSize: UInt64
    public var bsdMajor: Int32?
    public var bsdMinor: Int32?
    public var deviceVendor: String?
    public var deviceModel: String?
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
