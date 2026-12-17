import AppKit
import SwiftUI
import UniformTypeIdentifiers
import UnspoolCore

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        TabView(selection: $model.selectedTab) {
            ConvertTab()
                .tabItem { Label("Convert", systemImage: "arrow.triangle.2.circlepath") }
                .tag(AppTab.convert)
            SubtitlesTab()
                .tabItem { Label("Subtitles", systemImage: "captions.bubble") }
                .tag(AppTab.subtitles)
            TracksTab()
                .tabItem { Label("Tracks", systemImage: "slider.horizontal.3") }
                .tag(AppTab.tracks)
            MergeTab()
                .tabItem { Label("Merge", systemImage: "rectangle.stack.badge.plus") }
                .tag(AppTab.merge)
        }
        .overlay(alignment: .top) {
            if model.tools == nil {
                MissingFFmpegBanner()
            } else if Diagnostics.isTranslated {
                Label("This is the Intel version running on an Apple Silicon Mac. Download Unspool-arm64.zip instead for faster conversions.",
                      systemImage: "info.circle.fill")
                    .font(.callout)
                    .padding(8)
                    .frame(maxWidth: .infinity)
                    .background(.blue.opacity(0.15))
            }
        }
        .overlay(alignment: .bottom) {
            if let toast = model.toast {
                Label(toast, systemImage: "checkmark.circle.fill")
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(radius: 6, y: 2)
                    .padding(.bottom, 80)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.toast)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if model.availableUpdate != nil { UpdateButton() }
                DiagnosticsButton()
            }
        }
        .sheet(isPresented: $model.showUpdateSheet) { UpdateSheet() }
        .task { model.checkForUpdates(userInitiated: false) }
    }
}

struct ConvertTab: View {
    @Environment(AppModel.self) private var model
    @State private var dropTargeted = false

    var body: some View {
        Group {
            if let disc = model.disc {
                DiscView(disc: disc)
            } else if !model.files.isEmpty {
                FilesView()
            } else {
                DropZone(targeted: dropTargeted)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !urls.isEmpty, !model.isConverting else { return false }
            model.open(urls)
            return true
        } isTargeted: { dropTargeted = $0 }
    }
}

// MARK: - Empty state

struct DropZone: View {
    @Environment(AppModel.self) private var model
    var targeted: Bool

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 2.5, dash: [9, 7]))
                    .foregroundStyle(targeted ? Color.accentColor : Color.secondary.opacity(0.45))
                    .background(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .fill(targeted ? Color.accentColor.opacity(0.08) : Color.clear))
                VStack(spacing: 14) {
                    Image(systemName: "film.stack")
                        .font(.system(size: 56, weight: .light))
                        .foregroundStyle(targeted ? Color.accentColor : .secondary)
                    Text("Drop a DVD, Blu-ray or video files here")
                        .font(.title2.weight(.semibold))
                    Text("A VIDEO_TS or BDMV folder (unencrypted), or old AVI, MPG, WMV, MOV, FLV and other videos to turn into MKV or MP4.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 24)
                    Button("Choose…") { model.chooseFolder() }
                        .controlSize(.large)
                        .padding(.top, 4)
                }
                if model.isLoading {
                    ProgressView("Reading disc…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .frame(maxWidth: 460, maxHeight: 300)
            if let error = model.loadError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .frame(maxWidth: 460)
            }
            Spacer()
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct DiagnosticsButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Button {
            model.copyDiagnostics()
        } label: {
            Label(model.isCollectingDiagnostics ? "Collecting…" : "Copy Diagnostics", systemImage: "stethoscope")
                .labelStyle(.titleAndIcon)
        }
        .disabled(model.isCollectingDiagnostics)
        .help("Copy a report of what Unspool did and what went wrong, to paste into a chat")
    }
}

struct MissingFFmpegBanner: View {
    var body: some View {
        Label("ffmpeg wasn’t found inside the app. Rebuild with ./build.sh, or install it with Homebrew (brew install ffmpeg).",
              systemImage: "exclamationmark.triangle.fill")
            .font(.callout)
            .padding(10)
            .frame(maxWidth: .infinity)
            .background(.orange.opacity(0.2))
    }
}

// MARK: - Disc

