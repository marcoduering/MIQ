import Foundation

extension MIQParser {
    /// - Parameter compressed: Whether the file was gzipped. Only the NIfTI-2 format
    ///   label depends on it: `MIQFileKind.displayName` says "NIfTI-1", and the header
    ///   version is only known here while the compression is only known to the caller.
    func parseNifti(_ data: Data, compressed: Bool = false) throws -> MIQImage {
        let header = try parseNiftiHeader(from: data, compressed: compressed)
        guard data.count >= header.voxOffset else {
            throw MIQError.truncatedData
        }
        // Volume 0 must actually be present: the offset check above only proves the
        // payload *starts* inside the buffer. Subtraction (not `voxOffset + volumeBytes`)
        // so a header whose dims product lands near `Int.max` cannot trap; the offset is
        // non-negative and `<= count` by the guard above. `validateDimensionExtent` already
        // bounded the full dims product, of which `volumeBytes` is a factor.
        let volumeBytes = header.width * header.height * header.depth * header.datatype.bytesPerVoxel
        guard data.count - header.voxOffset >= volumeBytes else {
            throw MIQError.truncatedData
        }
        return MIQImage(header: header, storage: data, payloadOffset: header.voxOffset)
    }

    func parseNiftiHeader(from data: Data, compressed: Bool = false) throws -> MIQHeader {
        guard data.count >= 4 else { throw MIQError.truncatedData }

        let headerSizeLE = MIQBinaryReader.int32(data, 0, littleEndian: true)
        let headerSizeBE = MIQBinaryReader.int32(data, 0, littleEndian: false)

        let header: MIQHeader
        if headerSizeLE == 348 || headerSizeBE == 348 {
            header = try parseNifti1Header(from: data, littleEndian: headerSizeLE == 348)
        } else if headerSizeLE == 540 || headerSizeBE == 540 {
            header = try parseNifti2Header(from: data, littleEndian: headerSizeLE == 540, compressed: compressed)
        } else {
            throw MIQError.invalidHeaderSize(headerSizeLE)
        }
        try validateDimensionExtent(header.dimensions, bytesPerVoxel: header.datatype.bytesPerVoxel)
        return header
    }

    // MARK: - NIfTI-1 (348-byte header)

    private func parseNifti1Header(from data: Data, littleEndian: Bool) throws -> MIQHeader {
        guard data.count >= 348 else { throw MIQError.truncatedData }

        let dim = MIQBinaryReader.int16Array(data, 40, count: 8, littleEndian: littleEndian)
        let dimensions = try parseDimensions(dim.map { Int($0) })

        let datatype = try readAndValidateDatatype(data: data, at: 70, bitpixAt: 72, littleEndian: littleEndian)

        let pixdim = MIQBinaryReader.float32Array(data, 76, count: 8, littleEndian: littleEndian)
        let voxOffset = MIQBinaryReader.safeInt(MIQBinaryReader.float32(data, 108, littleEndian: littleEndian))
        let (sclSlope, sclInter) = normalizedScaling(
            slope: MIQBinaryReader.float32(data, 112, littleEndian: littleEndian),
            inter: MIQBinaryReader.float32(data, 116, littleEndian: littleEndian)
        )
        let qformCode = Int(MIQBinaryReader.int16(data, 252, littleEndian: littleEndian))
        let sformCode = Int(MIQBinaryReader.int16(data, 254, littleEndian: littleEndian))
        let quaternB = MIQBinaryReader.float32(data, 256, littleEndian: littleEndian)
        let quaternC = MIQBinaryReader.float32(data, 260, littleEndian: littleEndian)
        let quaternD = MIQBinaryReader.float32(data, 264, littleEndian: littleEndian)
        let srowX = MIQBinaryReader.float32Array(data, 280, count: 4, littleEndian: littleEndian)
        let srowY = MIQBinaryReader.float32Array(data, 296, count: 4, littleEndian: littleEndian)
        let srowZ = MIQBinaryReader.float32Array(data, 312, count: 4, littleEndian: littleEndian)

        let (orientationFrame, conflictingQform) = niftiOrientationFrame(
            sform: SformFields(code: sformCode, rowX: srowX, rowY: srowY, rowZ: srowZ),
            qform: QformFields(code: qformCode, quaternB: quaternB, quaternC: quaternC, quaternD: quaternD, qfac: pixdim[safe: 0] ?? 1)
        )

        return MIQHeader(
            littleEndian: littleEndian,
            dimensions: dimensions,
            pixdim: Array(pixdim.prefix(4)),
            datatype: datatype,
            voxOffset: max(352, voxOffset),
            sclSlope: sclSlope,
            sclInter: sclInter,
            qformCode: qformCode,
            sformCode: sformCode,
            srowX: srowX,
            srowY: srowY,
            srowZ: srowZ,
            orientationFrame: orientationFrame,
            conflictingQformOrientation: conflictingQform,
            comment: Self.headerComment(data, offset: 148, length: 80),
            spatialUnit: SpatialUnit(niftiUnits: Int(data[data.startIndex + 123]))
        )
    }

