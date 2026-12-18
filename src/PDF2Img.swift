import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PDFKit

// MARK: - Models & Helpers

enum OutputFormat: String {
    case jpg
    case png

    var fileExtension: String { rawValue }
    var uti: CFString {
        switch self {
        case .jpg: return "public.jpeg" as CFString
        case .png: return "public.png" as CFString
        }
    }
}

struct ConvertOptions {
    var format: OutputFormat = .jpg
    var scale: CGFloat = 3.5        // 3.5x = 252 DPI（超清锐利，适合发票/文字/印章）
    var jpegQuality: CGFloat = 0.94 // 高质量编码，消除文字与红章压缩噪点
    var maxPixelEdge: CGFloat = 8192
}

enum PDFTaskStatus {
    case converted(outputs: [URL], outputDir: URL?, pageCount: Int, totalBytes: Int64, elapsed: Double)
    case failed(error: String, elapsed: Double)
    case cancelled
}

struct PDFTaskOutcome {
    let src: URL
    let status: PDFTaskStatus
}

final class CancelToken {
    private let lock = NSLock()
    private var _cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _cancelled
    }

    func cancel() {
        lock.lock()
        _cancelled = true
        lock.unlock()
    }
}

func formatSize(_ bytes: Int64) -> String {
    if bytes < 1024 {
        return "\(bytes) B"
    }
    let kb = Double(bytes) / 1024.0
    if kb < 1024 {
        return kb < 100 ? String(format: "%.1f KB", kb) : String(format: "%.0f KB", kb)
    }
    let mb = kb / 1024.0
    return mb < 10 ? String(format: "%.2f MB", mb) : String(format: "%.1f MB", mb)
}

func fileSizeBytes(_ url: URL) -> Int64 {
    (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
}

// MARK: - Logging

final class Logger {
    private static let lock = NSLock()
    private static let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/pdf2img.log")
    private static let maxBytes = 200 * 1024
    private static let keepBytes = 100 * 1024

    static func append(_ lines: [String]) {
        guard !lines.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        let dir = logURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        if let attrs = try? fm.attributesOfItem(atPath: logURL.path),
           let sz = attrs[.size] as? Int,
           sz > maxBytes,
           let raw = try? Data(contentsOf: logURL) {
            var tail = raw.suffix(keepBytes)
            if let nl = tail.firstIndex(of: 0x0A) {
                let next = tail.index(after: nl)
                if next < tail.endIndex {
                    tail = tail[next...]
                }
            }
            try? Data(tail).write(to: logURL)
        }

        let payload = (lines.joined(separator: "\n") + "\n").data(using: .utf8) ?? Data()
        if fm.fileExists(atPath: logURL.path), let fh = try? FileHandle(forWritingTo: logURL) {
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: payload)
            try? fh.close()
        } else {
            try? payload.write(to: logURL)
        }
    }
}

// MARK: - PDF Rendering Engine

final class PDFConverterEngine {
    private static let pathLock = NSLock()

    static func pickUniqueFileURL(in dir: URL, stem: String, ext: String) -> URL {
        pathLock.lock()
        defer { pathLock.unlock() }
        let fm = FileManager.default
        let first = dir.appendingPathComponent("\(stem).\(ext)")
        if !fm.fileExists(atPath: first.path) {
            return first
        }
        var idx = 2
        while true {
            let cand = dir.appendingPathComponent("\(stem)_\(idx).\(ext)")
            if !fm.fileExists(atPath: cand.path) {
                return cand
            }
            idx += 1
        }
    }

    static func pickUniqueFolderURL(in dir: URL, stem: String) -> URL {
        pathLock.lock()
        defer { pathLock.unlock() }
        let fm = FileManager.default
        let first = dir.appendingPathComponent("\(stem)_图片", isDirectory: true)
        if !fm.fileExists(atPath: first.path) {
            try? fm.createDirectory(at: first, withIntermediateDirectories: true)
            return first
        }
        var idx = 2
        while true {
            let cand = dir.appendingPathComponent("\(stem)_图片_\(idx)", isDirectory: true)
            if !fm.fileExists(atPath: cand.path) {
                try? fm.createDirectory(at: cand, withIntermediateDirectories: true)
                return cand
            }
            idx += 1
        }
    }

