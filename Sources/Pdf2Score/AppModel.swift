import AppKit
import Foundation
import UniformTypeIdentifiers

/// The conversion queue and everything the main window binds to.
@MainActor
@Observable
final class AppModel {
    /// Shared so the AppKit delegate (Dock drops, "Open With…") can reach the
    /// same queue the window is showing.
    static let shared = AppModel()

    var jobs: [Job] = []
    var selectedJobID: Job.ID?
    var isRunning = false
    var needsBootstrap = !PythonEnvironment.isInstalled

    let settings = AppSettings()
    let bootstrap = BootstrapService()

    private let runner = WorkerRunner()

    /// True while the launch-time warm-up is still running.
    private(set) var isWarmingUp = false

    var selectedJob: Job? {
        jobs.first { $0.id == selectedJobID }
    }

    var pendingJobs: [Job] {
        jobs.filter { $0.state == .queued }
    }

    var summary: String {
        let done = jobs.filter { $0.state == .done }.count
        let failed = jobs.filter { $0.state == .failed }.count
        if isPreparing {
            return String(localized: "Starting the recognition engine… the first run after installing can take several minutes")
        }
        if jobs.isEmpty {
            return String(localized: isWarmingUp ? "Preparing the recognition engine…" : "No files yet")
        }
        // Nothing running but files waiting: say what to do, rather than
        // reporting a count that reads like a progress report.
        if !isRunning, !pendingJobs.isEmpty {
            return String(format: String(localized: "%d files ready — press Convert"),
                          pendingJobs.count)
        }
        var parts = [
            String(format: String(localized: "%d files"), jobs.count),
            String(format: String(localized: "%d done"), done),
        ]
        if failed > 0 { parts.append(String(format: String(localized: "%d failed"), failed)) }
        return parts.joined(separator: String(localized: "summary.separator"))
    }

    /// Called once when the window appears. Skipped when a conversion is
    /// already under way — on a cold bundle both processes would queue behind
    /// the same one-time signature check, doubling the wait for no gain.
    func warmUpIfNeeded() {
        guard !isWarmingUp, !isRunning, !needsBootstrap else { return }
        isWarmingUp = true
        Task {
            await WorkerRunner().warmUp()
            isWarmingUp = false
        }
    }

    // MARK: - Queue management

    /// Accepts PDFs, images and folders (scanned recursively), skipping files
    /// already queued.
    func add(urls: [URL]) {
        var seen = Set(jobs.flatMap(\.urls).map(\.standardizedFileURL))
        var added: [Job] = []
        for url in urls {
            for group in Self.expandToGroups(url, mergeImages: settings.mergePages) {
                let fresh = group.urls.filter { seen.insert($0.standardizedFileURL).inserted }
                guard !fresh.isEmpty else { continue }
                added.append(Job(urls: fresh, name: group.name))
            }
        }
        jobs.append(contentsOf: added)
        if selectedJobID == nil { selectedJobID = jobs.first?.id }
        if !added.isEmpty { scheduleAutoStart() }
    }

