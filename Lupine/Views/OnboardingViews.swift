import SwiftUI

struct LedgerOnboardingView: View {
    let store: LedgerStore
    let openFile: () -> Void
    let openFolder: () -> Void
    let exploreSample: () -> Void
    let cancel: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            LedgerStyle.background.ignoresSafeArea()

            GeometryReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        switch store.state {
                        case .needsFolderAccess(let request):
                            FolderAccessStep(
                                request: request,
                                openFolder: openFolder
                            )
                        case .failed(let message):
                            OpenErrorStep(
                                message: message,
                                retry: { Task { await store.retry() } },
                                openFile: openFile
                            )
                        case .empty, .starting, .opening, .ready, .stale:
                            OpenLedgerStep(
                                openFile: openFile,
                                exploreSample: exploreSample
                            )
                        }
                    }
                    .padding(.horizontal, 28)
                    .padding(.top, showsCloseButton ? 64 : 32)
                    .padding(.bottom, 32)
                    .frame(maxWidth: 380)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .center)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
            }

            if showsCloseButton {
                Button(action: cancel) {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(LedgerStyle.muted)
                        .frame(width: 30, height: 30)
                        .background(LedgerStyle.inset, in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(LedgerPress())
                .accessibilityLabel("Close")
                .accessibilityHint("Returns to open ledger")
                .padding(.top, 8)
                .padding(.trailing, 12)
                .disabled(store.isBusy)
            }
        }
        .foregroundStyle(LedgerStyle.ink)
    }

    private var showsCloseButton: Bool {
        switch store.state {
        case .needsFolderAccess, .failed: true
        case .empty, .starting, .opening, .ready, .stale: false
        }
    }
}

private struct OpenLedgerStep: View {
    let openFile: () -> Void
    let exploreSample: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 32) {
            VStack(spacing: 14) {
                Image("LupineIcon")
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 76, height: 76)
                    .shadow(
                        color: .black.opacity(colorScheme == .dark ? 0.4 : 0.14),
                        radius: 12,
                        x: 0,
                        y: 5
                    )
                    .accessibilityHidden(true)

                VStack(spacing: 6) {
                    Text("Lupine")
                        .font(.title.weight(.bold))
                        .foregroundStyle(LedgerStyle.ink)
                    Text("Open a Beancount file from Files.")
                        .font(.subheadline)
                        .foregroundStyle(LedgerStyle.muted)
                        .multilineTextAlignment(.center)
                }
            }

            VStack(spacing: 8) {
                OnboardingPrimaryButton(title: "Open Ledger", action: openFile)

                Button(action: exploreSample) {
                    Text("Explore Sample")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(LedgerStyle.muted)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(LedgerPress())
            }
        }
    }
}

private struct FolderAccessStep: View {
    let request: LedgerFolderRequest
    let openFolder: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Allow access to “\(request.folderName)”")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(LedgerStyle.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text("“\(request.fileName)” includes files from this folder.")
                    .font(.subheadline)
                    .foregroundStyle(LedgerStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let issue = request.issue {
                Text(issue)
                    .font(.footnote)
                    .foregroundStyle(LedgerStyle.clay)
                    .fixedSize(horizontal: false, vertical: true)
            }

            FolderTreeCard(request: request)

            OnboardingPrimaryButton(
                title: "Select “\(request.folderName)”",
                action: openFolder
            )
            .padding(.top, 4)
        }
    }
}

private struct FolderTreeCard: View {
    let request: LedgerFolderRequest

    var body: some View {
        let remaining = max(0, request.includeCount - request.includes.count)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "folder.fill")
                    .font(.subheadline)
                    .foregroundStyle(LedgerStyle.accent)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: request.folderName)
                        .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                        .foregroundStyle(LedgerStyle.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(verbatim: request.locationTrail)
                        .font(.caption2)
                        .foregroundStyle(LedgerStyle.faint)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 10)
            .background(LedgerStyle.inset.opacity(0.6))

            LedgerRule()

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Image(systemName: "doc.text")
                        .font(.caption)
                        .foregroundStyle(LedgerStyle.accent)
                        .frame(width: 15)
                    Text(verbatim: request.primaryRelativePath)
                        .font(.system(.footnote, design: .monospaced).weight(.medium))
                        .foregroundStyle(LedgerStyle.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                }

                if !request.includes.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(request.includes, id: \.self) { pattern in
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.turn.down.right")
                                    .font(.system(size: 9))
                                    .foregroundStyle(LedgerStyle.faint)
                                    .frame(width: 13)
                                Text(verbatim: pattern)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(LedgerStyle.muted)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 0)
                            }
                        }
                        if remaining > 0 {
                            Text("+\(remaining) more")
                                .font(.caption2)
                                .foregroundStyle(LedgerStyle.faint)
                                .padding(.leading, 19)
                        }
                    }
                    .padding(.leading, 14)
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 11)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .ledgerPanel(radius: 12)
        .accessibilityElement(children: .combine)
    }
}

private struct OpenErrorStep: View {
    let message: String
    let retry: () -> Void
    let openFile: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Couldn’t open ledger")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(LedgerStyle.ink)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(LedgerStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 8) {
                OnboardingPrimaryButton(title: "Try Again", action: retry)

                Button(action: openFile) {
                    Text("Open Ledger")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(LedgerStyle.muted)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(LedgerPress())
            }
        }
    }
}

private struct OnboardingPrimaryButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.body.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 50)
                .padding(.horizontal, 16)
                .background(LedgerStyle.accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(LedgerPress())
    }
}

#Preview("Onboarding · Open Ledger", traits: .fixedLayout(width: 402, height: 874)) {
    let store = LedgerStore()
    LedgerOnboardingView(store: store, openFile: {}, openFolder: {}, exploreSample: {}, cancel: {})
}

#Preview("Onboarding · Folder Access", traits: .fixedLayout(width: 402, height: 874)) {
    let sampleFolder = URL(fileURLWithPath: "/private/var/mobile/Library/Mobile Documents/com~apple~CloudDocs/Finances", isDirectory: true)
    let sampleFile = sampleFolder.appendingPathComponent("ledgers/main.beancount")
    let request = LedgerFolderRequest(
        file: sampleFile,
        folder: sampleFolder,
        includes: ["../shared/prices.beancount", "entries/*.bean", "budget.beancount", "accounts.beancount"],
        includeCount: 4,
        issue: "“ledgers” doesn’t include “../shared/prices.beancount”."
    )
    FolderAccessStep(request: request, openFolder: {})
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LedgerStyle.background)
}
