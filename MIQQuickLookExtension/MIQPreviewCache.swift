import AppKit
import MIQCore

/// Cached bundle of everything the preview UI needs for one (file, settings)
/// combination. Caching at this granularity lets `load()` skip parsing,
/// decompression, slicing, and windowing entirely on a hit.
final class MIQPreviewBundle: NSObject {
    let slices: [SlicePlane: NSImage]
    let orientations: [SlicePlane: SliceOrientationLabels]
    let metadataEntries: [MetadataEntry]
    /// Volumes along the 4th axis, so a cache hit shows the Volumes scrubber at
    /// once rather than only after the interactive state is re-read.
    let volumeCount: Int

    /// Bitmap bytes (RGBA), the cost `MIQPreviewCache` counts against its limit.
    /// `MIQImageBridge` makes the images at one point per pixel.
    var cost: Int {
        slices.values.reduce(0) { $0 + Int($1.size.width) * Int($1.size.height) * 4 }
    }

    init(slices: [SlicePlane: NSImage],
         orientations: [SlicePlane: SliceOrientationLabels],
         metadataEntries: [MetadataEntry],
         volumeCount: Int) {
        self.slices = slices
        self.orientations = orientations
        self.metadataEntries = metadataEntries
        self.volumeCount = volumeCount
    }
}

enum MIQPreviewCache {
    /// About 20 files at the largest slice size (three 512 × 512 RGBA slices each).
    private static let costLimitBytes = 64 * 1024 * 1024

    private nonisolated(unsafe) static let cache: NSCache<NSString, MIQPreviewBundle> = {
        let cache = NSCache<NSString, MIQPreviewBundle>()
        cache.totalCostLimit = costLimitBytes
        return cache
    }()

    static func bundle(for key: String) -> MIQPreviewBundle? {
        return cache.object(forKey: key as NSString)
    }

    static func insert(_ bundle: MIQPreviewBundle, for key: String) {
        cache.setObject(bundle, forKey: key as NSString, cost: bundle.cost)
    }

    /// Key derivable without parsing. File path + mtime uniquely identifies
    /// the file's contents; any setting that changes pixel output must be
    /// included here (see ARCHITECTURE.md).
    static func makeKey(
        fileURL: URL,
        maxDimension: Int,
        options: RenderingOptions
    ) -> String {
        let path = fileURL.standardizedFileURL.path
        let modDate: String
        if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
           let date = attrs[.modificationDate] as? Date {
            modDate = String(format: "%.6f", date.timeIntervalSinceReferenceDate)
        } else {
            modDate = ""
        }
        return "\(path)|\(modDate)|\(maxDimension)|\(options.lowerPercentile)|\(options.upperPercentile)|\(options.orientation.rawValue)|\(options.segmentationColoring.rawValue)"
    }
}
