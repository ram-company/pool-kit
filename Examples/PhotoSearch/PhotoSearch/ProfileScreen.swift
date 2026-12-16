@_spi(PoolCLI) import PoolKit
import SwiftUI

/// The profile flow, to try it: continue with photos, a moment of loading, then one card of what the photos say.
/// Nobody is asked anything. Sharing is a further step, and only there does the person review what leaves the phone.
struct ProfileScreen: View {
    let photos: PhotoIndex
    @Environment(\.dismiss) private var dismiss
    @State private var phase = Phase.start

    private enum Phase {
        case start
        case loading
        case result(PhotoProfile)
        case review(ProfileReview)
        case shared(String)
        case failed(String)
    }

    var body: some View {
        NavigationStack {
            Group {
                switch phase {
                case .start:
                    Start { phase = .loading }
                case .loading:
                    ProgressView("Reading your photos")
                case .result(let profile):
                    ProfileCard(profile: profile) { phase = .review(ProfileReview(profile)) }
                case .review(let review):
                    ReviewList(review: review) { phase = .review($0) } share: { share(review) }
                case .shared(let json):
                    SharedJSON(json: json)
                case .failed(let message):
                    ContentUnavailableView("No profile", systemImage: "person.crop.circle.badge.questionmark", description: Text(message))
                }
            }
            .navigationTitle("Your profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
        }
        .task(id: reading) {
            guard reading.isWanted else { return }
            await read()
        }
    }

    /// Whether the profile is still being read: before the first result, and after it while indexing goes on.
    private var isReading: Bool {
        switch phase {
        case .loading: true
        case .result(let profile): profile.entries.contains { !$0.isSettled }
        default: false
        }
    }

    private var reading: ProfileReading { ProfileReading(isWanted: isReading, status: photos.status) }

    /// Reads the profile, and again while a pass is working, as `RereadSchedule` says. It stops once every entry is
    /// settled, or once no pass works: when one starts or goes on, `reading` changes and the profile is read again.
    private func read() async {
        var schedule = RereadSchedule()
        while !Task.isCancelled {
            do {
                let profile = try await photos.profile()
                // A read that was cancelled may still return: the reading that replaced it shows its own.
                guard isReading, !Task.isCancelled else { return }
                phase = .result(profile)
                guard reading.repeats else { return }
                try await Task.sleep(for: schedule.next(photosRead: profile.library?.photos ?? 0))
            } catch {
                // A read or a wait that `reading` changing cut short is no failure: the reading that follows shows its own.
                guard !Task.isCancelled else { return }
                phase = .failed(error.localizedDescription)
                return
            }
        }
    }

    private func share(_ review: ProfileReview) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            phase = .shared(String(decoding: try encoder.encode(review.approved()), as: UTF8.self))
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }
}

/// When the profile card reads. It reads once whenever this changes while a profile is wanted, so a pass that starts,
/// goes on after a pause or ends is read at once; after that it reads again by itself only while a pass is working,
/// since a paused, ended or failed pass leaves the index as the last read found it.
struct ProfileReading: Equatable {
    /// The card has no profile yet, or one with entries that are not settled.
    var isWanted: Bool
    /// A pass is listing the library, loading the model or embedding.
    var passIsWorking: Bool

    init(isWanted: Bool, status: IndexStatus) {
        self.isWanted = isWanted
        passIsWorking = Library.Stage(status).running
    }

    /// Whether a read that left entries unsettled is followed by another after a wait.
    var repeats: Bool { isWanted && passIsWorking }
}

/// How long to wait before the profile is read again. While no photo is indexed (the model is still loading, the
/// library still listing) a read costs nothing, so every 2 seconds. From the first read that has photos: after 2, 4
/// and 8 seconds, then every 15, since each read goes over every vector.
struct RereadSchedule {
    private var wait = Duration.seconds(2)
    private var hasPhotos = false

    mutating func next(photosRead: Int) -> Duration {
        guard photosRead > 0 else { return .seconds(2) }
        if !hasPhotos { (hasPhotos, wait) = (true, .seconds(2)) }
        defer { wait = min(wait * 2, .seconds(15)) }
        return wait
    }
}

private struct Start: View {
    let action: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("See what your photos say", systemImage: "photo.on.rectangle.angled")
        } description: {
            Text("Your photos stay on this device.")
        } actions: {
            Button("Continue with Photos", action: action)
                .buttonStyle(.borderedProminent)
        }
    }
}

/// One card: what the photo files say, apart from what the photos show, each value covered until tapped.
private struct ProfileCard: View {
    let profile: PhotoProfile
    let share: () -> Void
    @State private var revealed = Set<String>()

    var body: some View {
        List {
            Section("From your photo files") {
                if let library = profile.library {
                    LabeledContent("Photos read", value: library.photos.formatted())
                    LabeledContent("Days with photos", value: library.days.formatted())
                }
                rows(profile.facts)
            }
            Section {
                rows(profile.inferred)
            } header: {
                Text("From what your photos show")
            } footer: {
                if let least = profile.entries.map(\.coverage).min(), least < 1 {
                    Text("Still indexing: \(least.formatted(.percent.precision(.fractionLength(0)))) of the last years read so far.")
                }
            }
            Section {
                Button(revealed.count == profile.entries.count ? "Hide All" : "Reveal All") {
                    revealed = revealed.count == profile.entries.count ? [] : Set(profile.entries.map(\.id))
                }
                Button("Share", action: share)
            } footer: {
                Text("Sharing shows you everything first.")
            }
        }
    }

    private func rows(_ entries: [PhotoProfile.Entry]) -> some View {
        ForEach(entries) { entry in
            let isRevealed = revealed.contains(entry.id)
            Button {
                if isRevealed { revealed.remove(entry.id) } else { revealed.insert(entry.id) }
            } label: {
                LabeledContent(entry.trait.title) {
                    Text(isRevealed ? entry.label : "Tap to reveal")
                        .foregroundStyle(isRevealed ? .primary : .tertiary)
                }
            }
            .tint(.primary)
        }
    }
}

/// The step before anything leaves the phone: each value the person's to leave out or correct.
private struct ReviewList: View {
    let review: ProfileReview
    let change: (ProfileReview) -> Void
    let share: () -> Void

    var body: some View {
        List {
            Section {
                ForEach(review.items) { item in
                    ItemRow(item: item) { edit in
                        var review = review
                        edit(&review)
                        change(review)
                    }
                }
            } header: {
                Text("What will be shared")
            } footer: {
                Text("Nothing has been shared.")
            }
            Section {
                Button("Share", action: share)
                    .frame(maxWidth: .infinity)
            }
        }
    }
}

private struct ItemRow: View {
    let item: ProfileReview.Item
    let edit: ((inout ProfileReview) -> Void) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { item.isShared }, set: { isShared in edit { $0.setShared(isShared, for: item.trait) } })) {
                LabeledContent(item.trait.title, value: item.label)
            }
            if item.trait.kind == .yesNo {
                Picker("Your answer", selection: Binding(get: { item.stated }, set: { stated in edit { $0.state(stated, for: item.trait) } })) {
                    Text("From photos").tag(ProfileStatement?.none)
                    Text("Yes").tag(ProfileStatement?.some(.yesNo(true)))
                    Text("No").tag(ProfileStatement?.some(.yesNo(false)))
                }
                .pickerStyle(.segmented)
            }
        }
        .opacity(item.isShared ? 1 : 0.5)
    }
}

private struct SharedJSON: View {
    let json: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("This is everything the app receives.")
                    .font(.headline)
                Text(json)
                    .font(.footnote.monospaced())
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
    }
}
