import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var isDropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            if model.jobs.isEmpty {
                DropPlaceholder()
            } else {
                JobList()
                Divider()
                LogPane()
            }
            Divider()
            StatusBar()
        }
        .frame(minWidth: 720, minHeight: 460)
        .task { model.warmUpIfNeeded() }
        .toolbar { Toolbar() }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
            return true
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: Binding(
            get: { model.needsBootstrap },
            set: { _ in }
        )) {
            BootstrapView()
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) {
        for provider in providers {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in model.add(urls: [url]) }
            }
        }
    }
}

// MARK: - Empty state

private struct DropPlaceholder: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "music.note.list")
                .font(.system(size: 52, weight: .thin))
                .foregroundStyle(.secondary)
            Text("Drop scores here")
                .font(.title2)
            Text("Drag in PDFs or images, or a whole folder. The images in one folder become one score.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Choose Files…") { model.chooseFiles() }
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }
}

// MARK: - Queue

private struct JobList: View {
    @Environment(AppModel.self) private var model

    private func retryLabel(for job: Job) -> String {
        let other = (job.engine ?? model.settings.engine).other
        return String(format: String(localized: "Re-recognise with %@"), other.label)
    }

    var body: some View {
        @Bindable var model = model
        List(selection: $model.selectedJobID) {
            ForEach(model.jobs) { job in
                JobRow(job: job, batchRunning: model.isRunning)
                    .tag(job.id)
                    .contextMenu {
                        Button("Show in Finder") { model.reveal(job) }
                            .disabled(job.outputs.isEmpty)
                        Button("Open in MuseScore") { model.openInMuseScore(job) }
                            .disabled(job.outputs.isEmpty)
                        Divider()
                        Button(retryLabel(for: job)) { model.retryWithOtherEngine(job) }
                            .disabled(model.isRunning || job.state == .queued)
                        Divider()
                        Button("Remove from List", role: .destructive) { model.remove(job) }
                            .disabled(model.isRunning && job.state == .running)
                    }
            }
        }
        .listStyle(.inset)
    }
}

private struct JobRow: View {
    @Bindable var job: Job
    let batchRunning: Bool

    var body: some View {
        HStack(spacing: 12) {
            StatusIcon(state: job.state, batchRunning: batchRunning)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 3) {
                Text(job.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(job.statusText(batchRunning: batchRunning))
                    if let message = job.message {
                        Text(verbatim: "·").foregroundStyle(.tertiary)
                        Text(message).lineLimit(1)
                    }
                }
                .font(.caption)
                .foregroundStyle(job.state == .failed ? Color.red : .secondary)
            }

            Spacer(minLength: 12)

            if job.state == .running || job.state == .preparing {
                if let fraction = job.fraction {
                    ProgressView(value: fraction)
                        .frame(width: 120)
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 120)
                }
            } else if job.state == .done {
                Text(job.engine?.label ?? "")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct StatusIcon: View {
    let state: Job.State
    let batchRunning: Bool

    var body: some View {
        switch state {
        case .queued:
            // A clock reads as "it is working on it". That is true only when a
            // batch is actually running; otherwise this file needs the user.
            if batchRunning {
                Image(systemName: "clock").foregroundStyle(.secondary)
            } else {
                Image(systemName: "circle.dashed").foregroundStyle(.orange)
            }
        case .preparing:
            Image(systemName: "gearshape.2").foregroundStyle(Color.accentColor)
        case .running:
            Image(systemName: "waveform").foregroundStyle(Color.accentColor)
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
        case .cancelled:
            Image(systemName: "xmark.circle").foregroundStyle(.secondary)
        }
    }
}

// MARK: - Log

private struct LogPane: View {
    @Environment(AppModel.self) private var model
    @State private var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            ScrollView {
                Text(model.selectedJob?.log ?? "")
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(height: 150)
            .background(Color(nsColor: .textBackgroundColor))
        } label: {
            Text(model.selectedJob.map {
                String(format: String(localized: "Processing log (%@)"), $0.name)
            } ?? String(localized: "Processing log"))
                .font(.caption)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

// MARK: - Chrome

private struct StatusBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 10) {
            Text(model.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(outputDescription)
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("Change…") { model.chooseOutputFolder() }
                .buttonStyle(.link)
                .font(.caption)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private var outputDescription: String {
        if let folder = model.settings.effectiveOutputDirectory {
            return String(format: String(localized: "Saving to %@"), folder.lastPathComponent)
        }
        return String(localized: "Saving next to each original")
    }
}

private struct Toolbar: ToolbarContent {
    @Environment(AppModel.self) private var model

    var body: some ToolbarContent {
        @Bindable var settings = model.settings

        ToolbarItemGroup {
            Button {
                model.chooseFiles()
            } label: {
                Label("Add Files", systemImage: "plus")
            }
            .disabled(model.isRunning)

            // The engine belongs next to the Convert button, not in Settings:
            // it is a per-batch decision, and seeing which one is selected is
            // half of knowing what to do when a result comes out wrong.
            Picker("Recognition engine", selection: $settings.engine) {
                ForEach(AppSettings.Engine.allCases, id: \.self) { engine in
                    Text(engine.label).tag(engine)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(model.isRunning)
            .help("The two engines are good at different things: homr copes better with photographed or soft-focus scans, Audiveris is steadier on clean engraving. When a result comes out badly, try the other one.")

            if model.isRunning {
                Button(role: .destructive) {
                    model.cancel()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
            } else {
                Button {
                    model.start()
                } label: {
                    Label("Convert", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("r", modifiers: .command)
                .disabled(model.pendingJobs.isEmpty || model.needsBootstrap)
            }

            Menu {
                Button("Retry Failed Items") { model.retryFailed() }
                Button("Clear Completed") { model.clearFinished() }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
            .disabled(model.jobs.isEmpty)
        }
    }
}
