import SwiftUI

struct RootView: View {
    @EnvironmentObject private var container: DependencyContainer

    var body: some View {
        content
            // Outside the sign-in switch: after a cold launch from Spotlight
            // the activity arrives before the stored session is restored.
            .continuesListeningActivities()
    }

    @ViewBuilder
    private var content: some View {
        if container.isSignedIn {
            // Tabs on compact width, sidebar on regular width; also hosts the
            // mini player, toast banners and the "Add to Playlist" sheet.
            AdaptiveShellView()
                .safeAreaInset(edge: .top, spacing: 0) { OfflineBanner() }
                .sheet(item: $container.pendingAdventureStart) { track in
                    SonicAdventureSheet(start: track)
                        .environmentObject(container)
                }
        } else {
            OnboardingView()
        }
    }
}
