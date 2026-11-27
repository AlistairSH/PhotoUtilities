import Foundation
import CryptoKit
import ImageIO
import Vision
import NativePhotoCore
import NativeSIFT

public struct AnalysisInput: Sendable, Codable {
    /// Source identity is independent of its location; a future Photos adapter can supply an asset ID.
    public let id: String
    public let url: URL
    public let keepsEmbeddedOrientation: Bool?
    public init(id: String, url: URL, keepsEmbeddedOrientation: Bool? = nil) {
        self.id = id
        self.url = url
        self.keepsEmbeddedOrientation = keepsEmbeddedOrientation
    }
}
public struct AnalysisProgress: Sendable {
    public enum Stage: String, Sendable { case validating, analyzing, matching, ranking, verifying, complete }
    public let stage: Stage
    public let completed: Int
    public let total: Int
    public let sourceID: String?
}
public struct AnalyzedSource: Sendable, Codable {
    public let input: AnalysisInput
    public let sha256: String
    public let rotation: RotationEvidence
    public let siftKeypoints: Int

    public func replacingFile(at url: URL, withBytesAt stagedURL: URL) throws -> AnalyzedSource {
        let digest = try AnalysisCoordinator.digest(stagedURL, checkpoint: { try Task.checkCancellation() })
        return AnalyzedSource(input: AnalysisInput(id: input.id, url: url, keepsEmbeddedOrientation: true),
                              sha256: digest, rotation: rotation, siftKeypoints: siftKeypoints)
    }

    /// A verified metadata edit changes the file hash without invalidating analysis.
    public func withMetadataChecksum(_ checksum: String) -> AnalyzedSource {
        AnalyzedSource(input: input, sha256: checksum, rotation: rotation, siftKeypoints: siftKeypoints)
    }

    public func matchesFile(at url: URL) throws -> Bool {
        try AnalysisCoordinator.digest(url, checkpoint: { try Task.checkCancellation() }) == sha256
    }

    public func matchesFile() throws -> Bool {
        try matchesFile(at: input.url)
    }
}
public struct PhotoReview: Sendable, Codable {
    public let sourceID: String
    public let tier: String
    public let reasons: [String]
    public let compositionAdvisories: [String]
    public let topPickReasons: [String]
    public let possibleMissedFocus: Bool
    public let focusReasons: [String]
    public let relativeFocus: String?
    public let rankWithinSet: Int
    public let setSize: Int
    public var tierLabel: String { tier == "Review" ? "Keep & Review" : tier }
}
public struct AnalysisConfiguration: Sendable, Codable {
    public let autoRotate: Bool
    public let visionFeaturePrintRevision: Int
    public let visionThreshold: Double
    public let likelyThreshold: Double
    public let openCVVersion: String
    public let numericalBackend: String
    public let operatingSystem: String
}
public struct AnalysisPairEvidence: Sendable, Codable {
    public let a: Int
    public let b: Int
    public let visionDistance: Double
    public let sift: SIFTMatch
}
public struct AnalysisResult: Sendable, Codable {
    public let configuration: AnalysisConfiguration
    /// Monotonic wall-clock seconds by phase, plus total; optional for older saved results.
    public let timings: [String: Double]?
    public let sources: [AnalyzedSource]
    public let batch: ReviewBatch
    public let pairEvidence: [AnalysisPairEvidence]
    public let photos: [PhotoReview]
    public let orderedGroups: [[Int]]
    public let orderedUngrouped: [Int]
    /// Complete policy evidence, reasons and measurements, in the existing review JSON format.
    public let policyJSON: Data
    public let sceneGenres: [String: [SceneGenre]]?
}

/// Validated, compact data consumed by the interactive review.
public struct AnalysisReview: Sendable {
    public let timings: [String: Double]
    public let sources: [AnalyzedSource]
    public let photos: [PhotoReview]
    public let orderedGroups: [[Int]]
    public let orderedUngrouped: [Int]
    public let previews: [AnalysisPreview]
    public let sceneGenres: [String: [SceneGenre]]?
}

public struct AnalysisPreview: Sendable {
    public struct Region: Sendable {
        public let id: String
        public let box: [Double]
    }
    public let aspect: Double
    public let regions: [Region]
}

