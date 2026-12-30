import Foundation
import Testing
@testable import MIQCore

/// The metadata panel's Spacing row: number format and NIfTI spatial unit.
struct SpacingReadoutTests {
    @Test(arguments: [
        (1, "1.00"), (5, "5.00"), (0.7, "0.70"), (0.125, "0.125"), (0.796875, "0.797"),
        (0.46875, "0.469"), (0.004, "0.004"), (0.0012, "0.0012"), (0.0005, "0.0005"), (0, "0.00"),
        (2.9999943, "3.00"), (1.0001, "1.00"),
    ] as [(Float, String)])
    func formatsSpacing(value: Float, expected: String) {
        #expect(MIQMetadata.formatSpacing(value) == expected)
    }

    /// `xyzt_units` values and the unit they show. The higher bits hold the time unit.
    private static let unitCodes: [(Int32, String)] = [
        (0, "mm"), (1, "m"), (2, "mm"), (3, "\u{00B5}m"), (4, "mm"), (5, "mm"), (6, "mm"), (7, "mm"),
        (2 | 8, "mm"), (3 | 16, "\u{00B5}m"),
    ]

    private static func spacing(_ data: Data) throws -> String {
        MIQMetadata(header: try MIQParser().parseNifti(data).header).spacing
    }

    @Test(arguments: unitCodes)
    func nifti1Unit(code: Int32, unit: String) throws {
        var data = TestMIQFactory.makeNii(width: 2, height: 2, depth: 2, datatype: .uint8, pixdim: [1, 1, 0.5, 2])
        data[123] = UInt8(code)
        #expect(try Self.spacing(data) == "1.00 \u{00D7} 0.50 \u{00D7} 2.00 \(unit)")
    }

    @Test(arguments: unitCodes)
    func nifti2Unit(code: Int32, unit: String) throws {
        var data = TestMIQFactory.makeNii2(width: 2, height: 2, depth: 2, datatype: .uint8)
        withUnsafeBytes(of: code.littleEndian) { data.replaceSubrange(500..<504, with: $0) }
        #expect(try Self.spacing(data) == "1.00 \u{00D7} 1.00 \u{00D7} 1.00 \(unit)")
    }

    @Test
    func bigEndianNifti2Unit() throws {
        var data = TestMIQFactory.makeNii2(width: 2, height: 2, depth: 2, datatype: .uint8, pixdim: [1, 25, 25, 50])
        withUnsafeBytes(of: Int32(3 | 8).littleEndian) { data.replaceSubrange(500..<504, with: $0) }
        // (offset, field size, count) of every numeric field the parser reads.
        for (offset, size, count) in [(0, 4, 1), (12, 2, 2), (16, 8, 8), (104, 8, 8), (168, 8, 3), (344, 4, 2), (500, 4, 1)] {
            for start in (0..<count).map({ offset + $0 * size }) {
                data.replaceSubrange(start..<start + size, with: Array(data[start..<start + size].reversed()))
            }
        }
        let header = try MIQParser().parseNifti(data).header
        #expect(!header.littleEndian)
        #expect(MIQMetadata(header: header).spacing == "25.00 \u{00D7} 25.00 \u{00D7} 50.00 \u{00B5}m")
    }

    @Test
    func otherFormatsUseMillimetres() throws {
        let data = TestMIQFactory.makeNrrd(width: 2, height: 2, depth: 2, datatype: .uint8)
        #expect(MIQMetadata(header: try MIQParser().parseNrrd(data).header).spacing.hasSuffix(" mm"))
    }
}