    /// 将单个 PDFPage 按正确方向与白底渲染为位图并写入目标图片文件
    static func renderPage(
        _ page: PDFPage,
        to destURL: URL,
        options: ConvertOptions
    ) -> Int64? {
        return autoreleasepool {
            let cropBox = page.bounds(for: .cropBox)
            let rotation = ((page.rotation % 360) + 360) % 360
            let isSwapped = (rotation == 90 || rotation == 270)
            let rawW = isSwapped ? cropBox.height : cropBox.width
            let rawH = isSwapped ? cropBox.width : cropBox.height
            guard rawW > 0, rawH > 0 else { return nil }

            // 防止超大幅面图纸 OOM：自动按上限等比收口
            let desiredW = rawW * options.scale
            let desiredH = rawH * options.scale
            let maxEdge = max(desiredW, desiredH)
            let effectiveScale: CGFloat
            if maxEdge > options.maxPixelEdge {
                effectiveScale = options.scale * (options.maxPixelEdge / maxEdge)
            } else {
                effectiveScale = options.scale
            }

            let pixelW = max(1, Int((rawW * effectiveScale).rounded()))
            let pixelH = max(1, Int((rawH * effectiveScale).rounded()))

            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            guard let ctx = CGContext(
                data: nil,
                width: pixelW,
                height: pixelH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                return nil
            }

            // 填充纯白底色（避免透明 PDF 在 JPG 下发黑）
            ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: pixelW, height: pixelH))
            ctx.interpolationQuality = .high
            ctx.setShouldAntialias(true)
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldSmoothFonts(true)
            ctx.setAllowsFontSmoothing(true)
            ctx.setAllowsFontSubpixelPositioning(true)
            ctx.setShouldSubpixelPositionFonts(true)
            ctx.setAllowsFontSubpixelQuantization(true)
            ctx.setShouldSubpixelQuantizeFonts(true)

            // 使用 PDFPage 原生 transform(for:) 保证旋转、裁剪框偏移 100% 精准
            ctx.saveGState()
            ctx.scaleBy(x: CGFloat(pixelW) / rawW, y: CGFloat(pixelH) / rawH)
            let transform = page.transform(for: .cropBox)
            ctx.concatenate(transform)
            page.draw(with: .cropBox, to: ctx)
            ctx.restoreGState()

            guard let cgImage = ctx.makeImage() else { return nil }