    // MARK: - NIfTI-2 (540-byte header)
    // Field types are widened relative to NIfTI-1: dim→int64, pixdim→float64,
    // vox_offset→int64, scl_slope/inter→float64, srow→float64, form_codes→int32.

    private func parseNifti2Header(from data: Data, littleEndian: Bool, compressed: Bool) throws -> MIQHeader {
        guard data.count >= 540 else { throw MIQError.truncatedData }

        let dim = MIQBinaryReader.int64Array(data, 16, count: 8, littleEndian: littleEndian)
        let dimensions = try parseDimensions(dim.map { Int($0) })

        let datatype = try readAndValidateDatatype(data: data, at: 12, bitpixAt: 14, littleEndian: littleEndian)

        let pixdim = MIQBinaryReader.float64Array(data, 104, count: 4, littleEndian: littleEndian).map { Float($0) }
        let voxOffset = Int(MIQBinaryReader.int64(data, 168, littleEndian: littleEndian))
        let (sclSlope, sclInter) = normalizedScaling(
            slope: Float(MIQBinaryReader.float64(data, 176, littleEndian: littleEndian)),
            inter: Float(MIQBinaryReader.float64(data, 184, littleEndian: littleEndian))
        )
        let qformCode = Int(MIQBinaryReader.int32(data, 344, littleEndian: littleEndian))
        let sformCode = Int(MIQBinaryReader.int32(data, 348, littleEndian: littleEndian))
        let quaternB = Float(MIQBinaryReader.float64(data, 352, littleEndian: littleEndian))
        let quaternC = Float(MIQBinaryReader.float64(data, 360, littleEndian: littleEndian))
        let quaternD = Float(MIQBinaryReader.float64(data, 368, littleEndian: littleEndian))
        let srowX = MIQBinaryReader.float64Array(data, 400, count: 4, littleEndian: littleEndian).map { Float($0) }
        let srowY = MIQBinaryReader.float64Array(data, 432, count: 4, littleEndian: littleEndian).map { Float($0) }
        let srowZ = MIQBinaryReader.float64Array(data, 464, count: 4, littleEndian: littleEndian).map { Float($0) }

        let (orientationFrame, conflictingQform) = niftiOrientationFrame(
            sform: SformFields(code: sformCode, rowX: srowX, rowY: srowY, rowZ: srowZ),
            qform: QformFields(code: qformCode, quaternB: quaternB, quaternC: quaternC, quaternD: quaternD, qfac: pixdim[safe: 0] ?? 1)
        )

        return MIQHeader(
            littleEndian: littleEndian,
            dimensions: dimensions,
            pixdim: Array(pixdim),
            datatype: datatype,
            voxOffset: max(544, voxOffset),
            sclSlope: sclSlope,
            sclInter: sclInter,
            qformCode: qformCode,
            sformCode: sformCode,
            srowX: srowX,
            srowY: srowY,
            srowZ: srowZ,
            formatLabel: compressed ? "Compressed NIfTI-2" : "NIfTI-2",
            orientationFrame: orientationFrame,
            conflictingQformOrientation: conflictingQform,
            comment: Self.headerComment(data, offset: 240, length: 80),
            spatialUnit: SpatialUnit(niftiUnits: Int(MIQBinaryReader.int32(data, 500, littleEndian: littleEndian)))
        )
    }

    // MARK: - Thumbnail gate

