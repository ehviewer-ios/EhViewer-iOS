import Foundation
import Testing
@testable import EhSpider

/// 重放后台慢页、并发进度和恢复，不请求真实图片。
@MainActor @Suite struct BackgroundDownloadTests {
    private func settings() -> LoaderSettings {
        var settings = LoaderSettings(workerCount: 1, preloadCount: 0)
        settings.idleTimeout = .milliseconds(250)
        settings.retryRoundDelays = []
        settings.transientRetryDelay = .zero
        return settings
    }

    private func manager(_ providers: [FakeProvider], _ dirs: TestDirs,
                         logs: LockedBox<[String]> = LockedBox([])) throws -> DownloadManager {
        let db = try EhDatabase.inMemory()
        var env = dirs.environment(MultiProvider(providers), database: db, settings: settings())
        env.diagnostics = { line in logs.withLock { $0.append(line) } }
        return DownloadManager(database: db, registry: GalleryLoaderRegistry(environment: env),
                               location: env.location, spiderInfoCache: env.spiderInfoCache)
    }

    @Test func stalledPageRetriesAfterOtherPages() async throws {
        let dirs = TestDirs()
        defer { dirs.cleanup() }
        let logs = LockedBox<[String]>([])
        let provider = FakeProvider(pages: 58, perPage: 58)
        let first = LockedBox(true)
        provider.imageHook = { index, url, progress in
            guard index == 53, first.withLock({ old in defer { old = false }; return old }) else { return }
            try Data([1, 2]).write(to: url)
            progress?(2, 12)
            try await Task.sleep(for: .seconds(4))
        }
        let dm = try manager([provider], dirs, logs: logs)
        dm.startDownload(galleryInfo(), label: nil)
        dm.enterBackground()
        try #require(await eventually { dm.isIdle })
        #expect(dm.downloadState(100) == DownloadInfo.stateFinish)
        #expect(provider.with { $0.downloads } == Array(0..<58) + [53])
        #expect(provider.with { $0.maxConcurrent } == 1)
        #expect(provider.with { $0.htmlURLs }.contains { $0.contains("&nl=") || $0.contains("?nl=") })
        #expect(logs.get.contains { $0.contains("第 54 页") && $0.contains("无数据超时") && $0.contains("2 B") })
        #expect(logs.get.contains { $0.contains("第 54 页") && $0.contains("2/5") })
        #expect(!logs.get.contains { $0.contains("https://") || $0.contains("nlkey") })
        #expect(try FileManager.default.contentsOfDirectory(atPath: dirs.temp.path).isEmpty)
        let folder = try #require(dm.downloadDirectory(for: 100))
        let image = try #require(SpiderNaming.findImageFile(in: folder, index: 53))
        #expect(try Data(contentsOf: image) == FakeProvider.imageData(53))
    }

