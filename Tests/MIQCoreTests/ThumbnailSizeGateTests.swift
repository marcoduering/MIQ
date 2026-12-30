import Foundation
import Testing
@testable import MIQCore

/// `MIQFileKind.declinesThumbnail` keeps Finder from fully decompressing one
/// large file per icon, without costing thumbnails that are cheap to render.
struct ThumbnailSizeGateTests {
    private static let threshold = 100

    @Test func niftiDeclinesBySizePerVolume() {
        func declines(_ kind: MIQFileKind, isLocal: Bool, volumes: Int?) -> Bool {
            kind.declinesThumbnail(fileSizeBytes: 1_000, isLocal: isLocal, thresholdBytes: Self.threshold,
                                   niftiVolumeCount: volumes)
        }
        for (kind, isLocal) in [(MIQFileKind.niiGz, true), (.niiGz, false), (.nii, false)] {
            #expect(declines(kind, isLocal: isLocal, volumes: 1))
            #expect(declines(kind, isLocal: isLocal, volumes: 3))    // a warp field
            #expect(!declines(kind, isLocal: isLocal, volumes: 10))  // exactly at the limit
            #expect(declines(kind, isLocal: isLocal, volumes: nil))  // failed probe
        }
        // Memory-mapped: never declined.
        #expect(!declines(.nii, isLocal: true, volumes: 1))
        #expect(!declines(.nii, isLocal: true, volumes: nil))
    }

    @Test func niftiVolumeCountMultipliesDimensionsFromTheFourth() throws {
        func count(_ dims: [Int16]) -> Int? {
            var data = TestMIQFactory.makeNii(width: 2, height: 2, depth: 2, datatype: .uint8)
            for (i, value) in ([Int16(dims.count)] + dims).enumerated() {
                withUnsafeBytes(of: value.littleEndian) { data.replaceSubrange(40 + i * 2..<42 + i * 2, with: $0) }
            }
            return MIQParser.niftiVolumeCount(prefix: data, compressed: false)
        }
        #expect(count([2, 2, 2]) == 1)
        #expect(count([2, 2, 2, 7]) == 7)
        #expect(count([2, 2, 2, 1, 3]) == 3)
        #expect(count([2, 2, 2, 4, 3]) == 12)
    }

    /// The probe hands inflate only the first 64 KB of the file, cut off mid-stream.
    @Test func niftiVolumeCountReadsTruncatedGzip() throws {
        var nii = TestMIQFactory.makeNii(width: 64, height: 64, depth: 32, datatype: .uint8, volumes: 5)
        var seed: UInt64 = 1  // noise, so the stream stays longer than the cut
        for i in 352..<nii.count {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            nii[i] = UInt8(seed >> 56)
        }
        let gz = try TestZlib.gzip(nii)
        #expect(gz.count > 64 * 1024)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).nii.gz")
        try gz.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(MIQParser.niftiVolumeCount(at: url, kind: .niiGz) == 5)
        #expect(MIQParser.niftiVolumeCount(prefix: gz.prefix(2048), compressed: true) == 5)
    }

    @Test func failedNiftiProbeIsNil() {
        #expect(MIQParser.niftiVolumeCount(prefix: Data(), compressed: true) == nil)
        #expect(MIQParser.niftiVolumeCount(prefix: Data(repeating: 7, count: 2048), compressed: true) == nil)
        #expect(MIQParser.niftiVolumeCount(prefix: Data(repeating: 7, count: 2048), compressed: false) == nil)
        #expect(MIQParser.niftiVolumeCount(at: URL(fileURLWithPath: "/nonexistent.nii.gz"), kind: .niiGz) == nil)
    }

    @Test func largeFullReadKindsDecline() {
        for kind in [MIQFileKind.mgz, .mifGz, .nrrd] {
            #expect(kind.declinesThumbnail(fileSizeBytes: Self.threshold + 1, isLocal: true, thresholdBytes: Self.threshold))
            #expect(kind.declinesThumbnail(fileSizeBytes: Self.threshold + 1, isLocal: false, thresholdBytes: Self.threshold))
        }
    }

    @Test func atOrBelowThresholdRenders() {
        for kind in MIQFileKind.allCases {
            #expect(!kind.declinesThumbnail(fileSizeBytes: Self.threshold, isLocal: false, thresholdBytes: Self.threshold))
        }
    }

    @Test func largeUncompressedMghMifDeclineOnlyOnNetwork() {
        for kind in [MIQFileKind.mgh, .mif] {
            // Memory-mapped locally: only the centre slice's pages are read.
            #expect(!kind.declinesThumbnail(fileSizeBytes: Self.threshold + 1, isLocal: true, thresholdBytes: Self.threshold))
            #expect(kind.declinesThumbnail(fileSizeBytes: Self.threshold + 1, isLocal: false, thresholdBytes: Self.threshold))
        }
    }

    @Test func largeRawNrrdDeclinesOnlyOnNetwork() {
        // Confirmed raw from its header: memory-mapped locally, like MIF.
        #expect(!MIQFileKind.nrrd.declinesThumbnail(fileSizeBytes: Self.threshold + 1, isLocal: true,
                                                    thresholdBytes: Self.threshold, hasRawPayload: true))
        #expect(MIQFileKind.nrrd.declinesThumbnail(fileSizeBytes: Self.threshold + 1, isLocal: false,
                                                   thresholdBytes: Self.threshold, hasRawPayload: true))
    }

    @Test func nrrdHeaderProbeReadsEncoding() {
        func header(_ fields: [String]) -> Data {
            Data((["NRRD0004", "type: uint8", "dimension: 3", "sizes: 4 4 1"] + fields)
                .joined(separator: "\n").utf8) + Data("\n\n".utf8) + Data(repeating: 0, count: 16)
        }
        #expect(MIQParser.nrrdHasRawPayload(prefix: header(["encoding: raw"])))
        #expect(MIQParser.nrrdHasRawPayload(prefix: header([])))                    // raw is the default
        #expect(!MIQParser.nrrdHasRawPayload(prefix: header(["encoding: gzip"])))
        #expect(!MIQParser.nrrdHasRawPayload(prefix: header(["encoding: raw", "data file: x.raw"])))
        #expect(!MIQParser.nrrdHasRawPayload(prefix: Data("NRRD0004\nencoding: raw\n".utf8)))  // no blank line within the probe
        #expect(!MIQParser.nrrdHasRawPayload(prefix: Data("not nrrd\n\n".utf8)))
    }

    @Test func unknownSizeNeverDeclines() {
        for kind in MIQFileKind.allCases {
            #expect(!kind.declinesThumbnail(fileSizeBytes: nil, isLocal: false, thresholdBytes: Self.threshold))
        }
    }
}
