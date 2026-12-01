//
//  SyncCoordinator.swift
//  CanvasArchiveApp
//
//  Main-actor façade over the `IncrementalSyncEngine` actor (Core, written by a
//  sibling agent). It owns no sync logic — it drives the engine, receives
//  `SyncProgress` callbacks on a background actor, and republishes everything the
//  UI observes on the main actor.
//
//  ── Assumed Core surface ─────────────────────────────────────────────────────
//  The brief describes `actor IncrementalSyncEngine` with `discoverCourses()`,
//  `plan(courseCanvasIDs:)` and `run(plan:cancellation:)` but no concrete
//  signatures. Everything the coordinator needs from it is captured in the
//  `SyncEngineProviding` protocol + value types below. When the real engine
//  lands, either conform it to `SyncEngineProviding` directly or drop a thin
//  adapter into `AppServices.live` (see AppEnvironment.swift).
//

import Foundation
import Observation
import os
import CanvasArchiveCore

// MARK: - Assumed engine contract

/// What the app layer needs from the incremental sync engine.
protocol SyncEngineProviding: Actor {
    /// Hit `/courses` and return the enrollable set (does not persist).
    func discoverCourses() async throws -> [DiscoveredCourse]

    /// Diff the selected courses against what is already on disk.
    func plan(courseCanvasIDs: [Int]) async throws -> SyncPlan

    /// Execute a plan. Progress is delivered through the `SyncProgressReporting`
    /// the engine was constructed with. `cancellation` is polled cooperatively.
    /// `media`, when set, replaces the archive's media settings for this run.
    func run(plan: SyncPlan, cancellation: SyncCancellationToken,
             media: MediaPreferences?) async throws -> SyncRunResult

    /// Reconcile every downloaded asset's DB record against what's actually on
    /// disk — catches a file deleted/corrupted outside the app (moved archive,
    /// manual cleanup, a disk error) without requiring a full redownload;
    /// anything missing is reset so the next sync re-fetches just that file.
    /// Returns the count reset back to `.planned`.
    @discardableResult
    func verifyOnDisk() async throws -> Int
}

/// A course as returned by discovery, before it exists in the store.
struct DiscoveredCourse: Sendable, Identifiable, Hashable {
    var id: Int { canvasID }
    var canvasID: Int
    var name: String
    var courseCode: String
    var term: String?
    /// `true` when a `Course` row already exists locally for this id.
    var isTracked: Bool = false
    var isOrganisation: Bool = false
}

/// Opaque-ish plan handed straight back to `run`. Also surfaced to the UI as a
/// human-readable summary via `SyncPlanSummary`.
struct SyncPlan: Sendable {
    var courseCanvasIDs: [Int]
    var lines: [Line]
    var totalNewItems: Int
    var totalUpdatedItems: Int
    var totalAssets: Int
    var estimatedBytes: Int64

    struct Line: Sendable, Identifiable {
        var id: Int { courseCanvasID }
        var courseCanvasID: Int
        var courseName: String
        var newItems: Int
        var updatedItems: Int
        var assetCount: Int
        var estimatedBytes: Int64
    }
}

/// The observable, view-facing projection of a `SyncPlan`.
struct SyncPlanSummary: Sendable {
    var courseCount: Int
    var newItems: Int
    var updatedItems: Int
    var assetCount: Int
    var estimatedBytes: Int64
    var lines: [SyncPlan.Line]

    init(_ plan: SyncPlan) {
        courseCount = plan.courseCanvasIDs.count
        newItems = plan.totalNewItems
        updatedItems = plan.totalUpdatedItems
        assetCount = plan.totalAssets
        estimatedBytes = plan.estimatedBytes
        lines = plan.lines
    }
}

struct SyncRunResult: Sendable {
    var startedAt: Date
    var finishedAt: Date
    var itemsDiscovered: Int
    var itemsUpdated: Int
    var bytesDownloaded: Int64
    var requestCount: Int
    var failureCount: Int
    /// Linked items Canvas refused or no longer has.
    var unavailableCount: Int = 0
    /// "X has a new version; your edited copy is kept as X (my edits).pdf".
    var keptEdits: [String] = []
    var wasCancelled: Bool
}

/// Cooperative cancellation flag shared with the engine actor. Reference type so
/// a copy handed across the actor boundary still cancels the in-flight run.
final class SyncCancellationToken: @unchecked Sendable {
    private let flag = OSAllocatedUnfairLock<Bool>(initialState: false)
    var isCancelled: Bool { flag.withLock { $0 } }
    func cancel() { flag.withLock { $0 = true } }
    func reset() { flag.withLock { $0 = false } }
}

// MARK: - Per-course progress

