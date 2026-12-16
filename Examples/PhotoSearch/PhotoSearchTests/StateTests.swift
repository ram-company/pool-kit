import Foundation
@testable import PhotoSearch
import PoolKit
import Testing

@Suite struct BarTests {
    private let half = IndexProgress(total: 100, embedded: 50, failed: 0, located: 0)
    private let all = IndexProgress(total: 100, embedded: 100, failed: 0, located: 0)

    private func bar(
        access: Library.Access = .full, failure: Library.Failure? = nil, download: ModelDownload = .nothingToFetch,
        status: IndexStatus = .idle, owesIndex: Bool = false, ranThisLaunch: Bool = false, stopped: Bool = false,
        leftDuringPass: Bool = false
    ) -> Library.Bar {
        Library.Bar(
            access: access, failure: failure, download: download, status: status, owesIndex: owesIndex,
            ranThisLaunch: ranThisLaunch, stopped: stopped, leftDuringPass: leftDuringPass)
    }

    @Test func hiddenUntilAccess() {
        #expect(bar(access: .notAsked, status: .readingLibrary(nil)) == .hidden)
        #expect(bar(access: .denied, download: .downloading(completedBytes: 1, totalBytes: 2)) == .hidden)
    }

    @Test func limitedAccessGetsTheBarLikeFullAccess() {
        #expect(bar(access: .limited, download: .downloading(completedBytes: 1, totalBytes: 4)) == .downloading(0.25))
    }

    @Test func failureWinsOverEverything() {
        let failure = Library.Failure(message: "No network", retry: .prepare)
        #expect(bar(failure: failure, status: .embedding(half, photosPerSecond: 3), owesIndex: true) == .failed(failure))
    }

    /// PoolKit goes on with a failed pass's saved work by itself: the bar then follows the pass that runs.
    @Test func aPassThatRunsAfterOneFailedShowsItsOwnProgress() {
        let failure = Library.Failure(message: "The disk is full", retry: .index)
        #expect(bar(failure: failure, status: .embedding(half, photosPerSecond: 3), ranThisLaunch: true) == .indexing(half))
        #expect(bar(failure: failure, status: .ready(half), ranThisLaunch: true) == .failed(failure))
    }

    @Test func downloadThenNoTapBeforeThePass() {
        #expect(bar(download: .downloading(completedBytes: 1, totalBytes: 4)) == .downloading(0.25))
        #expect(bar(download: .waitingForNetwork(completedBytes: 2, totalBytes: 4)) == .waitingForNetwork(0.5))
        #expect(bar(download: .done(totalBytes: 4)) == .hidden)
        #expect(bar(download: .nothingToFetch) == .hidden)
    }

    @Test func eachJobOfAPass() {
        #expect(bar(status: .readingLibrary(nil)) == .readingLibrary(nil))
        #expect(bar(status: .loadingModel) == .readingLibrary(nil))
        #expect(bar(status: .embedding(half, photosPerSecond: 3)) == .indexing(half))
        #expect(bar(status: .readingCreators(checked: 1, found: 0)) == .finishing)
        #expect(bar(status: .readingText(read: 1, withText: 0)) == .finishing)
        #expect(bar(status: .describing(described: 1)) == .finishing)
        #expect(bar(status: .readingFaces(read: 1, faces: 0)) == .findingPeople)
        #expect(bar(status: .paused(.lowPower, half), owesIndex: true) == .paused(.lowPower, half))
    }

    @Test func readingTheLibraryFillsTheBarAsItListsAndSaves() {
        let halfListed = IndexProgress(total: 100, embedded: 50, failed: 0, located: 0)
        #expect(bar(status: .readingLibrary(halfListed)) == .readingLibrary(0.0625))
        #expect(bar(status: .savingLibrary(.photos, done: 0, total: 100)) == .readingLibrary(0.5))
        #expect(bar(status: .savingLibrary(.places, done: 100, total: 100)) == .readingLibrary(1))
        let steps: [IndexStatus] = [
            .readingLibrary(halfListed), .listingLibrary(.people), .listingLibrary(.albums), .listingLibrary(.namedFaces),
            .savingLibrary(.photos, done: 50, total: 100), .savingLibrary(.photos, done: 100, total: 100),
            .savingLibrary(.albums, done: 1, total: 4), .savingLibrary(.events, done: 0, total: 0), .savingLibrary(.events, done: 3, total: 6),
            .savingLibrary(.places, done: 2, total: 9),
        ]
        let fractions = steps.map { status -> Double? in
            guard case .readingLibrary(let fraction) = bar(status: status) else { return nil }
            return fraction
        }
        #expect(fractions.allSatisfy { $0 != nil })
        #expect(fractions.compactMap(\.self) == fractions.compactMap(\.self).sorted())
    }

