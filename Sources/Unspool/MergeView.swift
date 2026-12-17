import AppKit
import SwiftUI
import UnspoolCore

struct MergeTab: View {
    @State private var model = MergeModel.shared
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            if model.items.isEmpty {
                MergeDropZone(model: model, targeted: dropTargeted)
            } else {
                MergeHeader(model: model)
                Divider()
                List {
                    ForEach(Array(model.items.enumerated()), id: \.element.id) { n, item in
                        MergeRow(model: model, item: item, number: n + 1, isLast: n == model.items.count - 1)
                    }
                    .onMove { model.move(from: $0, to: $1) }
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
                .disabled(model.isMerging)
                Divider()
                MergeBar(model: model)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !urls.isEmpty, !model.isMerging else { return false }
            model.add(urls)
            return true
        } isTargeted: { dropTargeted = $0 }
    }
}

struct MergeDropZone: View {
    var model: MergeModel
    var targeted: Bool

    var body: some View {
        VStack(spacing: 14) {
            Spacer()
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 2.5, dash: [9, 7]))
                    .foregroundStyle(targeted ? Color.accentColor : Color.secondary.opacity(0.45))
                    .background(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .fill(targeted ? Color.accentColor.opacity(0.08) : Color.clear))
                VStack(spacing: 12) {
                    Image(systemName: "rectangle.stack.badge.plus")
                        .font(.system(size: 52, weight: .light))
                        .foregroundStyle(targeted ? Color.accentColor : .secondary)
                    Text("Drop videos to join into one").font(.title2.weight(.semibold))
                    Text("MP4, MKV, AVI, MOV or any other videos. Put them in order, and Unspool makes a single MKV with a chapter at the start of each one.")
                        .multilineTextAlignment(.center).foregroundStyle(.secondary).padding(.horizontal, 24)
                    Button("Choose Videos…") { model.choose() }.controlSize(.large)
                }
            }
            .frame(maxWidth: 480, maxHeight: 280)
            Spacer()
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct MergeHeader: View {
    var model: MergeModel

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(model.items.count) video\(model.items.count == 1 ? "" : "s")").font(.title3.weight(.semibold))
                Text(details).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if model.isLoading { ProgressView().controlSize(.small) }
            Button("Sort by Name") { model.sortByName() }.disabled(model.isMerging || model.items.count < 2)
            Button("Clear") { model.clear() }.disabled(model.isMerging)
            Button("Add Videos…") { model.choose() }.disabled(model.isMerging)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    var details: String {
        var parts = ["Drag to change the order"]
        if model.totalDuration > 0 { parts.insert("\(MergeRow.time(model.totalDuration)) in total", at: 0) }
        return parts.joined(separator: " · ")
    }
}

struct MergeRow: View {
    var model: MergeModel
    var item: MergeItem
    var number: Int
    var isLast: Bool

    var body: some View {
        HStack(spacing: 10) {
            Text("\(number)")
                .font(.callout.monospacedDigit().weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 22, alignment: .trailing)
            Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path)).resizable().frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.url.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
                if let problem = item.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange)
                } else if let clip = item.clip {
                    Text([MergeRow.time(clip.duration), clip.summary].joined(separator: " · "))
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                } else {
                    Text("Reading…").font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Button { model.move(item.id, by: -1) } label: { Image(systemName: "chevron.up") }
                .buttonStyle(.borderless).disabled(number == 1).help("Move up")
            Button { model.move(item.id, by: 1) } label: { Image(systemName: "chevron.down") }
                .buttonStyle(.borderless).disabled(isLast).help("Move down")
            Button { model.remove(item.id) } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.borderless).foregroundStyle(.secondary).help("Remove from the list")
        }
        .padding(.vertical, 3)
    }

    static func time(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}

struct MergeBar: View {
    @Bindable var model: MergeModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch model.state {
            case .merging(let p):
                HStack {
                    ProgressView(value: p) { Text("Merging… \(Int(p * 100))%").font(.callout.monospacedDigit()) }
                    Button("Cancel", role: .cancel) { model.cancel() }.keyboardShortcut(.cancelAction)
                }
            case .done(let url, let joined):
                HStack {
                    Label("Saved \(url.lastPathComponent)" + (joined ? "." : " (re-encoded so the videos match)."),
                          systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Spacer()
                    Button("Show in Finder") { model.reveal() }
                }
            case .failed(let message):
                HStack {
                    Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).lineLimit(3)
                    Spacer()
                    Button("Copy Diagnostics") { AppModel.shared.copyDiagnostics() }
                }
            case .idle:
                EmptyView()
            }
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 6) {
                    planDescription
                }
                Spacer()
                Button("Merge…") { model.merge() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canMerge)
            }
        }
        .padding(16)
        .background(.bar)
    }

    @ViewBuilder
    var planDescription: some View {
        if model.items.contains(where: { $0.problem != nil }) {
            Text("Remove the files marked in orange to continue.").font(.callout)
        } else if model.items.count < 2 {
            Text("Add at least one more video.").font(.callout)
        } else if let plan = model.plan, !model.isLoading {
            if let reason = plan.reencodeReason {
                Text("The videos will be re-encoded to match (H.264, \(plan.width)×\(plan.height)). This takes a while.")
                    .font(.callout)
                Text(reason).font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 16) {
                    Picker("Quality:", selection: $model.quality) {
                        ForEach(Quality.allCases) { Text($0.label).tag($0) }
                    }
                    .fixedSize()
                    Toggle("Faster (Apple hardware encoder)", isOn: $model.hardwareEncoder)
                }
                .disabled(model.isMerging)
            } else {
                Text("These videos match, so they’re joined without re-encoding: quick, and the quality stays exactly the same.")
                    .font(.callout)
                if model.clips.contains(where: { !$0.subtitles.isEmpty }) && !plan.keepsSubtitles {
                    Text("Subtitles are left out because the videos don’t all have the same subtitle tracks.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } else {
            Text("Reading videos…").font(.callout)
        }
    }
}
