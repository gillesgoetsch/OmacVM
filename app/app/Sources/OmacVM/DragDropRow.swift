import OmacVMFeatures
import SwiftUI

/// Drag and drop of files from the Mac into the VM (feature drag-drop:
/// experimental, off by default; docs/drag-and-drop.md) in the VM window's
/// Sharing & Devices: one switch (PendingFeatureRow). While the VM runs it
/// runs this app's omacvm for the VM (its omacvm-drop service and share
/// mount) and the port and share come with the next start; while it is
/// stopped it writes the record and a pending file, and the app sets up the
/// VM's part at the next start (FeatureStart).
struct DragDropRow: View {
    @ObservedObject var state: AppState

    var body: some View {
        PendingFeatureRow(state: state, title: "Drag and drop files", switchState: DragDrop.switchState,
                          info: DragDrop.info, rules: DragDrop.row)
    }
}
