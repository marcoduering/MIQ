import Foundation
import zlib

enum MIQBinaryReader {
    static func int16(_ data: Foundation.Data, _ offset: Int, littleEndian: Bool) -> Int16 {
        return Int16(bitPattern: uint16(data, offset, littleEndian: littleEndian))
    }

    static func int32(_ data: Foundation.Data, _ offset: Int, littleEndian: Bool) -> Int32 {
        return Int32(bitPattern: uint32(data, offset, littleEndian: littleEndian))
    }

    static func float32(_ data: Foundation.Data, _ offset: Int, littleEndian: Bool) -> Float {
        return Float(bitPattern: uint32(data, offset, littleEndian: littleEndian))
    }

    static func int16Array(_ data: Foundation.Data, _ offset: Int, count: Int, littleEndian: Bool) -> [Int16] {
        return (0..<count).map { index in
            int16(data, offset + index * MemoryLayout<Int16>.size, littleEndian: littleEndian)
        }
    }

    static func float32Array(_ data: Foundation.Data, _ offset: Int, count: Int, littleEndian: Bool) -> [Float] {
        return (0..<count).map { index in
            float32(data, offset + index * MemoryLayout<Float>.size, littleEndian: littleEndian)
        }
    }

    static func int64(_ data: Foundation.Data, _ offset: Int, littleEndian: Bool) -> Int64 {
        return Int64(bitPattern: uint64(data, offset, littleEndian: littleEndian))
    }

    static func float64(_ data: Foundation.Data, _ offset: Int, littleEndian: Bool) -> Double {
        return Double(bitPattern: uint64(data, offset, littleEndian: littleEndian))
    }

    static func int64Array(_ data: Foundation.Data, _ offset: Int, count: Int, littleEndian: Bool) -> [Int64] {
        return (0..<count).map { index in
            int64(data, offset + index * MemoryLayout<Int64>.size, littleEndian: littleEndian)
        }
    }

    static func float64Array(_ data: Foundation.Data, _ offset: Int, count: Int, littleEndian: Bool) -> [Double] {
        return (0..<count).map { index in
            float64(data, offset + index * MemoryLayout<Double>.size, littleEndian: littleEndian)
        }
    }

    /// Float→`Int` that never traps: non-finite maps to 0, out-of-range clamps,
    /// the rest truncates toward zero. A plain `Int(_:)` traps on all three and
    /// kills the sandboxed extension. Used for a corrupt `vox_offset`, and for the
    /// label paths in `MIQVolume` — a garbage float payload is full of finite
    /// values beyond `Int.max`, which an `isFinite` guard alone does not cover.
    static func safeInt(_ value: Float) -> Int {
        guard value.isFinite else { return 0 }
        if value >= Float(Int.max) { return Int.max }
        if value <= Float(Int.min) { return Int.min }
        return Int(value)
    }

    /// `Double` overload of `safeInt(_:)`, for the float64 payload paths.
    static func safeInt(_ value: Double) -> Int {
        guard value.isFinite else { return 0 }
        if value >= Double(Int.max) { return Int.max }
        if value <= Double(Int.min) { return Int.min }
        return Int(value)
    }

    static func isLikelyGzip(_ data: Foundation.Data) -> Bool {
        guard data.count >= 2 else {
            return false
        }
        return data[data.startIndex] == 0x1F && data[data.startIndex + 1] == 0x8B
    }

    /// The gzip trailer's ISIZE field: the uncompressed size mod 2^32, so a hint
    /// that wraps for streams over 4 GiB (see `initialInflateCapacity`). `nil` when
    /// the data is too short to be a gzip stream.
    static func gzipSizeHint(_ data: Foundation.Data) -> UInt32? {
        guard data.count >= 18 else { return nil }
        return data.withUnsafeBytes { bytes -> UInt32 in
            bytes.loadUnaligned(fromByteOffset: data.count - 4, as: UInt32.self)
        }.littleEndian
    }

