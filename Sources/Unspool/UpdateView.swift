import SwiftUI
import UnspoolCore

struct UpdateButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Button {
            model.showUpdateSheet = true
        } label: {
            Label("Update Available", systemImage: "arrow.down.circle.fill")
                .labelStyle(.titleAndIcon)
        }
        .tint(.accentColor)
        .help("A newer version of Unspool is ready to install")
    }
}

struct UpdateSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 4) {
                    Text(headline).font(.title3.weight(.semibold))
                    Text("You have version \(Updater.currentVersion) (build \(Updater.currentBuild)).")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }

            switch model.updateState {
            case .idle, .checking:
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Checking GitHub…") }
            case .upToDate:
                Text("There’s nothing new to install.")
            case .available(let info):
                details(info)
                if model.isConverting {
                    Text("Finish or cancel the current conversion first.").font(.callout).foregroundStyle(.orange)
                }
            case .installing(let info):
                details(info)
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("\(model.installStep) Unspool will reopen by itself.")
                }
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                switch model.updateState {
                case .available:
                    Button("Later") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Install and Relaunch") { model.installUpdate() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.isConverting)
                case .installing:
                    Button("Cancel") { model.cancelUpdateInstall() }.keyboardShortcut(.cancelAction)
                case .failed:
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Try Again") { model.checkForUpdates(userInitiated: true) }
                        .keyboardShortcut(.defaultAction)
                default:
                    Button("OK") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(22)
        .frame(width: 440)
    }

    var headline: String {
        switch model.updateState {
        case .available(let info), .installing(let info):
            return "Unspool \(info.version) is available"
        case .upToDate: return "Unspool is up to date"
        case .failed: return "Couldn’t check for updates"
        default: return "Checking for updates"
        }
    }

    @ViewBuilder
    func details(_ info: UpdateInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Build \(info.build) · \(ByteCountFormatter.string(fromByteCount: info.size, countStyle: .file))")
                .font(.callout).foregroundStyle(.secondary)
            if !info.notes.isEmpty {
                Text(info.notes)
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
