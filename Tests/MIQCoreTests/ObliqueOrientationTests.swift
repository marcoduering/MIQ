import Foundation
import Testing
@testable import MIQCore

/// Double-oblique affines, where two storage axes share a dominant world axis (#13).
struct ObliqueOrientationTests {
    /// Sform-style rows of `first · second · …`, columns scaled by an anisotropic voxel size.
    private func rows(_ rotations: [(axis: Int, degrees: Double)]) -> [[Float]] {
        var m: [[Double]] = [[1, 0, 0], [0, 1, 0], [0, 0, 1]]
        for (axis, degrees) in rotations {
            let (c, s) = (cos(degrees * .pi / 180), sin(degrees * .pi / 180))
            let (i, j) = ((axis + 1) % 3, (axis + 2) % 3)
            // Right-multiplying by a rotation about `axis` mixes columns i and j.
            m = m.map { row in
                var out = row
                out[i] = c * row[i] + s * row[j]
                out[j] = c * row[j] - s * row[i]
                return out
            }
        }
        let voxelSize = [0.5, 1, 8]
        return m.map { row in zip(row, voxelSize).map { Float($0 * $1) } + [0] }
    }

    private func code(_ rows: [[Float]]) -> String? {
        OrientationFrame.from(srowX: rows[0], srowY: rows[1], srowZ: rows[2], source: .sform)?.code
    }

    /// Expected codes match nibabel's `aff2axcodes`.
    @Test
    func doubleObliqueRotationsResolve() {
        #expect(code(rows([(0, 40), (1, 40)])) == "RAS")
        #expect(code(rows([(2, 40), (0, 50)])) == "RSP")
        #expect(code(rows([(0, 30), (1, 30), (2, 30)])) == "RAS")
    }

    @Test
    func parallelColumnsMakeNoAnatomicalClaim() {
        #expect(code([[1, 2, 0, 0], [1, 2, 0, 0], [0, 0, 1, 0]]) == nil)
    }
}
