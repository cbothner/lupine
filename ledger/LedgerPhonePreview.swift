import SwiftUI

/// A 16 Pro canvas, including its safe areas. It also works on a different simulator runtime.
struct LedgerPhonePreview: View {
    var tab: ContentView.Tab

    var body: some View {
        GeometryReader { proxy in
            let width: CGFloat = 402
            let height: CGFloat = 874
            let scale = min(1, proxy.size.width / width, proxy.size.height / height)
            ContentView(tab: tab, restoreFolder: false)
                .safeAreaPadding(.top, 62)
                .safeAreaPadding(.bottom, 34)
                .frame(width: width, height: height)
                .overlay(alignment: .top) { statusBar }
                .overlay(alignment: .bottom) {
                    Capsule().fill(LedgerStyle.ink).frame(width: 134, height: 5).padding(.bottom, 8)
                        .accessibilityHidden(true).allowsHitTesting(false)
                }
                .background(LedgerStyle.background)
                .clipped()
                .scaleEffect(scale)
                .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .background(LedgerStyle.inset)
        .ignoresSafeArea()
    }

    private var statusBar: some View {
        ZStack {
            HStack {
                Text("9:41").font(.system(size: 16, weight: .semibold)).monospacedDigit()
                Spacer()
                Image(systemName: "cellularbars")
                Image(systemName: "wifi")
                Image(systemName: "battery.100percent")
            }
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(LedgerStyle.ink)
            .padding(.horizontal, 28)
            Capsule().fill(.black).frame(width: 126, height: 37)
        }
        .frame(height: 62)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}