            guard let dest = CGImageDestinationCreateWithURL(destURL as CFURL, options.format.uti, 1, nil) else {
                return nil
            }
            var props: [CFString: Any] = [
                kCGImagePropertyDPIWidth: 72.0 * effectiveScale,
                kCGImagePropertyDPIHeight: 72.0 * effectiveScale,
            ]
            if options.format == .jpg {
                props[kCGImageDestinationLossyCompressionQuality] = options.jpegQuality
            }
            CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { return nil }
            let sz = fileSizeBytes(destURL)
            return sz > 0 ? sz : nil
        }
    }

    static func convertOnePDF(
        srcURL: URL,
        options: ConvertOptions,
        cancel: CancelToken,
        onPageDone: ((Int, Int) -> Void)? = nil
    ) -> PDFTaskOutcome {
        let start = CFAbsoluteTimeGetCurrent()
        if cancel.isCancelled {
            return PDFTaskOutcome(src: srcURL, status: .cancelled)
        }

        guard let doc = PDFDocument(url: srcURL) else {
            return PDFTaskOutcome(src: srcURL, status: .failed(error: "无法读取 PDF 文件", elapsed: CFAbsoluteTimeGetCurrent() - start))
        }
        if doc.isLocked {
            return PDFTaskOutcome(src: srcURL, status: .failed(error: "PDF 已加密，无法直接转换", elapsed: CFAbsoluteTimeGetCurrent() - start))
        }
        let pageCount = doc.pageCount
        guard pageCount > 0 else {
            return PDFTaskOutcome(src: srcURL, status: .failed(error: "PDF 不包含有效页面", elapsed: CFAbsoluteTimeGetCurrent() - start))
        }

        let parentDir = srcURL.deletingLastPathComponent()
        let stem = srcURL.deletingPathExtension().lastPathComponent
        let ext = options.format.fileExtension

        // 单页 PDF：直接输出到原目录；多页 PDF：创建同名「原文件名_图片」子文件夹
        if pageCount == 1 {
            guard let page = doc.page(at: 0) else {
                return PDFTaskOutcome(src: srcURL, status: .failed(error: "无法解析第 1 页", elapsed: CFAbsoluteTimeGetCurrent() - start))
            }
            let outURL = pickUniqueFileURL(in: parentDir, stem: stem, ext: ext)
            guard let bytes = renderPage(page, to: outURL, options: options) else {
                try? FileManager.default.removeItem(at: outURL)
                return PDFTaskOutcome(src: srcURL, status: .failed(error: "页面渲染失败", elapsed: CFAbsoluteTimeGetCurrent() - start))
            }
            onPageDone?(1, 1)
            return PDFTaskOutcome(
                src: srcURL,
                status: .converted(outputs: [outURL], outputDir: nil, pageCount: 1, totalBytes: bytes, elapsed: CFAbsoluteTimeGetCurrent() - start)
            )
        }

        let outFolder = pickUniqueFolderURL(in: parentDir, stem: stem)
        let padWidth = max(2, String(pageCount).count)

        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4

        let lock = NSLock()
        var results = [URL?](repeating: nil, count: pageCount)
        var totalBytes: Int64 = 0
        var completedPages = 0
        var failedPages = 0

        for idx in 0..<pageCount {
            queue.addOperation {
                if cancel.isCancelled { return }
                // 每个线程独立打开轻量的 CGPDFDocument 或通过顺序/锁安全读取 PDFPage
                // 注意：PDFKit 的 PDFDocument 在跨线程并发 draw 时可能存在底层缓存竞争，
                // 因此每页通过独立 CGPDFDocument/PDFDocument 读取最稳妥零崩溃！
                guard let threadDoc = PDFDocument(url: srcURL),
                      let page = threadDoc.page(at: idx) else {
                    lock.lock()
                    failedPages += 1
                    completedPages += 1
                    let doneNow = completedPages
                    lock.unlock()
                    onPageDone?(doneNow, pageCount)
                    return
                }

                let fileName = String(format: "%0*d.%@", padWidth, idx + 1, ext)
                let outURL = outFolder.appendingPathComponent(fileName)
                if let sz = renderPage(page, to: outURL, options: options) {
                    lock.lock()
                    results[idx] = outURL
                    totalBytes += sz
                    completedPages += 1
                    let doneNow = completedPages
                    lock.unlock()
                    onPageDone?(doneNow, pageCount)
                } else {
                    try? FileManager.default.removeItem(at: outURL)
                    lock.lock()
                    failedPages += 1
                    completedPages += 1
                    let doneNow = completedPages
                    lock.unlock()
                    onPageDone?(doneNow, pageCount)
                }
            }
        }

        queue.waitUntilAllOperationsAreFinished()
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        if cancel.isCancelled {
            return PDFTaskOutcome(src: srcURL, status: .cancelled)
        }

        let validOutputs = results.compactMap { $0 }
        if validOutputs.isEmpty {
            try? FileManager.default.removeItem(at: outFolder)
            return PDFTaskOutcome(src: srcURL, status: .failed(error: "所有页面渲染失败", elapsed: elapsed))
        }

        if failedPages > 0 {
            return PDFTaskOutcome(
                src: srcURL,
                status: .converted(outputs: validOutputs, outputDir: outFolder, pageCount: validOutputs.count, totalBytes: totalBytes, elapsed: elapsed)
            )
        }

        return PDFTaskOutcome(
            src: srcURL,
            status: .converted(outputs: validOutputs, outputDir: outFolder, pageCount: validOutputs.count, totalBytes: totalBytes, elapsed: elapsed)
        )
    }
}

