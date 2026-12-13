import Foundation
import Testing
@testable import EhSpider

/// 重放后台慢页、并发进度和恢复，不请求真实图片。
@MainActor @Suite struct BackgroundDownloadTests {
    private func settings() -> LoaderSettings {
        var settings = LoaderSettings(workerCount: 1, preloadCount: 0)
        settings.idleTimeout = .milliseconds(150)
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
        provider.imageHook = { _, _, progress in
            for received in 1...9 {
                try await Task.sleep(for: .milliseconds(35))
                progress?(Int64(received), 12)
            }
        }
        let dm = try manager([provider], dirs)
        dm.startDownload(galleryInfo(), label: nil)
        dm.enterBackground()
        #expect(await eventually { dm.partialPageProgress > 0 && dm.partialPageProgress < 1 })
        #expect(await eventually { dm.isIdle })
        #expect(dm.downloadState(100) == DownloadInfo.stateFinish)
        #expect(provider.with { $0.downloads } == [0])
    }

    @Test func repeatedByteCountDoesNotExtendDeadline() async throws {
        let timer = PageTransfer(timeout: .milliseconds(120))
        await #expect(throws: PageTransfer.Stalled.self) {
            try await timer.run {
                for _ in 0..<25 {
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
}
