import SwiftUI

@main struct MyApp: App {
    var body: some Scene {
        WindowGroup {
            #if DEBUG && targetEnvironment(simulator)
            let arguments = ProcessInfo.processInfo.arguments
            if arguments.contains("--preview-16-pro") {
                LedgerPhonePreview(tab: ContentView.Tab.allCases.first { arguments.contains($0.rawValue.lowercased()) } ?? .income)
            } else {
                ContentView()
            }
            #else
            ContentView()
            #endif
        }
    }
}
