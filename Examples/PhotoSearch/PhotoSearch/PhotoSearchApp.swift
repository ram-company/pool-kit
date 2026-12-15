import SwiftUI

@main
struct PhotoSearchApp: App {
    @State private var library = Library()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView(library: library)
                .task(id: library.access) { await library.accessChanged() }
                // Decoded pictures beyond the screen are let go when the app leaves the foreground.
                .onChange(of: scenePhase, initial: true) { _, phase in
                    library.pictureMemoryChanged(isActive: phase == .active)
                    switch phase {
                    case .active: Task { await library.appBecameActive() }
                    case .background: library.appLeft()
                    default: break
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    library.pictureMemoryChanged(isActive: scenePhase == .active, warned: true)
                }
        }
        // The model download goes on while the app is away; the system wakes it when the download ends.
        .backgroundTask(.urlSession) { [photos = library.photos] identifier in
            await photos.handleBackgroundDownloadEvents(for: identifier)
        }
    }
}
