import Foundation
import EhCore

/// 外部打开链接：ehviewer://、站点链接、从“文件”App 打开的 zip
extension AppModel {
    static func isValidGalleryToken(_ token: String) -> Bool {
        token.count == 10 && token.unicodeScalars.allSatisfy { scalar in
            (scalar >= "0" && scalar <= "9") || (scalar >= "a" && scalar <= "f") || (scalar >= "A" && scalar <= "F")
        }
    }

    func handleOpenURL(_ url: URL) {
        lock.enforceGracePeriodIfNeeded()
        if lock.isLocked {
            pendingOpenURL = url
            return
        }
        if url.isFileURL {
            openExternalFile(url)
            return
        }
        var target = url.absoluteString
        if url.scheme?.lowercased() == "ehviewer" {
            // ehviewer://open?url=<站点链接>、ehviewer://g/<gid>/<token>
            if let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "url" })?.value {
                target = q
            } else if url.host?.lowercased() == "g" {
                let parts = url.pathComponents.filter { $0 != "/" }
                if parts.count >= 2, let gid = Int64(parts[0]), gid > 0, Self.isValidGalleryToken(parts[1]) {
                    readerRequest = nil
                    router.pendingRoute = .galleryToken(gid: gid, token: parts[1].lowercased())
                } else {
                    toast.showError("无法识别的链接")
                }
                return
            } else {
                toast.showError("无法识别的链接")
                return
            }
        }
        switch EhUrlRoute.parseEhUrl(target) {
        case let .galleryList(builder)?:
            readerRequest = nil
            router.pendingRoute = .list(builder, title: nil)
        case let .galleryDetail(gid, token)?:
            readerRequest = nil
            router.pendingRoute = .galleryToken(gid: gid, token: token)
        case let .galleryPage(gid, pToken, page)?:
            guard !resolvingPageURL else { return }
            resolvingPageURL = true
            toast.show("正在解析画廊链接…", systemImage: "link")
            Task {
                defer { resolvingPageURL = false }
                do {
                    let token = try await api.getGalleryToken(gid: gid, gtoken: pToken, page: page)
                    lock.enforceGracePeriodIfNeeded()
                    if lock.isLocked {
                        pendingOpenURL = url
                        return
                    }
                    readerRequest = nil
                    router.pendingRoute = .galleryToken(gid: gid, token: token)
                } catch {
                    toast.error(error)
                }
            }
        default:
            toast.showError("无法识别的链接")
        }
    }

    /// 从“文件”App 打开的归档：在后台复制到独立临时子目录后直接阅读（同时清理过期临时文件，避免影响已打开的归档）
    private func openExternalFile(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        guard ["zip", "cbz"].contains(ext) else {
            toast.showError("不支持的文件类型：\(ext)")
            return
        }
        let title = url.deletingPathExtension().lastPathComponent
        let baseDir = (directories.tempDir ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("external-open", isDirectory: true)
        if url.standardizedFileURL.path.hasPrefix(baseDir.standardizedFileURL.path + "/"),
           FileManager.default.fileExists(atPath: url.path) {
            openReader(ReaderRequest(source: .archive(url, title: title)))
            return
        }
        toast.show("正在准备文件…", systemImage: "doc.zipper")
        Task {
            do {
                let dest: URL = try await Task.detached(priority: .userInitiated) {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let fm = FileManager.default
                    try fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
                    // 清理超过 1 小时的旧临时归档，避免误删当前阅读器正打开的文件
                    let cutoff = Date().addingTimeInterval(-3600)
                    if let items = try? fm.contentsOfDirectory(at: baseDir, includingPropertiesForKeys: [.contentModificationDateKey]) {
                        for item in items {
                            let mod = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                            if mod < cutoff { try? fm.removeItem(at: item) }
                        }
                    }
                    let subDir = baseDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try fm.createDirectory(at: subDir, withIntermediateDirectories: true)
                    let safeTitle = title
                        .replacingOccurrences(of: "/", with: "_")
                        .replacingOccurrences(of: "\0", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let stem = safeTitle.isEmpty || safeTitle == "." || safeTitle == ".." ? UUID().uuidString : safeTitle
                    let dst = subDir.appendingPathComponent(stem + "." + ext)
                    try fm.copyItem(at: url, to: dst)
                    return dst
                }.value
                lock.enforceGracePeriodIfNeeded()
                if lock.isLocked {
                    pendingOpenURL = dest
                    return
                }
                openReader(ReaderRequest(source: .archive(dest, title: title)))
            } catch {
                toast.error(error)
            }
        }
    }
}
