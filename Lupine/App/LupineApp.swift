import SwiftUI

@main struct LupineApp: App {
    var body: some Scene {
        WindowGroup {
            #if DEBUG && targetEnvironment(simulator)
            let arguments = ProcessInfo.processInfo.arguments
            let tab = ContentView.Tab.allCases.first { arguments.contains($0.rawValue.lowercased()) } ?? .income
            if arguments.contains("--preview-16-pro") {
                LedgerPhonePreview(tab: tab)
            } else if arguments.contains("--preview-sample") {
                ContentView(tab: tab, previewSample: true)
            } else {
                ContentView()
            }
            #else
            ContentView()
            #endif
        }
    }
}