package struct ReviewPresentation {
    let photos: [PhotoReview]
    let groups: [[Int]]
    let ungrouped: [Int]
    let previews: [AnalysisPreview]

    package init(policy: [String: Any], inputs: [AnalysisInput], scales: [ReviewScale]) throws {
        func invalid(_ reason: String) -> ReviewError { .invalid("Couldn’t prepare review: \(reason).") }
        guard let groupRows = policy["groups"] as? [[String: Any]],
              let ungrouped = policy["unmatched"] as? [Int],
              let rows = policy["images"] as? [[String: Any]], rows.count == inputs.count else {
            throw invalid("invalid policy output")
        }
        let groups = try groupRows.map { row in
            guard let members = row["members"] as? [Int], members.count > 1 else {
                throw invalid("invalid review set")
            }
            return members
        }
        var rankings: [Int: (rank: Int, size: Int)] = [:]
        for set in groups + [ungrouped] {
            for (rank, index) in set.enumerated() {
                guard inputs.indices.contains(index), rankings[index] == nil else {
                    throw invalid("duplicate or out-of-range review set member")
                }
                rankings[index] = (rank + 1, set.count)
            }
        }
        var previewsByPath: [String: AnalysisPreview] = [:]
        for row in scales where row.max_dimension == 1024 {
            guard previewsByPath[row.path] == nil, row.pixel_size.count == 2,
                  row.pixel_size.allSatisfy({ $0 > 0 }),
                  row.focus.regions.allSatisfy({ $0.box.count == 4 && $0.box.allSatisfy(\.isFinite) }) else {
                throw invalid("invalid or duplicate preview measurements")
            }
            previewsByPath[row.path] = AnalysisPreview(
                aspect: Double(row.pixel_size[0]) / Double(row.pixel_size[1]),
                regions: row.focus.regions.map { .init(id: $0.id, box: $0.box) })
        }
        var photos: [PhotoReview] = []
        var previews: [AnalysisPreview] = []
        for (index, input) in inputs.enumerated() {
            let row = rows[index]
            guard row["path"] as? String == input.url.path,
                  let tier = row["tier_review"] as? [String: Any],
                  let tierName = tier["tier"] as? String,
                  ["Top Pick", "Review", "Possible Cull"].contains(tierName),
                  let reasons = tier["reasons"] as? [String],
                  let advisories = tier["composition_advisories"] as? [String],
                  let topReasons = tier["top_pick_reasons"] as? [String],
                  let focus = row["focus_review"] as? [String: Any],
                  let missed = focus["review_suggestion"] as? Bool,
                  let focusReasons = focus["reason"] as? [String],
                  let rank = rankings[index], let preview = previewsByPath[input.url.path] else {
                throw invalid("missing or inconsistent output for \(input.url.lastPathComponent)")
            }
            let relativeFocus: String?
            if let comparison = row["focus_comparison"] {
                guard let fields = comparison as? [String: Any], let role = fields["role"],
                      role is NSNull || role is String else {
                    throw invalid("invalid relative focus")
                }
                relativeFocus = role as? String
            } else {
                relativeFocus = nil
            }
            photos.append(PhotoReview(sourceID: input.id, tier: tierName, reasons: reasons,
                compositionAdvisories: advisories, topPickReasons: topReasons, possibleMissedFocus: missed,
                focusReasons: focusReasons, relativeFocus: relativeFocus, rankWithinSet: rank.rank, setSize: rank.size))
            previews.append(preview)
        }
        self.photos = photos
        self.groups = groups
        self.ungrouped = ungrouped
        self.previews = previews
    }
}

