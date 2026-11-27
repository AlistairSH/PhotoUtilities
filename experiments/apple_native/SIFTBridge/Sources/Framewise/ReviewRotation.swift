import CoreImage
import Foundation
import ImageIO
import NativePhotoAnalysis
import Photos
import UniformTypeIdentifiers

struct ReviewRotation {
    var savedSource: AnalyzedSource?
    var savedTurns = 0
    var saveFailure: String?
    var pendingTurns: Int

    init(source: AnalyzedSource) {
        pendingTurns = source.rotation.quarter_turns_clockwise
    }

    var totalTurns: Int { (savedTurns + pendingTurns) % 4 }

    mutating func rotateLeft() {
        pendingTurns = (pendingTurns + 3) % 4
        saveFailure = nil
    }

    mutating func didSave(_ source: AnalyzedSource) {
        savedSource = source
        savedTurns = totalTurns
        pendingTurns = 0
        saveFailure = nil
    }

    // EXIF includes mirrored orientations. Compose the display turn after that transform.
    static func orientation(_ original: Int, turnedClockwise turns: Int) -> Int {
        let cycle = [0, 6, 7, 8, 5, 2, 3, 4, 1]
        return (0..<turns).reduce((1...8).contains(original) ? original : 1) { value, _ in cycle[value] }
    }

    static func supportsFile(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return [.jpeg, .png, .tiff, .heic, .heif].contains(type)
    }

    static func saveFile(_ source: AnalyzedSource, turns: Int) throws -> AnalyzedSource {
        let url = source.input.url
        guard supportsFile(url) else { throw SaveError.losslessUnavailable }
        var coordinationError: NSError?
        var outcome: Result<AnalyzedSource, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { coordinated in
            outcome = Result { try saveCoordinatedFile(source, at: coordinated, turns: turns) }
        }
        // A completed replacement is authoritative even if the provider reports an error afterward.
        if let outcome { return try outcome.get() }
        if let coordinationError { throw coordinationError }
        throw SaveError.losslessUnavailable
    }

    private static func saveCoordinatedFile(_ source: AnalyzedSource, at url: URL, turns: Int) throws -> AnalyzedSource {
        try Task.checkCancellation()
        let manager = FileManager.default
        let baseline = try FileFavorite.fileStat(url)
        guard try source.matchesFile(at: url) else { throw SaveError.sourceChanged }
        guard let image = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(image) == 1,
              let type = CGImageSourceGetType(image) else { throw SaveError.unreadable }
        guard baseline.st_mode & 0o222 != 0, manager.isWritableFile(atPath: url.path) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        guard [.jpeg, .png, .tiff, .heic, .heif].contains(UTType(type as String)) else {
            throw SaveError.losslessUnavailable
        }

        // Stage on the same volume and publish only after verifying the result and source.
        let directory = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                        appropriateFor: url, create: true)
        defer { try? manager.removeItem(at: directory) }
        let candidate = directory.appendingPathComponent(url.lastPathComponent)
        guard let destination = CGImageDestinationCreateWithURL(candidate as CFURL, type, 1, nil) else {
            throw SaveError.losslessUnavailable
        }
        guard let metadata = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [String: Any] else {
            throw SaveError.unreadable
        }
        let original = metadata[kCGImagePropertyOrientation as String] as? Int ?? 1
        let target = orientation(original, turnedClockwise: turns)
        let options = [kCGImageDestinationOrientation: target] as CFDictionary
        guard CGImageDestinationCopyImageSource(destination, image, options, nil),
              let written = CGImageSourceCreateWithURL(candidate as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(written, 0, nil) as? [String: Any],
              (properties[kCGImagePropertyOrientation as String] as? Int ?? 1) == target,
              containsProperties(comparableProperties(metadata), in: comparableProperties(properties)),
              preservesAuxiliaryData(image, in: written) else {
            throw SaveError.losslessUnavailable
        }
        let updated = try source.replacingFile(at: source.input.url, withBytesAt: candidate)
        do {
            try FileFavorite.publishReplacement(at: url, candidate: candidate, digest: updated.sha256,
                                                baseline: baseline, matches: { try source.matchesFile(at: url) })
        } catch FileFavorite.StorageError.changed {
            throw SaveError.sourceChanged
        }
        return updated
    }

    private static func comparableProperties(_ properties: [String: Any]) -> [String: Any] {
        var result = properties
        result.removeValue(forKey: kCGImagePropertyFileSize as String)
        result.removeValue(forKey: kCGImagePropertyOrientation as String)
        let tiffKey = kCGImagePropertyTIFFDictionary as String
        if var tiff = result[tiffKey] as? [String: Any] {
            tiff.removeValue(forKey: kCGImagePropertyTIFFOrientation as String)
            result[tiffKey] = tiff.isEmpty ? nil : tiff
        }
        return result
    }

