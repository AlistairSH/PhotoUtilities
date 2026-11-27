import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import ImageIO
import CoreImage
import UniformTypeIdentifiers
import PhotosUI
import Photos
import NativePhotoAnalysis

enum ReviewPalette {
    #if os(macOS)
    static let background = Color(nsColor: .windowBackgroundColor)
    static let separator = Color(nsColor: .separatorColor)
    #else
    static let background = Color(uiColor: .systemGroupedBackground)
    static let separator = Color(uiColor: .separator)
    #endif
}

// Explicit wrapper alias also builds with CLT SDKs lacking the new State macro plugin.
typealias ViewState<Value> = SwiftUI.State<Value>

@MainActor final class PhotosSaveState: ObservableObject {
    @Published var activeURL: URL?
    @Published var savedURLs: Set<URL> = []
}

@MainActor final class ReviewModel: ObservableObject {
    @Published private(set) var incomingPreviews: [URL]?
    @Published var inputs: [URL] = []
    @Published var result: AnalysisReview?
    @Published var selectedSet = 0
    @Published var running = false
    @Published var cancelling = false
    @Published var status = "Choose photos to begin"
    @Published var fraction = 0.0
    @Published var phaseTitle = "Step 1 of 5 · Check selected photos"
    @Published var startedAt: Date?
    @Published var error: String?
    @Published private(set) var savingGenres = false
    @Published private var genres: [FavoriteIdentity: ReviewGenres] = [:]
    @Published private(set) var savingFavorite = false
    @Published private var favorites: [FavoriteIdentity: FavoriteState] = [:]
    @Published private(set) var savingRotation = false
    @Published private var rotations: [String: ReviewRotation] = [:]
    @Published private var savedInputURLs: Set<URL> = []
    let photosSaveState = PhotosSaveState()
    var savingToPhotos: Bool { photosSaveState.activeURL != nil }
    @Published private(set) var deleting = false
    @Published private(set) var removedURLs: Set<URL> = []
    private let coordinator = AnalysisCoordinator()
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var scoped: [URL] = []
    private var pickedFiles: [PickedPhotoFile] = []
    private var assetIdentifiers: [URL: String] = [:]
    private var photosTransfer: Progress?
    private var photosLoadedAt = Date()
    private var photosSavedAt: [String: Date] = [:]

    var isPhotosSelection: Bool { !pickedFiles.isEmpty }
    var busy: Bool { running || deleting || savingRotation || savingFavorite || savingGenres || savingToPhotos }

    var sets: [[Int]] {
        guard let result else { return [] }
        let sets = result.orderedGroups + (result.orderedUngrouped.isEmpty ? [] : [result.orderedUngrouped])
        return sets.map { $0.filter { !removedURLs.contains(result.sources[$0].input.url) } }
    }
    static var fileTypes: [UTType] {
        [.jpeg, .png, .tiff, .heic, .heif, .rawImage,
         UTType(importedAs: "com.adobe.photoshop-image", conformingTo: .image)]
            + [UTType(filenameExtension: "psd")].compactMap { $0 }
    }