// MARK: - Summary & Logging

struct BatchSummary {
    let status: String // "ok" | "warn" | "error"
    let title: String
    let detail: String
    let footnote: String
    let revealPaths: [URL]
    let autoClose: Double
}

func finalizeOutcomes(
    outcomes: [PDFTaskOutcome],
    skipped: [URL],
    format: OutputFormat,
    totalElapsed: Double
) -> BatchSummary {
    let df = DateFormatter()
    df.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let nowStr = df.string(from: Date())

    var logLines: [String] = []
    var okItems: [(src: URL, outputs: [URL], outputDir: URL?, pages: Int, bytes: Int64, elapsed: Double)] = []
    var failures: [(src: URL, error: String, elapsed: Double)] = []

    for item in outcomes {
        switch item.status {
        case .cancelled:
            logLines.append("[\(nowStr)] CANCEL \(item.src.lastPathComponent)")
        case let .converted(outputs, outputDir, pages, bytes, elapsed):
            okItems.append((item.src, outputs, outputDir, pages, bytes, elapsed))
            let targetDesc = outputDir?.lastPathComponent ?? (outputs.first?.lastPathComponent ?? "")
            logLines.append(String(format: "[%@] OK %@ -> %@ (%d pages, %lld bytes, %.2fs)", nowStr, item.src.lastPathComponent, targetDesc, pages, bytes, elapsed))
        case let .failed(error, elapsed):
            failures.append((item.src, error, elapsed))
            logLines.append(String(format: "[%@] ERR %@: %@ (%.2fs)", nowStr, item.src.lastPathComponent, error, elapsed))
        }
    }
    for sp in skipped {
        logLines.append("[\(nowStr)] SKIP \(sp.lastPathComponent)")
    }
    Logger.append(logLines)

    let revealPaths: [URL] = okItems.compactMap { item in
        if let folder = item.outputDir { return folder }
        return item.outputs.first
    }
    let fmtLabel = format.rawValue.uppercased()

    if okItems.count == 1 && failures.isEmpty && skipped.isEmpty {
        let r = okItems[0]
        if r.pages == 1, let singleFile = r.outputs.first {
            return BatchSummary(
                status: "ok",
                title: "PDF 转图片完成",
                detail: "\(singleFile.lastPathComponent) · 1 页 · \(formatSize(r.bytes))",
                footnote: String(format: "纯本地离线（高清 %@）· 耗时 %.2fs", fmtLabel, r.elapsed),
                revealPaths: revealPaths,
                autoClose: 4.0
            )
        } else {
            let folderName = r.outputDir?.lastPathComponent ?? ""
            return BatchSummary(
                status: "ok",
                title: "PDF 转图片完成",
                detail: "共 \(r.pages) 页 → \(folderName)/ · \(formatSize(r.bytes))",
                footnote: String(format: "纯本地离线（高清 %@）· 耗时 %.2fs", fmtLabel, r.elapsed),
                revealPaths: revealPaths,
                autoClose: 4.5
            )
        }
    }

    if !okItems.isEmpty && failures.isEmpty && skipped.isEmpty {
        let totalPages = okItems.reduce(0) { $0 + $1.pages }
        let totalBytes = okItems.reduce(Int64(0)) { $0 + $1.bytes }
        return BatchSummary(
            status: "ok",
            title: "PDF 批量转换完成",
            detail: "成功 \(okItems.count) 份 PDF（共 \(totalPages) 页）· \(formatSize(totalBytes))",
            footnote: String(format: "纯本地离线（高清 %@）· 耗时 %.2fs", fmtLabel, totalElapsed),
            revealPaths: revealPaths,
            autoClose: 4.5
        )
    }

    if !okItems.isEmpty {
        let totalPages = okItems.reduce(0) { $0 + $1.pages }
        var parts = ["成功 \(okItems.count) 份（\(totalPages) 页）"]
        if !skipped.isEmpty { parts.append("跳过 \(skipped.count) 个") }
        if !failures.isEmpty { parts.append("失败 \(failures.count) 份（\(failures[0].error)）") }
        return BatchSummary(
            status: failures.isEmpty ? "ok" : "warn",
            title: failures.isEmpty ? "PDF 转图片完成" : "PDF 转图片完成（有失败）",
            detail: parts.joined(separator: "、"),
            footnote: String(format: "纯本地离线 · 耗时 %.2fs", totalElapsed),
            revealPaths: revealPaths,
            autoClose: failures.isEmpty ? 4.5 : 8.0
        )
    }

    let firstErr = failures.first?.error ?? "未知错误"
    return BatchSummary(
        status: "error",
        title: "PDF 转图片失败",
        detail: "失败 \(failures.count) 份：\(firstErr)",
        footnote: String(format: "纯本地离线 · 耗时 %.2fs", totalElapsed),
        revealPaths: [],
        autoClose: 8.0
    )
}

