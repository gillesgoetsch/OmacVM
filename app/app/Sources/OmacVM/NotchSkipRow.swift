import OmacVMFeatures
import SwiftUI

/// Skip the notch (NotchSkip: the VM folder's notch-skip, off by default), in
/// the Display card under Start in, on a Mac whose built-in display has a
/// notch. Its (i) shows what it does in a picture. While the VM runs, the
/// app passes a change on to it at once (Runner.watchNotchSwitch).
struct NotchSkipRow: View {
    @ObservedObject var state: AppState
    /// The window pictures: the (i) open.
    var previewInfo = false
    @State private var on = false
    @State private var ready = true
    @State private var error: String?

    static let subtitle = "Bar items that don’t fit continue on the other side of the notch."
    static let info = "Off: items that don’t fit beside the notch go behind it. On: they continue on its other side, in the same order, and only hide when both sides are full. Omarchy’s hidden icons (Dictate, Screen Recording and the others) open right of the notch when they fit there, else left of it, while you point at the notch or the bar. External displays keep their bar as it is."

    private var folder: URL { state.config.folder }

    var body: some View {
        SettingRow(title: "Skip the notch", subtitle: error ?? (on && !ready ? NotchSkip.notReady : Self.subtitle),
                   subtitleIsError: error != nil, probe: "notch-skip",
                   infoButton: AnyView(NotchSkipInfoButton(shown: previewInfo))) {
            RowSwitch(title: "Skip the notch", isOn: Binding(get: { on }, set: { set($0) }))
        }
        .onAppear(perform: refresh)
        .onChange(of: state.config.folder) { _, _ in error = nil; refresh() }
        .onChange(of: state.tick) { _, _ in refresh() }
    }

    private func refresh() {
        on = NotchSkip.read(folder: folder)
        ready = NotchSkip.guestReady(folder: folder, features: try? String(
            contentsOf: folder.appendingPathComponent("features"), encoding: .utf8))
    }

    private func set(_ v: Bool) {
        guard v != on else { return }
        do {
            try NotchSkip.write(v, folder: folder)
            on = v
            error = nil
        } catch {
            self.error = "Could not save: \(error.localizedDescription)"
        }
    }
}

/// The (i) of Skip the notch: the picture and a few words, only on demand.
struct NotchSkipInfoButton: View {
    @State var shown = false

    var body: some View {
        Button { shown.toggle() } label: {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("About Skip the notch")
        .help(NotchSkipRow.info)
        .popover(isPresented: $shown, arrowEdge: .bottom) { NotchSkipInfo() }
    }
}

struct NotchSkipInfo: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            NotchSkipPicture()
            Text(NotchSkipRow.info)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 292, alignment: .leading)
        .padding(14)
    }
}

/// Full-screen apps use the notch strip (NotchApps: the VM folder's
/// notch-apps, off by default, #890), under Skip the notch. Only Full screen
/// including notch uses it; while the VM runs a change counts at once
/// (Runner.watchNotchSwitch).
struct NotchAppsRow: View {
    @ObservedObject var state: AppState
    @State private var on = false
    @State private var ready = true
    @State private var error: String?

    static let title = "Full-screen apps use the notch strip"
    static let subtitle = "Only with Full screen including notch. Off: the strip stays black, as on macOS."
    static let info = "Off: over an app in full screen (a video, Super+F) the strip beside the notch stays black, as macOS does. On: the app reaches the top edge of the display and the notch covers the middle of its top row; Omarchy’s bar comes back when the app leaves full screen. Only with Start in: Full screen including notch. External displays are not affected."

    private var folder: URL { state.config.folder }

    var body: some View {
        SettingRow(title: Self.title, subtitle: error ?? (on && !ready ? NotchApps.notReady : Self.subtitle),
                   subtitleIsError: error != nil, info: Self.info, probe: "notch-apps") {
            RowSwitch(title: Self.title, isOn: Binding(get: { on }, set: { set($0) }))
        }
        .onAppear(perform: refresh)
        .onChange(of: state.config.folder) { _, _ in error = nil; refresh() }
        .onChange(of: state.tick) { _, _ in refresh() }
    }

    private func refresh() {
        on = NotchApps.read(folder: folder)
        ready = NotchApps.guestReady(folder: folder, features: try? String(
            contentsOf: folder.appendingPathComponent("features"), encoding: .utf8))
    }

    private func set(_ v: Bool) {
        guard v != on else { return }
        do {
            try NotchApps.write(v, folder: folder)
            on = v
            error = nil
        } catch {
            self.error = "Could not save: \(error.localizedDescription)"
        }
    }
}
