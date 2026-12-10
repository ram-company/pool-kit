public import PoolIndex

extension PhotoIndex {
    /// Every stage of getting search ready, read together: the model's download, its load, the index's pass and the
    /// faces. Nothing stores it; it is read from `modelDownload`, `modelLoad`, `status` and `faces` each time, so a view
    /// that reads it redraws when any of them changes, and `Observations { photos.setup }` is one stream of them all.
    /// It weighs nothing against anything: an app that wants one bar gives each stage its own share.
    public var setup: Setup {
        Setup(download: modelDownload, model: modelLoad, indexing: status, faces: faces, findsFaces: config.faces != nil)
    }

    /// The stages of getting search ready, each in its own unit, as `PhotoIndex.setup` reads them.
    public struct Setup: Sendable, Hashable {
        /// One stage, each with a value of its own.
        public enum Stage: Sendable, Hashable, CaseIterable {
            case download, model, indexing, faces
        }

        public var download: ModelDownload
        public var model: ModelLoad
        public var indexing: IndexStatus
        public var faces: FaceStatus
        /// Whether the config reads faces; without it `faces` stays `.notStarted` and is never waited for.
        public var findsFaces: Bool

        public init(download: ModelDownload, model: ModelLoad, indexing: IndexStatus, faces: FaceStatus, findsFaces: Bool) {
            self.download = download
            self.model = model
            self.indexing = indexing
            self.faces = faces
            self.findsFaces = findsFaces
        }

        /// The stages working now. More than one at a time is normal: the model compiles while the library is listed.
        public var running: [Stage] { Stage.allCases.filter(isRunning) }

        private func isRunning(_ stage: Stage) -> Bool {
            switch stage {
            case .download:
                switch download {
                case .checking, .downloading: true
                case .notStarted, .waitingForNetwork, .nothingToFetch, .done: false
                }
            case .model: model.isUnderWay
            case .indexing:
                switch indexing {
                case .idle, .ready, .paused: false
                default: true
                }
            case .faces:
                switch faces {
                case .listingLibrary, .reading, .grouping: true
                case .notStarted, .paused, .done, .failed: false
                }
            }
        }
    }
}