    /// Begins the conversion shortly after files stop arriving.
    ///
    /// The delay is load-bearing. ContentView.handleDrop calls `add(urls:)`
    /// once per dropped item, asynchronously, so a five-file drag arrives as
    /// five separate calls. Starting on the first one would convert one file
    /// and leave the other four sitting in the queue — the very situation this
    /// feature exists to prevent — so each new arrival restarts the timer and
    /// the batch begins once the drop has settled.
    private func scheduleAutoStart() {
        guard settings.autoStart, !needsBootstrap, !isRunning else { return }
        autoStartTask?.cancel()
        autoStartTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            start()
        }
    }

    private var autoStartTask: Task<Void, Never>?

    func remove(_ job: Job) {
        jobs.removeAll { $0.id == job.id }
        if selectedJobID == job.id { selectedJobID = jobs.first?.id }
    }

    func clearFinished() {
        jobs.removeAll { $0.state == .done }
        if let selectedJobID, !jobs.contains(where: { $0.id == selectedJobID }) {
            self.selectedJobID = jobs.first?.id
        }
    }

    /// Re-runs one file through the engine that was not used last time.
    func retryWithOtherEngine(_ job: Job) {
        guard !isRunning else { return }
        let next = (job.engine ?? settings.engine).other
        job.reset()
        selectedJobID = job.id
        run([job], engine: next)
    }

    func retryFailed() {
        for job in jobs where job.state == .failed || job.state == .cancelled {
            job.reset()
        }
    }

    /// The files behind one queue row, and what to call it.
    struct InputGroup {
        let urls: [URL]
        /// nil names the row after its only file.
        let name: String?
    }

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "tif", "tiff", "bmp", "webp"]

    /// Page order, not dictionary order: plain `<` sorts page10 before page2,
    /// which for a merged folder of scans would silently reorder the music.
    private static func inPageOrder(_ a: URL, _ b: URL) -> Bool {
        a.path.compare(b.path, options: .numeric) == .orderedAscending
    }

    /// Turns one dropped item into queue rows.
    ///
    /// A PDF is a row on its own. Images are grouped by the folder holding
    /// them, because that is a grouping the user has already made — guessing
    /// from a drag's timing or from file names would sooner or later bind two
    /// unrelated photographs into one nonsense score.
    private static func expandToGroups(_ url: URL, mergeImages: Bool) -> [InputGroup] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return []
        }
        if !isDirectory.boolValue {
            let suffix = url.pathExtension.lowercased()
            guard suffix == "pdf" || imageExtensions.contains(suffix) else { return [] }
            return [InputGroup(urls: [url], name: nil)]
        }

        let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        )
        let found = (enumerator?.compactMap { $0 as? URL } ?? []).sorted(by: inPageOrder)

        var groups: [InputGroup] = []
        var imagesByFolder: [URL: [URL]] = [:]
        for file in found {
            let suffix = file.pathExtension.lowercased()
            if suffix == "pdf" {
                groups.append(InputGroup(urls: [file], name: nil))
            } else if imageExtensions.contains(suffix) {
                imagesByFolder[file.deletingLastPathComponent(), default: []].append(file)
            }
        }

        for (folder, images) in imagesByFolder.sorted(by: { inPageOrder($0.key, $1.key) }) {
            if mergeImages, images.count > 1 {
                groups.append(InputGroup(urls: images, name: folder.lastPathComponent))
            } else {
                groups += images.map { InputGroup(urls: [$0], name: nil) }
            }
        }
        return groups
    }

    // MARK: - Conversion

    func start() {
        run(pendingJobs, engine: settings.engine)
    }

    /// Runs an explicit set of files, optionally through the engine the user
    /// did not pick — that is what "retry with the other engine" uses.
    private func run(_ batch: [Job], engine: AppSettings.Engine) {
        guard !isRunning, !batch.isEmpty else { return }

        isRunning = true
        stopRequested = false
        // The worker's startup output carries no job id, so it belongs to
        // whichever file is first in line until the worker says otherwise.
        // Without this the log pane stays empty through the whole cold start
        // and through any failure that happens before the first file begins.
        activeJobID = batch.first?.id
        batch.first?.state = .preparing
        for job in batch { job.engine = engine }
        let queued = batch
        let payload = batch.map { (id: $0.id, name: $0.name, urls: $0.urls) }
        let options = settings.workerOptions(engine: engine)

        Task {
            do {
                // The stream is consumed here on the main actor, but the pipes
                // behind it are drained on background queues — see WorkerRunner.
                for await output in try runner.start(jobs: payload, options: options) {
                    switch output {
                    case .event(let event): handle(event)
                    case .log(let line): appendLog(line)
                    }
                }
            } catch {
                for job in queued where job.state != .done {
                    job.state = .failed
                    job.message = error.localizedDescription
                }
            }
            for job in queued where job.state == .running || job.state == .preparing {
                job.state = .cancelled
            }
            if settings.revealInFinderWhenDone {
                revealAllOutputs()
            }
            isRunning = false

            // Files added while this batch was running were never part of it:
            // `run` takes a snapshot of the queue and refuses to start a second
            // worker. Without this they would sit at "not started" after the
            // batch ends, waiting for a button press nobody expects to need.
            // Stop is an instruction to stop, so it does not chain.
            if settings.autoStart, !stopRequested, !pendingJobs.isEmpty {
                start()
            }
        }
    }

    func cancel() {
        stopRequested = true
        runner.cancel()
    }

    /// Set by Stop, so the queue is not immediately restarted by auto-start.
    private var stopRequested = false

    private func job(_ id: String) -> Job? {
        jobs.first { $0.id == id }
    }

    /// stderr has no job id on it, so it goes to whichever file is running.
    private var activeJobID: String?

    private func appendLog(_ line: String) {
        guard let activeJobID, let job = job(activeJobID) else { return }
        job.appendLog(line)
    }

    private func handle(_ event: WorkerRunner.Event) {
        switch event {
        case .starting, .ready:
            break

        case .fileStart(let id, let pages):
            activeJobID = id
            guard let job = job(id) else { return }
            job.state = .running
            job.pageCount = pages

        case .pageStart(let id, let page):
            activeJobID = id
            job(id)?.currentPage = page

        case .pageDone(let id, _):
            job(id)?.completedPages += 1

        case .pageError(let id, let page, let message):
            guard let job = job(id) else { return }
            job.completedPages += 1
            job.appendLog(String(format: String(localized: "Page %d failed: %@"), page, message) + "\n")

        case .fileDone(let id, let outputs, _, let warning):
            guard let job = job(id) else { return }
            job.state = .done
            job.outputs = outputs
            job.message = warning
            job.completedPages = job.pageCount

        case .fileError(let id, let message):
            guard let job = job(id) else { return }
            job.state = .failed
            job.message = message

        case .allDone:
            activeJobID = nil
        }
    }

    /// True while the worker is booting and no file has started yet, so the
    /// window can explain the wait instead of looking frozen.
    var isPreparing: Bool {
        jobs.contains { $0.state == .preparing }
    }

    // MARK: - Finder / MuseScore

    func reveal(_ job: Job) {
        guard !job.outputs.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(job.outputs)
    }

    func openInMuseScore(_ job: Job) {
        guard let musicxml = job.outputs.first(where: { $0.pathExtension == "musicxml" }) else {
            return
        }
        NSWorkspace.shared.open(musicxml)
    }

    private func revealAllOutputs() {
        let outputs = jobs.flatMap(\.outputs)
        guard !outputs.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(outputs)
    }

    func chooseOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose where the converted files should go")
        if panel.runModal() == .OK, let url = panel.url {
            settings.customOutputFolder = url
            settings.outputLocation = .customFolder
        }
    }

    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.pdf, .png, .jpeg, .tiff, .bmp, .webP, .folder]
        panel.prompt = String(localized: "Add")
        panel.message = String(localized: "Choose the scores to convert — a whole folder works too")
        if panel.runModal() == .OK {
            add(urls: panel.urls)
        }
    }
}
