import Foundation

/// Decides whether stepping past volume 0 of a volume-0-capped 4D file may load the
/// whole series into memory.
public enum VolumeExpansionBudget {
    /// Half of the Mac's memory. A quarter would refuse a standard HCP resting-state
    /// run (4.3 GB) on a 16 GB Mac.
    public static let bytes = Int(clamping: ProcessInfo.processInfo.physicalMemory / 2)

    /// - Parameters:
    ///   - fullSizeBytes: uncompressed size of all volumes (`MIQHeader.fullPayloadBytes`).
    ///   - fileSizeBytes: size on disk; counted for a compressed network file, which
    ///     is held in memory while it is decompressed. A local one is only mapped.
    /// - Returns: `false` for an uncompressed local file whatever its size: it is
    ///   memory-mapped, so nothing is loaded (one can still look capped when truncated).
    public static func isExceeded(
        fullSizeBytes: Int,
        fileSizeBytes: Int,
        isCompressed: Bool,
        isLocal: Bool,
        budgetBytes: Int = bytes
    ) -> Bool {
        guard isCompressed || !isLocal else { return false }
        let heldInput = isCompressed && !isLocal ? fileSizeBytes : 0
        let (needed, overflow) = fullSizeBytes.addingReportingOverflow(heldInput)
        return overflow || needed > budgetBytes
    }
}
