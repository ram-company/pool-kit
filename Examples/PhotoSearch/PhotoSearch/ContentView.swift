import PoolKit
import SwiftUI

struct ContentView: View {
    @Bindable var library: Library
    @State private var query = ""
    @State private var person: PersonSummary?
    @State private var showsReceipts = false
    @State private var showsProfile = false

    var body: some View {
        NavigationStack {
            LibraryGrid(library: library, query: query, person: $person)
                .navigationTitle("Photo Search")
                .searchable(text: $query, prompt: "Search your photos")
                .background { IndexFollower(library: library, query: query, person: person) }
                .task(id: library.access) { await library.watchLibrary() }
                .toolbar {
                    Button("Profile", systemImage: "person.text.rectangle") { showsProfile = true }
                    if !library.newReceipts.isEmpty {
                        Button { showsReceipts = true } label: {
                            Label("\(library.newReceipts.count)", systemImage: "doc.text")
                                .labelStyle(.titleAndIcon)
                        }
                        .accessibilityLabel("\(library.newReceipts.count) new receipts")
                    }
                }
                .sheet(isPresented: $showsProfile) { ProfileScreen(photos: library.photos) }
                .sheet(isPresented: $showsReceipts) {
                    Task { await library.markReceiptsRead() }
                } content: {
                    NewReceipts(photos: library.photos, matches: library.newReceipts)
                }
        }
    }
}

/// The reads that follow the index as it grows; a view of its own, so a progress tick reruns only this.
private struct IndexFollower: View {
    let library: Library
    let query: String
    let person: PersonSummary?

    var body: some View {
        Color.clear
            // A new text replaces the search before it; the index growing or settling runs it again.
            .task(id: SearchKey(text: query, person: person?.id, stage: library.stage)) {
                await library.search(query, person: person)
            }
            .task(id: StageKey(stage: library.stage, access: library.access)) { await library.stageChanged() }
    }
}

private struct StageKey: Equatable {
    let stage: Library.Stage
    let access: Library.Access
}

private struct SearchKey: Equatable {
    let text: String
    let person: String?
    let stage: Library.Stage
}

/// The photos or results under the pinned status; it reads the progress, so a tick reruns this view, not the screen.
private struct LibraryGrid: View {
    let library: Library
    let query: String
    @Binding var person: PersonSummary?

    var body: some View {
        let content = library.content(searching: Library.isSearching(query, person: person))
        let items = items(for: content)
        let shape = GridShape(
            top: content.showsBar && !library.people.isEmpty, bar: content.showsBar && library.bar != .hidden,
            note: content == .matches(partial: true))
        PhotoGrid(
            photos: library.photos, items: items, shape: shape,
            top: PeopleRow(library: library, selection: $person),
            header: GridHeader(library: library, note: shape.note)
        )
        .ignoresSafeArea()
        // Over the grid rather than behind it, so it centres in the space the keyboard leaves.
        .overlay {
            if items.count == 0 {
                Unavailable(content: content, query: query, library: library)
            }
        }
    }

    private func items(for content: Library.Content) -> GridItems {
        switch content {
        case .library: library.allPhotos.map { .library($0, change: library.photosChange) } ?? .photos([])
        case .matches: .matches(library.results?.matches ?? [])
        default: .photos([])
        }
    }
}

/// The people with a name, as chips: tapping one narrows the search to the photos they are in.
private struct PeopleRow: View {
    let library: Library
    @Binding var selection: PersonSummary?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                ForEach(library.people) { person in
                    let isSelected = selection?.id == person.id
                    Button("\(person.name ?? "") · \(person.photoCount)") {
                        selection = isSelected ? nil : person
                    }
                    .buttonStyle(.bordered)
                    .tint(isSelected ? .accentColor : .secondary)
                    .accessibilityLabel(Text("\(person.name ?? ""), ^[\(person.photoCount) photo](inflect: true)"))
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
    }
}

