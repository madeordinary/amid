import SwiftUI
import AmidCore

// Callers localize product copy explicitly. User/observed fields remain literal.
struct SectionHeading: View {
    var title: String
    var subtitle: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: title).font(.title3.weight(.semibold))
            if let subtitle { Text(verbatim: subtitle).font(.callout).foregroundStyle(.secondary) }
        }
    }
}

/// The screen's search field. Command-F puts the cursor in it and Escape clears it.
struct SearchField: View {
    let prompt: String
    @Binding var text: String
    let request: Int
    @FocusState private var focused: Bool
    var body: some View {
        TextField(text: $text, prompt: Text(verbatim: prompt)) { Text(verbatim: prompt) }
            .textFieldStyle(.roundedBorder).labelsHidden().focused($focused)
            .onChange(of: request) { focused = true }
            .onExitCommand { text = "" }
    }
}

struct MetricCard: View {
    let title: String
    let value: String
    let detail: String
    let symbol: String
    var badge: StatusBadge? = nil
    var footnote: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label { Text(verbatim: title) } icon: { Image(systemName: symbol) }.font(.subheadline).foregroundStyle(.secondary)
            Text(verbatim: value).font(.system(size: 25, weight: .medium, design: .rounded)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.6)
            Text(verbatim: detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let badge { badge }
            if let footnote { Text(verbatim: footnote).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
        }
        .frame(maxWidth: .infinity, minHeight: 78, maxHeight: .infinity, alignment: .topLeading)
        .padding(14)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.09)))
        .accessibilityElement(children: .combine)
    }
}

struct Notice: View {
    let title: String
    let detail: String
    var symbol: String = "info.circle"
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).foregroundStyle(.secondary).padding(.top, 2).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: title).font(.subheadline.weight(.semibold))
                Text(verbatim: detail).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }.padding(14).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
        // Combined, not a label with a value: a view with no control in it never passes its value on to VoiceOver.
        .accessibilityElement(children: .combine)
    }
}

struct EmptyState: View {
    let title: String
    let detail: String
    let symbol: String
    var body: some View {
        ContentUnavailableView { Label { Text(verbatim: title) } icon: { Image(systemName: symbol) } } description: { Text(verbatim: detail) }
            .frame(maxWidth: .infinity, minHeight: 220)
    }
}

/// The heading, plain remarks and figures of a details panel beside a list.
struct DetailHeading: View {
    let title: String
    let subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: title).font(.title3.weight(.semibold)).lineLimit(2).truncationMode(.middle)
            Text(verbatim: subtitle).font(.callout).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }.accessibilityElement(children: .combine)
    }
}
struct DetailNote: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(verbatim: text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
}
struct Facts: View {
    let values: [(name: String, value: String)]
    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible(), alignment: .topLeading), GridItem(.flexible(), alignment: .topLeading)], alignment: .leading, spacing: 10) {
            ForEach(values, id: \.name) { fact in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: fact.name).font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: fact.value).font(.body.weight(.medium)).monospacedDigit().textSelection(.enabled)
                }.accessibilityElement(children: .combine)
            }
        }
    }
}
extension View {
    func detailPanel() -> some View {
        padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.background, in: RoundedRectangle(cornerRadius: 10)).overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.09)))
    }
}

struct KeyValue: View {
    let name: String
    let value: String
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(verbatim: name).foregroundStyle(.secondary)
            Spacer()
            Text(verbatim: value).multilineTextAlignment(.trailing).textSelection(.enabled)
        }.font(.callout).accessibilityElement(children: .combine)
    }
}

/// A status chip that pairs text with a symbol; color is only a third cue (PRD §8).
struct StatusBadge: View {
    let text: String
    let symbol: String
    var tint: Color = .secondary
    var body: some View {
        Label { Text(verbatim: text) } icon: { Image(systemName: symbol) }
            .font(.caption.weight(.medium)).foregroundStyle(tint)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(tint.opacity(0.12), in: Capsule())
            .accessibilityElement(children: .combine)
    }
    static func pressure(_ pressure: Pressure, availability: Availability) -> StatusBadge {
        let tint: Color
        switch availability == .available ? pressure : .unknown {
        case .normal: tint = .green
        case .warning: tint = .orange
        case .critical: tint = .red
        case .unknown: tint = .secondary
        }
        return StatusBadge(text: localizedFormat("Pressure: %@", memoryPressureLabel(pressure, availability: availability)),
                           symbol: memoryPressureSymbol(availability == .available ? pressure : .unknown), tint: tint)
    }
}

struct KindBadge: View {
    let kind: GroupKind
    var body: some View {
        Text(verbatim: kind.title).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
            .lineLimit(1).fixedSize()
            .padding(.horizontal, 5).padding(.vertical, 1)
            .overlay(Capsule().strokeBorder(.secondary.opacity(0.4)))
            .accessibilityLabel(localizedFormat("Kind: %@", kind.title))
    }
}

/// One row of a ranked list: name and kind on the left, a primary and a secondary measurement on the right.
struct RankedRow: View {
    let name: String
    let kind: GroupKind?
    let caption: String
    let primary: String
    let secondary: String
    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    if let kind { KindBadge(kind: kind) }
                }
                Text(verbatim: caption).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 3) {
                Text(verbatim: primary).font(.callout.monospacedDigit())
                Text(verbatim: secondary).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 7).contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// One place that explains every unit and boundary, instead of caveats repeated on each screen.
struct GlossarySheet: View {
    let cores: Int
    @Environment(\.dismiss) private var dismiss
    private var entries: [(String, String)] {
        [
            (localized("CPU, % of Mac"), localizedFormat("Share of this Mac's total CPU capacity. All %ld logical cores fully busy is 100%%. System CPU uses this unit, so app values compare with it directly.", cores)),
            (localized("CPU, cores"), localized("The same measurement as cores in use: one core fully busy is 1.00 cores. This is the raw value other monitors show as 100% per core, so one app can exceed 100% there.")),
            (localized("Memory used"), localized("App memory plus wired memory plus compressed memory, as macOS's Activity Monitor defines it. Cached files are not counted because macOS reclaims them on demand.")),
            (localized("Memory pressure"), localized("macOS's own judgement of whether memory is scarce: normal, warning or critical. It, not how full memory looks, decides Amid's memory warnings.")),
            (localized("Swap"), localized("Memory macOS has moved to disk. Large swap with warning or critical pressure can slow the Mac; swap alone does not prove a problem.")),
            (localized("App and process memory"), localized("Physical footprint where macOS allows it, otherwise resident size (RSS), labelled where used. Shared and compressed memory mean app totals need not add up to memory used.")),
            (localized("Applications and projects"), localized("Two views of the same processes: by app bundle or executable, and by the project folder a process runs in. Don't add their totals together.")),
            (localized("Coverage"), localized("Processes macOS won't let Amid read stay outside the totals. Missing readings are shown as missing, never as zero.")),
            (localized("Load average"), localized("Runnable work over 1, 5 and 15 minutes. It is a count, not a percentage, and is separate from CPU use.")),
        ]
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("About these numbers").font(.title2.weight(.semibold))
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(entries, id: \.0) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: entry.0).font(.headline)
                            Text(verbatim: entry.1).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }.accessibilityElement(children: .combine)
                    }
                }
            }
        }.padding(26).frame(width: 560, height: 560)
    }
}
