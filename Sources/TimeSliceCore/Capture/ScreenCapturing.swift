import CoreGraphics
import Foundation

/// One captured foreground window image and metadata.
/// `image` is `nil` when image capture was skipped for an excluded application/window.
public struct CapturedWindow: @unchecked Sendable {
    public let image: CGImage?
    public let applicationName: String
    public let windowTitle: String?
    public let capturedAt: Date
    public let browserURL: String?
    public let documentPath: String?
    public let applicationBundlePath: String?

    public init(
        image: CGImage?,
        applicationName: String,
        windowTitle: String? = nil,
        capturedAt: Date,
        browserURL: String? = nil,
        documentPath: String? = nil,
        applicationBundlePath: String? = nil
    ) {
        self.image = image
        self.applicationName = applicationName
        self.windowTitle = windowTitle
        self.capturedAt = capturedAt
        self.browserURL = browserURL
        self.documentPath = documentPath
        self.applicationBundlePath = applicationBundlePath
    }
}

/// Captures the frontmost window image.
public protocol ScreenCapturing: Sendable {
    func captureFrontWindow() async throws -> CapturedWindow?
    func captureFrontWindow(
        shouldExcludeImage: @escaping @Sendable (_ applicationName: String, _ windowTitle: String?) -> Bool
    ) async throws -> CapturedWindow?
}

public extension ScreenCapturing {
    func captureFrontWindow(
        shouldExcludeImage: @escaping @Sendable (_ applicationName: String, _ windowTitle: String?) -> Bool
    ) async throws -> CapturedWindow? {
        try await captureFrontWindow()
    }
}

public enum ScreenCaptureError: LocalizedError {
    case permissionDenied
    case frontmostApplicationNotFound
    case targetWindowNotFound(applicationName: String)
    case selfApplicationSkipped

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Screen recording permission is not granted."
        case .frontmostApplicationNotFound:
            return "Frontmost application was not found."
        case let .targetWindowNotFound(applicationName):
            return "Target window was not found for \(applicationName)."
        case .selfApplicationSkipped:
            return "Capture skipped for this application."
        }
    }
}