    @Test func runningPassWinsOverSavedWork() {
        #expect(bar(status: .embedding(half, photosPerSecond: 3), owesIndex: true, ranThisLaunch: true) == .indexing(half))
    }

    @Test func savedWorkIsResumingBeforeAnyPass() {
        #expect(bar(status: .idle, owesIndex: true) == .resuming)
    }

    @Test func passTheSystemTookBackWhileAwayResumesRatherThanStops() {
        #expect(bar(status: .ready(half), owesIndex: true, ranThisLaunch: true, leftDuringPass: true) == .resuming)
    }

    @Test func savedWorkReadAsAPassEndsShowsNoStoppedBar() {
        #expect(bar(status: .ready(all), owesIndex: true, ranThisLaunch: true) == .hidden)
    }

    @Test func stoppedOnlyWhenThePersonStoppedThePass() {
        #expect(bar(status: .ready(half), owesIndex: true, ranThisLaunch: true, stopped: true) == .stopped)
        #expect(bar(status: .embedding(half, photosPerSecond: 3), ranThisLaunch: true, stopped: true) == .indexing(half))
    }

    @Test func settledPassHidesTheBar() {
        #expect(bar(status: .ready(all), ranThisLaunch: true) == .hidden)
    }
}

@Suite struct ContentTests {
    private let half = IndexProgress(total: 100, embedded: 50, failed: 0, located: 0)
    private let all = IndexProgress(total: 100, embedded: 100, failed: 0, located: 0)

    private func results(_ count: Int, partial: Bool, coverage: IndexProgress) -> SearchResults {
        let matches = (0..<count).map { index in
            Match(
                photo: PhotoRecord(
                    id: "\(index)", source: "test", contentSignature: "", creationDate: nil, modificationDate: nil, location: nil,
                    kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 1, pixelHeight: 1, duration: .zero),
                score: 1, area: nil)
        }
        return SearchResults(matches: matches, totalCount: count, hasMore: false, coverage: coverage, partial: partial)
    }

    @Test func notAskedShowsTheAllowAccessScreen() {
        let content = Library.Content(access: .notAsked, photoCount: nil, searching: false, results: nil, bar: .hidden, indexed: nil)
        #expect(content == .allowAccess)
        #expect(!content.showsBar)
    }

    @Test func emptyLibraryShowsNoPhotosWithoutTheBar() {
        let content = Library.Content(access: .limited, photoCount: 0, searching: false, results: nil, bar: .hidden, indexed: nil)
        #expect(content == .noPhotos(limited: true))
        #expect(!content.showsBar)
        #expect(
            Library.Content(access: .full, photoCount: 0, searching: true, results: nil, bar: .hidden, indexed: nil)
                == .noPhotos(limited: false))
    }

    @Test func limitedAccessShowsTheLibraryWithTheBar() {
        let content = Library.Content(access: .limited, photoCount: 5, searching: false, results: nil, bar: .hidden, indexed: nil)
        #expect(content == .library)
        #expect(content.showsBar)
    }

    @Test func deniedShowsNoAccess() {
        #expect(Library.Content(access: .denied, photoCount: nil, searching: true, results: nil, bar: .hidden, indexed: nil) == .noAccess)
    }

    @Test func notSearchingShowsTheWholeLibrary() {
        #expect(Library.Content(access: .full, photoCount: 100, searching: false, results: nil, bar: .indexing(half), indexed: half) == .library)
    }

    @Test func nothingFoundWhileIndexingSaysSo() {
        let found = results(0, partial: true, coverage: half)
        #expect(
            Library.Content(access: .full, photoCount: 100, searching: true, results: found, bar: .indexing(half), indexed: half)
                == .indexing(half))
    }

    @Test func nothingFoundBeforeTheFirstIndexSaysIndexing() {
        let none = IndexProgress(total: 0, embedded: 0, failed: 0, located: 0)
        #expect(
            Library.Content(access: .full, photoCount: 100, searching: true, results: nil, bar: .hidden, indexed: none) == .indexing(none))
    }

    @Test func partialMatchesShowWithTheirNote() {
        let found = results(3, partial: true, coverage: half)
        #expect(
            Library.Content(access: .full, photoCount: 100, searching: true, results: found, bar: .indexing(half), indexed: half)
                == .matches(partial: true))
    }

    @Test func completeIndexWithNoMatchesIsNoResults() {
        let found = results(0, partial: false, coverage: all)
        #expect(Library.Content(access: .full, photoCount: 100, searching: true, results: found, bar: .hidden, indexed: all) == .noResults)
    }

    @Test func completeMatches() {
        let found = results(2, partial: false, coverage: all)
        #expect(
            Library.Content(access: .full, photoCount: 100, searching: true, results: found, bar: .hidden, indexed: all)
                == .matches(partial: false))
    }
}

