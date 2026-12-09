import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

/// ScreenCaptureKit based implementation for foreground window capture.
public final class ScreenCaptureManager: ScreenCapturing, @unchecked Sendable {
    private struct CGWindowCandidate {
        let windowID: CGWindowID
        let frame: CGRect
        let title: String?
    }

    private let bundleIdentifierToSkip: String?
    private let browserURLResolver: (any BrowserURLResolving)?
    private let documentPathResolver: (any DocumentPathResolving)?
    private let windowCacheLock = NSLock()
    private var cachedWindowsByID: [CGWindowID: SCWindow] = [:]

    public init(
        bundleIdentifierToSkip: String? = Bundle.main.bundleIdentifier,
        browserURLResolver: (any BrowserURLResolving)? = BrowserURLResolver(),
        documentPathResolver: (any DocumentPathResolving)? = AccessibilityDocumentPathResolver()
    ) {
        self.bundleIdentifierToSkip = bundleIdentifierToSkip
        self.browserURLResolver = browserURLResolver
        self.documentPathResolver = documentPathResolver
    }

    public func hasScreenCapturePermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    public func requestScreenCapturePermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    public func captureFrontWindow() async throws -> CapturedWindow? {
        try await captureFrontWindow(shouldExcludeImage: { _, _ in false })
    }

    public func captureFrontWindow(
        shouldExcludeImage: @escaping @Sendable (_ applicationName: String, _ windowTitle: String?) -> Bool
    ) async throws -> CapturedWindow? {
        guard hasScreenCapturePermission() else {
            throw ScreenCaptureError.permissionDenied
        }

        guard let frontmostApplication = NSWorkspace.shared.frontmostApplication else {
            throw ScreenCaptureError.frontmostApplicationNotFound
        }
        let frontmostApplicationName = frontmostApplication.localizedName ?? "Unknown"

        if let bundleIdentifierToSkip, frontmostApplication.bundleIdentifier == bundleIdentifierToSkip {
            return nil
        }

        let frontmostCandidate = resolveFrontmostWindowCandidate(
            processIdentifier: frontmostApplication.processIdentifier
        )

        if shouldExcludeImage(frontmostApplicationName, frontmostCandidate?.title) {
            guard let frontmostCandidate else {
                throw ScreenCaptureError.targetWindowNotFound(applicationName: frontmostApplicationName)
            }
            return await makeCapturedWindow(
                image: nil,
                frontmostApplication: frontmostApplication,
                windowTitle: frontmostCandidate.title
            )
        }

        if let frontmostCandidate,
           let cachedWindow = cachedWindow(for: frontmostCandidate.windowID),
           isSameWindowSize(cachedWindow.frame, frontmostCandidate.frame) {
            let resolvedTitle = frontmostCandidate.title ?? cachedWindow.title
            if shouldExcludeImage(frontmostApplicationName, resolvedTitle) {
                return await makeCapturedWindow(
                    image: nil,
                    frontmostApplication: frontmostApplication,
                    windowTitle: resolvedTitle
                )
            }
            do {
                let capturedImage = try await captureWindowImage(
                    window: cachedWindow,
                    frame: frontmostCandidate.frame
                )
                return await makeCapturedWindow(
                    image: capturedImage,
                    frontmostApplication: frontmostApplication,
                    windowTitle: resolvedTitle
                )
            } catch {
                invalidateCachedWindow(for: frontmostCandidate.windowID)
            }
        }

        let shareableContent = try await SCShareableContent.excludingDesktopWindows(
            true,
            onScreenWindowsOnly: true
        )
        updateWindowCache(with: shareableContent.windows)

        let targetWindows = shareableContent.windows.filter { window in
            guard window.isOnScreen else {
                return false
            }

            guard let owningApplication = window.owningApplication else {
                return false
            }
            guard owningApplication.bundleIdentifier == frontmostApplication.bundleIdentifier else {
                return false
            }

            guard window.windowLayer == 0 else {
                return false
            }

            return window.frame.width > 1 && window.frame.height > 1
        }

        guard let targetWindow = resolveCaptureTargetWindow(
            from: targetWindows,
            preResolvedFrontmostWindowID: frontmostCandidate?.windowID
        ) else {
            throw ScreenCaptureError.targetWindowNotFound(applicationName: frontmostApplicationName)
        }

        if shouldExcludeImage(frontmostApplicationName, targetWindow.title) {
            return await makeCapturedWindow(
                image: nil,
                frontmostApplication: frontmostApplication,
                windowTitle: targetWindow.title
            )
        }

        let capturedImage = try await captureWindowImage(
            window: targetWindow,
            frame: targetWindow.frame
        )

        return await makeCapturedWindow(
            image: capturedImage,
            frontmostApplication: frontmostApplication,
            windowTitle: targetWindow.title
        )
    }

