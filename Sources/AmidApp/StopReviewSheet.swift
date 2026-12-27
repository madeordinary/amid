import SwiftUI
import AmidCore

/// The one way to stop a server, from any screen: what will happen, the person's own statement, one signal, and what came of it.
struct StopReviewSheet: View {
    let model: AppModel
    let process: ProcessSample
    @Environment(\.dismiss) private var dismiss
    @State private var preview: StopPreview?
    @State private var result: StopResult?
    @State private var declared = false
    @State private var busy = false
    @State private var closed = false
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(verbatim: title).font(.title2.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            if let result {
                Notice(title: localized("Stop result"), detail: stopResultDetail(result))
                HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
            } else if let preview {
                // Many children or ports scroll; the buttons always stay in view.
                let review = StopReview(model: model, preview: preview, declared: $declared, busy: busy)
                ViewThatFits(in: .vertical) { review; ScrollView { review } }.frame(maxHeight: 430)
                HStack {
                    // Closed at once: Stop must not work any more while the cancellation waits its turn.
                    Button("Cancel") { closed = true; dismiss(); withdraw(preview) }.keyboardShortcut(.cancelAction).disabled(busy)
                    Spacer()
                    // Once confirmed it can't be taken back, so nothing here may look as if it could.
                    if busy { ProgressView().controlSize(.small); Text("Stopping…").foregroundStyle(.secondary) }
                    if preview.canStop {
                        Button(role: .destructive) { stop(preview) } label: { Text(verbatim: localizedFormat("Stop %@", process.name)) }
                            .disabled(busy || (preview.requiresDevelopmentConfirmation && !declared))
                    }
                }
            } else {
                HStack(spacing: 10) { ProgressView().controlSize(.small); Text("Checking this exact process…").foregroundStyle(.secondary) }
                HStack { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction); Spacer() }
            }
        }.padding(26).frame(width: 580).interactiveDismissDisabled(busy)
            // Paused or locked, there is nothing left to confirm. A Stop that was confirmed still says what came of it.
            .onChange(of: model.observationID) { if !busy, result == nil { dismiss() } }
            .onDisappear { model.holdsStopResult = false }
            .task {
                guard preview == nil else { return }
                let reviewed = await model.previewStop(process)
                if Task.isCancelled { withdraw(reviewed) } else { preview = reviewed }
            }
    }
    private var title: String {
        process.projectPath.map { localizedFormat("Stop %@ in %@?", process.name, model.agentName($0)) } ?? localizedFormat("Stop %@?", process.name)
    }
    /// An answer nobody will give any more is used up, so nothing can confirm it later.
    private func withdraw(_ preview: StopPreview) { Task { _ = await model.confirmStop(preview, confirmed: false) } }
    private func stop(_ preview: StopPreview) {
        guard !busy, !closed else { return }
        busy = true; model.holdsStopResult = true
        let declaration = declared
        Task { result = await model.confirmStop(preview, confirmed: true, developmentConfirmed: declaration); busy = false }
    }
}

/// What exactly would be stopped, and what the person has to say about it.
struct StopReview: View {
    let model: AppModel
    let preview: StopPreview
    @Binding var declared: Bool
    let busy: Bool
    var body: some View {
        let target = preview.process
        VStack(alignment: .leading, spacing: 14) {
            if preview.canStop {
                Text("Amid asks this one process to quit, once. Whatever is using it loses its connection. Amid never force-quits.").fixedSize(horizontal: false, vertical: true)
            } else { Notice(title: localized("Stop unavailable"), detail: preview.disabledReason, symbol: "lock") }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: localizedFormat("Process %@, user %@, started %@", String(target.identity.pid), String(target.identity.uid), target.identity.startDate.formatted(date: .abbreviated, time: .standard)))
                Text(verbatim: target.executable)
                if let project = target.projectPath { Text(verbatim: project) }
                ForEach(preview.endpoints) { endpoint in Text(verbatim: "\(endpoint.address):\(endpoint.port) · \(endpoint.family) · \(portReach(endpoint.scope))") }
                if !preview.ancestors.isEmpty { Text(verbatim: localizedFormat("Started by: %@", (preview.ancestors + [URL(fileURLWithPath: target.executable).lastPathComponent]).joined(separator: " › "))) }
            }.font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            if !preview.descendants.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: localizedFormat("It started %ld processes that Amid will not stop:", preview.descendants.count)).font(.callout)
                    ForEach(preview.descendants) { child in
                        let name = model.snapshot.processes.first { $0.identity == child }.map { URL(fileURLWithPath: $0.executable).lastPathComponent } ?? localized("Unavailable")
                        Text(verbatim: localizedFormat("%@, process %@, started %@", name, String(child.pid), child.startDate.formatted(date: .omitted, time: .standard))).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                }
            }
            if preview.exposedToNetwork { Notice(title: localized("May be reachable from your network"), detail: localized("This server listens on all interfaces, not only on this Mac."), symbol: "network") }
            if preview.requiresDevelopmentConfirmation {
                if preview.declaration.isEmpty {
                    Text("Supported use: foreground static-file serving, without daemon, chroot, user/group switching, PID-file, syslog or redirect options. Amid does not inspect launch arguments; this declaration is yours.").font(.callout).foregroundStyle(.secondary)
                    Toggle("This server uses the supported development mode above, and I intend to stop it.", isOn: $declared).toggleStyle(.checkbox).disabled(busy)
                } else {
                    Text("Amid can't tell a development server from a model server, notebook or editor service that runs the same way, so this is yours to say. A process manager may start it again.").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Toggle(isOn: $declared) { Text(verbatim: preview.declaration).fixedSize(horizontal: false, vertical: true) }.toggleStyle(.checkbox).disabled(busy)
                }
            }
            if preview.canStop { Text("This check is good for two minutes.").font(.caption).foregroundStyle(.secondary) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
