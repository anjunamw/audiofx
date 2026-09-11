import AppKit
import Foundation
import UniformTypeIdentifiers

@MainActor
extension AudioFXEditorShellViewController {
    @objc func openDocument() {
        guard interactionMode == .live, let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.title = "Open audiofx Configuration"
        panel.prompt = "Open"
        let panelDelegate = AudioFXConfigOpenPanelDelegate()
        panel.delegate = panelDelegate
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.beginSheetModal(for: window) { [weak self] response in
            withExtendedLifetime(panelDelegate) {
                guard response == .OK, let url = panel.url else { return }
                MainActor.assumeIsolated {
                    self?.prepareToOpen(url, in: window)
                }
            }
        }
    }

    func prepareToOpen(_ url: URL, in window: NSWindow) {
        guard model.isDirty else {
            model.open(url: url)
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Save changes before opening another configuration?"
        alert.informativeText = "Opening \(url.lastPathComponent) will replace the current unsaved editor changes."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Discard Changes")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch response {
                case .alertFirstButtonReturn:
                    self.saveCurrentDocumentBeforeOpen(url, in: window)
                case .alertSecondButtonReturn:
                    self.model.open(url: url)
                default:
                    break
                }
            }
        }
    }

    func saveCurrentDocumentBeforeOpen(_ url: URL, in window: NSWindow) {
        if model.sourceURL != nil {
            do {
                try model.saveForShutdown()
                model.open(url: url)
            } catch {
                return
            }
            return
        }

        let panel = NSSavePanel()
        panel.title = "Save Current audiofx Configuration"
        panel.prompt = "Save"
        panel.allowedContentTypes = [.audiofxConfiguration]
        panel.allowsOtherFileTypes = true
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "config.toml"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let destination = panel.url else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                do {
                    try self.model.saveForShutdown(to: destination)
                    self.model.open(url: url)
                } catch {
                    return
                }
            }
        }
    }

    @objc func saveDocument() {
        guard interactionMode == .live else { return }
        model.save()
    }

    @objc func saveDocumentAs() {
        guard interactionMode == .live, let window = view.window else { return }
        let panel = NSSavePanel()
        panel.title = "Save audiofx Configuration As"
        panel.prompt = "Save"
        panel.allowedContentTypes = [.audiofxConfiguration]
        panel.allowsOtherFileTypes = true
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = model.sourceURL?.lastPathComponent ?? "config.toml"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated {
                self?.model.saveAs(url: url)
            }
        }
    }

    @objc func applyRoute() {
        guard interactionMode == .live else { return }
        model.applyRoute()
    }

    @objc func stopAudio() {
        guard interactionMode == .live else { return }
        onStop()
    }
}
