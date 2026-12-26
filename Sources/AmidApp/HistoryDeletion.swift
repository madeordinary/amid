import SwiftUI
import AmidCore

/// A settings change that would delete saved history, waiting for the person's answer. Nothing has changed yet.
struct PendingHistoryDeletion {
    let impact: HistoryDeletionImpact
    let change: (inout HistorySettings) -> Void

    /// What goes, in plain words. Exclusions reach further than the excluded group, because saved totals cannot be split.
    static func message(_ impact: HistoryDeletionImpact) -> String {
        if impact.everything { return localized("All saved measurements, alerts and Stop records will be deleted. This can't be undone.") }
        var sentences: [String] = []
        if let retention = impact.olderThan { sentences.append(localizedFormat("Saved history older than %@ will be deleted.", localized(retention.title))) }
        var parts: [String] = []
        if impact.applications > 0 { parts.append(localizedFormat("%ld saved apps", impact.applications)) }
        if impact.projects > 0 { parts.append(localizedFormat("%ld saved projects", impact.projects)) }
        if impact.quietProcesses { parts.append(localized("Other quiet processes")) }
        if !parts.isEmpty {
            sentences.append(localizedFormat("The saved history of %@ will be deleted, with any related alerts and Stop records.", parts.formatted(.list(type: .and))))
            if impact.quietProcesses || (impact.applications > 0 && impact.projects > 0) { sentences.append(localized("Saved totals are included because one app or project can't be taken out of them afterwards.")) }
        } else if impact.records > 0 { sentences.append(localizedFormat("%ld related alerts and Stop records will be deleted.", impact.records)) }
        sentences.append(localized("This can't be undone."))
        return sentences.joined(separator: " ")
    }
}

extension View {
    /// Asks before a settings change deletes saved history. Cancel leaves the setting as it was.
    func confirmsHistoryDeletion(_ pending: Binding<PendingHistoryDeletion?>, model: AppModel) -> some View {
        confirmationDialog("Delete saved history?", isPresented: Binding(get: { pending.wrappedValue != nil }, set: { if !$0 { pending.wrappedValue = nil } }),
                           titleVisibility: .visible, presenting: pending.wrappedValue) { request in
            Button("Delete and Continue", role: .destructive) { model.change(request.change) }
            Button("Cancel", role: .cancel) {}
        } message: { Text(verbatim: PendingHistoryDeletion.message($0.impact)) }
    }
}

/// Why history is unavailable or not being saved, with its one recovery action. Shown in the main window, Settings and the menu.
struct StoreErrorNotice: View {
    let model: AppModel
    var body: some View {
        if let storeError = model.storeError {
            HStack {
                Notice(title: model.storeReadable ? localized("Recent history isn't being saved") : localized("Saved history is unavailable"),
                       detail: storeError, symbol: "exclamationmark.triangle")
                if model.storeErrorRecoverable {
                    if model.storeReadable { Button("Save now") { Task { await model.saveHistoryNow() } } }
                    else { Button("Retry history access") { Task { await model.retryStore() } } }
                }
            }
        }
    }
}