    private func captureWindowImage(window: SCWindow, frame: CGRect) async throws -> CGImage {
        let contentFilter = SCContentFilter(desktopIndependentWindow: window)
        let streamConfiguration = SCStreamConfiguration()
        streamConfiguration.width = max(1, Int(frame.width.rounded()))
        streamConfiguration.height = max(1, Int(frame.height.rounded()))
        streamConfiguration.showsCursor = false

        return try await SCScreenshotManager.captureImage(
            contentFilter: contentFilter,
            configuration: streamConfiguration
        )
    }

    private func makeCapturedWindow(
        image: CGImage?,
        frontmostApplication: NSRunningApplication,
        windowTitle: String?
    ) async -> CapturedWindow {
        let frontmostApplicationName = frontmostApplication.localizedName ?? "Unknown"
        let frontmostApplicationBundlePath = frontmostApplication.bundleURL?.path

        let resolvedBrowserURL: String?
        if let bundleIdentifier = frontmostApplication.bundleIdentifier,
           let resolver = browserURLResolver {
            resolvedBrowserURL = await resolver.resolveBrowserURL(bundleIdentifier: bundleIdentifier)
        } else {
            resolvedBrowserURL = nil
        }
        let resolvedDocumentPath: String?
        if let resolver = documentPathResolver {
            resolvedDocumentPath = resolver.resolveDocumentPath(
                processIdentifier: frontmostApplication.processIdentifier
            )
        } else {
            resolvedDocumentPath = nil
        }

        return CapturedWindow(
            image: image,
            applicationName: frontmostApplicationName,
            windowTitle: windowTitle,
            capturedAt: Date(),
            browserURL: resolvedBrowserURL,
            documentPath: resolvedDocumentPath,
            applicationBundlePath: frontmostApplicationBundlePath
        )
    }

    private func cachedWindow(for windowID: CGWindowID) -> SCWindow? {
        windowCacheLock.withLock {
            cachedWindowsByID[windowID]
        }
    }

    private func updateWindowCache(with windows: [SCWindow]) {
        var updatedCache: [CGWindowID: SCWindow] = [:]
        updatedCache.reserveCapacity(windows.count)
        for window in windows where window.isOnScreen && window.windowLayer == 0 && window.frame.width > 1 && window.frame.height > 1 {
            updatedCache[window.windowID] = window
        }
        windowCacheLock.withLock {
            cachedWindowsByID = updatedCache
        }
    }

    private func invalidateCachedWindow(for windowID: CGWindowID) {
        windowCacheLock.withLock {
            _ = cachedWindowsByID.removeValue(forKey: windowID)
        }
    }

    private func isSameWindowSize(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        Int(lhs.width.rounded()) == Int(rhs.width.rounded())
            && Int(lhs.height.rounded()) == Int(rhs.height.rounded())
    }

    private func calculateWindowArea(_ frame: CGRect) -> CGFloat {
        frame.width * frame.height
    }

    private func hasExtremeAspectRatio(_ frame: CGRect) -> Bool {
        let width = frame.width
        let height = frame.height
        guard width > 0, height > 0 else {
            return true
        }

        let aspectRatio = max(width / height, height / width)
        // Guard against malformed frames that occasionally appear with fullscreen/video windows.
        return aspectRatio >= 6
    }