// MARK: - Native Glass HUD UI

final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class HUDVisualEffectView: NSVisualEffectView {
    var onMouseHoverChanged: ((Bool) -> Void)?
    private var trackingAreaRef: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onMouseHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onMouseHoverChanged?(false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        }
    }
}

final class CapsuleProgressTrack: NSView {
    private let fillView = NSView()
    private var progressValue: Double = 0.0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 3.0
        layer?.masksToBounds = true

        fillView.wantsLayer = true
        fillView.layer?.cornerRadius = 3.0
        addSubview(fillView)
        updateColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setProgress(_ value: Double) {
        progressValue = max(0.0, min(1.0, value))
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width * CGFloat(progressValue)
        fillView.frame = NSRect(x: 0, y: 0, width: max(progressValue > 0 ? 6 : 0, w), height: bounds.height)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
            self.fillView.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        }
    }
}

final class PDF2ImgHUDDelegate: NSObject, NSApplicationDelegate {
    private let validFiles: [URL]
    private let skippedFiles: [URL]
    private let options: ConvertOptions
    private let appIconURL: URL
    private let cancelToken = CancelToken()

    private var panel: HUDPanel!
    private var effectView: HUDVisualEffectView!
    private let iconView = NSImageView()
    private let badgeContainer = NSView()
    private let badgeImageView = NSImageView()

    private let titleLabel = NSTextField(labelWithString: "PDF 转图片中…")
    private let detailLabel = NSTextField(labelWithString: "准备渲染…")
    private let closeButton = NSButton()

    private let progressTrack = CapsuleProgressTrack()
    private let percentLabel = NSTextField(labelWithString: "0%")

    private let footnoteLabel = NSTextField(labelWithString: "")
    private let revealButton = NSButton(title: "在访达中显示", target: nil, action: nil)

    private var easeTimer: Timer?
    private var closeTimer: Timer?
    private var currentFraction: Double = 0.06
    private var targetFraction: Double = 0.85

    private var isDone = false
    private var isHovering = false
    private var isClosing = false
    private var revealURLs: [URL] = []

    init(validFiles: [URL], skippedFiles: [URL], options: ConvertOptions, appIconURL: URL) {
        self.validFiles = validFiles
        self.skippedFiles = skippedFiles
        self.options = options
        self.appIconURL = appIconURL
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupPanel()

        if validFiles.isEmpty {
            showDone(BatchSummary(
                status: "warn",
                title: "已跳过",
                detail: "未检测到有效的 PDF 文件",
                footnote: "已跳过 \(skippedFiles.count) 个文件",
                revealPaths: [],
                autoClose: 5.0
            ))
            return
        }

        startEasingTimer()
        startConversion()
    }

    private func resolveIconImage() -> NSImage? {
        if FileManager.default.fileExists(atPath: appIconURL.path),
           let img = NSImage(contentsOfFile: appIconURL.path) {
            return img
        }
        return NSImage(systemSymbolName: "doc.richtext", accessibilityDescription: "PDF 转图片")
    }