/// Serial actor keeps Vision/SIFT handles confined and CPU work away from MainActor.
/// At most one display scale is decoded at a time. Only compact feature handles,
/// measurements and pair records survive between images. Calls on this actor queue.
public actor AnalysisCoordinator {
    public init() {}

    /// Read-only file analysis. The caller retains sandbox/security-scoped access
    /// for the duration. Failure/cancellation throws; no partial result is published.
    /// Progress executes on this actor; hop to MainActor before updating UI state.
    /// Cancellation is cooperative between synchronous Vision/measurement/SIFT operations.
    public func analyze(_ inputs: [AnalysisInput], autoRotate: Bool = true, classifyScenes: Bool = false,
                        progress: @Sendable (AnalysisProgress) -> Void = { _ in }) async throws -> AnalysisResult {
        let output = try await run(inputs, autoRotate: autoRotate, classifyScenes: classifyScenes,
                                   collectDiagnostics: true, progress: progress)
        let review = output.review
        guard let diagnostics = output.diagnostics else { throw ReviewError.invalid("Missing analysis diagnostics") }
        return AnalysisResult(configuration: diagnostics.configuration, timings: review.timings, sources: review.sources,
            batch: diagnostics.batch, pairEvidence: diagnostics.pairs, photos: review.photos, orderedGroups: review.orderedGroups,
            orderedUngrouped: review.orderedUngrouped, policyJSON: diagnostics.policyJSON, sceneGenres: review.sceneGenres)
    }

    /// Interactive path omits pair diagnostics, full batch evidence and serialized policy JSON.
    public func analyzeForReview(_ inputs: [AnalysisInput], autoRotate: Bool = true, classifyScenes: Bool = false,
                                 progress: @Sendable (AnalysisProgress) -> Void = { _ in }) async throws -> AnalysisReview {
        try await run(inputs, autoRotate: autoRotate, classifyScenes: classifyScenes,
                      collectDiagnostics: false, progress: progress).review
    }

    private struct Diagnostics {
        let configuration: AnalysisConfiguration
        let batch: ReviewBatch
        let pairs: [AnalysisPairEvidence]
        let policyJSON: Data
    }

    private func run(_ inputs: [AnalysisInput], autoRotate: Bool, classifyScenes: Bool, collectDiagnostics: Bool,
                     progress: @Sendable (AnalysisProgress) -> Void) async throws
        -> (review: AnalysisReview, diagnostics: Diagnostics?) {
        let started = ProcessInfo.processInfo.systemUptime
        var previousStage: AnalysisProgress.Stage?
        var phaseStarted = started
        var timings: [String: Double] = [:]
        func check() throws { try Task.checkCancellation() }
        func report(_ stage: AnalysisProgress.Stage, _ done: Int, _ total: Int, _ id: String? = nil) {
            if previousStage != stage {
                let now = ProcessInfo.processInfo.systemUptime
                if let previousStage { timings[previousStage.rawValue] = now-phaseStarted }
                previousStage = stage; phaseStarted = now
            }
            progress(AnalysisProgress(stage:stage,completed:done,total:total,sourceID:id))
        }
        try check()
        guard !inputs.isEmpty, inputs.count <= 500,
              inputs.allSatisfy({ !$0.id.isEmpty && $0.url.isFileURL }),
              Set(inputs.map(\.id)).count == inputs.count,
              Set(inputs.map { $0.url.standardizedFileURL.resolvingSymlinksInPath() }).count == inputs.count else {
            throw ReviewError.invalid("Expected 1...500 distinct local files with unique source IDs")
        }
        guard SIFTFeatures.openCVVersion == "4.11.0" else { throw ReviewError.invalid("Expected pinned OpenCV 4.11.0") }
        var hashes: [String] = []
        report(.validating,0,inputs.count)
        for input in inputs {
            try check()
            let ext = input.url.pathExtension.lowercased()
            guard try input.url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                  ["jpg", "jpeg", "heic", "heif", "png", "tif", "tiff", "psd"].contains(ext)
                    || CGImageSourceCreateWithURL(input.url as CFURL, nil)
                        .flatMap(CGImageSourceGetType).map({ ($0 as String).hasSuffix("raw-image") }) == true else {
                throw ReviewError.invalid("Unsupported image file: \(input.url.path)")
            }
            hashes.append(try Self.digest(input.url,checkpoint:check))
            report(.validating,hashes.count,inputs.count,input.id)
        }
        var sources: [AnalyzedSource] = [], images: [ReviewImage] = [], scales: [ReviewScale] = []
        var prints: [VNFeaturePrintObservation] = [], features: [SIFTFeatures] = []
        var sceneGenres: [String: [SceneGenre]] = [:]
        report(.analyzing,0,inputs.count)
        for (i,input) in inputs.enumerated() {
            try check()
            try autoreleasepool {
                var sift: SIFTFeatures?
                let evidence = try LivePhotoAnalysis.analyze(url:input.url,autoRotate:autoRotate && input.keepsEmbeddedOrientation != true,checkpoint:check, inspectImage: { image in
                    if classifyScenes && !Task.isCancelled {
                        sceneGenres[input.id] = try? SceneGenre.classify(image)
                    }
                }) { rgba,w,h in
                    sift = try SIFTFeatures(rgba: rgba, width: w, height: h)
                }
                guard let sift, let primary = evidence.scales.first(where: { $0.max_dimension == 1024 }) else {
                    throw ReviewError.invalid("Missing primary measurements for \(input.url.lastPathComponent)")
                }
                features.append(sift)
                sources.append(AnalyzedSource(input:input,sha256:hashes[i],rotation:evidence.rotation,siftKeypoints:sift.keypointCount))
                images.append(ReviewImage(path:input.url.path,ranking:primary.ranking_native))
                scales += evidence.scales
                prints.append(evidence.featurePrint)
            }
            report(.analyzing,i+1,inputs.count,input.id)
        }
        let total = inputs.count*(inputs.count-1)/2
        var pairs: [ReviewPair] = []
        var pairEvidence: [AnalysisPairEvidence] = []
        pairs.reserveCapacity(total)
        if collectDiagnostics { pairEvidence.reserveCapacity(total) }
        report(.matching,0,total)
        for a in inputs.indices {
            for b in inputs.indices where b > a {
                try check()
                let pair = try autoreleasepool {
                    var distance: Float = 0
                    try prints[a].computeDistance(&distance,to:prints[b])
                    let match = try features[a].compare(to:features[b])
                    if collectDiagnostics {
                        pairEvidence.append(AnalysisPairEvidence(a: a, b: b, visionDistance: Double(distance), sift: match))
                    }
                    return ReviewPair(a: a, b: b, level: try Grouping.level(distance: Double(distance), sift: match.candidate))
                }
                pairs.append(pair)
                // Bound UI traffic while preserving cancellation at every pair.
                if pairs.count % 32 == 0 || pairs.count == total { report(.matching,pairs.count,total) }
            }
        }
        // Release per-image native descriptors before full-batch policy evaluation.
        features.removeAll(); prints.removeAll()
        try check()
        report(.ranking,0,1)
        try check()
        let (presentation, diagnostics) = try makePresentation(images: images, pairs: pairs, scales: scales,
            inputs: inputs, autoRotate: autoRotate, pairEvidence: collectDiagnostics ? pairEvidence : nil)
        images.removeAll(); pairs.removeAll(); scales.removeAll(); pairEvidence.removeAll()
        report(.ranking,1,1)
        report(.verifying,0,inputs.count)
        for (i,input) in inputs.enumerated() {
            try check()
            guard try Self.digest(input.url,checkpoint:check) == hashes[i] else {
                throw ReviewError.invalid("Source changed during analysis: \(input.id)")
            }
            report(.verifying,i+1,inputs.count,input.id)
        }
        try check()
        report(.complete,inputs.count,inputs.count)
        timings["total"] = ProcessInfo.processInfo.systemUptime-started
        return (AnalysisReview(timings: timings, sources: sources, photos: presentation.photos,
                               orderedGroups: presentation.groups, orderedUngrouped: presentation.ungrouped,
                               previews: presentation.previews, sceneGenres: classifyScenes ? sceneGenres : nil),
                diagnostics)
    }

    private func makePresentation(images: [ReviewImage], pairs: [ReviewPair], scales: [ReviewScale],
                                  inputs: [AnalysisInput], autoRotate: Bool, pairEvidence: [AnalysisPairEvidence]?) throws
        -> (ReviewPresentation, Diagnostics?) {
        let batch = try ReviewBatch(images: images, pairs: pairs, scales: scales)
        let policy = try ReviewPolicy.evaluate(batch)
        let presentation = try ReviewPresentation(policy: policy, inputs: inputs, scales: scales)
        guard let pairEvidence else { return (presentation, nil) }
        let configuration = AnalysisConfiguration(autoRotate:autoRotate,visionFeaturePrintRevision:2,
            visionThreshold:0.45,likelyThreshold:0.40,openCVVersion:SIFTFeatures.openCVVersion,
            numericalBackend:"accelerate",operatingSystem:ProcessInfo.processInfo.operatingSystemVersionString)
        let json = try JSONSerialization.data(withJSONObject: policy, options: [.sortedKeys])
        return (presentation, Diagnostics(configuration: configuration, batch: batch, pairs: pairEvidence, policyJSON: json))
    }

    fileprivate static func digest(_ url: URL, checkpoint: () throws -> Void) throws -> String {
        let file = try FileHandle(forReadingFrom:url)
        defer { try? file.close() }
        var hash = SHA256()
        while true {
            try checkpoint()
            let data = try file.read(upToCount:1024*1024) ?? Data()
            if data.isEmpty { break }
            hash.update(data:data)
        }
        return hash.finalize().map { String(format:"%02x",$0) }.joined()
    }
}