    private func hasNonEmptyWindowTitle(_ title: String?) -> Bool {
        guard let title else {
            return false
        }
        return title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private func isLikelyOverlayWindow(frame: CGRect, title: String?) -> Bool {
        let isShortHeightWindow = frame.height < 120
        guard isShortHeightWindow else {
            return false
        }

        if hasExtremeAspectRatio(frame) {
            return true
        }
        return hasNonEmptyWindowTitle(title) == false
    }

    private func isLikelyOverlayWindow(_ window: SCWindow) -> Bool {
        isLikelyOverlayWindow(frame: window.frame, title: window.title)
    }

    private func resolveLargestWindow(from windows: [SCWindow]) -> SCWindow? {
        windows.max(by: { calculateWindowArea($0.frame) < calculateWindowArea($1.frame) })
    }

    private func resolvePreferredWindow(from windows: [SCWindow]) -> SCWindow? {
        guard windows.isEmpty == false else {
            return nil
        }

        let titledWindows = windows.filter { hasNonEmptyWindowTitle($0.title) }
        if let largestTitledWindow = resolveLargestWindow(from: titledWindows) {
            return largestTitledWindow
        }
        return resolveLargestWindow(from: windows)
    }

    private func resolveCaptureTargetWindow(
        from candidateWindows: [SCWindow],
        preResolvedFrontmostWindowID: CGWindowID?
    ) -> SCWindow? {
        guard !candidateWindows.isEmpty else {
            return nil
        }

        let nonOverlayWindows = candidateWindows.filter { !isLikelyOverlayWindow($0) }
        let activeWindows = candidateWindows.filter(\.isActive)
        let activeNonOverlayWindows = activeWindows.filter { !isLikelyOverlayWindow($0) }

        if activeNonOverlayWindows.count == 1, let activeWindow = activeNonOverlayWindows.first {
            return activeWindow
        }

        if !activeNonOverlayWindows.isEmpty,
           let frontmostWindowID = preResolvedFrontmostWindowID,
           let frontmostActiveWindow = activeNonOverlayWindows.first(where: { $0.windowID == frontmostWindowID }) {
            return frontmostActiveWindow
        }

        if let frontmostWindowID = preResolvedFrontmostWindowID,
           let frontmostWindow = candidateWindows.first(where: { $0.windowID == frontmostWindowID }) {
            if !isLikelyOverlayWindow(frontmostWindow) {
                return frontmostWindow
            }
            if let preferredWindow = resolvePreferredWindow(from: nonOverlayWindows) {
                return preferredWindow
            }
            return frontmostWindow
        }

        if let preferredActiveWindow = resolvePreferredWindow(from: activeNonOverlayWindows) {
            return preferredActiveWindow
        }

        if let preferredWindow = resolvePreferredWindow(from: nonOverlayWindows) {
            return preferredWindow
        }

        if let frontmostWindowID = preResolvedFrontmostWindowID,
           let frontmostWindow = candidateWindows.first(where: { $0.windowID == frontmostWindowID }) {
            return frontmostWindow
        }

        let nonExtremeWindows = candidateWindows.filter { !hasExtremeAspectRatio($0.frame) }
        if let largestNonExtremeWindow = resolveLargestWindow(from: nonExtremeWindows) {
            return largestNonExtremeWindow
        }

        return resolveLargestWindow(from: candidateWindows)
    }

    private func resolveFrontmostWindowCandidate(processIdentifier: pid_t) -> CGWindowCandidate? {
        guard processIdentifier > 0 else {
            return nil
        }

        let windowListOptions: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard
            let windowInfoList = CGWindowListCopyWindowInfo(windowListOptions, kCGNullWindowID)
                as? [[String: Any]]
        else {
            return nil
        }

        var fallbackCandidate: CGWindowCandidate?

        for windowInfo in windowInfoList {
            guard
                let ownerProcessIdentifier = windowInfo[kCGWindowOwnerPID as String] as? NSNumber,
                ownerProcessIdentifier.int32Value == processIdentifier
            else {
                continue
            }

            let windowLayer = (windowInfo[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard windowLayer == 0 else {
                continue
            }

            let windowAlpha = (windowInfo[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard windowAlpha > 0 else {
                continue
            }

            guard let windowNumber = windowInfo[kCGWindowNumber as String] as? NSNumber else {
                continue
            }
            guard let windowBounds = resolveWindowBounds(from: windowInfo),
                  windowBounds.width > 1,
                  windowBounds.height > 1
            else {
                continue
            }

            let windowID = CGWindowID(windowNumber.uint32Value)
            let windowName = windowInfo[kCGWindowName as String] as? String
            let candidate = CGWindowCandidate(
                windowID: windowID,
                frame: windowBounds,
                title: windowName
            )
            if fallbackCandidate == nil {
                fallbackCandidate = candidate
            }

            if isLikelyOverlayWindow(frame: windowBounds, title: windowName) {
                continue
            }

            return candidate
        }

        return fallbackCandidate
    }

    private func resolveWindowBounds(from windowInfo: [String: Any]) -> CGRect? {
        guard
            let boundsDictionaryValue = windowInfo[kCGWindowBounds as String] as? [String: Any]
        else {
            return nil
        }
        let boundsDictionary = boundsDictionaryValue as CFDictionary
        return CGRect(dictionaryRepresentation: boundsDictionary)
    }
}
