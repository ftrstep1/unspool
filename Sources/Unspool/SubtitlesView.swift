import AppKit
import SwiftUI
import UnspoolCore

struct SubtitlesTab: View {
    @State private var model = SubtitlesModel.shared
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            if model.whisper == nil {
                Label("This build of Unspool doesn’t include the speech engine. Update to the latest version to use Subtitles.",
                      systemImage: "exclamationmark.triangle.fill")
                    .padding(10).frame(maxWidth: .infinity).background(.orange.opacity(0.2))
            } else if model.modelState != .ready {
                ModelCard(model: model)
            }
            if model.items.isEmpty {
                SubtitleDropZone(model: model, targeted: dropTargeted)
            } else {
                header
                Divider()
                List {
                    ForEach(model.items) { item in
                        SubtitleRow(model: model, item: item)
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
            }
            Divider()
            SubtitleOptionsBar(model: model)
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.isRunning else { return false }
            model.add(urls)
            return true
        } isTargeted: { dropTargeted = $0 }
    }

    var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "captions.bubble.fill").font(.system(size: 28)).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(model.items.count) video\(model.items.count == 1 ? "" : "s")").font(.title2.weight(.semibold))
                Text("English subtitles are saved next to each video as Name.en.srt.").font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Clear") { model.clear() }.disabled(model.isRunning)
            Button("Add…") { model.choose() }.disabled(model.isRunning)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }
}

struct ModelCard: View {
    var model: SubtitlesModel

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform.badge.magnifyingglass").font(.system(size: 26)).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 4) {
                Text("One-time download: Whisper speech model").font(.headline)
                Text("OpenAI’s most accurate model (large-v3), about 3.1 GB. It runs entirely on this Mac; nothing is uploaded.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                switch model.modelState {
                case .downloading(let p):
                    ProgressView(value: p) {
                        Text("Downloading… \(Int(p * 100))%").font(.caption)
                    }
                case .failed(let message):
                    Text(message).font(.callout).foregroundStyle(.red)
                default:
                    EmptyView()
                }
            }
            Spacer()
            if case .downloading = model.modelState {
                Button("Cancel") { model.cancelDownload() }
            } else {
                Button("Download") { model.downloadModels() }.buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .background(Color.accentColor.opacity(0.08))
    }
}

struct SubtitleDropZone: View {
    var model: SubtitlesModel
    var targeted: Bool

