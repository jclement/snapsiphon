import SwiftUI

/// About & Help: who made it, how the data is stored (so a future you — or
/// anyone you hand the bucket to — can reconstruct everything without the app),
/// what crypto is in play, and credits.
struct AboutView: View {
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                links

                // All help content lives in Resources/Help.md — one `## `
                // section per card. Edit the markdown, not this view.
                ForEach(HelpDoc.sections(), id: \.title) { section in
                    card(section.title) {
                        MarkdownBlocks(markdown: section.body)
                    }
                }

                Text(SettingsView.versionFooter)
                    .font(Theme.mono(10)).foregroundStyle(Theme.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 4)
            }
            .padding(16)
            .containerRelativeFrame(.horizontal)
        }
        .background(Theme.canvas.ignoresSafeArea())
        .navigationBarHidden(true)   // it's a tab now — the custom header carries it
    }

    private var header: some View {
        HStack(spacing: 14) {
            if !typeSize.isAccessibilitySize {
                Image(systemName: "camera.aperture")
                    .font(Theme.text(40, weight: .bold))
                    .foregroundStyle(Theme.teal)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("SnapSiphon").font(Theme.rounded(24, weight: .bold)).foregroundStyle(Theme.textPrimary)
                    .lineLimit(1).minimumScaleFactor(0.6)
                Text("Encrypted photo backup — your keys, your bucket")
                    .font(Theme.text(13)).foregroundStyle(Theme.textSecondary)
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    // At the top of the one tab that Face ID never locks, so anyone can reach them.
    private var links: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                linkRow("Privacy Policy", icon: "hand.raised.fill", url: Self.privacyURL)
                Divider().overlay(Theme.hairline)
                linkRow("Support", icon: "questionmark.circle.fill", url: Self.supportURL)
            }
        }
    }

    private static let privacyURL = URL(string: "https://www.straybits.ca/snapsiphon/privacy")!
    private static let supportURL = URL(string: "https://www.straybits.ca/snapsiphon/support")!

    private func linkRow(_ title: String, icon: String, url: URL) -> some View {
        Link(destination: url) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(Theme.text(16)).foregroundStyle(Theme.teal)
                    .frame(minWidth: 24)
                    .accessibilityHidden(true)
                Text(title).font(Theme.rounded(16, weight: .medium)).foregroundStyle(Theme.textPrimary)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right").font(Theme.text(13)).foregroundStyle(Theme.textTertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .accessibilityHint("Opens in your browser")
    }

    private func card(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            GroupCaption(title)
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    content()
                        .font(Theme.text(13))
                        .foregroundStyle(Theme.textSecondary)
                        .tint(Theme.teal)
                }
            }
        }
    }
}
