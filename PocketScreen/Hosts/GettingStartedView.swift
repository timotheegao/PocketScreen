import SwiftUI

struct MacSetupSteps: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            step(String(localized: "No Mac app to install"), detail: String(localized: "PocketScreen uses the screen sharing built into macOS."), icon: "desktopcomputer")
            step(String(localized: "Turn on Screen Sharing"), detail: String(localized: "On your Mac, go to System Settings → General → Sharing and turn on Screen Sharing."), icon: "rectangle.on.rectangle")
            step(String(localized: "Choose your Mac"), detail: String(localized: "Find your Mac automatically on the same Wi-Fi. Use Tailscale when you’re away from home."), icon: "wifi")
        }
        .padding(.vertical, 9)
    }

    private func step(_ title: String, detail: String, icon: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.body.weight(.medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 34, height: 34)
                .background(Color.accentColor.opacity(0.11), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct MacHelpView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section(String(localized: "Getting Started")) { MacSetupSteps() }
                NavigationLink {
                    GestureGuide()
                } label: {
                    Label("Touch Gestures", systemImage: "hand.draw")
                }
                Section(String(localized: "Troubleshooting")) {
                    tip(String(localized: "Can’t find your Mac?"), detail: String(localized: "Make sure your Mac is on, Screen Sharing is enabled, and both devices are on the same Wi-Fi."))
                    tip(String(localized: "Can’t connect away from home?"), detail: String(localized: "Open Tailscale on both devices and make sure they’re online on the same Tailscale network."))
                    tip(String(localized: "Screen sharing feels slow?"), detail: String(localized: "Try a more stable network, or tap the quality indicator and choose Standard Compatibility."))
                }
                NavigationLink {
                    PocketScreenAboutView()
                } label: {
                    Label(String(localized: "About PocketScreen"), systemImage: "info.circle")
                }
                .accessibilityIdentifier("help.about")
            }
            .navigationTitle(String(localized: "Connection Help"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(String(localized: "Done")) { dismiss() } } }
        }
        .iPadFormSheet()
    }

    private func tip(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.semibold))
            Text(detail).font(.footnote).foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
    }
}

private struct PocketScreenAboutView: View {
    var body: some View {
        List {
            Section {
                VStack(spacing: 8) {
                    Image(systemName: "rectangle.on.rectangle")
                        .font(.system(size: 28, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 62, height: 62)
                        .background(Color.accentColor.opacity(0.11), in: RoundedRectangle(cornerRadius: 18))
                        .accessibilityHidden(true)
                    Text("PocketScreen").font(.title3.bold())
                    Text(version).font(.footnote).foregroundStyle(.secondary)
                    Text(String(localized: "Connect to your Mac’s built-in Screen Sharing from an iPhone or iPad."))
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            }
            Section {
                NavigationLink {
                    LicenseTextView(name: "LICENSE", fileExtension: nil, title: "Apache-2.0")
                } label: {
                    Label("Apache-2.0", systemImage: "doc.text")
                }
                .accessibilityIdentifier("about.projectLicense")
                Link(destination: URL(string: "https://github.com/timotheegao/PocketScreen")!) {
                    Label("GitHub", systemImage: "arrow.up.right.square")
                }
            } footer: {
                Text("Copyright 2026 timotheegao")
            }
            Section(String(localized: "Acknowledgments")) {
                NavigationLink {
                    LicenseListView()
                } label: {
                    Label(String(localized: "Open Source Licenses"), systemImage: "doc.text")
                }
                .accessibilityIdentifier("about.licenses")
                Text(String(localized: "Thanks to rootshell-vnc and the other open source projects that make PocketScreen possible."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(String(localized: "About"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private var version: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        return String(localized: "Version \(version) (\(build))")
    }
}

private struct LicenseListView: View {
    var body: some View {
        List {
            license("rootshell-vnc", summary: "MIT · Rootshell LLC, Kit Knox")
            license("BigInt", summary: "MIT · Károly Lőrentey")
            license("swift-nio", summary: String(localized: "Apache 2.0 · Includes bundled code notices"))
            license("swift-nio-ssl", summary: String(localized: "Apache 2.0 · Includes the BoringSSL license"))
            license("swift-nio-transport-services", summary: "Apache 2.0")
            license("swift-atomics", summary: String(localized: "Apache 2.0 with Swift exception"))
            license("swift-collections", summary: String(localized: "Apache 2.0 with Swift exception"))
            license("swift-system", summary: String(localized: "Apache 2.0 with Swift exception"))
        }
        .navigationTitle(String(localized: "Open Source Licenses"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func license(_ name: String, summary: String) -> some View {
        NavigationLink {
            LicenseTextView(name: name, title: name)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(name)
                Text(summary).font(.footnote).foregroundStyle(.secondary)
            }
            .padding(.vertical, 3)
        }
        .accessibilityIdentifier("license.\(name)")
    }
}

private struct LicenseTextView: View {
    let name: String
    var fileExtension: String? = "txt"
    let title: String

    var body: some View {
        ScrollView {
            Text(licenseText)
                .font(.footnote)
                .textSelection(.enabled)
                .frame(maxWidth: 680, alignment: .leading)
                .padding()
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var licenseText: String {
        guard let url = Bundle.main.url(forResource: name, withExtension: fileExtension),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return String(localized: "Couldn’t load the license.")
        }
        if name == "rootshell-vnc" || name == "BigInt" {
            return text.components(separatedBy: "\n\n")
                .map { $0.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces) }
                .joined(separator: "\n\n")
        }
        return text
    }
}

struct GestureGuide: View {
    var body: some View {
        List {
            Section("Direct Touch") {
                step("hand.tap", "Tap to click. Tap with two fingers to right-click.")
                step("hand.draw", "Swipe to scroll. Tap to stop. Hold briefly before dragging a window.")
                step("arrow.up.left.and.arrow.down.right", "Pinch to zoom. Slide two fingers to pan a zoomed desktop.")
            }
            Section("Three Fingers") {
                step("switch.2", "Tap with three fingers or touch the right edge handle to open controls.")
                step("arrow.left.arrow.right", "Swipe left or right to switch desktops. Swipe up for Mission Control and down for app windows.")
                Text("These gestures use Control and the arrow keys. Enable the corresponding shortcuts in Mission Control on your Mac.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Keyboard") {
                step("keyboard", "Drag the keyboard by its handle. Double-tap the handle to reset it.")
                step("globe", "Use the language key for Pinyin, or tap the keyboard icon for the system input method.")
                step("text.cursor", "Auto Keyboard looks for a focus ring or a blinking caret after a tap. Open the keyboard from controls if needed.")
            }
        }
        .navigationTitle("Touch Gestures")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func step(_ icon: String, _ text: LocalizedStringKey) -> some View {
        Label(text, systemImage: icon)
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)
    }
}
