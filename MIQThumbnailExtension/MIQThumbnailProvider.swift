import AppKit
import OSLog
import QuickLookThumbnailing
import MIQCore

/// Quick Look thumbnail provider. Renders the axial centre slice of volume 0
/// as a static image — no labels, crosshair, interaction, or 4D navigation.
///
/// Claims the broad gzip UTIs (`public.gzip` / `org.gnu.gnu-zip-archive`)
/// because macOS resolves `.nii.gz` to `org.gnu.gnu-zip-archive`, not to the
/// narrow `org.nifti.nii-gz` UTI. Unrelated `.gz` archives are declined via
/// `MIQFileKind` so they keep the system archive icon.
final class MIQThumbnailProvider: QLThumbnailProvider {
    private let logger = MIQLogger.make(category: "thumbnail")

    override func provideThumbnail(
        for request: QLFileThumbnailRequest,
        _ handler: @escaping (QLThumbnailReply?, Error?) -> Void
    ) {
        let url = request.fileURL

        guard MIQConfig.showThumbnails else {
            handler(nil, nil)
            return
        }

        guard let kind = MIQFileKind(url: url) else {
            logger.notice("declining non-volume file, deferring to system icon: \(url.lastPathComponent, privacy: .private(mask: .hash))")
            handler(nil, nil)
            return
        }

        // Off by default: thumbnailing a network share means a parse per file
        // while browsing, which can hammer a slow mount. Local files are unaffected.
        let isLocal = VolumeLocation.isLocal(url)
        if !MIQConfig.showThumbnailsOnNetworkVolumes, !isLocal {
            logger.notice("declining thumbnail on network volume (disabled in settings): \(url.lastPathComponent, privacy: .private(mask: .hash))")
            handler(nil, nil)
            return
        }

        // A large file whose centre slice needs a full read/decompression would
        // cost one full gunzip per icon. Only large files pay a header probe: a local
        // NRRD/MetaImage, whose extension doesn't say whether the payload is
        // compressed, and a compressed or remote NIfTI, for its number of volumes.
        let fileSize = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        let threshold = MIQConfig.thumbnailSizeLimitBytes
        let hasRawPayload = kind.headerDecidesCompression && isLocal && (fileSize ?? 0) > threshold
            && MIQParser.hasRawPayload(at: url, kind: kind)
        let probesNifti = kind == .niiGz || (kind == .nii && !isLocal)
        let niftiVolumeCount = probesNifti && (fileSize ?? 0) > threshold
            ? MIQParser.niftiVolumeCount(at: url, kind: kind)
            : nil
        if kind.declinesThumbnail(fileSizeBytes: fileSize, isLocal: isLocal, thresholdBytes: threshold,
                                  hasRawPayload: hasRawPayload, niftiVolumeCount: niftiVolumeCount) {
            logger.notice("declining thumbnail for large \(kind.displayName, privacy: .public) file (\((fileSize ?? 0) / 1_048_576, privacy: .public) MB): \(url.lastPathComponent, privacy: .private(mask: .hash))")
            handler(nil, nil)
            return
        }

        do {
            let image = try Self.renderAxialCenter(url: url, request: request)
            let contextSize = Self.aspectFit(imageSize: image.size, within: request.maximumSize)
            let reply = QLThumbnailReply(contextSize: contextSize, currentContextDrawing: {
                image.draw(in: NSRect(origin: .zero, size: contextSize))
                return true
            })
            logger.notice("thumbnail rendered for: \(url.lastPathComponent, privacy: .private(mask: .hash))")
            handler(reply, nil)
        } catch {
            logger.error("thumbnail failed for \(url.lastPathComponent, privacy: .private(mask: .hash)): \(error.logCode, privacy: .public): \(error.localizedDescription, privacy: .private)")
            handler(nil, error)
        }
    }

    // MARK: - Rendering

    private static func renderAxialCenter(url: URL, request: QLFileThumbnailRequest) throws -> NSImage {
        try withSecurityScopedAccess(to: url) {
            let image = try MIQParser().parse(url: url)
            let volume = MIQVolume(image: image)

            let options = RenderingOptions(
                lowerPercentile: MIQConfig.thumbnailWindowLowerPercentile,
                upperPercentile: MIQConfig.thumbnailWindowUpperPercentile,
                orientation: MIQConfig.thumbnailImageOrientation,
                segmentationColoring: MIQConfig.thumbnailSegmentationColoring
            )

            // Detection self-decodes volume 0's three center planes, so it only
            // runs when colouring is enabled (`segmentationDetectionEligible`
            // returns false for `.off`) — a grayscale thumbnail still decodes
            // exactly one slice. With a LUT active, windowing is replaced.
            let lut = volume.buildSegmentationLut(options: options)
            let slice = volume.centerSlice(
                plane: .axial,
                volumeIndex: 0,
                maxDimension: thumbnailPixelBudget(for: request),
                options: options,
                windowBounds: nil,
                lut: lut
            )

            guard let nsImage = MIQImageBridge.makeNSImage(from: slice) else {
                throw MIQError.malformedFile("thumbnail: could not build an image from the axial centre slice")
            }
            return nsImage
        }
    }

    /// Pixel cap for the rendered slice, derived from the requested size × scale
    /// and clamped so an unusually large request can't blow the render budget.
    private static func thumbnailPixelBudget(for request: QLFileThumbnailRequest) -> Int {
        let longestPoints = max(request.maximumSize.width, request.maximumSize.height)
        let pixels = Int((longestPoints * request.scale).rounded())
        // Cap at 512: medical volumes are rarely >256² per slice, so a larger
        // render budget only upscales (nearest-neighbor) without adding detail.
        return min(512, max(64, pixels))
    }

    private static func aspectFit(imageSize: CGSize, within maxSize: CGSize) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0,
              maxSize.width > 0, maxSize.height > 0 else { return maxSize }
        let scale = min(maxSize.width / imageSize.width, maxSize.height / imageSize.height)
        return CGSize(width: max(1, imageSize.width * scale), height: max(1, imageSize.height * scale))
    }

    private static func withSecurityScopedAccess<T>(to url: URL, _ body: () throws -> T) throws -> T {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
        return try body()
    }
}