    // ImageIO may add default EXIF fields when creating orientation metadata.
    // Every pre-existing property outside the orientation fields must survive.
    private static func containsProperties(_ original: [String: Any], in candidate: [String: Any]) -> Bool {
        original.allSatisfy { key, value in
            guard let updated = candidate[key] else { return false }
            if let nested = value as? [String: Any], let updated = updated as? [String: Any] {
                return containsProperties(nested, in: updated)
            }
            return NSDictionary(dictionary: [key: value]).isEqual(to: [key: updated])
        }
    }

    private static func preservesAuxiliaryData(_ source: CGImageSource, in candidate: CGImageSource) -> Bool {
        var types = [kCGImageAuxiliaryDataTypeHDRGainMap, kCGImageAuxiliaryDataTypeDepth,
                     kCGImageAuxiliaryDataTypeDisparity, kCGImageAuxiliaryDataTypePortraitEffectsMatte,
                     kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte,
                     kCGImageAuxiliaryDataTypeSemanticSegmentationHairMatte,
                     kCGImageAuxiliaryDataTypeSemanticSegmentationTeethMatte,
                     kCGImageAuxiliaryDataTypeSemanticSegmentationGlassesMatte,
                     kCGImageAuxiliaryDataTypeSemanticSegmentationSkyMatte]
        if #available(macOS 15, iOS 18, *) { types.append(kCGImageAuxiliaryDataTypeISOGainMap) }
        return types.allSatisfy { type in
            guard let original = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, type) as NSDictionary? else {
                return true
            }
            guard let output = CGImageSourceCopyAuxiliaryDataInfoAtIndex(candidate, 0, type) as NSDictionary?,
                  let data = original[kCGImageAuxiliaryDataInfoData] as? Data else { return false }
            return data == output[kCGImageAuxiliaryDataInfoData] as? Data
        }
    }

    static func savePhotos(_ source: AnalyzedSource, identifier: String, turns: Int,
                           loadedAt: Date) async throws -> (AnalyzedSource, PickedPhotoFile) {
        try await ReviewRemoval.authorizePhotosAccess()
        try Task.checkCancellation()
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject,
              asset.mediaType == .image, !asset.mediaSubtypes.contains(.photoLive),
              asset.canPerform(.content) else { throw SaveError.photosUnavailable }
        if let modified = asset.modificationDate, modified > loadedAt { throw SaveError.sourceChanged }

        let input: PHContentEditingInput = try await withCheckedThrowingContinuation { continuation in
            let options = PHContentEditingInputRequestOptions()
            options.isNetworkAccessAllowed = true
            options.canHandleAdjustmentData = { _ in false }
            asset.requestContentEditingInput(with: options) { input, info in
                if let input { continuation.resume(returning: input) }
                else { continuation.resume(throwing: info[PHContentEditingInputErrorKey] as? Error ?? SaveError.photosUnavailable) }
            }
        }
        try Task.checkCancellation()
        guard let url = input.fullSizeImageURL else { throw SaveError.unreadable }
        let output = PHContentEditingOutput(contentEditingInput: input)
        let destination = try output.renderedContentURL(for: .jpeg)
        let oriented = orientation(Int(input.fullSizeImageOrientation), turnedClockwise: turns)
        let (updated, copy) = try await Task.detached(priority: .userInitiated) {
            guard let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: false]) else {
                throw SaveError.unreadable
            }
            var properties = image.properties
            properties[kCGImagePropertyOrientation as String] = 1
            var tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            properties[kCGImagePropertyTIFFDictionary as String] = tiff
            let turned = image.oriented(forExifOrientation: Int32(oriented)).settingProperties(properties)
            let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
            try CIContext().writeJPEGRepresentation(of: turned, to: destination,
                colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!, options: [quality: 1])
            let copy = try PickedPhotoFile(copying: destination, preferredName: source.input.url.lastPathComponent)
            return (try source.replacingFile(at: copy.url, withBytesAt: copy.url), copy)
        }.value
        guard let current = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject,
              current.modificationDate == asset.modificationDate else { throw SaveError.sourceChanged }
        output.adjustmentData = PHAdjustmentData(formatIdentifier: "local.photoutilities.review.rotation",
            formatVersion: "1", data: Data([UInt8(turns)]))
        try Task.checkCancellation()
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest(for: current).contentEditingOutput = output
        }
        return (updated, copy)
    }

    enum SaveError: LocalizedError {
        case sourceChanged, unreadable, losslessUnavailable, photosUnavailable

        var errorDescription: String? {
            switch self {
            case .sourceChanged: "This photo changed since it was loaded. Choose it again before saving a rotation."
            case .unreadable: "Framewise couldn’t read the full-resolution photo."
            case .losslessUnavailable: "Framewise couldn’t update this file’s orientation without rewriting its image data. The file was left intact."
            case .photosUnavailable: "Photos doesn’t allow Framewise to edit this asset. For Live Photos, rotate the photo in Photos."
            }
        }
    }
}
