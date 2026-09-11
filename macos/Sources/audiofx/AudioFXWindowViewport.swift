import AppKit

@MainActor
final class AudioFXWindowViewportController: NSViewController {
    private static let minimumDocumentSize = NSSize(width: 640, height: 400)
    private let contentController: NSViewController
    private let viewport = NSScrollView()
    private var documentWidth: NSLayoutConstraint?
    private var documentHeight: NSLayoutConstraint?

    init(contentController: NSViewController) {
        self.contentController = contentController
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        viewport.drawsBackground = true
        viewport.backgroundColor = AudioFXPalette.background
        viewport.hasHorizontalScroller = true
        viewport.hasVerticalScroller = true
        viewport.autohidesScrollers = true
        viewport.scrollerStyle = .overlay
        viewport.automaticallyAdjustsContentInsets = false
        view = NSView()
        viewport.frame = view.bounds
        viewport.autoresizingMask = [.width, .height]
        view.addSubview(viewport)

        let document = AudioFXFlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        viewport.documentView = document
        addChild(contentController)
        let content = contentController.view
        content.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(content)

        let fitWidth = document.widthAnchor.constraint(equalToConstant: Self.minimumDocumentSize.width)
        let fitHeight = document.heightAnchor.constraint(equalToConstant: Self.minimumDocumentSize.height)
        documentWidth = fitWidth
        documentHeight = fitHeight
        fitWidth.priority = NSLayoutConstraint.Priority(rawValue: 999)
        fitHeight.priority = NSLayoutConstraint.Priority(rawValue: 999)
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.minimumDocumentSize.width),
            document.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.minimumDocumentSize.height),
            fitWidth,
            fitHeight,
            content.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            content.topAnchor.constraint(equalTo: document.topAnchor),
            content.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])
    }

    override func viewWillLayout() {
        super.viewWillLayout()
        documentWidth?.constant = max(viewport.contentSize.width, Self.minimumDocumentSize.width)
        documentHeight?.constant = max(viewport.contentSize.height, Self.minimumDocumentSize.height)
    }
}