    private func setupPanel() {
        let width: CGFloat = 360
        let height: CGFloat = 94
        let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let vf = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let frame = NSRect(x: vf.maxX - width - 18, y: vf.maxY - height - 18, width: width, height: height)

        panel = HUDPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.alphaValue = 0.0

        effectView = HUDVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        effectView.material = .popover
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 14
        effectView.layer?.masksToBounds = true
        effectView.layer?.borderWidth = 0.5
        effectView.effectiveAppearance.performAsCurrentDrawingAppearance {
            self.effectView.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        }
        effectView.onMouseHoverChanged = { [weak self] hovering in
            self?.handleHoverChanged(hovering)
        }
        panel.contentView = effectView

        iconView.frame = NSRect(x: 16, y: (height - 44) / 2, width: 44, height: 44)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.image = resolveIconImage()
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = 10
        iconView.layer?.masksToBounds = true
        effectView.addSubview(iconView)

        badgeContainer.frame = NSRect(x: 45, y: 21, width: 18, height: 18)
        badgeContainer.wantsLayer = true
        badgeContainer.layer?.cornerRadius = 9
        badgeContainer.layer?.backgroundColor = NSColor.white.cgColor
        badgeContainer.isHidden = true
        badgeImageView.frame = NSRect(x: 1, y: 1, width: 16, height: 16)
        badgeImageView.imageScaling = .scaleProportionallyUpOrDown
        badgeContainer.addSubview(badgeImageView)
        effectView.addSubview(badgeContainer)

        let rightX: CGFloat = 72
        let rightWidth: CGFloat = width - rightX - 14

        closeButton.frame = NSRect(x: width - 30, y: height - 30, width: 20, height: 20)
        closeButton.isBordered = false
        closeButton.title = ""
        closeButton.bezelStyle = .regularSquare
        if let xImg = NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
            closeButton.image = xImg.withSymbolConfiguration(cfg)
        }
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        effectView.addSubview(closeButton)

        titleLabel.frame = NSRect(x: rightX, y: height - 32, width: rightWidth - 26, height: 20)
        titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.usesSingleLineMode = true
        effectView.addSubview(titleLabel)

        detailLabel.frame = NSRect(x: rightX, y: height - 54, width: rightWidth, height: 17)
        detailLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingMiddle
        detailLabel.usesSingleLineMode = true
        effectView.addSubview(detailLabel)

        progressTrack.frame = NSRect(x: rightX, y: 20, width: rightWidth - 40, height: 6)
        progressTrack.setProgress(currentFraction)
        effectView.addSubview(progressTrack)

        percentLabel.frame = NSRect(x: width - 50, y: 15, width: 36, height: 16)
        percentLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        percentLabel.textColor = .secondaryLabelColor
        percentLabel.alignment = .right
        effectView.addSubview(percentLabel)

        footnoteLabel.frame = NSRect(x: rightX, y: 15, width: rightWidth - 102, height: 16)
        footnoteLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        footnoteLabel.textColor = .tertiaryLabelColor
        footnoteLabel.lineBreakMode = .byTruncatingTail
        footnoteLabel.usesSingleLineMode = true
        footnoteLabel.isHidden = true
        effectView.addSubview(footnoteLabel)

