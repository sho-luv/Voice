// SPDX-License-Identifier: GPL-3.0-or-later
// AboutView.swift — "About Voice": which build is running and the Faraday Soft links.

import AppKit
import SwiftUI

/// Every address the About screen links to, in one place (checked by `Voice --selftest`).
enum AboutLinks {
    static let website = URL(string: "https://faradaysoft.com")!
    static let moreApps = URL(string: "https://faradaysoft.com/apps/")!
    static let x = URL(string: "https://x.com/faraday_soft")!
    static let support = URL(string: "mailto:support@faradaysoft.com?subject=Voice")!

    /// Prints one line per check and returns the number of failures.
    static func selfTest() -> Int {
        let cases: [(String, URL, String)] = [
            ("website", website, "https://faradaysoft.com"),
            ("more apps", moreApps, "https://faradaysoft.com/apps/"),
            ("X", x, "https://x.com/faraday_soft"),
            ("support", support, "mailto:support@faradaysoft.com?subject=Voice"),
        ]
        var failures = 0
        print("\nAbout links:")
        for (name, url, expected) in cases {
            let ok = url.absoluteString == expected
            print("  \(ok ? "ok  " : "FAIL") \(name): \(url.absoluteString)")
            if !ok { failures += 1 }
        }
        let sample = AboutView.versionLine(["CFBundleShortVersionString": "4.0.4", "CFBundleVersion": "12"])
        print("  \(sample == "Version 4.0.4 (12)" ? "ok  " : "FAIL") version line: \(sample)")
        if sample != "Version 4.0.4 (12)" { failures += 1 }
        return failures
    }
}

/// Opened from "About Voice…" in the menu bar menu and the ⓘ button on the home screen. A sheet, like Support and Look.
struct AboutView: View {
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss

    /// "Version 4.0.4 (4.0.4)".
    static func versionLine(_ info: [String: Any]) -> String {
        "Version \(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))"
    }

    private var info: [String: Any] { Bundle.main.infoDictionary ?? [:] }
    /// build-app.sh stamps the commit; an unstamped build has none.
    private var commit: String? { info["VoiceGitCommit"] as? String }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("ABOUT VOICE").font(.mono(11, weight: .bold)).foregroundStyle(theme.mutedInk)
                Spacer()
                IconButton(systemImage: "xmark", label: "Close") { dismiss() }
            }
            HStack(alignment: .center, spacing: 16) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 84, height: 84).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("VOICE").font(.display(56)).foregroundStyle(theme.ink)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Self.versionLine(info))
                        if let commit { Text("Commit \(commit)") }
                    }
                    .font(.mono(11.5)).foregroundStyle(theme.mutedInk)
                    .textSelection(.enabled)
                }
            }
            Text("Made by Faraday Soft").font(.heavy(15)).foregroundStyle(theme.ink)
            Panel(padding: 8) {
                VStack(spacing: 2) {
                    AboutLinkRow(symbol: "globe", title: "Website", detail: "faradaysoft.com", url: AboutLinks.website)
                    AboutLinkRow(symbol: "square.grid.2x2", title: "More Faraday Soft apps", url: AboutLinks.moreApps)
                    AboutLinkRow(symbol: "at", title: "Follow on X", detail: "@faraday_soft", url: AboutLinks.x)
                    AboutLinkRow(symbol: "envelope", title: "Contact Support", detail: "support@faradaysoft.com", url: AboutLinks.support)
                }
            }
            Spacer(minLength: 0)
            Text("ALL LOCAL · NO ACCOUNTS · GPL-3.0").font(.mono(9.5, weight: .semibold)).foregroundStyle(theme.mutedInk)
        }
        .padding(.horizontal, 22)
        .padding(.top, 24)
        .padding(.bottom, 20)
        .frame(width: 480, height: 500)
    }
}

/// One link: icon, title and the address it goes to. Presses down with a tick, opens in the default browser or mail app.
private struct AboutLinkRow: View {
    let symbol: String, title: String
    var detail: String?
    let url: URL
    @Environment(\.theme) private var theme
    @State private var hovering = false

    var body: some View {
        Button {
            Feedback.tick()
            NSWorkspace.shared.open(url)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.system(size: 14, weight: .bold)).foregroundStyle(theme.accent).frame(width: 20)
                Text(title).font(.heavy(14)).foregroundStyle(theme.ink).lineLimit(1).fixedSize()
                Spacer(minLength: 8)
                if let detail { Text(detail).font(.mono(11.5)).foregroundStyle(theme.mutedInk).lineLimit(1) }
                Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .bold)).foregroundStyle(theme.mutedInk)
            }
            .padding(.horizontal, 10)
            .frame(height: 38)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(theme.ink.opacity(hovering ? 0.08 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(CardPressStyle())
        .onHover { hovering = $0 }
        .help(url.absoluteString)
        .accessibilityLabel(detail.map { "\(title), \($0)" } ?? title)
        .accessibilityHint(url.scheme == "mailto" ? "Writes an email in your mail app" : "Opens in your web browser")
        .accessibilityAddTraits(.isLink)
    }
}