struct CourseSyncStatus: Sendable, Identifiable {
    enum Stage: Sendable { case waiting, active, done, failed }
    var id: Int { courseCanvasID }
    var courseCanvasID: Int
    var courseName: String
    var stage: Stage = .waiting
    var phase: SyncProgress.Phase?
    var detail: String = ""
    var unitsCompleted: Int = 0
    var unitsTotal: Int = 0
    var bytesDownloaded: Int64 = 0

    /// Progress through the whole course, not just the current stage: pages
    /// and lecture videos are most of the work, so they get most of the bar.
    var fraction: Double {
        let within = unitsTotal > 0 ? min(1, Double(unitsCompleted) / Double(unitsTotal)) : 0
        switch phase {
        case .discovering, .fetchingMetadata, nil: return stage == .done ? 1 : 0.02
        case .localizingHTML: return 0.05 + 0.75 * within
        case .downloadingAssets: return 0.80 + 0.15 * within
        case .localizingVideos, .indexing, .exporting: return 0.95
        case .done: return 1
        }
    }
}

// MARK: - Coordinator

@MainActor
@Observable
final class SyncCoordinator: SyncProgressReporting {

    enum RunState: Equatable {
        case idle
        case loadingCourses
        case planning
        case running
        case finished
        case failed(String)
    }

    // Published state ---------------------------------------------------------
    private(set) var runState: RunState = .idle
    private(set) var phase: SyncProgress.Phase?
    private(set) var progressFraction: Double = 0
    private(set) var bytesDownloaded: Int64 = 0
    private(set) var perCourse: [Int: CourseSyncStatus] = [:]
    private(set) var discoveredCourses: [DiscoveredCourse] = []
    private(set) var currentPlan: SyncPlanSummary?
    /// "2.4 MB/s · about 3 min left" while a sync runs.
    private(set) var throughputLabel: String?
    @ObservationIgnored private var meter = ThroughputMeter()
    private(set) var lastRun: SyncRunResult?
    private(set) var lastError: String?

    private(set) var isVerifying = false
    private(set) var lastVerifyResetCount: Int?
    private(set) var lastVerifyError: String?

    var isRunning: Bool { runState == .running }

    /// Something is running or waiting on the download list.
    var isBusy: Bool { workTask != nil || !pendingCourseIDs.isEmpty }

    var orderedPerCourse: [CourseSyncStatus] {
        perCourse.values.sorted { $0.courseName.localizedCaseInsensitiveCompare($1.courseName) == .orderedAscending }
    }

    // Collaborators ---------------------------------------------------------
    @ObservationIgnored private var engine: (any SyncEngineProviding)!
    @ObservationIgnored private var plan: SyncPlan?
    @ObservationIgnored private var workTask: Task<Void, Never>?
    @ObservationIgnored private let cancellation = SyncCancellationToken()

    /// The engine needs `self` as its `SyncProgressReporting`, so it is built
    /// here via a factory rather than injected — this breaks the init cycle.
    /// Called on the main actor after every sync that wasn't cancelled.
    @ObservationIgnored var onSyncFinished: (@MainActor () -> Void)?

    init(engineFactory: (any SyncProgressReporting) -> any SyncEngineProviding) {
        self.engine = nil
        self.engine = engineFactory(self)
    }

    // MARK: Intents

