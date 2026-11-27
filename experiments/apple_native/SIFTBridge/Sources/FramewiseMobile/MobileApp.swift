import NativePhotoAnalysis
import Photos
import PhotosUI
import SwiftUI
import UIKit

@main
struct FramewiseMobileApp: App {
    @StateObject private var model = ReviewModel()

    var body: some Scene {
        WindowGroup { MobileReview(model: model) }
    }
}

private struct MobileReview: View {
    @ObservedObject var model: ReviewModel
    @Environment(\.horizontalSizeClass) private var widthClass
    @ViewState private var filesPresented = false
    @ViewState private var photos: [PhotosPickerItem] = []
    @ViewState private var zoom: ZoomItem?
    @ViewState private var boxes = true

    var body: some View {
        Group {
            if usesSidebar && model.result != nil {
                NavigationSplitView {
                    List {
                        ForEach(setIndices, id: \.self) { index in
                            Button {
                                model.selectedSet = index
                            } label: {
                                Label(setTitle(index), systemImage: model.selectedSet == index ? "checkmark.circle.fill" : "rectangle.stack")
                            }
                        }
                    }
                    .navigationTitle("Review Sets")
                } detail: {
                    review
                }
            } else {
                NavigationStack { review }
            }
        }
        .fileImporter(isPresented: $filesPresented, allowedContentTypes: ReviewModel.fileTypes,
                      allowsMultipleSelection: true) { result in
            switch result {
            case let .success(urls): model.reviewFiles(urls)
            case let .failure(error): model.error = error.localizedDescription
            }
        }
        .onChange(of: photos) { _, selection in
            if !selection.isEmpty { model.loadPhotos(selection); photos = [] }
        }
        .sheet(item: $zoom) { item in
            let rotation = model.rotation(for: item.source)
            ReviewZoom(model: model, source: item.source, preview: rotation.savedSource ?? item.source,
                       turns: rotation.pendingTurns)
        }
        .alert("Couldn’t finish review", isPresented: Binding(
            get: { model.error != nil && zoom == nil },
            set: { if !$0 { model.error = nil } })) {
                Button("OK") { model.error = nil }
            } message: { Text(model.error ?? "") }
    }

    private struct ZoomItem: Identifiable {
        let source: AnalyzedSource
        var id: String { source.input.id }
    }

    private var usesSidebar: Bool { UIDevice.current.userInterfaceIdiom == .pad && widthClass == .regular }
    private var columns: [GridItem] {
        usesSidebar ? [GridItem(.adaptive(minimum: 270), spacing: 14)] : [GridItem(.flexible())]
    }

    private var setIndices: [Int] { model.sets.indices.filter { !model.sets[$0].isEmpty } }

    private func setTitle(_ index: Int) -> String {
        index == model.result?.orderedGroups.count ? "Ungrouped" : "Set \(index + 1)"
    }

    private var photosPicker: some View {
        PhotosPicker(selection: $photos, maxSelectionCount: 500, selectionBehavior: .ordered,
                     matching: .images, preferredItemEncoding: .current, photoLibrary: .shared()) {
            Label("Choose from Photos…", systemImage: "photo.on.rectangle")
        }
        .disabled(model.busy)
    }

    private var review: some View {
        VStack(spacing: 0) {
            if model.running {
                VStack(alignment: .leading, spacing: 8) {
                    Text(model.phaseTitle).font(.headline)
                    Text(model.status).font(.caption)
                    ProgressView(value: model.fraction)
                    Button("Stop Analysis", action: model.cancel).disabled(model.cancelling)
                }
                .padding()
                ScanPreviewGrid(urls: model.incomingPreviews ?? model.inputs)
            } else if let result = model.result, model.sets.indices.contains(model.selectedSet) {
                ScrollView {
                    Text(model.status).font(.caption).foregroundStyle(.secondary).padding(.horizontal)
                    if !usesSidebar {
                        Picker("Review set", selection: $model.selectedSet) {
                            ForEach(setIndices, id: \.self) { Text(setTitle($0)).tag($0) }
                        }
                    }
                    Toggle("Subject boxes", isOn: $boxes).padding(.horizontal)
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(Array(model.sets[model.selectedSet].enumerated()), id: \.element) { rank, index in
                            card(result, index: index, rank: rank + 1)
                        }
                    }
                    .padding()
                }
            } else {
                ContentUnavailableView {
                    Label("Review Photos", systemImage: "photo.stack")
                } description: {
                    Text(model.inputs.isEmpty ? "Framewise reviews photos and automatically saves initial genres and alignment where supported." : model.status)
                } actions: {
                    VStack(spacing: 12) {
                        Button("Choose Files…", systemImage: "folder") { filesPresented = true }
                        photosPicker
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.busy)
                }
            }
        }
        .background(ReviewPalette.background)
        .navigationTitle("Framewise")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu("Review Actions", systemImage: "ellipsis.circle") {
                    Button("Choose Files…", systemImage: "folder") { filesPresented = true }
                        .disabled(model.busy)
                    photosPicker
                    Button("Analyze Again", action: model.analyze).disabled(model.inputs.isEmpty || model.busy)
                }
            }
        }
    }

    private func card(_ result: AnalysisReview, index: Int, rank: Int) -> some View {
        let source = result.sources[index]
        let rotation = model.rotation(for: source)
        return PhotoCard(source: source, photo: result.photos[index],
            scale: result.previews[index], boxes: boxes,
            fromPhotos: model.isPhotosSelection, rank: rank, setSize: model.sets[model.selectedSet].count,
            rotation: rotation, rotationSaved: model.wasRotationSaved(source),
            rotateLeft: { model.rotateLeft(source) }, saveRotation: { model.saveRotation(source) },
            canRotate: !model.busy, canSaveRotation: model.canSaveRotation(source),
            favorite: FavoriteOverlay(state: model.favorite(for: source), enabled: !model.busy) {
                model.toggleFavorite(source)
            }, genres: model.genreControls(for: source),
            openZoom: { zoom = ZoomItem(source: source) }, requestDelete: { model.delete(source) },
            canDelete: model.canDelete(source), saveToPhotos: { model.saveToPhotos(source) },
            photosSaveState: model.photosSaveState)
    }
}