    /// How many volume-0-sized blocks a NIfTI file holds, from its header alone: the
    /// product of dimensions 4 and up, not `MIQHeader.volumes`, which would call a
    /// warp field (x, y, z, 1, 3) one volume. Reads only the start of the file.
    /// `nil` if that fails.
    public static func niftiVolumeCount(at url: URL, kind: MIQFileKind) -> Int? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let prefix = try? handle.read(upToCount: 64 * 1024) else { return nil }
        return niftiVolumeCount(prefix: prefix, compressed: kind.isCompressed)
    }

    static func niftiVolumeCount(prefix: Data, compressed: Bool) -> Int? {
        // 1 KB covers the longer NIfTI-2 header (540 bytes). The capped inflate
        // accepts input cut off mid-stream.
        guard let start = compressed ? try? MIQBinaryReader.gunzip(prefix, maxOutputBytes: 1024) : prefix,
              let header = try? MIQParser().parseNiftiHeader(from: start) else { return nil }
        return header.dimensions.dropFirst(3).reduce(1, *)
    }

    // MARK: - Shared helpers

    private struct SformFields {
        let code: Int
        let rowX: [Float]
        let rowY: [Float]
        let rowZ: [Float]
    }

    private struct QformFields {
        let code: Int
        let quaternB: Float
        let quaternC: Float
        let quaternD: Float
        let qfac: Float
    }

    /// Resolves the anatomical orientation frame per NIfTI-1 spec rules: prefer
    /// sform when present and non-degenerate; otherwise fall back to qform; otherwise
    /// `nil`. Sform wins when both are valid because the spec treats sform as the
    /// "newer" / preferred transform. Also returns the qform's orientation code when
    /// both are valid and disagree (e.g. sform RAS, qform LAS): tools that prefer the
    /// qform then show the image in another orientation. The codes alone can't decide
    /// that — an axis near 45° between two world axes (an oblique scan) can tip
    /// either way on rounding — so a conflict also needs some storage axis to point
    /// more than 45° away from where the other transform puts it.
    private func niftiOrientationFrame(sform: SformFields, qform: QformFields) -> (OrientationFrame?, String?) {
        let qformRows = qform.code > 0
            ? OrientationFrame.quaternionRows(b: qform.quaternB, c: qform.quaternC, d: qform.quaternD, qfac: qform.qfac)
            : nil
        let qformFrame = qformRows.flatMap {
            OrientationFrame.from(srowX: $0[0], srowY: $0[1], srowZ: $0[2], source: .qform)
        }
        if sform.code > 0,
           let frame = OrientationFrame.from(srowX: sform.rowX, srowY: sform.rowY, srowZ: sform.rowZ, source: .sform) {
            guard let qformFrame, let qformRows, qformFrame.code != frame.code,
                  Self.someAxisDiverges([sform.rowX, sform.rowY, sform.rowZ], qformRows) else {
                return (frame, nil)
            }
            return (frame, qformFrame.code)
        }
        return (qformFrame, nil)
    }

    /// Whether some storage axis (a column of the 3×3 part) differs by more than 45°
    /// between two sform-style row sets. Scale-invariant, so voxel size doesn't count.
    private static func someAxisDiverges(_ a: [[Float]], _ b: [[Float]]) -> Bool {
        let cos45 = Float(0.5).squareRoot()
        return (0..<3).contains { col in
            let u = a.map { $0[safe: col] ?? 0 }
            let v = b.map { $0[safe: col] ?? 0 }
            let dot = zip(u, v).reduce(0) { $0 + $1.0 * $1.1 }
            let norms = (u.reduce(0) { $0 + $1 * $1 } * v.reduce(0) { $0 + $1 * $1 }).squareRoot()
            return norms > 0 && dot < cos45 * norms
        }
    }

    private func readAndValidateDatatype(data: Data, at datatypeOffset: Int, bitpixAt bitpixOffset: Int, littleEndian: Bool) throws -> MIQDatatype {
        let raw = MIQBinaryReader.int16(data, datatypeOffset, littleEndian: littleEndian)
        guard let datatype = MIQDatatype(rawValue: raw) else { throw MIQError.unsupportedDatatype(Int32(raw)) }
        let bitpix = Int(MIQBinaryReader.int16(data, bitpixOffset, littleEndian: littleEndian))
        if bitpix != datatype.bytesPerVoxel * 8 { throw MIQError.unsupportedDatatype(Int32(raw)) }
        return datatype
    }

    private func parseDimensions(_ dim: [Int]) throws -> [Int] {
        let ndim = dim[0]
        guard ndim >= 1 else { throw MIQError.invalidDimensions }
        var dimensions: [Int] = []
        for idx in 1...max(3, min(7, ndim)) {
            dimensions.append(max(1, dim[idx]))
        }
        while dimensions.count < 4 { dimensions.append(1) }
        return dimensions
    }
}
