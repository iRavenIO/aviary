import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The clusters that runs can go to: add one with its place file, or take one out.
struct PlacesSection: View {
    let model: PlacesModel
    @State private var removing: RunPlace?

    var body: some View {
        SectionCard("Clusters") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                if model.places.isEmpty {
                    Text("No cluster. Runs are on this Mac.")
                        .avStyle("body").foregroundStyle(Color.av.textSecondary)
                }
                ForEach(model.places) { row($0) }
                HStack(spacing: Tokens.Spacing.m) {
                    Text(verbatim: RunPlaceText.preview)
                        .avStyle("caption").foregroundStyle(Color.av.textSecondary)
                    Spacer(minLength: Tokens.Spacing.m)
                    Button(RunPlaceText.add, action: add)
                        .buttonStyle(.secondaryPill).disabled(model.isBusy)
                }
                if let text = model.errorText { NoteLine(text: text, kind: .warning) }
            }
        }
        .task { await model.load() }
        .alert(
            "Remove this cluster?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { place in
            Button("Remove", role: .destructive) { Task { await model.remove(place) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Its key is deleted from this Mac. To use it again you need its place file.")
        }
    }

    private func row(_ place: RunPlace) -> some View {
        HStack(spacing: Tokens.Spacing.m) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Text(verbatim: NewRunSheet.title(place))
                    .avStyle("bodyStrong").foregroundStyle(Color.av.textPrimary)
                Text(verbatim: Self.detail(place))
                    .avStyle("caption").foregroundStyle(Color.av.textSecondary)
            }
            Spacer(minLength: Tokens.Spacing.m)
            Button("Remove") { removing = place }
                .buttonStyle(.secondaryPill)
                .disabled(place.openRuns > 0 || model.isBusy)
                .help(
                    place.openRuns > 0
                        ? "It has open runs. Stop them first." : "Remove this cluster")
        }
        .frame(minHeight: Tokens.RowHeight.tableRow)
    }

    static func detail(_ place: RunPlace) -> String {
        let address = EventRows.safe(place.address, limit: 120)
        switch place.openRuns {
        case 0: return address
        case 1: return "\(address), 1 open run"
        default: return "\(address), \(place.openRuns) open runs"
        }
    }

    private func add() {
        guard let path = Self.choosePlaceFile() else { return }
        Task { await model.add(path: path, name: "") }
    }

    /// The Mac's open panel for a place file. The daemon reads the file and keeps its key.
    static func choosePlaceFile() -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add"
        panel.message = "Choose the place file of the cluster. Its owner gives it to you."
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
}