    /// Initial output capacity for an in-memory inflate.
    ///
    /// The gzip trailer's ISIZE field is the uncompressed size **mod 2^32**, so it
    /// wraps for any stream over 4 GiB — it is a sizing hint only and can never
    /// bound the output. (Trusting it as a bound silently produced a short payload:
    /// a >4 GiB volume rendered with missing data and no error.) The stream's real
    /// end is what zlib validates the trailer against at `Z_STREAM_END`.
    ///
    /// The ratio bound keeps `avail_out` proportionate to the input so a bogus hint
    /// can't hand inflate a wildly oversized first window — DEFLATE expands at most
    /// ~1032:1, so 1100 is never under-allocated for a legitimate stream. The floor
    /// keeps a hint that wrapped to zero (a stream whose size is an exact multiple
    /// of 4 GiB) from starting at nothing.
    ///
    /// Over-allocating is cheap: measured Aug 2026, `Data(count:)` is demand-zeroed,
    /// so even `Data(count: 4 GB)` moves `phys_footprint` (what jetsam reads) by
    /// 0.0 MB; pages cost only what inflate actually writes. A lying trailer
    /// therefore buys an attacker virtual address space and nothing else.
    ///
    /// Not defended against: a *genuine* bomb (~4 MB inflating to ~4 GB), which does
    /// commit every page. That is deliberate — real sparse volumes (a mostly-zero
    /// segmentation mask) reach comparable ratios, so any bound tight enough to
    /// catch a bomb would reject legitimate data. The failure mode is a
    /// jetsam-killed short-lived preview extension: no data loss, no code execution,
    /// system recovers.
    static let inflateCapacityFloor = 1 << 16

    /// `expectedSize` is what the image header declares, when the caller knows it. It
    /// undoes the wrap: the result is the smallest size at or above it that agrees with
    /// ISIZE. Starting from the wrapped hint instead means doubling, and unlike a fresh
    /// `Data(count:)`, growing one zero-fills (commits) the new space: a 5.7 GB series
    /// peaked at 11.4 GB. Still only a hint, ignored beyond the ratio bound.
    static func initialInflateCapacity(compressedCount: Int, isize: UInt32, expectedSize: Int = 0) -> Int {
        var capacity = Int(isize)
        let ratioBound = compressedCount.multipliedReportingOverflow(by: 1100)
        if !ratioBound.overflow {
            capacity = Swift.min(capacity, ratioBound.partialValue)
            if expectedSize > capacity, expectedSize <= ratioBound.partialValue {
                let wraps = (expectedSize - Int(isize) + Int(UInt32.max)) >> 32
                capacity = Swift.min(Int(isize) + wraps << 32, ratioBound.partialValue)
            }
        }
        return Swift.max(capacity, inflateCapacityFloor)
    }

    /// Most output one `inflate` call may produce in the in-memory variants. The
    /// windows exist for cancellation: with the whole ISIZE hint as one window, a
    /// typical stream inflated in a single call and a dismissed preview's
    /// decompression (a large local `.mgz`/`.mif.gz`, the 4D `.nii.gz` expansion)
    /// could not stop until it finished. Chunking `avail_out` never changes
    /// inflate's output, and at 4 MiB the per-call overhead is immaterial (warm
    /// 611 MB `.mif.gz`: same minimum as 16 MiB windows). Each window is also one
    /// progress report for `ReadAhead.Rolling`, whose lead must cover the input a
    /// window consumes — don't raise this without raising that lead.
    static let inflateOutputWindow = 4 << 20