struct DiscView: View {
    @Environment(AppModel.self) private var model
    var disc: DVDDisc

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if !disc.warnings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(disc.warnings, id: \.self) { w in
                        Label(w, systemImage: "exclamationmark.triangle").font(.callout)
                    }
                }
                .foregroundStyle(.orange)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.08))
            }
            List {
                ForEach(disc.titles) { title in
                    TitleRow(title: title, isMain: title.number == disc.mainTitle?.number)
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            Divider()
            OptionsPanel()
        }
    }

    var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "opticaldisc.fill")
                .font(.system(size: 30))
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(disc.name).font(.title2.weight(.semibold)).lineLimit(1)
                Text("\(disc.titles.count) title\(disc.titles.count == 1 ? "" : "s") · \(disc.videoTSURL.path)")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if disc.titles.count > 1 {
                Button(model.selected.count == disc.titles.count ? "Select Main Only" : "Select All") {
                    if model.selected.count == disc.titles.count {
                        model.selected = disc.mainTitle.map { [$0.number] } ?? []
                    } else {
                        model.selected = Set(disc.titles.map(\.number))
                    }
                }
                .disabled(model.isConverting)
            }
            Button("Open Another…") { model.chooseFolder() }
                .disabled(model.isConverting)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

struct TitleRow: View {
    @Environment(AppModel.self) private var model
    var title: DVDTitle
    var isMain: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Toggle("", isOn: Binding(
                get: { model.selected.contains(title.number) },
                set: { on in
                    if on { model.selected.insert(title.number) } else { model.selected.remove(title.number) }
                }))
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(model.isConverting)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("Title \(title.number)").font(.headline)
                    if isMain {
                        Text("MAIN").font(.caption2.weight(.bold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.18), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }
                    if title.isFallback {
                        Text("NO INDEX").font(.caption2.weight(.bold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.orange.opacity(0.18), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                }
                Text(details).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 8)
            if let job = model.jobs[title.number] {
                JobStatusView(job: job).frame(width: 230, alignment: .trailing)
            } else {
                Text(title.formattedDuration)
                    .font(.body.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    var details: String {
        var parts: [String] = []
        if title.chapterStarts.count > 1 { parts.append("\(title.chapterStarts.count) chapters") }
        if let a = title.aspect { parts.append(a.rawValue) }
        if let s = title.standard { parts.append(s.rawValue) }
        if !title.audioTracks.isEmpty {
            parts.append(title.audioTracks.map(\.displayName).joined(separator: ", "))
        }
        if !title.subtitleTracks.isEmpty {
            parts.append("Subtitles: " + title.subtitleTracks.map(\.displayName).joined(separator: ", "))
        }
        if title.angles > 1 { parts.append("\(title.angles) angles (angle 1 is converted)") }
        if title.isFallback { parts.append(ByteCountFormatter.string(fromByteCount: title.totalBytes, countStyle: .file)) }
        return parts.joined(separator: " · ")
    }
}

struct JobStatusView: View {
    var job: Job

    var body: some View {
        switch job.state {
        case .waiting:
            Text("Waiting").foregroundStyle(.secondary)
        case .analyzing:
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Analyzing…") }
                .foregroundStyle(.secondary)
        case .converting(let f):
            VStack(alignment: .trailing, spacing: 2) {
                ProgressView(value: f).frame(width: 150)
                Text("\(Int(f * 100))%").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        case .done:
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([job.output])
            } label: {
                Label("Done", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
            .buttonStyle(.plain)
            .help("Show \(job.output.lastPathComponent) in Finder")
        case .failed(let message):
            Label("Failed (click for details)", systemImage: "xmark.octagon.fill")
                .foregroundStyle(.red)
                .help(message)
                .onTapGesture {
                    let alert = NSAlert()
                    alert.messageText = job.titleNumber > 0 ? "Title \(job.titleNumber) couldn’t be converted" : "\(job.output.deletingPathExtension().lastPathComponent) couldn’t be converted"
                    alert.informativeText = message
                    alert.addButton(withTitle: "Copy Diagnostics")
                    alert.addButton(withTitle: "Close")
                    if alert.runModal() == .alertFirstButtonReturn {
                        AppModel.shared.copyDiagnostics()
                    }
                }
        case .cancelled:
            Text("Cancelled").foregroundStyle(.secondary)
        }
    }
}

// MARK: - Video files

struct FilesView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "film.stack.fill").font(.system(size: 28)).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.files.first?.discName ?? "\(model.files.count) video\(model.files.count == 1 ? "" : "s")").font(.title2.weight(.semibold))
                    Text(model.files.contains { $0.playlist != nil } ? "Blu-ray · tick the playlists to convert. The main movie is ticked." : "Drop more files to add them.").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Clear") { model.clearFiles() }.disabled(model.isConverting)
                Button("Add…") { model.chooseFolder() }.disabled(model.isConverting)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            Divider()
            List {
                ForEach(model.files) { item in
                    HStack(spacing: 12) {
                        if item.playlist != nil {
                            Toggle("", isOn: Binding(get: { item.included }, set: { model.setIncluded(item.id, $0) }))
                                .labelsHidden().disabled(model.isConverting)
                                .help("Convert this playlist")
                            Image(systemName: item.isMainPlaylist ? "opticaldisc.fill" : "opticaldisc")
                                .font(.system(size: 24)).foregroundStyle(.tint).frame(width: 32, height: 32)
                        } else {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path)).resizable().frame(width: 32, height: 32)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.displayName).font(.headline).lineLimit(1).truncationMode(.middle)
                            if let problem = item.problem {
                                Text(problem).font(.callout).foregroundStyle(.red).lineLimit(2)
                            } else if let info = item.info {
                                Text("\(info.formattedDuration) · \(info.summary)\(item.playlist.map { $0.chapterStarts.count > 1 ? " · \($0.chapterStarts.count) chapters" : "" } ?? "")")
                                    .font(.callout).foregroundStyle(.secondary)
                            } else {
                                Text("Reading…").font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 8)
                        if item.output != nil {
                            JobStatusView(job: Job(titleNumber: 0, output: item.output!, state: item.state))
                                .frame(width: 230, alignment: .trailing)
                        } else if !model.isConverting {
                            Button { model.removeFile(item.id) } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).foregroundStyle(.secondary).help("Remove from the list")
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            Divider()
            OptionsPanel()
        }
    }
}

// MARK: - Options

struct OptionsPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 12) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Format").gridColumnAlignment(.trailing)
                    VStack(alignment: .leading, spacing: 4) {
                        Picker("Format", selection: $model.options.format) {
                            ForEach(OutputFormat.allCases) { Text($0.label).tag($0) }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 260)
                        Text(model.options.format.detail)
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if model.options.format.reencodes {
                    GridRow {
                        Text("Quality")
                        HStack(spacing: 16) {
                            Picker("Quality", selection: $model.options.quality) {
                                ForEach(Quality.allCases) { Text($0.label).tag($0) }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(maxWidth: 280)
                            Picker("Deinterlace", selection: $model.options.deinterlace) {
                                ForEach(Deinterlace.allCases) { Text($0.label).tag($0) }
                            }
                            .frame(maxWidth: 200)
                            .help("Home video from camcorders and DVD recorders is usually interlaced. Automatic only fixes frames the disc marks as interlaced.")
                        }
                    }
                    GridRow {
                        Text("")
                        Toggle("Use the Mac’s hardware encoder (much faster, slightly larger files)", isOn: $model.options.hardwareEncoder)
                    }
                } else {
                    GridRow {
                        Text("")
                        Toggle("Include subtitles", isOn: $model.options.includeSubtitles)
                    }
                }
                GridRow {
                    Text("Save to")
                    HStack {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: model.outputFolder.path))
                            .resizable().frame(width: 16, height: 16)
                        Text(model.outputFolder.path)
                            .lineLimit(1).truncationMode(.middle)
                        Button("Change…") { model.chooseOutputFolder() }
                    }
                }
            }
            .disabled(model.isConverting)

            HStack {
                if model.isConverting {
                    ProgressView(value: model.overallProgress).frame(maxWidth: 240)
                }
                Spacer()
                if !model.isConverting && (model.jobs.values.contains(where: { $0.state == .done }) || model.files.contains(where: { $0.state == .done })) {
                    Button("Show in Finder") { model.revealOutputs() }
                }
                if model.isConverting {
                    Button("Cancel", role: .cancel) { model.cancel() }
                        .keyboardShortcut(.cancelAction)
                } else {
                    Button(convertLabel) { model.startConversion() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!model.canConvert || model.tools == nil)
                }
            }
        }
        .padding(16)
        .background(.bar)
    }

    var convertLabel: String {
        let n = model.convertCount
        let noun = model.disc != nil ? "Title" : "Video"
        switch n {
        case 0: return "Convert"
        case 1: return "Convert \(noun)"
        default: return "Convert \(n) \(noun)s"
        }
    }
}
