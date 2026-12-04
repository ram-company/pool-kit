import Photos
import PoolKit
import PoolPhotoLibrary
import SwiftUI
import UIKit

/// What a grid shows: the whole library, read from Photos only as cells ask, or a short list of results.
enum GridItems {
    /// Every photo, and how Photos turned the fetch before it into this one, when it said.
    case library(PHFetchResult<PHAsset>, change: PHFetchResultChangeDetails<PHAsset>?)
    case matches([Match])
    case photos([PhotoRecord])

    var count: Int {
        switch self {
        case .library(let assets, _): assets.count
        case .matches(let matches): matches.count
        case .photos(let photos): photos.count
        }
    }

    func photo(at index: Int) -> PhotoRecord {
        switch self {
        case .library(let assets, _): PhotoLibrarySource.record(for: assets.object(at: index))
        case .matches(let matches): matches[index].photo
        case .photos(let photos): photos[index]
        }
    }

    func match(at index: Int) -> Match? {
        if case .matches(let matches) = self { matches[index] } else { nil }
    }

    /// What the grid does to show `new` in place of these items.
    func update(to new: GridItems) -> GridUpdate {
        switch (self, new) {
        case (.library(let old, _), .library(let fetched, let change)):
            if old === fetched { return .none }
            guard let change, change.hasIncrementalChanges, change.fetchResultBeforeChanges === old else { return .reload }
            return .apply(change)
        case (.matches(let old), .matches(let found)):
            return Self.update(from: old, to: found, id: \.photo.id)
        case (.photos(let old), .photos(let listed)):
            return Self.update(from: old, to: listed, id: \.id)
        default:
            return .reload
        }
    }

    private static func update<Item: Equatable>(from old: [Item], to new: [Item], id: (Item) -> String) -> GridUpdate {
        if old == new { return .none }
        return old.map(id) == new.map(id) ? .reconfigure : .reload
    }

    var isLibrary: Bool {
        if case .library = self { true } else { false }
    }
}

enum GridUpdate: Equatable {
    case none
    /// The same photos in the same places; what the cells show of them changed.
    case reconfigure
    case apply(PHFetchResultChangeDetails<PHAsset>)
    case reload
}

/// What sits above the photos; only a change to it moves them, so only then is the layout redone.
struct GridShape: Equatable {
    var top = false
    var bar = false
    var note = false

    var hasHeader: Bool { bar || note }
}

/// Square cells that fill the width under a header pinned to the top.
struct PhotoGrid<Top: View, Header: View>: UIViewControllerRepresentable {
    let photos: PhotoIndex
    let items: GridItems
    var shape = GridShape()
    /// Scrolls away with the photos.
    var top: Top
    /// Scrolls with the photos until it reaches the navigation bar, then stays under it.
    var header: Header

    func makeUIViewController(context: Context) -> PhotoGridController<Top, Header> {
        PhotoGridController(photos: photos, items: items, shape: shape, top: top, header: header)
    }

    func updateUIViewController(_ controller: PhotoGridController<Top, Header>, context: Context) {
        controller.update(items: items, shape: shape, top: top, header: header)
    }
}

extension PhotoGrid where Top == EmptyView, Header == EmptyView {
    init(photos: PhotoIndex, items: GridItems) {
        self.init(photos: photos, items: items, top: EmptyView(), header: EmptyView())
    }
}

