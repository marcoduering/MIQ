import Foundation
import Testing
@testable import MIQCore

/// The memory guard for loading a whole 4D series, and the inflate buffer size that
/// keeps such a load at its real size.
struct VolumeExpansionBudgetTests {
    private static func isExceeded(full: Int, file: Int = 0, compressed: Bool, local: Bool) -> Bool {
        VolumeExpansionBudget.isExceeded(
            fullSizeBytes: full, fileSizeBytes: file, isCompressed: compressed, isLocal: local, budgetBytes: 1000
        )
    }

    @Test(arguments: [(999, false), (1000, false), (1001, true)])
    func compressedLocalFile(full: Int, exceeded: Bool) {
        // The mapped input doesn't count.
        #expect(Self.isExceeded(full: full, file: 5000, compressed: true, local: true) == exceeded)
    }

    @Test(arguments: [(999, false), (1000, false), (1001, true)])
    func uncompressedNetworkFile(full: Int, exceeded: Bool) {
        #expect(Self.isExceeded(full: full, file: full, compressed: false, local: false) == exceeded)
    }

    @Test
    func compressedNetworkFileCountsItsInput() {
        #expect(!Self.isExceeded(full: 600, file: 400, compressed: true, local: false))
        #expect(Self.isExceeded(full: 600, file: 401, compressed: true, local: false))
        #expect(Self.isExceeded(full: .max, file: 1, compressed: true, local: false))
    }

    @Test
    func uncompressedLocalFileIsNeverRefused() {
        #expect(!Self.isExceeded(full: .max, file: 1, compressed: false, local: true))
    }

    @Test
    func fullSizeCountsEveryDimension() throws {
        // 5D: 2 × 2 × 2 × 3 × 4 int16. `volumes` is dim 4 only.
        var data = TestMIQFactory.makeNii(width: 2, height: 2, depth: 2, datatype: .int16, volumes: 3)
        data[40] = 5
        data[50] = 4
        let header = try MIQParser().parseNiftiHeader(from: data)
        #expect(header.volumes == 3)
        #expect(header.fullPayloadBytes == 2 * 2 * 2 * 3 * 4 * 2)
    }

    @Test
    func inflateBufferUndoesTheSizeHintWrap() {
        let size = 5_722_407_952  // doubling the wrapped hint ended at 11.4 GB
        let hint = UInt32(truncatingIfNeeded: size)
        func capacity(_ expected: Int, compressed: Int = 1 << 30) -> Int {
            MIQBinaryReader.initialInflateCapacity(compressedCount: compressed, isize: hint, expectedSize: expected)
        }
        #expect(capacity(size) == size)
        // Bytes after the last volume: the hint still gives the exact size.
        #expect(capacity(size - 100) == size)
        #expect(capacity(0) == Int(hint))
        #expect(capacity(100) == Int(hint))
        // More than the compressed bytes can hold: a lying header is ignored.
        #expect(capacity(.max) == Int(hint))
    }
}