/// The grid's pinned header: where the download and the index stand, and a note while results are partial.
private struct GridHeader: View {
    let library: Library
    let note: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            let bar = library.bar
            if bar != .hidden {
                StatusLine(bar: bar, library: library)
            }
            if note {
                Text("More results may appear as indexing goes on.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }
}

/// What the person can do about the download and the index; every state keeps one height.
private struct StatusLine: View {
    let bar: Library.Bar
    let library: Library
    /// How tall the row is with a button, which rises above the text it shares a baseline with.
    @ScaledMetric(relativeTo: .body) private var rowHeight = 47

    var body: some View {
        let showsProgress = fraction != nil || isWorking
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.subheadline)
                    .lineLimit(2, reservesSpace: true)
                    .minimumScaleFactor(0.8)
                    // The bar below reads the same words with its value, as one element.
                    .accessibilityHidden(showsProgress)
                Spacer()
                action
            }
            .frame(minHeight: rowHeight, alignment: .bottom)
            ProgressView(value: fraction ?? 0)
                .opacity(showsProgress ? 1 : 0)
                .accessibilityHidden(!showsProgress)
                .accessibilityLabel(title)
                .accessibilityValue(fraction.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "In progress")
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
    }

    private var title: String {
        switch bar {
        case .hidden: ""
        case .downloading(let fraction): "Downloading the search model · \(fraction.formatted(.percent.precision(.fractionLength(0))))"
        case .waitingForNetwork: "Waiting for Wi-Fi to download the search model"
        case .readingLibrary: "Reading your library"
        case .resuming: "Resuming indexing"
        case .indexing(let progress): "Indexing \(progress.embedded.formatted()) of \(progress.total.formatted()) photos"
        case .finishing: "Finishing up"
        case .findingPeople: "Finding people"
        case .paused(let reason, _): Self.pausedText(reason)
        case .stopped: "Indexing stopped. It goes on shortly; what’s done is saved."
        case .failed(let failure): failure.message
        }
    }

    private var fraction: Double? {
        switch bar {
        case .downloading(let fraction), .waitingForNetwork(let fraction): fraction
        case .readingLibrary(let fraction): fraction
        case .indexing(let progress), .paused(_, let progress): Double(progress.embedded) / Double(max(progress.total, 1))
        // Every photo is embedded, so the track stays full rather than moving back.
        case .finishing: 1
        default: nil
        }
    }

    private var isWorking: Bool {
        switch bar {
        case .readingLibrary, .resuming, .findingPeople: true
        default: false
        }
    }

    @ViewBuilder private var action: some View {
        switch bar {
        case .paused, .stopped:
            Button("Resume") { Task { await library.resumeButtonTapped() } }
                .buttonStyle(.bordered)
        case .failed:
            Button("Try Again") { Task { await library.tryAgainButtonTapped() } }
                .buttonStyle(.bordered)
        default:
            EmptyView()
        }
    }

    static func pausedText(_ reason: IndexPause) -> String {
        switch reason {
        case .lowPower: "Paused for Low Power Mode"
        case .heat: "Paused while your iPhone cools down"
        case .notCharging: "Paused until your iPhone is charging"
        case .byApp: "Paused"
        @unknown default: "Paused"
        }
    }
}

/// What fills the screen when there are no photos to show, centred.
private struct Unavailable: View {
    let content: Library.Content
    let query: String
    let library: Library

    var body: some View {
        switch content {
        case .allowAccess:
            ContentUnavailableView {
                Label("Search Your Photos", systemImage: "photo.on.rectangle.angled")
            } description: {
                Text("Photo Search finds photos by what’s in them. Your photos stay on your iPhone.")
            } actions: {
                Button("Allow Access to Photos") { Task { await library.allowAccessButtonTapped() } }
                    .buttonStyle(.borderedProminent)
            }
        case .noAccess:
            ContentUnavailableView {
                Label("No Access to Photos", systemImage: "photo.badge.exclamationmark")
            } description: {
                Text("Allow Photo Search to read your photos in Settings to search them.")
            } actions: {
                OpenSettings()
            }
        case .noPhotos(let limited):
            ContentUnavailableView {
                Label("No Photos", systemImage: "photo.on.rectangle")
            } description: {
                Text(limited ? "Choose which photos Photo Search can see in Settings." : "Photos you take or save appear here.")
            } actions: {
                if limited { OpenSettings() }
            }
        case .indexing(let progress):
            ContentUnavailableView {
                Label("Indexing Your Photos", systemImage: "photo.stack")
            } description: {
                if let progress, progress.total > 0 {
                    Text("\(progress.embedded.formatted()) of \(progress.total.formatted()) photos so far. Results appear as indexing goes on.")
                } else {
                    Text("Search looks through your photos once they’re indexed.")
                }
            }
        case .noResults:
            ContentUnavailableView.search(text: query)
        case .library, .matches:
            EmptyView()
        }
    }
}

private struct OpenSettings: View {
    var body: some View {
        Button("Open Settings") {
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        }
        .buttonStyle(.borderedProminent)
    }
}