    @Test func increasingBytesExtendDeadline() async throws {
        let dirs = TestDirs()
        defer { dirs.cleanup() }
        let provider = FakeProvider(pages: 1)
        let observed = LockedBox(false)
        provider.imageHook = { _, _, progress in
            let started = ContinuousClock.now
            var received: Int64 = 0
            // 持续推送递增字节直到既超过 idleTimeout（250ms），又被测试观测到中间进度，避免高负载下下载先结束。
            while ContinuousClock.now < started + .seconds(5) {
                received += 1
                progress?(received, 10_000)
                if ContinuousClock.now >= started + .milliseconds(450), observed.get { break }
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        let dm = try manager([provider], dirs)
        dm.startDownload(galleryInfo(), label: nil)
        dm.enterBackground()
        let sawPartial = await eventually { dm.partialPageProgress > 0 && dm.partialPageProgress < 1 }
        observed.withLock { $0 = true }
        #expect(sawPartial)
        #expect(await eventually { dm.isIdle })
        #expect(dm.downloadState(100) == DownloadInfo.stateFinish)
        #expect(provider.with { $0.downloads } == [0])
    }

    @Test func repeatedByteCountDoesNotExtendDeadline() async throws {
        let timer = PageTransfer(timeout: .milliseconds(120))
        await #expect(throws: PageTransfer.Stalled.self) {
            try await timer.run {
                for _ in 0..<100 {
                    timer.received(1)
                    try await Task.sleep(for: .milliseconds(20))
                }
            }
        }
        #expect(LoaderSettings().downloadIdleLimit == .seconds(12))
        #expect(LoaderSettings(downloadTimeout: 30).downloadIdleLimit == .seconds(30))
    }

    @Test func deferredPageDoesNotResetRetryBudget() async throws {
        let dirs = TestDirs()
        defer { dirs.cleanup() }
        let provider = FakeProvider(pages: 3)
        provider.downloadFailures = [0: 100]
        let dm = try manager([provider], dirs)
        dm.startDownload(galleryInfo(), label: nil)
        #expect(await eventually { dm.isIdle })
        #expect(dm.downloadState(100) == DownloadInfo.stateFailed)
        #expect(provider.with { $0.downloads } == [0, 1, 2] + Array(repeating: 0, count: GalleryLoader.maxAttempts - 1))
        #expect(dm.downloadInfo(100)?.legacy == 1)
    }

    @Test func lastMissingPageYieldsToNextGalleryOnlyOnce() async throws {
        let dirs = TestDirs()
        defer { dirs.cleanup() }
        let order = LockedBox<[Int64]>([])
        let a = FakeProvider(gid: 1, pages: 2)
        let b = FakeProvider(gid: 2, pages: 1)
        for provider in [a, b] {
            let gid = provider.gid
            provider.imageHook = { index, _, _ in
                if gid == 1 && index == 0 { return }
                let attempts = order.withLock { all in all.append(gid); return all.filter { $0 == gid }.count }
                if attempts <= 2 { try await Task.sleep(for: .seconds(4)) }
            }
        }
        let dm = try manager([a, b], dirs)
        dm.startDownload(galleryInfo(1), label: nil)
        dm.startDownload(galleryInfo(2), label: nil)
        dm.enterBackground()
        try #require(await eventually { dm.isIdle })
        #expect(order.get == [1, 2, 1, 1, 2, 2])
        #expect(a.with { $0.downloads }.filter { $0 == 0 }.count == 1)
        #expect(dm.downloadState(1) == DownloadInfo.stateFinish)
        #expect(dm.downloadState(2) == DownloadInfo.stateFinish)
    }

    @Test func lastMissingPageKeepsNodeAndAttemptAfterYield() async throws {
        let dirs = TestDirs()
        defer { dirs.cleanup() }
        let logs = LockedBox<[String]>([])
        let a = FakeProvider(gid: 1, pages: 44, perPage: 44)
        let b = FakeProvider(gid: 2, pages: 1)
        let gate = AsyncGate()
        let first = LockedBox(true)
        a.imageHook = { index, _, _ in
            guard index == 3, first.withLock({ old in defer { old = false }; return old }) else { return }
            await gate.wait()
            throw URLError(.timedOut)
        }
        let dm = try manager([a, b], dirs, logs: logs)
        await dm.registry.updateEnvironment {
            $0.settings.workerCount = 2
            $0.settings.downloadTimeout = 30
        }
        dm.startDownload(galleryInfo(1), label: nil)
        dm.startDownload(galleryInfo(2), label: nil)
        dm.enterBackground()
        let onlyFourthPageMissing = await eventually { dm.downloadInfo(1)?.finished == 43 }
        await gate.release()
        try #require(onlyFourthPageMissing)
        try #require(await eventually { dm.isIdle })
        #expect(dm.downloadState(1) == DownloadInfo.stateFinish)
        #expect(dm.downloadState(2) == DownloadInfo.stateFinish)
        #expect(a.with { $0.downloads.sorted() } == (Array(0..<44) + [3]).sorted())
        #expect(a.with { $0.htmlURLs.last?.hasSuffix("/1-4?nl=apikey3") } == true)
        #expect(logs.get.contains { $0.contains("第 4 页等待超时，画廊移至队尾") })
        #expect(logs.get.contains { $0.contains("第 4 页 图片 2/5 收到响应") })
        #expect(!logs.get.contains { $0.contains("失败 0 页") || $0.contains("apikey3") })
    }

    @Test func yieldingDoesNotGrantExtraAttempts() async throws {
        let dirs = TestDirs()
        defer { dirs.cleanup() }
        let a = FakeProvider(gid: 1, pages: 1)
        let b = FakeProvider(gid: 2, pages: 1)
        a.imageHook = { _, _, _ in throw URLError(.timedOut) }
        let dm = try manager([a, b], dirs)
        dm.startDownload(galleryInfo(1), label: nil)
        dm.startDownload(galleryInfo(2), label: nil)
        try #require(await eventually { dm.isIdle })
        #expect(dm.downloadState(1) == DownloadInfo.stateFailed)
        #expect(dm.downloadState(2) == DownloadInfo.stateFinish)
        #expect(a.with { $0.downloads.count } == GalleryLoader.maxAttempts)
        #expect(a.with { $0.htmlURLs.last?.hasSuffix("?nl=nlkey1&nl=nlkey2&nl=nlkey3&nl=nlkey4") } == true)
    }

    @Test func stoppingYieldedGalleryClearsRetryState() async throws {
        let dirs = TestDirs()
        defer { dirs.cleanup() }
        let a = FakeProvider(gid: 1, pages: 1)
        let b = FakeProvider(gid: 2, pages: 1)
        let first = LockedBox(true)
        a.imageHook = { _, _, _ in
            if first.withLock({ old in defer { old = false }; return old }) { throw URLError(.timedOut) }
        }
        let gate = AsyncGate()
        b.gate = gate
        let dm = try manager([a, b], dirs)
        // b 通过 gate 暂挂直到校验完让位状态，避免短 idleTimeout 在 gate 放行前误触发超时。
        await dm.registry.updateEnvironment { $0.settings.downloadTimeout = 10 }
        dm.startDownload(galleryInfo(1), label: nil)
        dm.startDownload(galleryInfo(2), label: nil)
        let yielded = await eventually { dm.currentGid == 2 && dm.waitList == [1] }
        dm.stopDownload(1)
        dm.startDownload(galleryInfo(1), label: nil)
        await gate.release()
        try #require(yielded)
        try #require(await eventually { dm.isIdle })
        #expect(dm.downloadState(1) == DownloadInfo.stateFinish)
        let urls = a.with { $0.htmlURLs }
        #expect(urls.count == 2 && urls.first == urls.last)
    }

    @Test func delayedGrantResumesWithoutForegroundOrStoppedItems() async throws {
        let dirs = TestDirs()
        defer { dirs.cleanup() }
        let a = FakeProvider(gid: 1, pages: 2)
        let b = FakeProvider(gid: 2, pages: 1)
        let entered = LockedBox(false)
        a.imageHook = { index, _, _ in
            if index == 1 && entered.withLock({ seen in defer { seen = true }; return !seen }) {
                try await Task.sleep(for: .seconds(4))
            }
        }
        let dm = try manager([a, b], dirs)
        // 本测试验证后台时间到期后的暂停与恢复，避免短 idleTimeout 在等待进入 imageHook 期间抢先触发让位。
        await dm.registry.updateEnvironment { $0.settings.downloadTimeout = 10 }
        dm.startDownload(galleryInfo(1), label: nil)
        dm.startDownload(galleryInfo(2), label: nil)
        dm.enterBackground()
        try #require(await eventually { entered.get })
        dm.backgroundTimeWillExpire()
        dm.backgroundTimeWillExpire()
        #expect(dm.waitList == [1, 2])
        dm.stopDownload(2)
        dm.resumeSuspendedQueue()
        dm.resumeSuspendedQueue()
        #expect(dm.currentGid == 1 && dm.isInBackground && !dm.isSuspended)
        #expect(await eventually { dm.isIdle })
        #expect(a.with { $0.downloads } == [0, 1, 1])
        #expect(b.with { $0.downloads }.isEmpty)
        #expect(dm.downloadState(1) == DownloadInfo.stateFinish)
    }

    @Test func queueCheckpointPrecedesSystemExpiration() async throws {
        let gate = AsyncGate()
        let pages = [71, 72, 73].map { FakeProvider(gid: Int64($0), pages: 1) }
        for page in pages { page.gate = gate }
        let f = try DownloadManagerTests.Fixture(pages)
        defer { f.dirs.cleanup() }
        let m = f.manager
        for id: Int64 in [71, 72, 73] { m.startDownload(galleryInfo(id), label: nil) }
        m.enterBackground()
        m.stopDownload(72)
        // 即使没有收到 expirationHandler，也应恢复下载顺序，并以数据库中的手动停止状态为准。
        let fresh = DownloadManager(database: f.db, registry: GalleryLoaderRegistry(environment: await f.registry.environment),
                                    location: m.location, spiderInfoCache: m.spiderInfoCache, restorePending: true)
        #expect(fresh.currentGid == 71 && fresh.waitList == [73])
        #expect(fresh.downloadState(72) == DownloadInfo.stateNone)
        m.backgroundTimeWillExpire()
        await gate.release()
        #expect(await eventually { fresh.isIdle })
        #expect(fresh.downloadState(71) == DownloadInfo.stateFinish)
        #expect(fresh.downloadState(73) == DownloadInfo.stateFinish)
    }

    @Test func diagnosticsExcludePayloadAndAddresses() async throws {
        let dirs = TestDirs()
        defer { dirs.cleanup() }
        let logs = LockedBox<[String]>([])
        let provider = FakeProvider(pages: 2)
        provider.pageErrors[0] = [EhError.network("https://example.org/secret-token")]
        let dm = try manager([provider], dirs, logs: logs)
        dm.startDownload(galleryInfo(title: "secret-title"), label: nil)
        try #require(await eventually { dm.isIdle })
        #expect(dm.downloadState(100) == DownloadInfo.stateFinish)
        #expect(logs.get.contains { $0.contains("网络错误") && $0.contains("ms") })
        #expect(!logs.get.contains { $0.contains("secret") || $0.contains("example.org") })
        #expect(PageTransfer.isTimeout(URLError(.timedOut)))
        #expect(PageTransfer.isTimeout(EhError.network(EhTransportError.timedOut.description)))
        #expect(!PageTransfer.isTimeout(CancellationError()))
    }

    @Test func multipleDeferredPagesCompleteWithBoundedConcurrency() async throws {
        let dirs = TestDirs()
        defer { dirs.cleanup() }
        let provider = FakeProvider(pages: 20)
        provider.downloadFailures = [0: 1, 1: 1, 2: 2, 3: 1]
        provider.imageDelay = .milliseconds(8)
        var config = settings()
        config.workerCount = 3
        let registry = GalleryLoaderRegistry(environment: dirs.environment(provider, settings: config))
        let (loader, events) = await registry.obtainWithEvents(galleryInfo(), mode: .download)
        let result = try #require(await collect(events) { e, _ in
            if case .finished(_, true) = e { return true }
            return false
        })
        #expect(loadedCount(result) == 20)
        #expect(provider.with { $0.downloads.count } == 25)
        #expect(provider.with { $0.maxConcurrent } <= 3)
        #expect(!result.contains { if case .pageFailed = $0 { return true }; return false })
        await registry.release(loader, mode: .download)
    }

    @Test func byteFractionsIgnoreUnknownTotalsAndResetAfterRetries() {
        let speed = SpeedReminder()
        speed.onDownload(index: 0, contentLength: 200, receivedSize: 100)
        speed.onDownload(index: 1, contentLength: 400, receivedSize: 100)
        speed.onDownload(index: 2, contentLength: -1, receivedSize: 999)
        #expect(speed.partialPageProgress == 0.75 && speed.receivedBytes == 1199)
        for _ in 0..<5 { _ = speed.tick(seconds: 1, total: 3, downloaded: 0) }
        #expect(speed.partialPageProgress == 0.75)
        speed.onDownload(index: 1, contentLength: -1, receivedSize: 0)
        #expect(speed.partialPageProgress == 0.5)
        speed.onDone(index: 0)
        #expect(speed.partialPageProgress == 0)
        speed.reset()
        #expect(speed.receivedBytes == 0)
    }

    @Test func queueKeepsKnownPageCountsUntilLoaderCorrectsThem() async throws {
        let dirs = TestDirs()
        defer { dirs.cleanup() }
        let dm = try manager([FakeProvider(gid: 1, pages: 2), FakeProvider(gid: 2, pages: 3)], dirs)
        var first = galleryInfo(1)
        first.pages = 20
        var next = galleryInfo(2)
        next.pages = 120
        dm.startDownload(first, label: nil)
        dm.startDownload(next, label: nil)
        dm.reloadFromDatabase()
        #expect(dm.downloadInfo(1)?.total == 20)
        #expect(dm.downloadInfo(2)?.total == 120)
        #expect(dm.waitList == [2])
        try #require(await eventually { dm.isIdle })
        #expect(dm.downloadInfo(1)?.total == 2)
        #expect(dm.downloadInfo(2)?.total == 3)
    }

    @Test func liveProgressTracksCurrentQueueWhenAddingGalleries() {
        var progress = DownloadTaskProgress()
        let system = Progress(totalUnitCount: DownloadTaskProgress.totalUnits)
        // 第一批接近完成时连续追加画廊，系统进度应跟随队列从 93% 回到 33%、31%。
        let samples: [(Int64, Int64, Double)] = [
            (93, 100, 0.93), (99, 300, 0.33), (124, 400, 0.31),
            (185, 500, 0.37), (240, 500, 0.48)
        ]
        for (processed, total, expected) in samples {
            progress.update(processed: processed, total: total)
            system.completedUnitCount = progress.completedUnits
            #expect(progress.fraction == expected)
            #expect(abs(system.fractionCompleted - expected) < 1e-9)
            #expect(!system.isFinished)
        }
    }

    @Test func systemProgressRecalculatesWhenPageCountChanges() {
        var progress = DownloadTaskProgress()
        progress.update(processed: 940, total: 1000)
        #expect(progress.completedUnits == DownloadTaskProgress.totalUnits * 94 / 100)
        // 真实页数替换估计值，即使没有新页完成，也应立即修正进度。
        progress.update(processed: 940, total: 1220)
        #expect(progress.fraction == 940.0 / 1220)
        progress.update(processed: 940, total: 1000)
        #expect(progress.completedUnits == DownloadTaskProgress.totalUnits * 94 / 100)
        progress.update(processed: 940, total: 1220)
        for page in 941..<1220 {
            let previous = progress.completedUnits
            progress.update(processed: Int64(page), total: 1220)
            #expect(progress.completedUnits > previous)
            #expect(progress.completedUnits < DownloadTaskProgress.totalUnits)
        }
        let last = progress.completedUnits
        for _ in 0..<30 { progress.update(processed: 1219, total: 1220) }
        #expect(progress.completedUnits == last)
    }

    @Test func liveProgressDoesNotDoubleCountRetriedWork() {
        var progress = DownloadTaskProgress()
        progress.update(processed: 9, total: 30)
        let original = progress.completedUnits
        progress.update(processed: 10, total: 30)
        let afterFailure = progress.completedUnits
        progress.update(processed: 11, total: 30)
        #expect(progress.completedUnits > afterFailure)
        for _ in 0..<10 {
            progress.update(processed: 8, total: 30)
            #expect(progress.completedUnits < original)
            progress.update(processed: 9, total: 30)
            #expect(progress.completedUnits == original)
        }
    }

    @Test func liveProgressReservesCompletionAndHandlesEmptyQueue() {
        var progress = DownloadTaskProgress()
        #expect(progress.completedUnits == 0)
        progress.update(processed: 30, total: 30)
        #expect(progress.completedUnits == DownloadTaskProgress.totalUnits - 1)
        progress.update(processed: 31, total: 30)
        #expect(progress.completedUnits == DownloadTaskProgress.totalUnits - 1)
        progress.update(processed: 0, total: 0)
        #expect(progress.completedUnits == 0)
    }

    @Test func recoveryShowsOnlyCurrentWork() {
        var item = DownloadInfo(gid: 12, title: "secret", state: DownloadInfo.stateDownload)
        item.finished = 4
        item.total = 44
        #expect(DownloadTaskProgress.recoveryDescription(current: item, waiting: 2, hasArchives: false)
                == "当前 4/44 页 · 2 个画廊等待中")
        item.finished = 5
        #expect(DownloadTaskProgress.recoveryDescription(current: item, waiting: 0, hasArchives: false)
                == "当前 5/44 页")
        item.state = DownloadInfo.stateFailed
        #expect(DownloadTaskProgress.recoveryDescription(current: item, waiting: 0, hasArchives: true)
                == "正在处理归档")
        #expect(DownloadTaskProgress.recoveryDescription(current: nil, waiting: 0, hasArchives: false) == nil)
    }
}