    func reviewFiles(_ urls: [URL]) {
        guard !busy, !urls.isEmpty else { return }
        guard urls.count <= 500 else { error = "Choose up to 500 photos at a time."; return }
        let access = urls.filter { $0.startAccessingSecurityScopedResource() }
        scoped.forEach { $0.stopAccessingSecurityScopedResource() }
        scoped = access
        pickedFiles = []
        assetIdentifiers = [:]
        setInputs(urls.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) })
        analyze()
    }

    #if os(macOS)
    func chooseFiles() {
        guard !busy else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose photos to review"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = Self.fileTypes
        guard panel.runModal() == .OK else { return }
        reviewFiles(panel.urls)
    }

    func reviewScannedPhotos(_ urls: [URL], folder: URL) {
        guard !busy, !urls.isEmpty else { return }
        let access = folder.startAccessingSecurityScopedResource()
        scoped.forEach { $0.stopAccessingSecurityScopedResource() }
        scoped = access ? [folder] : []
        pickedFiles = []
        assetIdentifiers = [:]
        setInputs(urls)
        analyze()
    }

    #endif

    func loadPhotos(_ selection: [PhotosPickerItem]) {
        guard !busy, !selection.isEmpty else { return }
        let previousStatus = status
        let loadedAt = Date()
        generation = UUID()
        running = true; cancelling = false; error = nil; fraction = 0
        incomingPreviews = []
        phaseTitle = "Load selected photos"
        status = "Loaded 0 of \(selection.count) selected photos"
        startedAt = Date()
        task = Task(priority: .userInitiated) {
            defer { finishScan() }
            var loaded: [PickedPhotoFile] = []
            var identifiers: [URL: String] = [:]
            do {
                for item in selection {
                    try Task.checkCancellation()
                    let transfer = AsyncThrowingStream<PickedPhotoFile, Error> { continuation in
                        photosTransfer = item.loadTransferable(type: PickedPhotoFile.self) { result in
                            switch result {
                            case .success(let photo):
                                if let photo { continuation.yield(photo) }
                                continuation.finish()
                            case .failure(let error):
                                continuation.finish(throwing: error)
                            }
                        }
                    }
                    var iterator = transfer.makeAsyncIterator()
                    let transferred = try await iterator.next()
                    photosTransfer = nil
                    try Task.checkCancellation()
                    guard let photo = transferred else {
                        throw PickedPhotoFile.ImportError.unavailable
                    }
                    loaded.append(photo)
                    incomingPreviews?.append(photo.url)
                    identifiers[photo.url] = item.itemIdentifier
                    status = "Loaded \(loaded.count) of \(selection.count) selected photos"
                    fraction = Double(loaded.count) / Double(selection.count)
                }
                scoped.forEach { $0.stopAccessingSecurityScopedResource() }
                scoped = []
                pickedFiles = loaded
                assetIdentifiers = identifiers
                photosLoadedAt = loadedAt
                setInputs(loaded.map(\.url))
                incomingPreviews = nil
                await scan()
            } catch {
                status = Task.isCancelled ? "Scan stopped" : previousStatus
                if !Task.isCancelled {
                    self.error = "Couldn’t load photo \(loaded.count + 1) of \(selection.count) from Photos. \(error.localizedDescription)"
                }
            }
        }
    }

    private func setInputs(_ urls: [URL]) {
        inputs = urls
        favorites = [:]
        genres = [:]
        rotations = [:]
        photosSavedAt = [:]
        savedInputURLs = []
        photosSaveState.savedURLs = []
        removedURLs = []
        result = nil; selectedSet = 0; error = nil
        status = "\(inputs.count) photos ready"
    }
    func analyze() {
        guard !busy, !inputs.isEmpty else { return }
        running = true
        task = Task(priority: .userInitiated) {
            defer { finishScan() }
            await scan()
        }
    }

    private func finishScan() {
        incomingPreviews = nil
        photosTransfer = nil
        running = false
        cancelling = false
        task = nil
    }

    private func scan() async {
        guard !Task.isCancelled else {
            status = "Scan stopped"
            return
        }
        generation = UUID()
        let runID = generation, urls = inputs
        let analysisInputs = urls.map {
            AnalysisInput(id: $0.absoluteString, url: $0, keepsEmbeddedOrientation: savedInputURLs.contains($0) ? true : nil)
        }
        cancelling = false; error = nil; result = nil; fraction = 0
        removedURLs = []
        status = "Preparing analysis…"
        phaseTitle = "Step 1 of 5 · Check selected photos"; startedAt = Date()
        let activity = ProcessInfo.processInfo.beginActivity(options:.userInitiatedAllowingIdleSystemSleep,
            reason:"Review user-selected photos")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        var initialEdits = InitialEdits()
        do {
            let value = try await coordinator.analyzeForReview(analysisInputs, classifyScenes: true) { progress in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == runID, self.running, !self.cancelling, self.result == nil else { return }
                    let title: String, detail: String
                    let count = progress.completed.formatted(), total = progress.total.formatted()
                    switch progress.stage {
                    case .validating:
                        title = "Step 1 of 5 · Check selected photos"
                        detail = "Checked \(count) of \(total) selected photos"
                    case .analyzing:
                        title = "Step 2 of 5 · Analyze photos"
                        detail = "Analyzed \(count) of \(total) selected photos"
                    case .matching:
                        title = "Step 3 of 5 · Compare photo pairs"
                        detail = "Compared \(count) of \(total) pairs across \(urls.count.formatted()) selected photos"
                    case .ranking:
                        title = "Step 4 of 5 · Rank the review"
                        detail = "Organizing \(urls.count.formatted()) photos into review sets"
                    case .verifying:
                        title = "Step 5 of 5 · Verify originals"
                        detail = "Verified \(count) of \(total) selected photos"
                    case .complete:
                        title = "Finishing review"
                        detail = "Preparing the review for \(urls.count.formatted()) photos"
                    }
                    self.phaseTitle = title
                    self.status = detail
                    self.fraction = progress.total == 0 ? 1 : Double(progress.completed)/Double(progress.total)
                }
            }
            try Task.checkCancellation()
            let loadedFavorites = try await loadFavorites(value.sources)
            try Task.checkCancellation()
            favorites = loadedFavorites
            rotations = [:]
            result = value; selectedSet = 0
            try await applyInitialEdits(value, summary: &initialEdits)
            try Task.checkCancellation()
            fraction = 1
            status = initialEdits.message(heading: "Scan complete · \(value.photos.count) reviewed")
        } catch is CancellationError {
            status = initialEdits.message(heading: "Scan stopped")
        } catch {
            self.error = error.localizedDescription
            status = "Analysis could not finish"
        }
    }
    func cancel() {
        guard running, !cancelling else { return }
        cancelling = true; status = "Stopping scan…"
        task?.cancel()
        photosTransfer?.cancel()
    }

    private func favoriteIdentity(for url: URL) -> FavoriteIdentity? {
        if isPhotosSelection { return assetIdentifiers[url].map(FavoriteIdentity.photos) }
        return .file(url)
    }

    private func loadFavorites(_ sources: [AnalyzedSource]) async throws -> [FavoriteIdentity: FavoriteState] {
        if isPhotosSelection {
            let identifiers = Set(sources.compactMap { assetIdentifiers[$0.input.url] })
            do {
                let states = try await PhotosFavorite.read(Array(identifiers))
                return Dictionary(uniqueKeysWithValues: identifiers.map { id in
                    (.photos(id), states[id] ?? .unavailable(FavoriteError.photosUnavailable.localizedDescription))
                })
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return Dictionary(uniqueKeysWithValues: identifiers.map { (.photos($0), .unavailable(error.localizedDescription)) })
            }
        }
        let previous = favorites
        let worker = Task.detached(priority: .userInitiated) {
            var states: [FavoriteIdentity: FavoriteState] = [:]
            for source in sources {
                try Task.checkCancellation()
                let url = source.input.url
                if let state = previous[.file(url)], state.fileSnapshot?.sessionOnly == true {
                    states[.file(url)] = state
                } else {
                    states[.file(url)] = .file(FileFavorite.load(url))
                }
            }
            return states
        }
        return try await withTaskCancellationHandler(operation: { try await worker.value },
                                                     onCancel: { worker.cancel() })
    }

    func favorite(for source: AnalyzedSource) -> FavoriteState {
        let url = (rotation(for: source).savedSource ?? source).input.url
        return favoriteIdentity(for: url).flatMap { favorites[$0] }
            ?? .unavailable(FavoriteError.photosUnavailable.localizedDescription)
    }

    func toggleFavorite(_ source: AnalyzedSource) {
        let current = rotation(for: source).savedSource ?? source
        let url = current.input.url
        guard !busy, inputs.contains(url), let identity = favoriteIdentity(for: url),
              let state = favorites[identity], state.unavailableReason == nil else { return }
        let favorite = !state.isFavorite
        if let file = state.fileSnapshot, file.sessionOnly {
            favorites[identity] = .file(.init(isFavorite: favorite, sessionOnly: true, note: file.note))
            return
        }
        savingFavorite = true
        Task {
            defer { savingFavorite = false }
            do {
                switch identity {
                case .file:
                    var draft = rotation(for: source)
                    let digest = try await Task.detached(priority: .userInitiated) {
                        try FileFavorite.write(favorite, to: url, expectedDigest: current.sha256)
                    }.value
                    draft.savedSource = current.withMetadataChecksum(digest)
                    rotations[source.input.id] = draft
                    favorites[identity] = .file(.init(isFavorite: favorite, sessionOnly: false,
                                                      note: state.fileSnapshot?.note))
                case let .photos(identifier):
                    if let editedAt = try await PhotosFavorite.write(favorite, identifier: identifier,
                        loadedAt: photosSavedAt[identifier] ?? photosLoadedAt) {
                        photosSavedAt[identifier] = editedAt
                    }
                    favorites[identity] = .known(favorite)
                }
            } catch {
                if case FileFavorite.StorageError.unsafe = error {
                    favorites[identity] = .file(.init(isFavorite: favorite, sessionOnly: true,
                        note: error.localizedDescription))
                    return
                }
                self.error = "Couldn’t change Favorite for “\(url.lastPathComponent)”. \(error.localizedDescription)"
            }
        }
    }

    private func genreIdentity(for source: AnalyzedSource) -> FavoriteIdentity {
        let url = (rotation(for: source).savedSource ?? source).input.url
        return favoriteIdentity(for: url) ?? .file(url)
    }

    func genreControls(for source: AnalyzedSource) -> GenreControls {
        GenreControls(state: genres[genreIdentity(for: source)] ?? ReviewGenres(),
                      enabled: !busy) { self.toggleGenre($0, for: source) }
    }

    private enum InitialEdit {
        case saved, previewOnly, unverified, unchanged
    }

    private struct InitialEdits {
        var saved = 0
        var previewOnly = 0
        var unverified = 0

        mutating func record(_ edit: InitialEdit) {
            switch edit {
            case .saved: saved += 1
            case .previewOnly: previewOnly += 1
            case .unverified: unverified += 1
            case .unchanged: break
            }
        }

        func message(heading: String) -> String {
            let savedText = saved == 1 ? "1 initial change saved" : "\(saved) initial changes saved"
            var parts = [heading, savedText]
            if previewOnly > 0 { parts.append("\(previewOnly) preview-only") }
            if unverified > 0 { parts.append("\(unverified) could not be verified") }
            return parts.joined(separator: " · ")
        }
    }

    private func applyInitialEdits(_ value: AnalysisReview, summary: inout InitialEdits) async throws {
        phaseTitle = "Apply initial genres and alignment"
        for (index, source) in value.sources.enumerated() {
            try Task.checkCancellation()
            let identity = genreIdentity(for: source)
            var state = genres[identity] ?? ReviewGenres()
            let suggestions = value.sceneGenres?[source.input.id]
            state.analysisUnavailable = suggestions == nil
            let additions = Set(suggestions ?? []).subtracting(GenreDismissals.read(identity))
            state.labels.formUnion(additions)
            genres[identity] = state
            fraction = Double(index) / Double(value.sources.count)
            status = "Applying initial changes for photo \(index + 1) of \(value.sources.count)"
            summary.record(await saveGenres(for: source, adding: additions, removing: []))

            try Task.checkCancellation()
            guard rotation(for: source).pendingTurns != 0 else { continue }
            do {
                try await persistRotation(source)
                summary.record(.saved)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                var draft = rotation(for: source)
                draft.saveFailure = error.localizedDescription
                rotations[source.input.id] = draft
                summary.record(.previewOnly)
            }
        }
    }

    private func toggleGenre(_ genre: SceneGenre, for source: AnalyzedSource) {
        guard !busy else { return }
        let identity = genreIdentity(for: source)
        var state = genres[identity] ?? ReviewGenres()
        let remove = state.labels.contains(genre)
        if remove {
            // Keep a saved label visible until storage confirms removal.
            if !state.savedLabels.contains(genre) { state.labels.remove(genre) }
        } else {
            state.labels.insert(genre)
        }
        GenreDismissals.set(genre, dismissed: remove, for: identity)
        genres[identity] = state
        savingGenres = true
        Task {
            defer { savingGenres = false }
            _ = await saveGenres(for: source, adding: remove ? [] : [genre], removing: remove ? [genre] : [])
        }
    }

    private func saveGenres(for source: AnalyzedSource, adding: Set<SceneGenre>, removing: Set<SceneGenre>) async -> InitialEdit {
        let identity = genreIdentity(for: source)
        var state = genres[identity] ?? ReviewGenres()
        var draft = rotation(for: source)
        let current = draft.savedSource ?? source
        state.detail = nil
        state.failureReason = nil
        var outcome = InitialEdit.unchanged
        do {
            switch identity {
            case .file:
                if isPhotosSelection { throw GenreError.assetUnavailable }
                let url = current.input.url
                let expected = current.sha256
                let insert = Set(adding.map(\.rawValue))
                let delete = Set(removing.map(\.rawValue))
                let worker = Task.detached(priority: .userInitiated) {
                    try FileFavorite.updateGenres(adding: insert, removing: delete, to: url, expectedDigest: expected)
                }
                let change = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                   onCancel: { worker.cancel() })
                let persisted = Set(change.keywords.compactMap(SceneGenre.init(rawValue:)))
                state.labels.subtract(state.savedLabels.subtracting(persisted))
                state.labels.formUnion(persisted)
                state.savedLabels = persisted
                if let failure = change.failure { throw failure }
                state.labels.subtract(removing.subtracting(persisted))
                if change.digest != expected {
                    outcome = .saved
                    draft.savedSource = current.withMetadataChecksum(change.digest)
                    rotations[source.input.id] = draft
                }
            case .photos(let identifier):
                guard #available(macOS 27, iOS 27, *) else { throw GenreError.assetUnavailable }
                let change = try await PhotosGenres.write(identifier: identifier, adding: Set(adding.map(\.rawValue)),
                    removing: Set(removing.map(\.rawValue)),
                    loadedAt: photosSavedAt[identifier] ?? photosLoadedAt)
                let existing = Set(change.keywords.compactMap(SceneGenre.init(rawValue:)))
                state.labels.subtract(state.savedLabels.subtracting(existing))
                state.labels.subtract(removing)
                state.labels.formUnion(existing)
                state.savedLabels = existing
                if change.changed { outcome = .saved }
                if let editedAt = change.editedAt { photosSavedAt[identifier] = editedAt }
            }
        } catch GenreError.verification {
            state.detail = "Framewise couldn’t verify the genre change in Photos."
            genres[identity] = state
            return .unverified
        } catch {
            let savedRemovals = removing.intersection(state.savedLabels)
            state.labels.formUnion(savedRemovals)
            if error is CancellationError {
                genres[identity] = state
                return .unchanged
            }
            if !savedRemovals.isEmpty {
                state.detail = isPhotosSelection ? "Couldn’t remove the genre from Photos." : "Couldn’t remove the genre from the file."
                state.failureReason = error.localizedDescription
            } else if !state.labels.isEmpty || !removing.isEmpty {
                state.detail = "Genres are available for this review only."
                state.failureReason = error.localizedDescription
            }
        }
        genres[identity] = state
        if state.failureReason != nil, !adding.isSubset(of: state.savedLabels) { return .previewOnly }
        return outcome
    }

    func rotation(for source: AnalyzedSource) -> ReviewRotation {
        rotations[source.input.id] ?? ReviewRotation(source: source)
    }

    func rotateLeft(_ source: AnalyzedSource) {
        guard !busy else { return }
        var draft = rotation(for: source)
        draft.rotateLeft()
        rotations[source.input.id] = draft
    }

    func wasRotationSaved(_ source: AnalyzedSource) -> Bool {
        savedInputURLs.contains((rotation(for: source).savedSource ?? source).input.url)
    }

    func canSaveRotation(_ source: AnalyzedSource) -> Bool {
        let draft = rotation(for: source)
        let url = (draft.savedSource ?? source).input.url
        guard !busy, inputs.contains(url), draft.pendingTurns != 0 else { return false }
        if isPhotosSelection {
            return ReviewRemoval.photosLibraryAccessEnabled && assetIdentifiers[url] != nil
        }
        return ReviewRotation.supportsFile(url)
    }

    func saveRotation(_ source: AnalyzedSource) {
        guard canSaveRotation(source) else { return }
        savingRotation = true
        Task {
            defer { savingRotation = false }
            do {
                try await persistRotation(source)
                status = isPhotosSelection ? "Saved rotation to Photos" : "Saved rotation to file"
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func persistRotation(_ source: AnalyzedSource) async throws {
        try Task.checkCancellation()
        var draft = rotation(for: source)
        let current = draft.savedSource ?? source
        let url = current.input.url
        let turns = draft.pendingTurns
        let updated: AnalyzedSource
        if isPhotosSelection {
            guard let identifier = assetIdentifiers[url] else { throw ReviewRotation.SaveError.photosUnavailable }
            let (saved, copy) = try await ReviewRotation.savePhotos(current, identifier: identifier,
                turns: turns, loadedAt: photosSavedAt[identifier] ?? photosLoadedAt)
            updated = saved
            pickedFiles.removeAll { $0.url == url }
            pickedFiles.append(copy)
            assetIdentifiers.removeValue(forKey: url)
            assetIdentifiers[copy.url] = identifier
            photosSavedAt[identifier] = Date()
            inputs = inputs.map { $0 == url ? copy.url : $0 }
        } else {
            let worker = Task.detached(priority: .userInitiated) {
                try ReviewRotation.saveFile(current, turns: turns)
            }
            updated = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                            onCancel: { worker.cancel() })
        }
        // An edit can finish while Stop is pending. Retain its new file version.
        savedInputURLs.remove(url)
        savedInputURLs.insert(updated.input.url)
        draft.didSave(updated)
        rotations[source.input.id] = draft
    }

    private func canSaveToPhotos(_ source: AnalyzedSource) -> Bool {
        let url = source.input.url
        return !busy && !isPhotosSelection && ReviewImport.photosAddAccessEnabled
            && inputs.contains(url) && !photosSaveState.savedURLs.contains(url)
    }

    func saveToPhotos(_ source: AnalyzedSource) {
        guard canSaveToPhotos(source) else { return }
        let current = rotation(for: source).savedSource ?? source
        let name = current.input.url.lastPathComponent
        photosSaveState.activeURL = source.input.url
        Task {
            defer { photosSaveState.activeURL = nil }
            do {
                let note = try await Task.detached(priority: .userInitiated) {
                    try await ReviewImport.saveToPhotos(current)
                }.value
                photosSaveState.savedURLs.insert(source.input.url)
                if let note { self.error = note }
            } catch {
                self.error = "Couldn’t save “\(name)” to Photos. \(error.localizedDescription)"
            }
        }
    }

    func canDelete(_ source: AnalyzedSource) -> Bool {
        #if os(iOS)
        guard isPhotosSelection else { return false }
        #endif
        let url = (rotation(for: source).savedSource ?? source).input.url
        return !busy && inputs.contains(url)
            && (!isPhotosSelection || (ReviewRemoval.photosLibraryAccessEnabled && assetIdentifiers[url] != nil))
    }

    func delete(_ source: AnalyzedSource) {
        guard canDelete(source) else { return }
        let current = rotation(for: source).savedSource ?? source
        let url = current.input.url
        let identifier = assetIdentifiers[url]
        deleting = true
        Task {
            defer { deleting = false }
            do {
                let removed: Set<URL>
                if let identifier {
                    try await ReviewRemoval.deleteFromPhotos(identifier: identifier)
                    removed = Set(assetIdentifiers.filter { $0.value == identifier }.keys)
                    pickedFiles.removeAll { removed.contains($0.url) }
                    for url in removed { assetIdentifiers.removeValue(forKey: url) }
                    status = "Moved to Recently Deleted"
                } else {
                    try await Task.detached(priority: .userInitiated) { try ReviewRemoval.trash(current) }.value
                    removed = [url]
                    if let index = scoped.firstIndex(of: url) {
                        scoped.remove(at: index).stopAccessingSecurityScopedResource()
                    }
                    status = "Moved to Trash"
                }
                inputs.removeAll { removed.contains($0) }
                let reviewed = result?.sources.filter {
                    removed.contains((rotation(for: $0).savedSource ?? $0).input.url)
                } ?? []
                removedURLs.formUnion(reviewed.map(\.input.url))
                savedInputURLs.subtract(removed)
                if inputs.isEmpty {
                    result = nil
                    selectedSet = 0
                } else if sets[selectedSet].isEmpty {
                    selectedSet = sets.firstIndex { !$0.isEmpty } ?? 0
                }
            } catch let error as PHPhotosError where identifier != nil && error.code == .userCancelled {
                return
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

actor Thumbnails {
    static let shared = Thumbnails()
    private let cache = NSCache<NSString, CGImage>()
    private let context = CIContext()
    init() { cache.totalCostLimit = 64*1024*1024 }
    func image(url: URL, turns: Int, checksum: String, fullResolution: Bool = false) throws -> CGImage {
        let key = "\(url.absoluteString)|\(turns)|\(checksum)" as NSString
        if !fullResolution, let image = cache.object(forKey:key) { return image }
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        if !fullResolution { options[kCGImageSourceThumbnailMaxPixelSize] = 640 }
        guard let source = CGImageSourceCreateWithURL(url as CFURL,nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source,0,options as CFDictionary)
        else { throw CocoaError(.fileReadCorruptFile) }
        var image = thumbnail
        if turns != 0 {
            let view = CIImage(cgImage:thumbnail).oriented(CGImagePropertyOrientation(rawValue:[1,6,3,8][turns])!)
            guard let turned = context.createCGImage(view,from:view.extent) else { throw CocoaError(.fileReadCorruptFile) }
            image = turned
        }
        if !fullResolution { cache.setObject(image,forKey:key,cost:image.bytesPerRow*image.height) }
        return image
    }
}

func duration(_ seconds: Double) -> String {
    let count = max(0,Int(seconds))
    return count >= 60 ? "\(count/60)m \(count%60)s" : "\(count)s"
}
func timingLabel(_ stage: String) -> String {
    switch stage {
    case "validating": return "Check photos"
    case "analyzing": return "Analyze photos"
    case "matching": return "Compare pairs"
    case "ranking": return "Rank review"
    default: return "Verify originals"
    }
}

func tierColor(_ tier: String) -> Color {
    tier == "Top Pick" ? .green : tier == "Possible Cull" ? .orange : .blue
}
func regionColor(_ id: String) -> Color {
    if id.hasPrefix("faces") { return .red }
    if id.hasPrefix("people") { return .green }
    if id.hasPrefix("animals") { return .orange }
    if id.hasPrefix("objectness") { return .purple }
    return .cyan
}

struct PhotoCard: View {
    let source: AnalyzedSource
    let photo: PhotoReview
    let scale: AnalysisPreview
    let boxes: Bool
    let fromPhotos: Bool
    let rank: Int
    let setSize: Int
    let rotation: ReviewRotation
    let rotationSaved: Bool
    let rotateLeft: () -> Void
    let saveRotation: () -> Void
    let canRotate: Bool
    let canSaveRotation: Bool
    let favorite: FavoriteOverlay
    let genres: GenreControls
    let openZoom: () -> Void
    let requestDelete: () -> Void
    let canDelete: Bool
    let saveToPhotos: () -> Void
    let photosSaveState: PhotosSaveState
    @ViewState private var thumbnail: CGImage?
    @ViewState private var unavailable = false

    private func reviewNote(_ reason: String) -> String {
        switch reason {
        case "Utility image": "Possible reference material"
        case "Low subject detail — bottom 10% of full sample": "Less subject detail than full set"
        case "Low subject detail — peer ≥1.5× on both detail metrics": "A similar photo shows more subject detail"
        case "More endpoint clipping — ≥2 percentage points above best reference": "Detail lost in bright or dark areas"
        case "Both eyes reported closed on every assessed face; open-eye alternative available": "Eyes may be closed"
        case "Farther from center/thirds anchors — provisional composition suggestion": "Possible poor composition"
        case "Top aesthetic decile across the entire sample, with no technical cull flags": "Among the highest-rated photos in this review"
        case "Highest face-capture score ≥0.10 above every other scored group member": "Best face capture in this set"
        case "Subject detail ≥1.5× every same-kind peer on both Laplacian and Tenengrad": "More subject detail than comparable shots"
        case let detail where detail.contains("attention-only focus fallback"):
            "An area that draws attention may be soft. Framewise couldn’t identify the subject."
        case let detail where detail.contains("has less measured detail than outside pixels"):
            "A detected subject may be softer than its surroundings."
        case let detail where detail.hasPrefix("Low global detail"):
            "The whole photo shows less detail than other photos in this review."
        default: reason
        }
    }

    private var previewSource: AnalyzedSource { rotation.savedSource ?? source }
    private var boxTurns: Int { (rotation.totalTurns - source.rotation.quarter_turns_clockwise + 4) % 4 }

    private func rotatedBox(_ box: [Double]) -> CGRect {
        let x = box[0], y = box[1], w = box[2], h = box[3]
        switch boxTurns {
        case 1: return CGRect(x: 1 - y - h, y: x, width: h, height: w)
        case 2: return CGRect(x: 1 - x - w, y: 1 - y - h, width: w, height: h)
        case 3: return CGRect(x: y, y: 1 - x - w, width: h, height: w)
        default: return CGRect(x: x, y: y, width: w, height: h)
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text(photo.tierLabel).font(.headline)
                Spacer()
                Text("\(rank)/\(setSize)").monospacedDigit()
            }.padding(10).background(tierColor(photo.tier).opacity(0.22))
            ZStack {
                Color.black.opacity(0.08)
                if let thumbnail {
                    Image(decorative:thumbnail,scale:1).resizable().scaledToFit()
                } else {
                    Label(unavailable ? "Preview unavailable" : "Loading preview…",systemImage:"photo")
                        .foregroundStyle(.secondary)
                }
                if boxes && thumbnail != nil {
                    GeometryReader { geometry in
                        ForEach(Array(scale.regions.enumerated()),id:\.offset) { _,region in
                            let box = rotatedBox(region.box)
                            Rectangle().stroke(regionColor(region.id),lineWidth:2)
                                .frame(width: geometry.size.width * box.width, height: geometry.size.height * box.height)
                                .position(x: geometry.size.width * box.midX, y: geometry.size.height * box.midY)
                        }
                    }.clipped()
                }
            }
                .aspectRatio(thumbnail.map { CGFloat($0.width) / CGFloat($0.height) } ?? (boxTurns % 2 == 0 ? CGFloat(scale.aspect) : 1 / CGFloat(scale.aspect)), contentMode: .fit)
                .frame(maxWidth: .infinity, alignment: .center)
                .accessibilityLabel(source.input.url.lastPathComponent)
                .overlay(alignment: .bottomLeading) { favorite }
                .overlay(alignment: .topTrailing) { RawPreviewBadge(url: previewSource.input.url) }
            VStack(alignment:.leading,spacing:7) {
                Text(source.input.url.lastPathComponent).font(.headline).lineLimit(1)
                    .help(fromPhotos ? "Selected from Photos" : source.input.url.path)
                genres
                if let detail = favorite.state.detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                Text("Rank within set: \(rank)/\(setSize)").font(.caption).foregroundStyle(.secondary)
                let reviewReasons = photo.topPickReasons + photo.reasons + photo.compositionAdvisories
                if photo.possibleMissedFocus {
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(Array(Set(photo.focusReasons.map(reviewNote))).sorted(), id: \.self) { Text($0).font(.caption) }
                            if let role = photo.relativeFocus { Text("Relative focus: \(role)").font(.caption) }
                            ForEach(reviewReasons.filter { $0.hasPrefix("Low subject detail") }, id: \.self) {
                                Text(reviewNote($0)).font(.caption)
                            }
                        }
                    } label: {
                        Label("Possible Missed Focus", systemImage: "viewfinder").foregroundStyle(.orange)
                    }
                } else if let role = photo.relativeFocus {
                    Text("Relative focus: \(role)").font(.caption)
                }
                ForEach(reviewReasons.filter { !photo.possibleMissedFocus || !$0.hasPrefix("Low subject detail") },
                        id: \.self) { Text(reviewNote($0)).font(.caption) }
                if rotation.pendingTurns != 0 {
                    let degrees = [0, 90, 180, 90][rotation.pendingTurns]
                    let direction = rotation.pendingTurns == 3 ? "left" : "right"
                    Label(rotation.pendingTurns == 2 ? "Rotated 180° · Preview only" : "Rotated \(degrees)° \(direction) · Preview only",
                          systemImage: "rotate.left").font(.caption)
                        .help(rotation.saveFailure ?? "This rotation is visible in the review.")
                } else if rotationSaved {
                    Label("Rotation saved", systemImage: "checkmark.circle").font(.caption)
                }
                Spacer(minLength: 0)
                Grid(horizontalSpacing: 8, verticalSpacing: 6) {
                    GridRow {
                        Button(action: openZoom) { PhotoActionLabel("Zoom…", icon: "magnifyingglass") }
                        #if os(iOS)
                        if fromPhotos {
                            Button(action: requestDelete) { PhotoActionLabel("Delete…", icon: "trash") }
                                .disabled(!canDelete)
                        }
                        #else
                        Button(action: requestDelete) { PhotoActionLabel("Delete…", icon: "trash") }
                            .disabled(!canDelete)
                            .help(fromPhotos && !ReviewRemoval.photosLibraryAccessEnabled
                                  ? "Photos deletion requires a build with Photos read/write access."
                                  : "Remove this photo")
                        #endif
                    }
                    GridRow {
                        Button(action: rotateLeft) { PhotoActionLabel("Rotate Left", icon: "rotate.left") }
                            .disabled(!canRotate)
                        Button(action: saveRotation) { PhotoActionLabel("Save Rotation", icon: "square.and.arrow.down") }
                            .disabled(!canSaveRotation)
                            .help(fromPhotos ? "Save the displayed rotation to Photos" : "Save the displayed rotation to this file")
                    }
                    if !fromPhotos {
                        GridRow {
                            #if os(macOS)
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([source.input.url])
                            } label: {
                                PhotoActionLabel("Show in Finder", icon: "folder")
                            }
                            #endif
                            SaveToPhotosButton(state: photosSaveState, url: source.input.url,
                                               enabled: canRotate, save: saveToPhotos)
                        }
                    }
                }
                .font(.caption)
                .controlSize(.small)
                .buttonStyle(.bordered)
            }.padding(.horizontal,12).padding(.bottom,12)
        }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.background).clipShape(RoundedRectangle(cornerRadius:12))
            .overlay(RoundedRectangle(cornerRadius:12).stroke(ReviewPalette.separator))
            .task(id: "\(previewSource.input.url)|\(previewSource.sha256)|\(rotation.pendingTurns)") {
                thumbnail = nil
                unavailable = false
                do {
                    let image = try await Thumbnails.shared.image(url: previewSource.input.url,
                        turns: rotation.pendingTurns, checksum: previewSource.sha256)
                    try Task.checkCancellation(); thumbnail = image
                } catch is CancellationError {} catch { unavailable = true }
            }
    }
}