final class PhotoGridController<Top: View, Header: View>: UICollectionViewController,
    UICollectionViewDataSourcePrefetching
{
    static var cellSide: CGFloat { 100 }
    private static var topKind: String { "top" }
    private static var headerKind: String { "header" }
    private static var spacing: CGFloat { 2 }

    private let photos: PhotoIndex
    private var items: GridItems
    private var shape: GridShape
    private var top: Top
    private var header: Header
    private let cellRegistration: UICollectionView.CellRegistration<UICollectionViewCell, GridCell>

    /// The box a cell's picture fits inside, in pixels; prefetches ask for the same box.
    private var pixels: CGSize {
        let side = Self.cellSide * traitCollection.displayScale
        return CGSize(width: side, height: side)
    }

    init(photos: PhotoIndex, items: GridItems, shape: GridShape, top: Top, header: Header) {
        self.photos = photos
        self.items = items
        self.shape = shape
        self.top = top
        self.header = header
        cellRegistration = UICollectionView.CellRegistration { cell, _, item in
            cell.contentConfiguration = UIHostingConfiguration {
                PhotoCell(photos: photos, photo: item.photo, match: item.match, pixels: item.pixels)
            }
            .margins(.all, 0)
        }
        super.init(collectionViewLayout: Self.layout())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private static func layout() -> UICollectionViewCompositionalLayout {
        let configuration = UICollectionViewCompositionalLayoutConfiguration()
        configuration.boundarySupplementaryItems = [
            NSCollectionLayoutBoundarySupplementaryItem(
                layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .estimated(1)),
                elementKind: topKind, alignment: .top)
        ]
        return UICollectionViewCompositionalLayout(
            sectionProvider: { _, environment in
                let width = environment.container.effectiveContentSize.width
                let columns = max(1, Int((width + spacing) / (cellSide + spacing)))
                let side = (width - spacing * CGFloat(columns - 1)) / CGFloat(columns)
                let item = NSCollectionLayoutItem(
                    layoutSize: NSCollectionLayoutSize(widthDimension: .absolute(side), heightDimension: .absolute(side)))
                let group = NSCollectionLayoutGroup.horizontal(
                    layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .absolute(side)),
                    repeatingSubitem: item, count: columns)
                group.interItemSpacing = .fixed(spacing)
                let section = NSCollectionLayoutSection(group: group)
                section.interGroupSpacing = spacing
                let header = NSCollectionLayoutBoundarySupplementaryItem(
                    layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .estimated(1)),
                    elementKind: headerKind, alignment: .top)
                header.pinToVisibleBounds = true
                header.zIndex = 1
                section.boundarySupplementaryItems = [header]
                return section
            }, configuration: configuration)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        collectionView.prefetchDataSource = self
        collectionView.alwaysBounceVertical = true
        for kind in [Self.topKind, Self.headerKind] {
            collectionView.register(UICollectionViewCell.self, forSupplementaryViewOfKind: kind, withReuseIdentifier: kind)
        }
    }

    /// Redraws only what changed: the hosted header and top row follow their own data between calls.
    func update(items new: GridItems, shape: GridShape, top: Top, header: Header) {
        let reshaped = shape != self.shape
        self.shape = shape
        self.top = top
        self.header = header
        let update = items.update(to: new)
        let switchesKind = new.isLibrary != items.isLibrary
        items = new
        switch update {
        case .none:
            break
        case .reconfigure:
            collectionView.reconfigureItems(at: collectionView.indexPathsForVisibleItems)
        case .apply(let change):
            apply(change)
        case .reload:
            collectionView.reloadData()
            if switchesKind {
                collectionView.setContentOffset(CGPoint(x: 0, y: -collectionView.adjustedContentInset.top), animated: false)
            }
        }
        guard reshaped else { return }
        for kind in [Self.topKind, Self.headerKind] {
            for case let view as UICollectionViewCell in collectionView.visibleSupplementaryViews(ofKind: kind) {
                configure(view, kind: kind)
            }
        }
        guard view.window != nil else { return collectionView.collectionViewLayout.invalidateLayout() }
        UIView.animate(withDuration: 0.3) {
            self.collectionView.collectionViewLayout.invalidateLayout()
            self.collectionView.layoutIfNeeded()
        }
    }

    /// Photos' own change details, so added, removed and edited photos animate in place.
    private func apply(_ change: PHFetchResultChangeDetails<PHAsset>) {
        func paths(_ indexes: IndexSet?) -> [IndexPath] { (indexes ?? []).map { IndexPath(item: $0, section: 0) } }
        collectionView.performBatchUpdates {
            collectionView.deleteItems(at: paths(change.removedIndexes))
            collectionView.insertItems(at: paths(change.insertedIndexes))
            change.enumerateMoves { from, to in
                self.collectionView.moveItem(at: IndexPath(item: from, section: 0), to: IndexPath(item: to, section: 0))
            }
        }
        collectionView.reconfigureItems(at: paths(change.changedIndexes))
    }

    private func configure(_ view: UICollectionViewCell, kind: String) {
        view.contentConfiguration = if kind == Self.topKind {
            UIHostingConfiguration { if shape.top { top } }.margins(.all, 0)
        } else {
            UIHostingConfiguration { if shape.hasHeader { header } }.margins(.all, 0)
        }
    }

    override func numberOfSections(in collectionView: UICollectionView) -> Int { 1 }

    override func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        items.count
    }

    override func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let item = GridCell(photo: items.photo(at: indexPath.item), match: items.match(at: indexPath.item), pixels: pixels)
        return collectionView.dequeueConfiguredReusableCell(using: cellRegistration, for: indexPath, item: item)
    }

    override func collectionView(
        _ collectionView: UICollectionView, viewForSupplementaryElementOfKind kind: String, at indexPath: IndexPath
    ) -> UICollectionReusableView {
        let view = collectionView.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: kind, for: indexPath)
        if let cell = view as? UICollectionViewCell { configure(cell, kind: kind) }
        return view
    }

    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        let count = items.count
        photos.prefetchThumbnails(for: indexPaths.filter { $0.item < count }.map { items.photo(at: $0.item) }, fitting: pixels)
    }

    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        let count = items.count
        photos.cancelPrefetch(for: indexPaths.filter { $0.item < count }.map { items.photo(at: $0.item) }, fitting: pixels)
    }
}

private struct GridCell {
    let photo: PhotoRecord
    let match: Match?
    let pixels: CGSize
}