    /// `maxInputWindow` is internal and exists only so tests can exercise input
    /// refills without a 4 GiB fixture; production uses the `avail_in` maximum.
    ///
    /// Throws `CancellationError` (not `MIQError`) when the calling task is
    /// cancelled; that is polled between output windows.
    ///
    /// `onInputProgress` is called with the compressed bytes consumed so far
    /// before each output window — what `ReadAhead.Rolling` follows.
    ///
    /// `expectedSize`: see `initialInflateCapacity`.
    static func gunzip(
        _ data: Foundation.Data,
        expectedSize: Int = 0,
        maxInputWindow: Int = Int(UInt32.max),
        onInputProgress: ((Int) -> Void)? = nil
    ) throws -> Foundation.Data {
        guard data.count >= 18, maxInputWindow >= 1 else {
            throw MIQError.decompressionFailed
        }

        var stream = z_stream()
        guard inflateInit2_(&stream, 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw MIQError.decompressionFailed
        }
        defer { inflateEnd(&stream) }

        // Gzip trailer: last 4 bytes = ISIZE (uncompressed size mod 2^32,
        // little-endian). It seeds the first allocation and nothing else — see
        // `initialInflateCapacity`. The buffer grows until zlib reports the stream
        // end, so a wrapped or patched trailer costs a realloc, never a short read.
        let isize = data.withUnsafeBytes { bytes -> UInt32 in
            bytes.loadUnaligned(fromByteOffset: data.count - 4, as: UInt32.self)
        }.littleEndian

        var capacity = initialInflateCapacity(compressedCount: data.count, isize: isize, expectedSize: expectedSize)
        var output = Data(count: capacity)
        var produced = 0
        var status: Int32 = Z_OK
        var cancelled = false

        data.withUnsafeBytes { inBuf in
            guard let inBase = inBuf.bindMemory(to: Bytef.self).baseAddress else {
                status = Z_DATA_ERROR
                return
            }
            var fed = 0  // input bytes handed to zlib so far

            while true {
                if Task.isCancelled { cancelled = true; break }
                onInputProgress?(Int(stream.total_in))
                feedInputWindow(&stream, base: inBase, count: data.count, fed: &fed, maxWindow: maxInputWindow)
                status = output.withUnsafeMutableBytes { outBuf -> Int32 in
                    guard let outBase = outBuf.bindMemory(to: Bytef.self).baseAddress else {
                        return Z_DATA_ERROR
                    }
                    // Windowed for cancellation (`inflateOutputWindow`), which also
                    // keeps each window within `avail_out`'s UInt32.
                    let window = Swift.min(capacity - produced, inflateOutputWindow)
                    stream.next_out = outBase + produced
                    stream.avail_out = UInt32(window)
                    let ret = inflate(&stream, Z_NO_FLUSH)
                    produced += window - Int(stream.avail_out)
                    return ret
                }
                if status == Z_STREAM_END { break }
                if status != Z_OK && status != Z_BUF_ERROR { break }
                if stream.avail_out > 0 {
                    // Output space left but no stream end: zlib consumed the current
                    // input window. Truncated only once *all* input has been fed.
                    if fed < data.count { continue }
                    status = Z_DATA_ERROR
                    break
                }
                if produced < capacity { continue }  // buffer has room, just refill the window
                let grown = capacity.multipliedReportingOverflow(by: 2)
                guard !grown.overflow else {
                    status = Z_MEM_ERROR
                    break
                }
                capacity = grown.partialValue
                output.count = capacity              // growth is what guarantees forward progress
            }
        }

        if cancelled { throw CancellationError() }
        guard status == Z_STREAM_END else {
            throw MIQError.decompressionFailed
        }

        if produced < output.count {
            output.removeLast(output.count - produced)
        }
        return output
    }

    /// `avail_in` is a UInt32, so compressed input past 4 GiB is fed in windows,
    /// the same way output is. Refills only once zlib has consumed the current
    /// window. Chunking the input never changes inflate's output.
    private static func feedInputWindow(
        _ stream: inout z_stream,
        base: UnsafePointer<Bytef>,
        count: Int,
        fed: inout Int,
        maxWindow: Int
    ) {
        guard stream.avail_in == 0, fed < count else { return }
        let window = Swift.min(count - fed, maxWindow, Int(UInt32.max))
        stream.next_in = UnsafeMutablePointer(mutating: base + fed)
        stream.avail_in = UInt32(window)
        fed += window
    }