    func loadCourses() {
        guard workTask == nil else { return }
        runState = .loadingCourses
        lastError = nil
        workTask = Task { [self] in
            defer { self.workTask = nil }
            do {
                let courses = try await engine.discoverCourses()
                self.discoveredCourses = courses.sorted {
                    $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
                self.runState = .idle
            } catch is CancellationError {
                self.runState = .idle
            } catch {
                self.fail(error)
            }
        }
    }

    func buildPlan(selected: [Int]) {
        guard workTask == nil, !selected.isEmpty else { return }
        runState = .planning
        lastError = nil
        workTask = Task { [self] in
            defer { self.workTask = nil }
            do {
                let plan = try await engine.plan(courseCanvasIDs: selected)
                self.plan = plan
                self.currentPlan = SyncPlanSummary(plan)
                self.seedPerCourse(from: plan)
                self.runState = .idle
            } catch is CancellationError {
                self.runState = .idle
            } catch {
                self.fail(error)
            }
        }
    }

    /// - Parameter media: settings chosen when starting this download (video
    ///   quality, compression); `nil` uses the archive's defaults.
    func startSync(media: MediaPreferences? = nil) {
        guard workTask == nil, let plan else { return }
        cancellation.reset()
        runState = .running
        phase = .discovering
        progressFraction = 0
        bytesDownloaded = 0
        meter.reset()
        throughputLabel = nil
        lastError = nil
        workTask = Task { [self, cancellation] in
            defer { self.workTask = nil; self.drainPending() }
            do {
                let result = try await engine.run(plan: plan, cancellation: cancellation, media: media)
                self.lastRun = result
                self.phase = .done
                self.progressFraction = 1
                self.runState = .finished
                self.markAllCoursesFinished(cancelled: result.wasCancelled)
                if !result.wasCancelled { self.onSyncFinished?() }
            } catch is CancellationError {
                self.runState = .idle
            } catch {
                self.fail(error)
            }
        }
    }

    /// Ordered download queue. Courses asked for while a run is already in
    /// flight land here (deduplicated, order preserved) and start — one course
    /// at a time — the moment the current run ends. The user can reorder or
    /// drop entries before they run.
    @ObservationIgnored private var pendingCourseIDs: [Int] = []
    /// View-facing snapshot of the queue (id + resolved name), in run order.
    private(set) var queuedCourses: [CourseSyncStatus] = []
    var queuedCourseCount: Int { pendingCourseIDs.count }

    private func publishQueue() {
        queuedCourses = pendingCourseIDs.map {
            CourseSyncStatus(courseCanvasID: $0, courseName: name(for: $0), stage: .waiting)
        }
    }

    /// Reorder a queued course (drag-and-drop from the queue list).
    func moveQueued(fromOffsets: IndexSet, toOffset: Int) {
        pendingCourseIDs.move(fromOffsets: fromOffsets, toOffset: toOffset)
        publishQueue()
    }

    /// Drop a course from the queue before it runs.
    func removeQueued(_ courseCanvasID: Int) {
        pendingCourseIDs.removeAll { $0 == courseCanvasID }
        perCourse[courseCanvasID] = nil
        publishQueue()
    }

    /// Discover + plan + run for the given courses, skipping the interactive
    /// review. When idle, the whole batch runs now (courses fan out inside one
    /// engine run). When a run is already active, the courses are appended to
    /// the queue and run one at a time as it drains.
    func quickSync(courseCanvasIDs: [Int]) {
        let ids = courseCanvasIDs
        guard !ids.isEmpty else { return }

        if workTask != nil {
            for id in ids where !pendingCourseIDs.contains(id) {
                pendingCourseIDs.append(id)
                if perCourse[id] == nil {
                    perCourse[id] = CourseSyncStatus(courseCanvasID: id, courseName: name(for: id), stage: .waiting)
                }
            }
            publishQueue()
            return
        }

        cancellation.reset()
        // Straight into the running view — no silent "planning" gap. Building
        // the plan is itself a full course crawl (can take a minute on a slow
        // link); surfacing it as a live phase with a Cancel button beats a
        // dead spinner.
        runState = .running
        phase = .discovering
        progressFraction = 0
        bytesDownloaded = 0
        meter.reset()
        throughputLabel = nil
        lastError = nil
        seedPerCourse(fromIDs: courseCanvasIDs)
        workTask = Task { [self, cancellation] in
            defer { self.workTask = nil; self.drainPending() }
            do {
                self.phase = .fetchingMetadata
                let plan = try await engine.plan(courseCanvasIDs: courseCanvasIDs)
                self.plan = plan
                self.currentPlan = SyncPlanSummary(plan)
                self.seedPerCourse(from: plan)
                self.phase = .fetchingMetadata
                let result = try await engine.run(plan: plan, cancellation: cancellation, media: nil)
                self.lastRun = result
                self.phase = .done
                self.progressFraction = 1
                self.runState = .finished
                self.markAllCoursesFinished(cancelled: result.wasCancelled)
                if !result.wasCancelled { self.onSyncFinished?() }
            } catch is CancellationError {
                self.runState = .idle
            } catch {
                self.fail(error)
            }
        }
    }

    /// Put every given course on the download list as its own entry: the first
    /// starts now (when idle), the rest queue behind it and run one at a time.
    /// Order preserved; already-queued / already-running courses are skipped.
    func syncAll(courseCanvasIDs: [Int]) {
        for id in courseCanvasIDs {
            if pendingCourseIDs.contains(id) { continue }
            if perCourse[id]?.stage == .active { continue }
            quickSync(courseCanvasIDs: [id])
        }
    }

    /// Start the next queued course now that the previous run has ended —
    /// one at a time, so the queue order the user set is honored.
    private func drainPending() {
        guard workTask == nil, !pendingCourseIDs.isEmpty else { return }
        let next = pendingCourseIDs.removeFirst()
        publishQueue()
        quickSync(courseCanvasIDs: [next])
    }

    func cancel() {
        pendingCourseIDs.removeAll()
        publishQueue()
        cancellation.cancel()
        workTask?.cancel()
    }

    // MARK: Pause / resume

    /// Courses a pause stopped, kept across launches so Resume works after a quit.
    private(set) var pausedCourseIDs: [Int] = UserDefaults.standard.array(forKey: SyncCoordinator.pausedKey) as? [Int] ?? []
    static let pausedKey = "sync.pausedCourseIDs"

    /// Stop after the current request and remember every unfinished course.
    /// Nothing saved is lost: a sync only redoes what's new, and a half-saved
    /// lecture video carries on from where it stopped.
    func pause() {
        guard isBusy else { return }
        let unfinished = perCourse.values.filter { $0.stage == .active || $0.stage == .waiting }
            .map(\.courseCanvasID).sorted()
        pausedCourseIDs = Self.merge(unfinished, pendingCourseIDs, into: pausedCourseIDs)
        UserDefaults.standard.set(pausedCourseIDs, forKey: Self.pausedKey)
        cancel()
    }

    func resume() {
        let ids = pausedCourseIDs
        pausedCourseIDs = []
        UserDefaults.standard.removeObject(forKey: Self.pausedKey)
        syncAll(courseCanvasIDs: ids)
    }

    /// `existing` then `new` lists in order, each id once.
    nonisolated static func merge(_ lists: [Int]..., into existing: [Int]) -> [Int] {
        var out = existing
        for id in lists.joined() where !out.contains(id) { out.append(id) }
        return out
    }

    /// Reconcile every downloaded asset against what's actually on disk —
    /// doesn't touch Canvas at all, just checks local file integrity. Anything
    /// missing/corrupted is reset to `.planned` so the *next* sync re-fetches
    /// just that file, without a full redownload.
    func verifyArchive() {
        guard workTask == nil, !isVerifying else { return }
        isVerifying = true
        lastVerifyError = nil
        lastVerifyResetCount = nil
        Task { [self] in
            defer { self.isVerifying = false }
            do {
                self.lastVerifyResetCount = try await engine.verifyOnDisk()
            } catch {
                self.lastVerifyError = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            }
        }
    }

    func reset() {
        guard workTask == nil else { return }
        runState = .idle
        phase = nil
        progressFraction = 0
        currentPlan = nil
        plan = nil
        perCourse.removeAll()
        pendingCourseIDs.removeAll()
        publishQueue()
        lastError = nil
    }

    // MARK: SyncProgressReporting

    /// Called by the engine on its own executor; hop to the main actor to mutate
    /// observable state.
    nonisolated func report(_ progress: SyncProgress) async {
        await MainActor.run { self.apply(progress) }
    }

    // MARK: Private

    private func apply(_ progress: SyncProgress) {
        phase = progress.phase

        if let cid = progress.courseCanvasID {
            var status = perCourse[cid] ?? CourseSyncStatus(courseCanvasID: cid, courseName: name(for: cid))
            status.stage = progress.phase == .done ? .done : .active
            status.phase = progress.phase
            status.detail = progress.detail
            status.unitsCompleted = progress.unitsCompleted
            status.unitsTotal = progress.unitsTotal
            status.bytesDownloaded = max(status.bytesDownloaded, progress.bytesDownloaded)
            perCourse[cid] = status
            bytesDownloaded = perCourse.values.reduce(0) { $0 + $1.bytesDownloaded }
        } else {
            bytesDownloaded = max(bytesDownloaded, progress.bytesDownloaded)
        }

        // Aggregate fraction across all courses in the plan.
        let statuses = perCourse.values
        if !statuses.isEmpty {
            progressFraction = statuses.map(\.fraction).reduce(0, +) / Double(statuses.count)
        }
        if progress.phase == .done {
            meter.reset()
            throughputLabel = nil
        } else {
            meter.record(bytes: bytesDownloaded, fraction: progressFraction)
            throughputLabel = meter.label
        }
    }

    private func seedPerCourse(from plan: SyncPlan) {
        perCourse = Dictionary(uniqueKeysWithValues: plan.lines.map { line in
            (line.courseCanvasID,
             CourseSyncStatus(courseCanvasID: line.courseCanvasID,
                              courseName: line.courseName,
                              unitsTotal: line.newItems + line.updatedItems))
        })
    }

    /// Placeholder rows so the running view isn't blank while the plan (a full
    /// course crawl) is still in flight. Names come from discovery when known.
    private func seedPerCourse(fromIDs ids: [Int]) {
        perCourse = Dictionary(uniqueKeysWithValues: ids.map { id in
            (id, CourseSyncStatus(courseCanvasID: id, courseName: name(for: id), stage: .active))
        })
    }

    private func markAllCoursesFinished(cancelled: Bool) {
        for key in perCourse.keys {
            perCourse[key]?.stage = cancelled ? .failed : .done
        }
    }

    private func name(for canvasID: Int) -> String {
        discoveredCourses.first { $0.canvasID == canvasID }?.name
            ?? currentPlan?.lines.first { $0.courseCanvasID == canvasID }?.courseName
            ?? "Course \(canvasID)"
    }

    private func fail(_ error: Error) {
        let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        lastError = message
        runState = .failed(message)
    }
}
