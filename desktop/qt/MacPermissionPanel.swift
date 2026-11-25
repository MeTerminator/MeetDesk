import AppKit
import UniformTypeIdentifiers

private final class AppDragRow: NSView, NSDraggingSource {
    let file: URL
    var dropEnded: ((NSDragOperation) -> Void)?
    let icon: NSImage
    private var origin = NSPoint.zero

    init(file: URL) {
        self.file = file
        icon = NSWorkspace.shared.icon(forFile: file.path)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        let image = NSImageView(image: icon)
        let label = NSTextField(labelWithString: file.lastPathComponent)
        label.font = .systemFont(ofSize: 15, weight: .medium)
        let stack = NSStackView(views: [image, label])
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            image.widthAnchor.constraint(equalToConstant: 32), image.heightAnchor.constraint(equalToConstant: 32),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor), heightAnchor.constraint(equalToConstant: 52)
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func updateLayer() { layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor }
    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) { origin = event.locationInWindow }

    override func mouseDragged(with event: NSEvent) {
        let point = event.locationInWindow
        guard hypot(point.x - origin.x, point.y - origin.y) > 3 else { return }
        let payload = NSPasteboardItem()
        for type in [NSPasteboard.PasteboardType.fileURL, .URL, .string] {
            payload.setString(file.absoluteString, forType: type)
        }
        // Older privacy panes consume a property list of POSIX paths.
        if let filenames = UTType(tag: "NSFilenamesPboardType",
                                  tagClass: UTTagClass(rawValue: "com.apple.nspboard-type"),
                                  conformingTo: nil) {
            payload.setPropertyList([file.path], forType: .init(filenames.identifier))
        }
        let item = NSDraggingItem(pasteboardWriter: payload)
        let cursor = convert(point, from: nil)
        item.setDraggingFrame(NSRect(x: cursor.x - 16, y: cursor.y - 16, width: 32, height: 32), contents: icon)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) {
        dropEnded?(operation)
    }
}

private final class PermissionPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    let file: URL

    init(file: URL, pane: String) {
        self.file = file
        super.init(contentRect: NSRect(x: 0, y: 0, width: 410, height: 156),
                   styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        title = pane
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        worksWhenModal = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let help = NSTextField(wrappingLabelWithString: "将下方应用拖入权限列表。如果列表中已有此应用，请直接打开它的开关。")
        let row = AppDragRow(file: file)
        row.dropEnded = { [weak help] operation in
            help?.stringValue = operation.isEmpty
                ? "列表未接收。点列表下方的 ＋ 并验证身份，再把应用拖入文件选择窗口，或按 ⇧⌘G 粘贴应用路径。"
                : "请查看列表中该应用的开关，并按系统提示确认。"
        }
        let reveal = NSButton(title: "在访达中显示", target: self, action: #selector(showInFinder))
        let copy = NSButton(title: "复制应用路径", target: self, action: #selector(copyPath))
        let controls = NSStackView(views: [copy, reveal])
        let stack = NSStackView(views: [help, row, controls])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.translatesAutoresizingMaskIntoConstraints = false
        guard let content = contentView else { return }
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            row.widthAnchor.constraint(equalTo: stack.widthAnchor),
            help.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
    }

    @objc private func copyPath() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(file.path, forType: .string)
    }

    @objc private func showInFinder() { NSWorkspace.shared.activateFileViewerSelecting([file]) }
}

private var guide: PermissionPanel?

@_cdecl("meetdesk_hide_permission_panel")
func hidePermissionPanel() {
    guide?.close()
    guide = nil
}

@_cdecl("meetdesk_show_permission_panel")
func showPermissionPanel(_ path: UnsafePointer<CChar>, _ accessibility: Bool) {
    hidePermissionPanel()
    let file = URL(fileURLWithPath: String(cString: path)).standardizedFileURL
    let pane = accessibility ? "辅助功能" : "屏幕与系统音频录制"
    let panel = PermissionPanel(file: file, pane: pane)
    guide = panel
    if let area = (NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main)?.visibleFrame {
        panel.setFrameOrigin(NSPoint(x: area.maxX - panel.frame.width - 18, y: area.minY + 18))
    }
    let anchor = accessibility ? "Accessibility" : "ScreenCapture"
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + anchor),
       !NSWorkspace.shared.open(url) { panel.title = "请手动打开隐私与安全性 → " + pane }
    panel.orderFrontRegardless()
}