    /// Streaming gunzip that stops once at least `maxOutputBytes` have been
    /// produced (or the stream ends first). Used to decompress only the prefix a
    /// Quick Look preview actually reads (header + the requested volume) instead
    /// of the whole — often 100x less work for 4D files. Producing exactly the
    /// requested cap is a deliberate success, not a truncation error.
    ///
    /// For the full-stream case (cap >= uncompressed size) the chunked inflate
    /// produces byte-identical output to the single-shot `gunzip(_:)` above. Also
    /// polls cancellation between output windows, like `gunzip(_:)`.
    static func gunzip(
        _ data: Foundation.Data,
        maxOutputBytes: Int,
        maxInputWindow: Int = Int(UInt32.max),
        onInputProgress: ((Int) -> Void)? = nil
    ) throws -> Foundation.Data {
        guard data.count >= 18, maxOutputBytes >= 1, maxInputWindow >= 1 else {
            throw MIQError.decompressionFailed
        }

        let isize = data.withUnsafeBytes { bytes -> UInt32 in
            bytes.loadUnaligned(fromByteOffset: data.count - 4, as: UInt32.self)
        }.littleEndian

        // ISIZE only seeds the allocation (it wraps at 4 GiB — see
        // `initialInflateCapacity`). `maxOutputBytes` is the caller's contract and
        // the sole hard ceiling on what this produces.
        return try inflatePrefix(
            data,
            windowBits: 16 + MAX_WBITS,
            initialCapacity: initialInflateCapacity(compressedCount: data.count, isize: isize),
            maxOutputBytes: maxOutputBytes,
            maxInputWindow: maxInputWindow,
            onInputProgress: onInputProgress,
            verifyTrailer: false
        )
    }

    /// Inflates a zlib-wrapped (RFC 1950) stream, the encoding MetaImage writes
    /// for `CompressedData = True`, stopping once `maxOutputBytes` are produced.
    /// A gzip stream is accepted too (zlib's header auto-detection), since some
    /// writers emit one. Unlike gzip, zlib has no size trailer: the caller passes
    /// the payload size its header declares as the cap, and the ratio bound keeps
    /// a crafted header from sizing the first allocation off the compressed size.
    ///
    /// Unlike the gzip prefix path, the stream's check value (Adler-32, or a gzip
    /// CRC-32) must verify: a corrupted stream otherwise rendered as a valid image
    /// whenever it still filled the cap. MetaIO rejects these too
    /// (`MET_PerformUncompression` requires `Z_STREAM_END`). A stream that runs on
    /// past the declared size keeps its prefix, as MetaIO does — it can't be
    /// verified without decoding the rest.
    static func inflateZlib(
        _ data: Foundation.Data,
        maxOutputBytes: Int,
        maxInputWindow: Int = Int(UInt32.max)
    ) throws -> Foundation.Data {
        guard data.count >= 2, maxOutputBytes >= 1, maxInputWindow >= 1 else {
            throw MIQError.decompressionFailed
        }
        return try inflatePrefix(
            data,
            windowBits: 32 + MAX_WBITS,
            initialCapacity: initialInflateCapacity(compressedCount: data.count, isize: UInt32.max),
            maxOutputBytes: maxOutputBytes,
            maxInputWindow: maxInputWindow,
            onInputProgress: nil,
            verifyTrailer: true
        )
    }