@Suite struct AutoStartTests {
    private func start(
        access: Library.Access = .full, failure: Library.Failure? = nil, prepared: Bool = true, isActive: Bool = true,
        running: Bool = false, indexedBefore: Bool = false, owesIndex: Bool = false, ranThisLaunch: Bool = false,
        leftDuringPass: Bool = false
    ) -> Library.AutoStart? {
        Library.AutoStart(
            access: access, failure: failure, prepared: prepared, isActive: isActive, running: running,
            indexedBefore: indexedBefore, owesIndex: owesIndex, ranThisLaunch: ranThisLaunch, leftDuringPass: leftDuringPass)
    }

    @Test func modelReadyWithAccessStartsTheFirstIndexWithoutATap() {
        #expect(start(prepared: false) == nil)
        #expect(start() == .continuing)
        #expect(start(access: .limited) == .continuing)
    }

    @Test func noAccessStartsNothing() {
        #expect(start(access: .notAsked) == nil)
        #expect(start(access: .denied) == nil)
    }

    @Test func modelReadyWhileAwayStartsOnTheNextActivation() {
        #expect(start(isActive: false) == nil)
        #expect(start(isActive: true) == .continuing)
    }

    @Test func aSecondTriggerWhileAPassRunsStartsNothing() {
        #expect(start(running: true) == nil)
        #expect(start(ranThisLaunch: true) == nil)
    }

    @Test func afterTheFirstIndexEachLaunchAddsNewPhotos() {
        #expect(start(indexedBefore: true) == .newPhotos)
    }

    @Test func savedWorkIsLeftToPoolKit() {
        #expect(start(owesIndex: true) == nil)
    }

    @Test func aPassTheSystemTookBackGoesOnWhenThePersonReturns() {
        #expect(start(isActive: false, owesIndex: true, ranThisLaunch: true, leftDuringPass: true) == nil)
        #expect(start(owesIndex: true, ranThisLaunch: true, leftDuringPass: true) == .continuing)
    }

    @Test func aFailureWaitsForTryAgain() {
        #expect(start(failure: Library.Failure(message: "No network", retry: .index)) == nil)
    }
}

@Suite struct LatestReadTests {
    @Test func anOlderReadEndingLaterLeavesTheNewerOne() {
        var reads = LatestRead<Int>()
        let older = reads.start()
        let newer = reads.start()
        reads.finish(newer, with: 2, cancelled: false)
        reads.finish(older, with: 1, cancelled: false)
        #expect(reads.value == 2)
    }

    @Test func aCancelledOrFailedReadLeavesWhatWasShown() {
        var reads = LatestRead<Int>()
        reads.finish(reads.start(), with: 1, cancelled: false)
        reads.finish(reads.start(), with: 2, cancelled: true)
        reads.finish(reads.start(), with: nil, cancelled: false)
        #expect(reads.value == 1)
    }
}

@Suite struct SearchRuleTests {
    @Test func blankTextIsNoSearch() {
        #expect(!Library.isSearching(" ", person: nil))
        #expect(!Library.isSearching("\n", person: nil))
        #expect(!Library.isSearching(" \n\t", person: nil))
        #expect(Library.isSearching("receipt\n", person: nil))
    }
}