private struct PhotoActionLabel: View {
    let title: String
    let icon: String

    init(_ title: String, icon: String) {
        self.title = title
        self.icon = icon
    }

    var body: some View {
        Label(title, systemImage: icon)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)
    }
}

private struct SaveToPhotosButton: View {
    @ObservedObject var state: PhotosSaveState
    let url: URL
    let enabled: Bool
    let save: () -> Void

    var body: some View {
        let saved = state.savedURLs.contains(url)
        let saving = state.activeURL == url
        Button(action: save) {
            PhotoActionLabel(saved ? "Saved to Photos" : saving ? "Saving to Photos…" : "Save to Photos",
                             icon: saved ? "checkmark.circle" : "photo.badge.plus")
        }
        .disabled(!enabled || saved || state.activeURL != nil || !ReviewImport.photosAddAccessEnabled)
        .help(ReviewImport.photosAddAccessEnabled ? "Copy this original file to Photos" : "Requires a build with Photos access")
        .font(.caption)
    }
}

#if os(macOS)
struct ReviewWindow: View {
    @ObservedObject var model: ReviewModel
    @ViewState private var boxes = true
    @ViewState private var columnVisibility: NavigationSplitViewVisibility = .automatic
    @ViewState private var showsProcessingTime = false
    @ViewState private var photosSelection: [PhotosPickerItem] = []
    @ViewState private var zoomSelection: ZoomSelection?
    @ViewState private var showsScanner = false
    @ViewState private var deleteSelection: AnalyzedSource?