    /// The capped inflate loop behind `gunzip(_:maxOutputBytes:)` and
    /// `inflateZlib`; `windowBits` selects the container. With `verifyTrailer`, a
    /// filled cap is only a success once zlib has checked the trailer (or the
    /// stream turns out to be longer than the cap); without it, a filled cap is a
    /// deliberate prefix stop that never reaches the trailer.
    private static func inflatePrefix(
        _ data: Foundation.Data,
        windowBits: Int32,
        initialCapacity: Int,
        maxOutputBytes: Int,
        maxInputWindow: Int,
        onInputProgress: ((Int) -> Void)?,
        verifyTrailer: Bool
    ) throws -> Foundation.Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw MIQError.decompressionFailed
        }
        defer { inflateEnd(&stream) }

        var capacity = Swift.min(initialCapacity, maxOutputBytes)
        var output = Data(count: capacity)
        var produced = 0
        var status: Int32 = Z_OK
        var cancelled = false
        var continuesPastCap = false

        data.withUnsafeBytes { inBuf in
            guard let inBase = inBuf.bindMemory(to: Bytef.self).baseAddress else {
                status = Z_DATA_ERROR
                return
            }
            var fed = 0  // input bytes handed to zlib so far

            while true {
                if Task.isCancelled { cancelled = true; break }
                onInputProgress?(Int(stream.total_in))
                feedInputWindow(&stream, base: inBase, count: data.count, fed: &fed, maxWindow: maxInputWindow)
                status = output.withUnsafeMutableBytes { outBuf -> Int32 in
                    guard let outBase = outBuf.bindMemory(to: Bytef.self).baseAddress else {
                        return Z_DATA_ERROR
                    }
                    let window = Swift.min(capacity - produced, inflateOutputWindow)
                    stream.next_out = outBase + produced
                    stream.avail_out = UInt32(window)
                    let ret = inflate(&stream, Z_NO_FLUSH)
                    produced += window - Int(stream.avail_out)
                    return ret
                }
                if status == Z_STREAM_END { break }
                if status != Z_OK && status != Z_BUF_ERROR { break }
                if stream.avail_out > 0 {               // input window consumed
                    if fed < data.count { continue }    // more input to feed
                    break                               // input ended before the stream did
                }
                if produced < capacity { continue }     // buffer has room, refill the window
                if capacity == maxOutputBytes { break } // requested prefix produced: deliberate stop
                let grown = capacity.multipliedReportingOverflow(by: 2)
                capacity = grown.overflow ? maxOutputBytes : Swift.min(grown.partialValue, maxOutputBytes)
                output.count = capacity
            }

            // The cap filled before zlib reached the trailer: keep inflating into a
            // one-byte scratch buffer, as MetaIO does, until the stream ends (the
            // check value verified) or yields a byte past the cap.
            guard verifyTrailer, !cancelled, produced == maxOutputBytes,
                  status == Z_OK || status == Z_BUF_ERROR else { return }
            var scratch: Bytef = 0
            while true {
                feedInputWindow(&stream, base: inBase, count: data.count, fed: &fed, maxWindow: maxInputWindow)
                status = withUnsafeMutablePointer(to: &scratch) { byte -> Int32 in
                    stream.next_out = byte
                    stream.avail_out = 1
                    return inflate(&stream, Z_NO_FLUSH)
                }
                if status == Z_STREAM_END { break }
                if status != Z_OK && status != Z_BUF_ERROR { break }
                if stream.avail_out == 0 { continuesPastCap = true; break }
                if status == Z_OK, stream.avail_in > 0 { continue }
                if stream.avail_in == 0, fed < data.count { continue }
                break                                   // input ended before the trailer
            }
        }

        if cancelled { throw CancellationError() }
        // Success: the whole stream decompressed, OR we filled the requested cap
        // (a deliberate early stop). Z_BUF_ERROR with a filled cap is expected —
        // it means "no output space left", which is exactly why we stopped. A
        // verified cap needs the trailer or proof the stream runs on, and never
        // accepts a zlib error.
        let filledCap = verifyTrailer ? continuesPastCap : produced == maxOutputBytes
        guard status == Z_STREAM_END || filledCap else {
            throw MIQError.decompressionFailed
        }
        if produced < output.count {
            output.removeLast(output.count - produced)
        }
        return output
    }

    /// Streaming gunzip that pulls compressed bytes from `handle` in chunks and
    /// stops as soon as `hasEnough(produced)` returns `true` — or the input ends
    /// first (full decompression). The point is the *read*: it touches the file
    /// only as far into the compressed stream as the requested output prefix
    /// needs, so on a network volume it never reads the tail. (The in-memory
    /// `gunzip(_:maxOutputBytes:)` above can't do this — `Data(contentsOf:)` on a
    /// network mount reads every byte before inflate runs, because `.mappedIfSafe`
    /// won't map a remote volume.)
    ///
    /// `hasEnough` is re-evaluated after each inflate step against the cumulative
    /// output; it returns `false` until the caller can compute its bound (e.g.
    /// once the header is present). When it never becomes `true`, the whole stream
    /// is decompressed and the output is byte-identical to `gunzip(_:)`.
    ///
    /// Cancellation is checked before each input chunk, so a dismissed preview
    /// stops pulling compressed bytes off a slow mount instead of running the
    /// stream to completion. Throws `CancellationError` in that case (callers
    /// already treat it distinctly from `MIQError`).
    static func gunzip(
        from handle: FileHandle,
        inputChunkBytes: Int = 1 << 18,
        hasEnough: (Foundation.Data) -> Bool
    ) throws -> Foundation.Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw MIQError.decompressionFailed
        }
        defer { inflateEnd(&stream) }

        var output = Foundation.Data()
        var outChunk = [UInt8](repeating: 0, count: inputChunkBytes)
        let outCapacity = outChunk.count
        var done = false
        var sawStreamEnd = false

        while !done {
            try Task.checkCancellation()
            guard let input = try handle.read(upToCount: inputChunkBytes), !input.isEmpty else {
                break // compressed input exhausted before `hasEnough` — full stream
            }
            try input.withUnsafeBytes { (inBuf: UnsafeRawBufferPointer) in
                guard let inBase = inBuf.bindMemory(to: Bytef.self).baseAddress else {
                    throw MIQError.decompressionFailed
                }
                stream.next_in = UnsafeMutablePointer(mutating: inBase)
                stream.avail_in = UInt32(input.count)
                while stream.avail_in > 0 {
                    let ret: Int32 = outChunk.withUnsafeMutableBytes { (outBuf: UnsafeMutableRawBufferPointer) -> Int32 in
                        guard let outBase = outBuf.bindMemory(to: Bytef.self).baseAddress else {
                            return Z_MEM_ERROR
                        }
                        stream.next_out = outBase
                        stream.avail_out = UInt32(outCapacity)
                        let r = inflate(&stream, Z_NO_FLUSH)
                        let produced = outCapacity - Int(stream.avail_out)
                        if produced > 0 { output.append(outBase, count: produced) }
                        return r
                    }
                    if ret == Z_STREAM_END { sawStreamEnd = true; done = true; break }
                    if ret == Z_BUF_ERROR { break } // no progress possible — need more input
                    guard ret == Z_OK else { throw MIQError.decompressionFailed }
                    if hasEnough(output) { done = true; break }
                }
            }
            if !done && hasEnough(output) { done = true }
        }

        // A bounded early stop (`hasEnough`) is a deliberate success. Only a stream
        // that ran dry without ever ending *and* without satisfying the bound is a
        // real failure — that's a truncated/corrupt member.
        guard done || sawStreamEnd else {
            throw MIQError.decompressionFailed
        }
        return output
    }

    static func uint16(_ data: Foundation.Data, _ offset: Int, littleEndian: Bool) -> UInt16 {
        let base = data.startIndex + offset
        let b0 = UInt16(data[base])
        let b1 = UInt16(data[base + 1])
        if littleEndian {
            return b0 | (b1 << 8)
        }
        return (b0 << 8) | b1
    }

    static func uint32(_ data: Foundation.Data, _ offset: Int, littleEndian: Bool) -> UInt32 {
        let base = data.startIndex + offset
        let b0 = UInt32(data[base])
        let b1 = UInt32(data[base + 1])
        let b2 = UInt32(data[base + 2])
        let b3 = UInt32(data[base + 3])
        if littleEndian {
            return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
        }
        return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
    }

    static func uint64(_ data: Foundation.Data, _ offset: Int, littleEndian: Bool) -> UInt64 {
        let base = data.startIndex + offset
        let b0 = UInt64(data[base])
        let b1 = UInt64(data[base + 1])
        let b2 = UInt64(data[base + 2])
        let b3 = UInt64(data[base + 3])
        let b4 = UInt64(data[base + 4])
        let b5 = UInt64(data[base + 5])
        let b6 = UInt64(data[base + 6])
        let b7 = UInt64(data[base + 7])
        if littleEndian {
            return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24) | (b4 << 32) | (b5 << 40) | (b6 << 48) | (b7 << 56)
        }
        return (b0 << 56) | (b1 << 48) | (b2 << 40) | (b3 << 32) | (b4 << 24) | (b5 << 16) | (b6 << 8) | b7
    }
}