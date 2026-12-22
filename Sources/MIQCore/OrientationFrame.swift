import Foundation

/// Provenance of an `OrientationFrame` — which header field the anatomical
/// mapping was derived from. Useful for diagnostics and for tie-breaking when
/// multiple sources are present.
public enum OrientationSource: String, Sendable, Hashable {
    case sform
    case qform
    case mifLayout
    case mghDirectionCosines
    case nrrdSpaceDirections
    case metaImageTransform
}

/// Authoritative per-storage-axis anatomical mapping for a volume. When non-nil,
/// every storage axis has a distinct anatomical role (R/L, A/P, S/I); when nil,
/// the file's orientation is genuinely undeterminable.
///
/// Built once at parse time by each format-specific parser, then consumed by
/// `OrientationResolver` as the single source of truth for both display labels
/// and slice planning. `nil` causes the resolver to emit `SliceOrientationLabels.unknown`
/// and reoriented view modes to fall back to `.stored` slicing.
public struct OrientationFrame: Sendable, Hashable {
    public let axes: [StorageAxisOrientation]
    public let source: OrientationSource

    public init(axes: [StorageAxisOrientation], source: OrientationSource) {
        self.axes = axes
        self.source = source
    }

    /// Three-letter code, e.g. "RAS".
    public var code: String { axes.map(\.letter).joined() }

    /// Build a frame from three sform-style row vectors (one per world axis: x, y, z).
    /// Storage axes are the columns. The largest remaining |direction cosine| is
    /// assigned first and each world axis is used once, so double-oblique scans whose
    /// columns share a dominant world axis still resolve (as in nibabel's
    /// `io_orientation`). Returns nil when the columns don't span three dimensions
    /// (zero, parallel or non-finite).
    public static func from(
        srowX: [Float],
        srowY: [Float],
        srowZ: [Float],
        source: OrientationSource
    ) -> OrientationFrame? {
        // Unit columns, so voxel size doesn't influence the assignment. Double keeps
        // nearly equal Float components from rounding into ties.
        let columns = (0..<3).map { col -> [Double] in
            let v = [srowX, srowY, srowZ].map { Double($0[safe: col] ?? 0) }
            let norm = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
            return v.map { $0 / norm }
        }
        let (a, b, c) = (columns[0], columns[1], columns[2])
        let determinant = a[0] * (b[1] * c[2] - b[2] * c[1])
            - a[1] * (b[0] * c[2] - b[2] * c[0])
            + a[2] * (b[0] * c[1] - b[1] * c[0])
        // A zero column gives NaN, which fails this check too.
        guard abs(determinant) > 0.01 else { return nil }

        let worldAxes: [AnatomicalAxis] = [.rightLeft, .anteriorPosterior, .superiorInferior]
        var axes = [StorageAxisOrientation?](repeating: nil, count: 3)
        var freeRows = [0, 1, 2]
        while !freeRows.isEmpty {
            var best = (col: 0, row: 0, magnitude: -1.0)
            for col in 0..<3 where axes[col] == nil {
                for row in freeRows where abs(columns[col][row]) > best.magnitude {
                    best = (col, row, abs(columns[col][row]))
                }
            }
            axes[best.col] = StorageAxisOrientation(
                axis: worldAxes[best.row],
                positive: columns[best.col][best.row] >= 0
            )
            freeRows.removeAll { $0 == best.row }
        }
        return OrientationFrame(axes: axes.compactMap { $0 }, source: source)
    }

    /// Build a frame from a NIfTI qform quaternion. `qfac` is `pixdim[0]`'s sign
    /// (+1 or -1) — the spec reflects the k-axis when `qfac < 0`. Caller must
    /// only invoke this when `qform_code > 0`: all-zero `b/c/d` is the identity
    /// rotation, not a missing one.
    public static func fromQuaternion(b: Float, c: Float, d: Float, qfac: Float) -> OrientationFrame? {
        let rows = quaternionRows(b: b, c: c, d: d, qfac: qfac)
        return from(srowX: rows[0], srowY: rows[1], srowZ: rows[2], source: .qform)
    }

    /// The qform's rotation matrix (qfac applied) as three sform-style rows, so it
    /// can be compared column by column with an sform.
    static func quaternionRows(b: Float, c: Float, d: Float, qfac: Float) -> [[Float]] {
        let aSquared = max(0, 1 - b * b - c * c - d * d)
        let a = aSquared.squareRoot()
        let qfacSign: Float = qfac < 0 ? -1 : 1

        // NIfTI-1 spec: R = [[a²+b²-c²-d², 2(bc-ad), 2(bd+ac)],
        //                   [2(bc+ad), a²+c²-b²-d², 2(cd-ab)],
        //                   [2(bd-ac), 2(cd+ab), a²+d²-b²-c²]]
        // The third column is then scaled by qfac to account for left-handed coords.
        let r00 = a * a + b * b - c * c - d * d
        let r01 = 2 * (b * c - a * d)
        let r02 = 2 * (b * d + a * c) * qfacSign
        let r10 = 2 * (b * c + a * d)
        let r11 = a * a + c * c - b * b - d * d
        let r12 = 2 * (c * d - a * b) * qfacSign
        let r20 = 2 * (b * d - a * c)
        let r21 = 2 * (c * d + a * b)
        let r22 = (a * a + d * d - b * b - c * c) * qfacSign

        return [
            [r00, r01, r02],
            [r10, r11, r12],
            [r20, r21, r22]
        ]
    }
}
