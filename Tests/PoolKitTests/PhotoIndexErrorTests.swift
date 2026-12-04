import Foundation
@_spi(PoolCLI) @testable import PoolKit
import Testing

@Suite struct PhotoIndexErrorTests {
    @Test func theDescriptionIsTheSuggestionAndTheCodeWithNothingTheErrorCarries() {
        let error = PhotoIndexError.index(.unknownName(.album, "Holiday with Anna", known: ["Anna's birthday"]))
        #expect(error.localizedDescription == "\(error.suggestion) (index.unknown_name)")
        #expect(!error.localizedDescription.contains("Anna"))
    }

    @Test func oneTestSaysWhetherAnyPieceWasCancelled() {
        let cancelled: [PhotoIndexError] = [
            .model(.cancelled), .index(.cancelled), .indexing(.cancelled), .indexing(.index(.cancelled)),
            .indexing(.photoLabeler(.cancelled)), .indexing(.screenshotLabeler(.cancelled)), .download(.cancelled),
            .category(.cancelled), .places(.cancelled), .picture(.cancelled),
        ]
        for error in cancelled { #expect(error.isCancellation, "\(error.code)") }
        let others: [PhotoIndexError] = [
            .download(.failed("offline")), .picture(.timedOut), .index(.indexerRunning(pid: 1)), .source(.access(.denied)), .protectedData,
        ]
        for error in others { #expect(!error.isCancellation, "\(error.code)") }
    }

    @Test func theSuggestionIsAlsoTheRecoverySuggestion() {
        let error = PhotoIndexError.download(.failed("offline"))
        #expect(error.recoverySuggestion == error.suggestion)
        #expect((error as any LocalizedError).recoverySuggestion == error.suggestion)
    }

    @Test func aDirectoryThatCannotBeWrittenIsNotRetryableWhicheverPieceSaysSo() {
        #expect(!PhotoIndexError.model(.unwritable("full")).isRetryable)
        #expect(!PhotoIndexError.people(.unwritable("full")).isRetryable)
        #expect(PhotoIndexError.people(.locked("held")).isRetryable)
        #expect(PhotoIndexError.people(.locked("held")).code == "people.locked")
    }

    @Test func aStoppedPassIsOneCaseHoweverItStopped() {
        let stops: [IndexingError<PhotoIndexError>] = [.cancelled, .index(.cancelled), .failed(.index(.cancelled))]
        for stop in stops {
            guard case .indexing(.cancelled) = PhotoIndexError(stop) else {
                Issue.record("\(stop) became \(PhotoIndexError(stop))")
                continue
            }
        }
    }

    @Test func aPassRefusedPhotosAccessHasTheCodeSearchGives() {
        let refused = PhotoIndexError(IndexingError<PhotoIndexError>.source(.access(.denied)))
        #expect(refused.code == PhotoIndexError.source(.access(.denied)).code)
        #expect(refused.code == "source.access_denied")
    }

    @Test func photosAccessNotAskedForYetIsNotRetryable() {
        #expect(!PhotoIndexError.source(.access(.notDetermined)).isRetryable)
    }

    @Test func anInvalidQueryKeepsItsCodeAndSaysWhetherTheTextOrTheLimitWasWrong() {
        let text = PhotoIndexError.search(.invalidQuery(.empty))
        let limit = PhotoIndexError.search(.invalidQuery(.limitOutOfRange(0)))
        #expect(text.code == "search.invalid_query" && limit.code == "search.invalid_query")
        #expect(text.suggestion.contains("text"))
        #expect(limit.suggestion.contains("limit") && limit.suggestion.contains("10,000"))
    }

    @Test func aRefusedTaskIdPointsAtRegisteringItFirst() {
        #expect(PhotoIndexError.scheduling(.notPermitted("com.example.pool.maintenance")).suggestion.contains("registerBackgroundTasks()"))
    }
}
