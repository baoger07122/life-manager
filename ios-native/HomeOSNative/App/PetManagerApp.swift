import SwiftUI

@main
struct PetManagerApp: App {
    @StateObject private var store = HomeStore(storageScope: .petManager)

    var body: some Scene {
        WindowGroup {
            PetManagerRootView()
                .environmentObject(store)
                .environment(\.locale, Locale(identifier: "zh_CN"))
                .preferredColorScheme(.light)
        }
    }
}