    var body: some View {
        VStack(spacing: 14) {
            Spacer()
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 2.5, dash: [9, 7]))
                    .foregroundStyle(targeted ? Color.accentColor : Color.secondary.opacity(0.45))
                VStack(spacing: 12) {
                    Image(systemName: "captions.bubble")
                        .font(.system(size: 52, weight: .light))
                        .foregroundStyle(targeted ? Color.accentColor : .secondary)
                    Text("Drop videos to make English subtitles").font(.title2.weight(.semibold))
                    Text("Any spoken language: Italian, French, Japanese, English… Unspool detects it and writes English subtitles.")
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

struct SubtitleRow: View {
    var model: SubtitlesModel
    var item: SubtitleItem
    @State private var showReport = false

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path)).resizable().frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.url.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
                status
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    var status: some View {
        switch item.state {
        case .waiting:
            Text("Waiting").font(.callout).foregroundStyle(.secondary)
        case .running(.transcribing(let p)):
            VStack(alignment: .leading, spacing: 3) {
                Text(progressLine(p)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                if !p.latestLine.isEmpty {
                    Text("“\(p.latestLine)”")
                        .font(.callout.italic())
                        .foregroundStyle(.primary.opacity(0.8))
                        .lineLimit(2)
                        .help("The latest line Whisper wrote")
                }
            }
        case .running(let stage):
            Text(describe(stage)).font(.callout).foregroundStyle(.secondary)
        case .done(let r):
            Text("\(r.languageName)\(r.translated ? " → English" : "") · \(r.cues.count) lines · \(Int((r.confidentShare * 100).rounded()))% high confidence"
                 + (r.flagged.isEmpty ? "" : " · \(r.flagged.count) to check"))
                .font(.callout)
                .foregroundStyle(r.confidentShare >= 0.9 ? Color.green : Color.orange)
        case .failed(let message):
            Text(message).font(.callout).foregroundStyle(.red).lineLimit(2)
        case .cancelled:
            Text("Cancelled").font(.callout).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    var trailing: some View {
        switch item.state {
        case .running(.transcribing(let p)):
            VStack(alignment: .trailing, spacing: 2) {
                Text("\(Int(p.fraction * 100))%").font(.title3.monospacedDigit().weight(.semibold))
                ProgressView(value: p.fraction).frame(width: 160)
            }
        case .running(.detectingLanguage(let i, let n)):
            VStack(alignment: .trailing, spacing: 2) {
                Text("\(i) of \(n)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                ProgressView(value: Double(i - 1) / Double(max(n, 1))).frame(width: 160)
            }
        case .running:
            ProgressView().controlSize(.small)
        case .done:
            HStack {
                Button("Report") { showReport = true }
                    .popover(isPresented: $showReport, arrowEdge: .bottom) { ReportPopover(model: model, item: item) }
                Button("Show in Finder") { model.reveal(item) }
            }
        case .failed:
            Button("Copy Diagnostics") { AppModel.shared.copyDiagnostics() }
        default:
            if !model.isRunning {
                Button { model.remove(item.id) } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Remove from the list")
            }
        }
    }

    func progressLine(_ p: TranscriptionProgress) -> String {
        let name = Locale.current.localizedString(forLanguageCode: p.language)?.capitalized ?? p.language
        var parts = [p.translating ? "Translating \(name) to English" : "Transcribing \(name)"]
        if p.duration > 0 { parts.append("at \(Self.clock(p.position)) of \(Self.clock(p.duration))") }
        if let left = model.timeLeft(for: item.id, fraction: p.fraction) { parts.append(left) }
        return parts.joined(separator: " · ")
    }

    static func clock(_ t: Double) -> String {
        let s = Int(t)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    func describe(_ stage: SubtitleStage) -> String {
        switch stage {
        case .preparingAudio: return "Preparing audio…"
        case .detectingLanguage(let i, let n): return "Listening for the spoken language (sample \(i) of \(n))…"
        case .transcribing(let p): return progressLine(p)
        case .embedding: return "Adding subtitles to a copy of the video…"
        }
    }
}

struct ReportPopover: View {
    var model: SubtitlesModel
    var item: SubtitleItem

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if case .done(let r) = item.state {
                ScrollView {
                    Text(r.report(fileName: item.url.lastPathComponent))
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 560, height: min(420, 140 + CGFloat(r.flagged.count) * 18))
                Text("Lines are flagged when Whisper was less than \(Int(0.55 * 100))% sure of the words, or when a translated line may not have come out in English. Jump to those times in your player to check them.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Copy Report") { model.copyReport(item) }
                }
            }
        }
        .padding(14)
    }
}

struct SubtitleOptionsBar: View {
    @Bindable var model: SubtitlesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text("Spoken language").gridColumnAlignment(.trailing)
                    Picker("Spoken language", selection: $model.options.language) {
                        ForEach(SubtitlesModel.languages, id: \.name) { lang in
                            Text(lang.name).tag(lang.code)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 240)
                }
                GridRow {
                    Text("Subtitles")
                    Text("Always English. Non-English speech is translated by Whisper.").foregroundStyle(.secondary)
                }
                GridRow {
                    Text("")
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("Save an .srt file next to the video", isOn: $model.options.saveSRT)
                        Toggle("Also add the subtitles to a copy of the video", isOn: $model.options.embedInCopy)
                        Toggle("Also save subtitles in the original language (takes about twice as long)", isOn: $model.options.alsoOriginalLanguage)
                    }
                }
            }
            .disabled(model.isRunning)

            HStack {
                if model.isRunning, let started = model.startedAt {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text("Elapsed \(Self.clock(ctx.date.timeIntervalSince(started)))")
                            .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if model.isRunning {
                    Button("Cancel", role: .cancel) { model.cancel() }.keyboardShortcut(.cancelAction)
                } else {
                    Button("Create Subtitles") { model.start() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!model.canStart)
                }
            }
        }
        .padding(16)
        .background(.bar)
    }

    static func clock(_ t: Double) -> String {
        let s = Int(t)
        return String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60)
    }
}
