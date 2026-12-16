import AppKit
import SwiftUI
import UnspoolCore

struct TracksTab: View {
    @State private var model = TracksModel.shared
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            if let file = model.file {
                TracksHeader(model: model, file: file)
                Divider()
                List {
                    if !file.video.isEmpty {
                        Section("Video (always kept)") {
                            ForEach(file.video) { t in
                                Label(t.formatDescription + (t.isAttachedPicture ? " · cover picture" : ""), systemImage: "film")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    TrackSection(model: model, type: "audio", title: "Audio", tracks: file.audio)
                    TrackSection(model: model, type: "subtitle", title: "Subtitles", tracks: file.subtitles)
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
                .disabled(model.isSaving || model.isLoading)
                Divider()
                TracksSaveBar(model: model)
            } else {
                TracksDropZone(model: model, targeted: dropTargeted)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !urls.isEmpty, !model.isSaving else { return false }
            model.open(urls)
            return true
        } isTargeted: { dropTargeted = $0 }
    }
}

struct TracksDropZone: View {
    var model: TracksModel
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
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 52, weight: .light))
                        .foregroundStyle(targeted ? Color.accentColor : .secondary)
                    Text("Drop an MKV to remove tracks").font(.title2.weight(.semibold))
                    Text("Untick the audio languages and subtitles you don’t need, then save. Nothing is re-encoded, so it’s quick and the quality stays exactly the same.")
                        .multilineTextAlignment(.center).foregroundStyle(.secondary).padding(.horizontal, 24)
                    Button("Choose MKV…") { model.choose() }.controlSize(.large)
                }
                if model.isLoading {
                    ProgressView("Reading tracks…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .frame(maxWidth: 480, maxHeight: 280)
            if let error = model.loadError {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).frame(maxWidth: 480)
            }
            Spacer()
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct TracksHeader: View {
    var model: TracksModel
    var file: TrackFile

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: file.url.path)).resizable().frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.url.lastPathComponent).font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                Text([duration, file.size > 0 ? TracksModel.bytes(file.size) : nil,
                      "\(file.audio.count) audio", "\(file.subtitles.count) subtitle\(file.subtitles.count == 1 ? "" : "s")"]
                        .compactMap { $0 }.joined(separator: " · "))
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if model.isLoading { ProgressView().controlSize(.small) }
            Button("Clear") { model.clear() }.disabled(model.isSaving)
            Button("Open Another…") { model.choose() }.disabled(model.isSaving)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    var duration: String? {
        guard file.duration > 0 else { return nil }
        let s = Int(file.duration.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}

struct TrackSection: View {
    @Bindable var model: TracksModel
    var type: String
    var title: String
    var tracks: [Track]

    var body: some View {
        Section {
            if tracks.isEmpty {
                Text("None in this file").foregroundStyle(.secondary)
            }
            ForEach(tracks) { t in
                TrackRow(model: model, track: t)
            }
        } header: {
            HStack {
                Text(title)
                Spacer()
                if tracks.count > 1 {
                    Menu("Keep only") {
                        ForEach(model.languages(type), id: \.self) { lang in
                            Button(Languages.name(lang)) { model.keepOnly(type, language: lang) }
                        }
                        Divider()
                        Button("All \(title.lowercased())") { model.setAll(type, kept: true) }
                        if type == "subtitle" { Button("No subtitles") { model.setAll(type, kept: false) } }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }
        } footer: {
            defaultPicker
        }
    }

    @ViewBuilder
    var defaultPicker: some View {
        if type == "audio", model.keptAudio.count > 1 {
            Picker("Plays first:", selection: $model.defaultAudio) {
                ForEach(model.keptAudio) { t in Text(TrackRow.name(t)).tag(Optional(t.index)) }
            }
            .frame(maxWidth: 420)
            .padding(.vertical, 4)
        } else if type == "subtitle", !model.keptSubtitles.isEmpty {
            Picker("Shown automatically:", selection: $model.defaultSubtitle) {
                Text("None (turn on in the player)").tag(Int?.none)
                ForEach(model.keptSubtitles) { t in Text(TrackRow.name(t)).tag(Optional(t.index)) }
            }
            .frame(maxWidth: 420)
            .padding(.vertical, 4)
        }
    }
}

struct TrackRow: View {
    var model: TracksModel
    var track: Track

    var body: some View {
        Toggle(isOn: Binding(get: { model.isKept(track) }, set: { model.setKept(track, $0) })) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.languageName).font(.headline)
                        .strikethrough(!model.isKept(track), color: .secondary)
                    Text(details).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: 8)
                ForEach(track.flags, id: \.self) { TrackBadge(text: $0) }
                if track.isDefault { TrackBadge(text: "Default", tint: .accentColor) }
            }
            .opacity(model.isKept(track) ? 1 : 0.5)
        }
        .toggleStyle(.checkbox)
        .padding(.vertical, 2)
    }

    var details: String {
        var parts = [track.formatDescription]
        if let title = track.title { parts.append("“\(title)”") }
        return parts.joined(separator: " · ")
    }

    static func name(_ t: Track) -> String {
        var s = "\(t.languageName) – \(t.formatDescription)"
        if let title = t.title { s += " – \(title)" }
        if !t.flags.isEmpty { s += " (\(t.flags.joined(separator: ", ")))" }
        return s
    }
}

struct TrackBadge: View {
    var text: String
    var tint: Color = .secondary

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .foregroundStyle(tint)
            .background(tint.opacity(0.12), in: Capsule())
    }
}

struct TracksSaveBar: View {
    @Bindable var model: TracksModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch model.saveState {
            case .saving(let p):
                HStack {
                    ProgressView(value: p) { Text("Saving… \(Int(p * 100))%").font(.callout.monospacedDigit()) }
                    Button("Cancel", role: .cancel) { model.cancel() }.keyboardShortcut(.cancelAction)
                }
            case .done(let url):
                HStack {
                    Label("Saved \(url.lastPathComponent). The list now shows the saved file.", systemImage: "checkmark.circle.fill")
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
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.changeSummary).font(.callout)
                    Toggle("Replace the original (it goes to the Trash)", isOn: $model.replaceOriginal)
                        .disabled(model.isSaving)
                    if !model.replaceOriginal, let file = model.file {
                        Text("Saves a new copy: \(TrackEditor.suggestedOutput(for: file.url).lastPathComponent)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(model.replaceOriginal ? "Save and Replace" : "Save Copy") { model.save() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canSave)
            }
        }
        .padding(16)
        .background(.bar)
    }
}