        revealButton.frame = NSRect(x: width - 110, y: 12, width: 96, height: 22)
        revealButton.bezelStyle = .rounded
        revealButton.controlSize = .small
        revealButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        revealButton.target = self
        revealButton.action = #selector(revealClicked)
        revealButton.isHidden = true
        effectView.addSubview(revealButton)

        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = 1.0
        }
    }

    private func startEasingTimer() {
        easeTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            guard let self = self, !self.isDone else { return }
            if self.currentFraction < self.targetFraction {
                let remaining = self.targetFraction - self.currentFraction
                let step = max(0.006, remaining * 0.12)
                self.currentFraction = min(self.targetFraction, self.currentFraction + step)
                self.progressTrack.setProgress(self.currentFraction)
                self.percentLabel.stringValue = "\(Int((self.currentFraction * 100.0).rounded()))%"
            }
        }
    }

    private func startConversion() {
        let totalFiles = validFiles.count
        if totalFiles == 1 {
            titleLabel.stringValue = "PDF 转图片中…"
            detailLabel.stringValue = "\(validFiles[0].lastPathComponent) · 正在渲染…"
        } else {
            titleLabel.stringValue = "PDF 批量转换（0/\(totalFiles)）"
            detailLabel.stringValue = "共 \(totalFiles) 份 PDF · 准备渲染…"
        }
        currentFraction = 0.08
        targetFraction = 0.25
        progressTrack.setProgress(currentFraction)
        percentLabel.stringValue = "\(Int((currentFraction * 100.0).rounded()))%"

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let batchStart = CFAbsoluteTimeGetCurrent()
            var outcomes: [PDFTaskOutcome] = []

            for (fileIdx, url) in validFiles.enumerated() {
                if self.cancelToken.isCancelled { break }
                let outcome = PDFConverterEngine.convertOnePDF(
                    srcURL: url,
                    options: self.options,
                    cancel: self.cancelToken,
                    onPageDone: { pageDone, pageTotal in
                        guard !self.cancelToken.isCancelled else { return }
                        let fileBase = Double(fileIdx) / Double(totalFiles)
                        let fileSpan = 1.0 / Double(totalFiles)
                        let frac = max(0.08, min(0.98, fileBase + fileSpan * (Double(pageDone) / Double(max(1, pageTotal)))))
                        DispatchQueue.main.async {
                            guard !self.isDone else { return }
                            self.currentFraction = max(self.currentFraction, frac)
                            self.targetFraction = max(self.targetFraction, min(0.99, frac + 0.05))
                            self.progressTrack.setProgress(self.currentFraction)
                            self.percentLabel.stringValue = "\(Int((self.currentFraction * 100.0).rounded()))%"
                            if totalFiles == 1 {
                                self.titleLabel.stringValue = "PDF 转图片（\(pageDone)/\(pageTotal) 页）"
                                self.detailLabel.stringValue = url.lastPathComponent
                            } else {
                                self.titleLabel.stringValue = "PDF 批量转换（\(fileIdx + 1)/\(totalFiles)）"
                                self.detailLabel.stringValue = "\(url.lastPathComponent)（第 \(pageDone)/\(pageTotal) 页）"
                            }
                        }
                    }
                )
                outcomes.append(outcome)
            }

            let totalElapsed = CFAbsoluteTimeGetCurrent() - batchStart
            if self.cancelToken.isCancelled {
                _ = finalizeOutcomes(outcomes: outcomes, skipped: self.skippedFiles, format: self.options.format, totalElapsed: totalElapsed)
                return
            }

            let summary = finalizeOutcomes(outcomes: outcomes, skipped: self.skippedFiles, format: self.options.format, totalElapsed: totalElapsed)
            DispatchQueue.main.async {
                self.showDone(summary)
            }
        }
    }

    private func showDone(_ summary: BatchSummary) {
        isDone = true
        easeTimer?.invalidate()
        easeTimer = nil
        currentFraction = 1.0
        targetFraction = 1.0

        titleLabel.stringValue = summary.title
        detailLabel.stringValue = summary.detail

        progressTrack.isHidden = true
        percentLabel.isHidden = true

        footnoteLabel.stringValue = summary.footnote
        footnoteLabel.isHidden = false

        revealURLs = summary.revealPaths.filter { FileManager.default.fileExists(atPath: $0.path) }
        if revealURLs.isEmpty {
            revealButton.isHidden = true
            footnoteLabel.frame.size.width = 360 - 72 - 14
        } else {
            revealButton.isHidden = false
            footnoteLabel.frame.size.width = 360 - 72 - 14 - 102
        }

        applyStatusBadge(summary.status)

        if !isHovering {
            scheduleCloseTimer(after: max(0.5, summary.autoClose))
        }
    }

    private func applyStatusBadge(_ status: String) {
        let symbolName: String
        let color: NSColor
        switch status {
        case "warn":
            symbolName = "exclamationmark.circle.fill"
            color = .systemOrange
        case "error":
            symbolName = "xmark.circle.fill"
            color = .systemRed
        default:
            symbolName = "checkmark.circle.fill"
            color = .systemGreen
        }
        if let sym = NSImage(systemSymbolName: symbolName, accessibilityDescription: status) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
            badgeImageView.image = sym.withSymbolConfiguration(cfg)
            badgeImageView.contentTintColor = color
            badgeContainer.isHidden = false
        }
    }

    private func scheduleCloseTimer(after interval: TimeInterval) {
        closeTimer?.invalidate()
        closeTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            self?.fadeOutAndExit(code: 0)
        }
    }

    private func handleHoverChanged(_ hovering: Bool) {
        isHovering = hovering
        guard isDone, !isClosing else { return }
        if hovering {
            closeTimer?.invalidate()
            closeTimer = nil
        } else {
            scheduleCloseTimer(after: 1.5)
        }
    }

    @objc private func closeClicked() {
        if !isDone {
            cancelToken.cancel()
            fadeOutAndExit(code: 2)
        } else {
            fadeOutAndExit(code: 0)
        }
    }

    @objc private func revealClicked() {
        if !revealURLs.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(revealURLs)
        }
        fadeOutAndExit(code: 0)
    }

    private func fadeOutAndExit(code: Int32) {
        guard !isClosing else { return }
        isClosing = true
        closeTimer?.invalidate()
        easeTimer?.invalidate()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = 0.0
        }, completionHandler: {
            exit(code)
        })
    }
}