@Suite struct GridUpdateTests {
    private func match(_ id: String, reasons: [Match.Reason] = []) -> Match {
        var match = Match(
            photo: PhotoRecord(
                id: id, source: "test", contentSignature: "", creationDate: nil, modificationDate: nil, location: nil,
                kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 1, pixelHeight: 1, duration: .zero),
            score: 1, area: nil)
        match.reasons = reasons
        return match
    }

    @Test func sameResultsAgainChangeNothing() {
        #expect(GridItems.matches([match("a")]).update(to: .matches([match("a")])) == .none)
    }

    @Test func samePhotosWithNewReasonsRedrawTheCellsInPlace() {
        let before = GridItems.matches([match("a")])
        let after = GridItems.matches([match("a", reasons: [.words(["total"])])])
        #expect(before.update(to: after) == .reconfigure)
    }

    @Test func otherPhotosReload() {
        #expect(GridItems.matches([match("a")]).update(to: .matches([match("b")])) == .reload)
    }
}

@Suite struct ProfileReadingTests {
    private let half = IndexProgress(total: 100, embedded: 50, failed: 0, located: 0)
    private let all = IndexProgress(total: 100, embedded: 100, failed: 0, located: 0)

    private func reading(_ status: IndexStatus, isWanted: Bool = true) -> ProfileReading {
        ProfileReading(isWanted: isWanted, status: status)
    }

    @Test func aPauseEndsTheRereadingAndThePassGoingOnStartsItAgainUntilTheProfileIsSettled() {
        let embedding = reading(.embedding(half, photosPerSecond: 3)), paused = reading(.paused(.lowPower, half))
        #expect(embedding.repeats)
        #expect(!paused.repeats)
        // The card reads whenever the value changes: the pass going on is a change, as the pause was.
        #expect(paused != embedding)
        let settled = reading(.ready(all), isWanted: false)
        #expect(!settled.isWanted && !settled.repeats)
    }

    /// A pass that fails puts `status` back to what it was before it: idle before the first, else the last one's end.
    @Test func aPassThatFailedEndsTheRereading() {
        #expect(!reading(.idle).repeats)
        #expect(!reading(.ready(half)).repeats)
        // What the failed pass embedded is read once more.
        #expect(reading(.idle) != reading(.embedding(half, photosPerSecond: 3)))
    }

    @Test func thePassIsWorkingFromItsListingToItsLastVector() {
        let working: [IndexStatus] = [.readingLibrary(nil), .listingLibrary(.photos), .savingLibrary(.photos, done: 1, total: 2), .loadingModel]
        #expect(working.allSatisfy { reading($0).repeats })
        // Text and faces add no vector, so nothing a profile reads.
        #expect(!reading(.readingText(read: 1, withText: 0)).repeats)
        #expect(!reading(.readingFaces(read: 1, faces: 0)).repeats)
    }
}

@Suite struct RereadScheduleTests {
    @Test func theShortStepsStartWithTheFirstReadThatHasPhotos() {
        var schedule = RereadSchedule()
        // A model that takes half a minute to load: every read is empty, and none of them uses up a step.
        for _ in 0..<15 { #expect(schedule.next(photosRead: 0) == .seconds(2)) }
        #expect([624, 900, 1_400, 1_820, 2_927, 4_159].map { schedule.next(photosRead: $0) } == [2, 4, 8, 15, 15, 15].map { Duration.seconds($0) })
    }

    @Test func aLibraryThatIsIndexedAlreadyBacksOffAtOnce() {
        var schedule = RereadSchedule()
        #expect((0..<5).map { _ in schedule.next(photosRead: 9_327) } == [2, 4, 8, 15, 15].map { Duration.seconds($0) })
    }
}

@Suite struct PictureMemoryTests {
    @Test func theWholeBudgetInFrontAndAQuarterAway() {
        #expect(Library.memoryPolicies(isActive: true, warned: false) == [.normal])
        #expect(Library.memoryPolicies(isActive: false, warned: false) == [.conserving])
    }

    /// Every picture goes once; in front the budget comes back at once, or each tile would be read again until the app leaves.
    @Test func aWarningInFrontLetsEveryPictureGoAndKeepsTheBudget() {
        #expect(Library.memoryPolicies(isActive: true, warned: true) == [.minimal, .normal])
    }

    @Test func aWarningAwayKeepsNothingUntilTheAppIsInFrontAgain() {
        #expect(Library.memoryPolicies(isActive: false, warned: true) == [.minimal])
    }
}
