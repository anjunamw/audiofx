import AppKit
import Foundation
import UniformTypeIdentifiers

extension UTType {
    /// The audiofx configuration document type. The bundled app declares
    /// `com.audiofx.toml` (conforming to `public.plain-text`, extension `toml`)
    /// in its Info.plist; when that declaration is registered this resolves to
    /// it, otherwise it falls back to a dynamic plain-text type keyed on the
    /// `toml` extension. Used to keep a Save name like `config.toml` intact
    /// instead of the panel appending `.txt`.
    static let audiofxConfiguration: UTType =
        UTType("com.audiofx.toml")
        ?? UTType(filenameExtension: "toml", conformingTo: .plainText)
        ?? .plainText
}

/// Enables `.toml` (and legacy `.txt`) files in an `NSOpenPanel`.
///
/// A `.toml` file on disk resolves to a `public.data` dynamic UTType that does
/// NOT conform to `public.plain-text`, so an `allowedContentTypes` filter greys
/// it out — which is why the earlier UTType-only fix left `.toml` unselectable.
/// Filtering by filename extension through the panel delegate enables the file
/// regardless of how LaunchServices typed it, independent of any Info.plist
/// registration timing.
final class AudioFXConfigOpenPanelDelegate: NSObject, NSOpenSavePanelDelegate {
    static let allowedExtensions: Set<String> = ["toml", "txt"]

    /// True for directories (so the user can navigate) and for files whose
    /// extension is an accepted configuration extension.
    func shouldEnable(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return true
        }
        return Self.allowedExtensions.contains(url.pathExtension.lowercased())
    }

    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        shouldEnable(url)
    }
}
