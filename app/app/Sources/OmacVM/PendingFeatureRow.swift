import Foundation
import OmacVMFeatures
import SwiftUI

/// One switch in the VM window for a feature the VM's next start sets up
/// (PendingSwitch: drag-drop, security-key), the same feature as in the
/// control centre and `omacvm enable/disable FEATURE`. While the VM runs it
/// runs this app's omacvm for the VM and the feature's port comes with the
/// next start; while it is stopped it writes the record and a pending file,
/// and the app sets up the VM's part at the next start (FeatureStart).
/// `rules`: the feature's rules for the switch (MacIME.row's).
struct PendingFeatureRow: View {
    @ObservedObject var state: AppState
    let title: String
    var badge: String?
    let switchState: PendingSwitch
    let info: String
    let rules: (_ record: String?, _ pending: String?, _ running: Bool, _ busy: Bool, _ cli: Bool) -> MacIME.Row
    @State private var record: String?
    @State private var pending: String?
    @State private var busy = false
    @State private var note: String?

    var body: some View {
        let running = state.vmRunning()
        let row = rules(record, pending, running, busy, TerminalCommand.available)
        let n = note ?? row.note
        SettingRow(title: title, badge: badge, subtitle: n,
                   subtitleIsError: n?.hasPrefix("Could not") == true, info: info, probe: switchState.feature) {
            if busy { ProgressView().controlSize(.small) }
            RowSwitch(title: title, isOn: Binding(get: { row.on }, set: { v in if v != row.on { flip(v, running: running) } }),
                      enabled: row.enabled)
        }
        .onAppear(perform: refresh)
        .onChange(of: state.config) { _, _ in note = nil; refresh() }
        .onChange(of: state.tick) { _, _ in if !busy { refresh() } }
        .onChange(of: running) { _, _ in note = nil; refresh() }
        .onReceive(NotificationCenter.default.publisher(for: FeatureStart.done)) { _ in refresh() }
    }

    private func refresh() {
        let f = state.config.folder
        record = try? String(contentsOf: f.appendingPathComponent("features"), encoding: .utf8)
        pending = try? String(contentsOf: f.appendingPathComponent(switchState.pendingFile), encoding: .utf8)
    }

    private func flip(_ value: Bool, running: Bool) {
        if running { run(value) } else { write(value) }
    }

    /// The VM is stopped: the record and the pending file, for its next start.
    private func write(_ value: Bool) {
        note = FeatureSwitch.writeStopped(switchState, folder: state.config.folder, on: value).map { "Could not switch: \($0)" }
        refresh()
    }

    /// `omacvm enable|disable FEATURE` for this VM, off the main thread.
    private func run(_ value: Bool) {
        let c = state.config
        let sw = switchState
        busy = true
        note = nil
        Task.detached {
            let err = FeatureSwitch.runCLI([sw], on: value, config: c)
            await MainActor.run {
                busy = false
                refresh()
                if let err { note = "Could not switch: \(err)" }
                else { note = "Restart the VM to use it." }
            }
        }
    }
}