    private struct ZoomSelection: Identifiable {
        let source: AnalyzedSource
        let preview: AnalyzedSource
        let turns: Int
        var id: String { source.input.id }
    }

    private func favoriteOverlay(for source: AnalyzedSource) -> FavoriteOverlay {
        FavoriteOverlay(state: model.favorite(for: source), enabled: !model.busy) { model.toggleFavorite(source) }
    }

    private var reviewError: Binding<Bool> {
        Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })
    }

    private var toolbarBusy: Bool { model.busy && !model.savingToPhotos }

    private func photosPicker(disabled: Bool) -> some View {
        PhotosPicker(selection: $photosSelection, maxSelectionCount: 500, selectionBehavior: .ordered,
                     matching: .images, preferredItemEncoding: .current, photoLibrary: .shared()) {
            Label("Choose from Photos…", systemImage: "photo.on.rectangle")
        }
        .disabled(disabled)
    }

    private func photoGrid(result: AnalysisReview, members: [Int], width: CGFloat) -> some View {
        let spacing: CGFloat = 18
        let columns = max(1, Int((width + spacing) / (280 + spacing)))
        let cardWidth = min(430, (width - CGFloat(columns - 1) * spacing) / CGFloat(columns))
        return LazyVStack(alignment: .leading, spacing: spacing) {
            ForEach(Array(stride(from: 0, to: members.count, by: columns)), id: \.self) { start in
                PhotoCardRow(cardWidth: cardWidth, spacing: spacing) {
                    ForEach(start..<min(start + columns, members.count), id: \.self) { offset in
                        let index = members[offset]
                        let source = result.sources[index]
                        let rotation = model.rotation(for: source)
                        PhotoCard(source: source, photo: result.photos[index],
                            scale: result.previews[index], boxes: boxes,
                            fromPhotos: model.isPhotosSelection, rank: offset + 1, setSize: members.count,
                            rotation: rotation, rotationSaved: model.wasRotationSaved(source),
                            rotateLeft: { model.rotateLeft(source) }, saveRotation: { model.saveRotation(source) },
                            canRotate: !model.busy, canSaveRotation: model.canSaveRotation(source),
                            favorite: favoriteOverlay(for: source), genres: model.genreControls(for: source),
                            openZoom: { zoomSelection = ZoomSelection(source: source, preview: rotation.savedSource ?? source,
                                                                       turns: rotation.pendingTurns) },
                            requestDelete: {
                                if model.isPhotosSelection { model.delete(source) }
                                else { deleteSelection = source }
                            }, canDelete: model.canDelete(source),
                            saveToPhotos: { model.saveToPhotos(source) }, photosSaveState: model.photosSaveState)
                            .id(source.input.id)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            VStack(spacing: 0) {
                // Keep the scrolling list inside the content area when macOS
                // extends the sidebar material behind the window controls.
                Color.clear.frame(height: 1).accessibilityHidden(true)
                List(selection:Binding<Int?>(get:{model.selectedSet},set:{if let value = $0 { model.selectedSet = value }})) {
                    Section("Review") {
                        ForEach(Array(model.sets.enumerated().filter { !$0.element.isEmpty }),id:\.offset) { index,members in
                            let ungrouped = index == model.result?.orderedGroups.count
                            Label("\(ungrouped ? "Ungrouped" : "Set \(index+1)") · \(members.count)",systemImage:ungrouped ? "square.grid.2x2" : "rectangle.stack")
                                .tag(index)
                        }
                    }
                }
                .listStyle(.sidebar)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(alignment:.leading,spacing:8) {
                        Text(model.savingFavorite ? "Saving Favorite…" : model.savingRotation ? "Saving rotation…" : model.deleting ? "Removing photo…" : model.status).font(.caption).foregroundStyle(.secondary)
                        if let result = model.result {
                            ForEach(["Top Pick","Review","Possible Cull"],id:\.self) { tier in
                                HStack { Circle().fill(tierColor(tier)).frame(width:7,height:7)
                                    Text(tier == "Review" ? "Keep & Review" : tier)
                                    Spacer()
                                    Text("\(result.sources.indices.filter { result.photos[$0].tier == tier && !model.removedURLs.contains(result.sources[$0].input.url) }.count)")
                                }.font(.caption)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .fixedSize(horizontal: false, vertical: true)
                    .background(.bar)
                }
            }
            .navigationTitle("Framewise")
            .navigationSplitViewColumnWidth(min:180,ideal:220)
        } detail: {
            VStack(spacing:0) {
                if model.running {
                    VStack(alignment:.leading,spacing:8) {
                        Text(model.phaseTitle).font(.headline)
                        HStack { Text(model.status); Spacer(); Button("Stop Scan",action:model.cancel).disabled(model.cancelling) }
                        ProgressView(value:model.fraction)
                        if let started = model.startedAt {
                            TimelineView(.periodic(from:started,by:1)) { context in
                                Text("Elapsed: \(duration(context.date.timeIntervalSince(started))) · Progress shown for this step")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }.padding().background(.bar)
                }
                if let previews = model.incomingPreviews, !previews.isEmpty {
                    ScanPreviewGrid(urls: previews)
                } else if let result = model.result, model.sets.indices.contains(model.selectedSet) {
                    let members = model.sets[model.selectedSet]
                    Color.clear.frame(height: 1).accessibilityHidden(true)
                    GeometryReader { viewport in
                        ScrollView {
                            VStack(alignment:.leading,spacing:18) {
                                HStack {
                                    VStack(alignment:.leading,spacing:5) {
                                        Text(model.selectedSet < result.orderedGroups.count ? "Related set \(model.selectedSet+1)" : "Ungrouped photos").font(.largeTitle.bold())
                                        Text(model.status).font(.caption).foregroundStyle(.secondary)
                                        Text("\(members.count) \(members.count == 1 ? "photo" : "photos") · Ranked for your review").foregroundStyle(.secondary)
                                    }
                                    Spacer(); Toggle("Subject boxes",isOn:$boxes).toggleStyle(.switch).fixedSize()
                                }
                                if boxes { Text("Boxes: red - faces, green - people, orange - animals, purple - objects, cyan - attention areas.").font(.caption).foregroundStyle(.secondary) }
                                photoGrid(result: result, members: members, width: max(0, viewport.size.width - 48))
                            }.padding(24)
                        }
                    }
                    .clipped()
                    .background(Color(nsColor:.windowBackgroundColor))
                } else {
                    if model.running, model.incomingPreviews == nil, !model.inputs.isEmpty {
                        ScanPreviewGrid(urls: model.inputs)
                    } else {
                        ContentUnavailableView {
                            Label(model.running ? "Reviewing your photos" : "A clearer view of your photos",systemImage:"photo.stack")
                        } description: {
                            Text(model.running ? "Related sets and review suggestions will appear when analysis finishes." : "Choose up to 500 photos. Framewise automatically saves initial genres and alignment where supported.")
                        } actions: {
                            if !model.running {
                                if model.inputs.isEmpty {
                                    HStack(spacing: 10) {
                                        Button("Choose Files…", systemImage: "plus", action: model.chooseFiles)
                                            .buttonStyle(.borderedProminent)
                                        photosPicker(disabled: model.busy)
                                        Button("Scan Photos…", systemImage: "scanner") { showsScanner = true }
                                    }
                                    .buttonStyle(.bordered)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .disabled(model.busy)
                                }
                                else { Button("Scan Again",action:model.analyze).buttonStyle(.borderedProminent) }
                            }
                        }.frame(maxWidth:.infinity,maxHeight:.infinity)
                    }
                }
            }.navigationTitle("Framewise")
        }
        .toolbar {
            ToolbarItemGroup {
                // Keep the window toolbar stable while PhotoKit saves. The
                // model still guards file selection, Photos selection and rescans.
                Button("Choose Files…",systemImage:"plus",action:model.chooseFiles).disabled(toolbarBusy)
                photosPicker(disabled: toolbarBusy)
                Button("Scan Photos…", systemImage: "scanner") { showsScanner = true }.disabled(toolbarBusy)
                Button("Scan Again",systemImage:"sparkle.magnifyingglass",action:model.analyze).disabled(model.inputs.isEmpty || toolbarBusy)
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Processing time", systemImage: "clock") {
                    showsProcessingTime.toggle()
                }
                .font(.caption)
                .popover(isPresented: $showsProcessingTime, arrowEdge: .top) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Processing time").font(.headline)
                        ForEach(["validating","analyzing","matching","ranking","verifying"],id:\.self) { stage in
                            HStack {
                                Text(timingLabel(stage)); Spacer()
                                Text(duration(model.result?.timings[stage] ?? 0)).monospacedDigit()
                            }.font(.caption)
                        }
                    }
                    .padding()
                    .frame(width: 220)
                }
                .disabled(model.running || model.result?.timings == nil)
            }
        }
        .onChange(of: photosSelection) { _, selection in
            guard !selection.isEmpty else { return }
            model.loadPhotos(selection)
            photosSelection = []
        }
        .sheet(isPresented: $showsScanner) { ScannerPanel(review: model.reviewScannedPhotos) }
        .sheet(item: $zoomSelection) {
            ReviewZoom(model: model, source: $0.source, preview: $0.preview, turns: $0.turns)
        }
        .onChange(of: model.running) {
            if model.running { showsProcessingTime = false }
        }
        .alert("Move photo to Trash?",
               isPresented: Binding(get: { deleteSelection != nil }, set: { if !$0 { deleteSelection = nil } }),
               presenting: deleteSelection) { source in
            Button("Move to Trash", role: .destructive) {
                model.delete(source)
            }
            Button("Cancel", role: .cancel) {}
        } message: { source in
            Text("“\(source.input.url.lastPathComponent)” will move to the Mac Trash.")
        }
        .alert("Couldn’t finish review", isPresented: Binding(
            get: { zoomSelection == nil && reviewError.wrappedValue },
            set: { if zoomSelection == nil { reviewError.wrappedValue = $0 } })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
        .frame(minWidth:900,minHeight:600)
    }
}

final class ReviewAppDelegate: NSObject, NSApplicationDelegate {
    weak var reviewWindow: NSWindow?
    var openReviewWindow: (() -> Void)?

    func showReviewWindow() {
        let app = NSApplication.shared
        if app.isHidden { app.unhide(nil) }
        if let reviewWindow, reviewWindow.isMiniaturized || reviewWindow.isVisible {
            if reviewWindow.isMiniaturized { reviewWindow.deminiaturize(nil) }
            reviewWindow.makeKeyAndOrderFront(nil)
        } else {
            openReviewWindow?()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard hasVisibleWindows, reviewWindow?.isVisible == true, reviewWindow?.isMiniaturized == false else {
            guard reviewWindow != nil || openReviewWindow != nil else { return true }
            showReviewWindow()
            return false
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        PickedPhotoFile.discardStaging()
    }
}

private struct ReviewWindowReference: NSViewRepresentable {
    let delegate: ReviewAppDelegate

    func makeNSView(context: Context) -> WindowObserver {
        let observer = WindowObserver()
        observer.appDelegate = delegate
        return observer
    }

    func updateNSView(_ observer: WindowObserver, context: Context) {}

    final class WindowObserver: NSView {
        weak var appDelegate: ReviewAppDelegate?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            appDelegate?.reviewWindow = window
            window.titlebarSeparatorStyle = .line
        }
    }
}

@main struct FramewiseApp: App {
    @NSApplicationDelegateAdaptor(ReviewAppDelegate.self) private var delegate
    @StateObject private var model = ReviewModel()
    @Environment(\.openWindow) private var openWindow
    @ViewState private var helpTopic: HelpTopic? = .scan
    @ViewState private var helpQuery = ""

    var body: some Scene {
        Window("Framewise",id:"review") {
            ReviewWindow(model:model)
                .background(ReviewWindowReference(delegate: delegate).allowsHitTesting(false))
                .onAppear(perform: registerReviewWindowAction)
        }
        .defaultSize(width:1200,height:800)
        .commands {
            CommandGroup(before: .windowArrangement) {
                Button("Show Framewise") {
                    registerReviewWindowAction()
                    delegate.showReviewWindow()
                }
            }
            CommandGroup(replacing: .help) {
                Button("Framewise Help") { showHelp(.scan) }
                Button("Privacy Policy") { openWindow(id: "privacy") }
                Divider()
                ForEach(HelpTopic.allCases, id: \.self) { topic in
                    Button(topic.title) { showHelp(topic) }
                }
            }
        }

        Settings { ScannerSettings() }

        Window("Privacy Policy", id: "privacy") {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Framewise Privacy Policy").font(.title.bold())
                    Text(Self.privacyPolicy).textSelection(.enabled)
                    if let address = Bundle.main.object(forInfoDictionaryKey: "FramewisePrivacyPolicyURL") as? String,
                       let url = URL(string: address), url.scheme == "https" {
                        Link("View privacy policy online", destination: url)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
            }
            .frame(minWidth: 420, minHeight: 300)
        }
        .defaultSize(width: 560, height: 440)
        .commandsRemoved()

        Window("Framewise Help", id: "help") {
            FramewiseHelp(topic: $helpTopic, query: $helpQuery)
                .onAppear(perform: registerReviewWindowAction)
        }
        .defaultSize(width: 740, height: 460)
        .commandsRemoved()
    }

    private static var privacyPolicy: String {
        guard let url = Bundle.main.url(forResource: "PrivacyPolicy", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return "Framewise processes selected photos on your Mac." }
        return text
    }

    private func registerReviewWindowAction() {
        delegate.openReviewWindow = { [openWindow] in openWindow(id: "review") }
    }

    private func showHelp(_ topic: HelpTopic) {
        helpQuery = ""
        helpTopic = topic
        openWindow(id: "help")
    }
}

#endif