/// The receipts the watch found in new photos; closing the sheet marks them read.
private struct NewReceipts: View {
    let photos: PhotoIndex
    let matches: [WatchMatch]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            PhotoGrid(photos: photos, items: .photos(matches.map(\.photo)))
                .ignoresSafeArea()
                .navigationTitle("New receipts")
                .toolbar { Button("Done") { dismiss() } }
        }
    }
}

/// One cell of a grid: a photo, or a result with why it matched. A reused cell starts afresh for its new photo.
struct PhotoCell: View {
    let photos: PhotoIndex
    let photo: PhotoRecord
    let match: Match?
    let pixels: CGSize

    var body: some View {
        Group {
            if let match {
                MatchCell(photos: photos, match: match, pixels: pixels)
            } else {
                Picture(photos: photos, photo: photo, pixels: pixels)
            }
        }
        .id(photo)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Self.label(for: photo))
        .accessibilityAddTraits(.isImage)
    }

    /// What VoiceOver reads for a photo: what it is, and when it was taken.
    static func label(for photo: PhotoRecord) -> String {
        let kind = photo.isScreenshot ? "Screenshot" : photo.kind == .video ? "Video" : "Photo"
        guard let date = photo.creationDate else { return kind }
        return "\(kind), \(date.formatted(date: .long, time: .shortened))"
    }
}

/// A photo's picture from PoolKit: the one in memory at once, else a blurry step first over the photo's average colour.
struct Picture: View {
    let photos: PhotoIndex
    let photo: PhotoRecord
    let pixels: CGSize
    @State private var image: CGImage?
    @State private var blurry = false

    var body: some View {
        Color(cgColor: photos.averageColor(of: photo) ?? CGColor(gray: 0.5, alpha: 0.15))
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image = image ?? photos.cachedThumbnail(for: photo, fitting: pixels) {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFill()
                        .blur(radius: blurry ? 4 : 0)
                }
            }
            .clipped()
            .task(id: photo) { await loadPicture() }
    }

    private func loadPicture() async {
        do throws(PhotoIndexError) {
            for try await step in photos.images(for: photo, fitting: pixels) {
                image = step.image
                blurry = step.isDegraded
            }
        } catch {
            // The last step or the colour stays; a photo only in iCloud loads when the cell comes back on a network.
            return
        }
    }
}

/// One result. A long press shows why it matched and the text PoolKit read from it.
struct MatchCell: View {
    let photos: PhotoIndex
    let match: Match
    let pixels: CGSize

    var body: some View {
        Picture(photos: photos, photo: match.photo, pixels: pixels)
            .contextMenu {
                // A menu with no items turns the preview off, and a match found by what the photo shows has no reasons.
                if match.reasons.isEmpty {
                    Text("Looks like what you searched for")
                }
                ForEach(match.reasons, id: \.self) { reason in
                    Text(Self.describe(reason))
                }
            } preview: {
                MatchPreview(photos: photos, match: match)
            }
    }

    static func describe(_ reason: Match.Reason) -> String {
        switch reason {
        case .words(let words): "Has the words \(words.map { "“\($0)”" }.joined(separator: ", "))"
        case .place(let place): "Taken in \(place)"
        case .dates(let from, let to): "Taken \(dateRange(from: from, to: to))"
        case .category(let category): "Looks like \(category)"
        }
    }

    private static func dateRange(from: Date?, to: Date?) -> String {
        switch (from, to) {
        case let (from?, to?): "between \(from.formatted(date: .abbreviated, time: .omitted)) and \(to.formatted(date: .abbreviated, time: .omitted))"
        case let (from?, nil): "after \(from.formatted(date: .abbreviated, time: .omitted))"
        case let (nil, to?): "before \(to.formatted(date: .abbreviated, time: .omitted))"
        case (nil, nil): "at the dates searched"
        }
    }
}

/// The long-press preview: the photo larger, and the text PoolKit read from it, when it read any.
private struct MatchPreview: View {
    let photos: PhotoIndex
    let match: Match
    @State private var image: CGImage?
    @State private var text: String?
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFit()
            }
            if let text, !text.isEmpty {
                Text(text)
                    .font(.footnote)
                    .lineLimit(6)
                    .padding([.horizontal, .bottom])
            }
        }
        .frame(width: 320)
        .task { await load() }
    }

    private func load() async {
        let side = 320 * displayScale
        async let picture = try? photos.thumbnail(for: match.photo, fitting: CGSize(width: side, height: side))
        text = try? await photos.text(of: match.photo)
        image = await picture
    }
}
