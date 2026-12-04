import PoolSources
import Testing

@Suite struct LibraryChangeTests {
    @Test func aFlagIsSetOnlyWhereItIsNotAndTakenBackForThosePhotos() {
        let state = LibraryState(present: ["1", "2", "3"], shownOnly: ["3"], flagged: ["2"])
        let outcome = LibraryChange.favorite(photos: ["1", "2", "3", "4", "1"], isFavorite: true).settled(against: state).outcome
        #expect(outcome == ChangeOutcome(
            changed: ["1"], unchanged: ["2"], missing: ["4"], refused: ["3"], inverse: [.favorite(photos: ["1"], isFavorite: false)]))
        #expect(LibraryChange.hide(photos: ["2"], isHidden: false).settled(against: state).outcome.inverse == [.hide(photos: ["2"], isHidden: true)])
    }

    @Test func aDeleteLeavesWhatTheSourceOnlyShowsAndCannotBeTakenBack() {
        let state = LibraryState(present: ["1", "2"], shownOnly: ["2"])
        let outcome = LibraryChange.delete(photos: ["1", "2", "gone"]).settled(against: state).outcome
        #expect(outcome == ChangeOutcome(changed: ["1"], missing: ["gone"], refused: ["2"]))
    }

    @Test func membershipChangesOnlyForPhotosOnTheOtherSideOfIt() {
        let state = LibraryState(present: ["1", "2"], members: ["a": ["1"]], titles: ["a": "Trip"])
        let added = LibraryChange.addToAlbum(album: "a", photos: ["1", "2"]).settled(against: state).outcome
        #expect(added == ChangeOutcome(
            changed: ["2"], unchanged: ["1"], album: .init(id: "a", title: "Trip"), inverse: [.removeFromAlbum(album: "a", photos: ["2"])]))
        let removed = LibraryChange.removeFromAlbum(album: "a", photos: ["1", "2"]).settled(against: state).outcome
        #expect(removed.changed == ["1"] && removed.unchanged == ["2"] && removed.inverse == [.addToAlbum(album: "a", photos: ["1"])])
        #expect(LibraryChange.addToAlbum(album: "a", photos: ["1"]).settled(against: state).outcome.inverse.isEmpty)
    }

    /// `2` is in both albums before the move: it leaves the first, and going back must not take it out of the second.
    @Test func aMoveGoesBackWithoutTakingWhatTheSecondAlbumAlreadyHeld() {
        let state = LibraryState(present: ["1", "2", "3"], members: ["a": ["1", "2"], "b": ["2"]], titles: ["a": "Trip", "b": "Best"])
        let (outcome, arriving) = LibraryChange.moveBetweenAlbums(from: "a", to: "b", photos: ["1", "2", "3"]).settled(against: state)
        #expect(arriving == ["1"])
        #expect(outcome == ChangeOutcome(
            changed: ["1", "2"], unchanged: ["3"], album: .init(id: "b", title: "Best"),
            inverse: [.addToAlbum(album: "a", photos: ["1", "2"]), .removeFromAlbum(album: "b", photos: ["1"])]))
    }

    @Test func anAlbumComesBackByItsOldTitleOrWithItsOldPhotos() {
        let state = LibraryState(members: ["a": ["1", "2"]], titles: ["a": "Trip"])
        #expect(LibraryChange.renameAlbum(album: "a", title: "Skate").settled(against: state).outcome.inverse == [.renameAlbum(album: "a", title: "Trip")])
        #expect(LibraryChange.renameAlbum(album: "a", title: "Trip").settled(against: state).outcome.inverse.isEmpty)
        let deleted = LibraryChange.deleteAlbum(album: "a").settled(against: state).outcome
        #expect(deleted.album == .init(id: "a", title: "Trip") && deleted.inverse == [.createAlbum(title: "Trip", photos: ["1", "2"])])
    }
}