// MARK: - CLI Headless Runner & Entry Point

@main
enum PDF2ImgMain {
    static func main() {
        var useHUD = true
        var options = ConvertOptions()
        var rawPaths: [String] = []

        let args = Array(CommandLine.arguments.dropFirst())
        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--no-hud":
                useHUD = false
            case "--format":
                if i + 1 < args.count, let f = OutputFormat(rawValue: args[i + 1].lowercased()) {
                    options.format = f
                    i += 1
                }
            case "--scale":
                if i + 1 < args.count, let s = Double(args[i + 1]), s > 0.2, s <= 6.0 {
                    options.scale = CGFloat(s)
                    i += 1
                }
            case "--quality":
                if i + 1 < args.count, let q = Double(args[i + 1]), q >= 0.1, q <= 1.0 {
                    options.jpegQuality = CGFloat(q)
                    i += 1
                }
            default:
                rawPaths.append(arg)
            }
            i += 1
        }

        if rawPaths.isEmpty {
            exit(0)
        }

        let fm = FileManager.default
        var seen = Set<String>()
        var validFiles: [URL] = []
        var skippedFiles: [URL] = []

        for raw in rawPaths {
            let url = URL(fileURLWithPath: raw).standardizedFileURL
            if seen.contains(url.path) { continue }
            seen.insert(url.path)

            var isDir: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDir),
               !isDir.boolValue,
               url.pathExtension.lowercased() == "pdf" {
                validFiles.append(url)
            } else {
                skippedFiles.append(url)
            }
        }

        if !useHUD {
            if validFiles.isEmpty {
                print("已跳过：未检测到有效的 PDF 文件")
                exit(0)
            }
            let start = CFAbsoluteTimeGetCurrent()
            let cancel = CancelToken()
            var outcomes: [PDFTaskOutcome] = []
            for url in validFiles {
                outcomes.append(PDFConverterEngine.convertOnePDF(srcURL: url, options: options, cancel: cancel))
            }
            let summary = finalizeOutcomes(outcomes: outcomes, skipped: skippedFiles, format: options.format, totalElapsed: CFAbsoluteTimeGetCurrent() - start)
            print("\(summary.title): \(summary.detail) (\(summary.footnote))")
            exit(summary.status == "error" ? 1 : 0)
        }

        let exeURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let appIconURL = exeURL.deletingLastPathComponent().appendingPathComponent("AppIcon.png")

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = PDF2ImgHUDDelegate(validFiles: validFiles, skippedFiles: skippedFiles, options: options, appIconURL: appIconURL)
        app.delegate = delegate
        app.run()
    }
}
