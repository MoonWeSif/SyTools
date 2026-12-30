import AppKit
import Carbon.HIToolbox
import SwiftUI

/// 图片列表：系统的集合视图，多选、框选、方向键、拖动排序都用系统的。
struct ImageGridView: NSViewRepresentable {
    let model: ImagePDFModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = ImageGridItem.size
        layout.minimumInteritemSpacing = 12
        layout.minimumLineSpacing = 14
        layout.sectionInset = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        let view = ImageCollectionView()
        view.collectionViewLayout = layout
        view.isSelectable = true
        view.allowsMultipleSelection = true
        view.allowsEmptySelection = true
        view.backgroundColors = [.clear]
        view.register(ImageGridItem.self, forItemWithIdentifier: ImageGridItem.identifier)
        view.registerForDraggedTypes([Coordinator.pageType, .fileURL, .png, .tiff] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) })
        view.setDraggingSourceOperationMask(.move, forLocal: true)
        view.setDraggingSourceOperationMask([], forLocal: false)
        view.delegate = context.coordinator
        view.model = model
        context.coordinator.attach(view)
        let scroll = NSScrollView()
        scroll.documentView = view
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(images: model.images, selection: model.selection, thumbnails: model.thumbnails, pages: model.pageNumbers)
    }

    final class Coordinator: NSObject, NSCollectionViewDelegate {
        static let pageType = NSPasteboard.PasteboardType("com.syferie.SyTools.imagePage")

        private let model: ImagePDFModel
        private weak var view: NSCollectionView?
        private var source: NSCollectionViewDiffableDataSource<Int, UUID>?
        private var images: [UUID: ImagePage] = [:]
        private var order: [UUID] = []
        private var thumbnails: [UUID: NSImage] = [:]
        private var pages: [UUID: ClosedRange<Int>] = [:]
        private var isSyncing = false

        init(model: ImagePDFModel) { self.model = model }

        func attach(_ view: NSCollectionView) {
            self.view = view
            source = NSCollectionViewDiffableDataSource(collectionView: view) { [weak self] view, indexPath, id in
                let item = view.makeItem(withIdentifier: ImageGridItem.identifier, for: indexPath)
                if let item = item as? ImageGridItem { self?.configure(item, id) }
                return item
            }
        }

        private func configure(_ item: ImageGridItem, _ id: UUID) {
            guard let image = images[id] else { return }
            item.show(image, thumbnail: thumbnails[id], pages: pages[id])
        }

        func update(images new: [ImagePage], selection: Set<UUID>, thumbnails: [UUID: NSImage], pages: [UUID: ClosedRange<Int>]) {
            guard let view, let source else { return }
            images = Dictionary(uniqueKeysWithValues: new.map { ($0.id, $0) })
            self.thumbnails = thumbnails
            self.pages = pages
            let ids = new.map(\.id)
            if ids != order {
                let isFirst = order.isEmpty
                order = ids
                var snapshot = NSDiffableDataSourceSnapshot<Int, UUID>()
                snapshot.appendSections([0])
                snapshot.appendItems(ids)
                source.apply(snapshot, animatingDifferences: !isFirst && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            }
            for case let item as ImageGridItem in view.visibleItems() {
                if let path = view.indexPath(for: item), let id = source.itemIdentifier(for: path) { configure(item, id) }
            }
            let paths = Set(ids.indices.filter { selection.contains(ids[$0]) }.map { IndexPath(item: $0, section: 0) })
            if paths != view.selectionIndexPaths {
                isSyncing = true
                let added = paths.subtracting(view.selectionIndexPaths)
                view.selectionIndexPaths = paths
                isSyncing = false
                // 粘贴、移动之后滚到看得见。
                if let first = added.min() { view.scrollToItems(at: [first], scrollPosition: .nearestHorizontalEdge) }
            }
        }

        // MARK: 选中

        func collectionView(_ view: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) { syncSelection(view, reveal: indexPaths.min()) }
        func collectionView(_ view: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) { syncSelection(view, reveal: nil) }

        private func syncSelection(_ view: NSCollectionView, reveal: IndexPath?) {
            guard !isSyncing else { return }
            model.selection = Set(view.selectionIndexPaths.compactMap { source?.itemIdentifier(for: $0) })
            if let reveal, model.selection.count == 1, let id = source?.itemIdentifier(for: reveal) { model.revealInPreview(id) }
        }

        // MARK: 拖动

        func collectionView(_ view: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> (any NSPasteboardWriting)? {
            guard let id = source?.itemIdentifier(for: indexPath) else { return nil }
            let item = NSPasteboardItem()
            item.setString(id.uuidString, forType: Self.pageType)
            return item
        }

        func collectionView(_ view: NSCollectionView, validateDrop info: any NSDraggingInfo, proposedIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                            dropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
            dropOperation.pointee = .before
            return info.draggingPasteboard.availableType(from: [Self.pageType]) != nil ? .move : .copy
        }

        func collectionView(_ view: NSCollectionView, acceptDrop info: any NSDraggingInfo, indexPath: IndexPath, dropOperation: NSCollectionView.DropOperation) -> Bool {
            accept(info.draggingPasteboard, at: indexPath.item)
        }

        /// 自己的图片：调顺序。外面拖进来的：文件、浏览器和「照片」给的图片，加到那个位置。
        func accept(_ pasteboard: NSPasteboard, at index: Int) -> Bool {
            let moved = (pasteboard.pasteboardItems ?? []).compactMap { $0.string(forType: Self.pageType) }.compactMap(UUID.init)
            if !moved.isEmpty {
                model.move(Set(moved), to: index)
                return true
            }
            if case let .files(urls) = ClipboardContent.read(pasteboard) {
                model.add(urls, at: index)
                return true
            }
            let promises = (pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver]) ?? []
            if !promises.isEmpty {
                receive(promises, at: index)
                return true
            }
            if case let .images(images) = ClipboardContent.read(pasteboard) {
                model.add(images, at: index)
                return true
            }
            return false
        }

        private func receive(_ promises: [NSFilePromiseReceiver], at index: Int) {
            let folder = model.inbox()
            var offset = 0
            for promise in promises {
                promise.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: .main) { [weak model] url, error in
                    guard error == nil else { return }
                    MainActor.assumeIsolated {
                        model?.add([url], at: index + offset)
                        offset += 1
                    }
                }
            }
        }
    }
}

/// 集合视图本身：删除键、回车、右键菜单。
final class ImageCollectionView: NSCollectionView {
    weak var model: ImagePDFModel?

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch Int(event.keyCode) {
        case kVK_Delete where flags.isEmpty, kVK_ForwardDelete where flags.isEmpty: model?.removeSelection()
        case kVK_Return where flags.isEmpty: model?.beginCropping()
        default: super.keyDown(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        if event.clickCount == 2, indexPathForItem(at: convert(event.locationInWindow, from: nil)) != nil { model?.beginCropping() }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let model, let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)), model.images.indices.contains(path.item) else { return nil }
        let id = model.images[path.item].id
        if !model.selection.contains(id) { model.selection = [id] }
        let menu = NSMenu()
        func add(_ title: String, isOn: Bool = false, _ action: @escaping () -> Void) {
            let item = ClosureMenuItem(title: title, action: action)
            item.state = isOn ? .on : .off
            menu.addItem(item)
        }
        add("裁剪…") { model.beginCropping(id) }
        add("向左转") { model.rotate(clockwise: false) }
        add("向右转") { model.rotate(clockwise: true) }
        add("左右翻转") { model.flip() }
        menu.addItem(.separator())
        for filter in ImageEdit.Filter.allCases { add(filter.title, isOn: model.commonFilter == filter) { model.setFilter(filter) } }
        menu.addItem(.separator())
        add("移到最前") { model.move(model.selection, to: 0) }
        add("移到最后") { model.move(model.selection, to: model.images.count) }
        add("复制一份") { model.duplicateSelection() }
        add("转成图片格式…") { model.convertToImages(model.selectedImages) }
        menu.addItem(.separator())
        add("从列表里删除") { model.removeSelection() }
        return menu
    }
}

final class ClosureMenuItem: NSMenuItem {
    private let run: () -> Void

    init(title: String, action run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(perform(_:)), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func perform(_ sender: Any?) { run() }
}

/// 一张图片：缩略图、在第几页、名字。
final class ImageGridItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("SyTools.ImageGridItem")
    static let size = NSSize(width: 148, height: 178)

    private let picture = NSImageView()
    private let frameView = NSBox()
    private let badge = PageBadge()
    private let label = NSTextField(labelWithString: "")

    override func loadView() {
        let view = NSView(frame: NSRect(origin: .zero, size: Self.size))
        frameView.boxType = .custom
        frameView.cornerRadius = 8
        frameView.contentViewMargins = .zero
        frameView.titlePosition = .noTitle
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.wantsLayer = true
        picture.unregisterDraggedTypes()
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        label.alignment = .center
        label.lineBreakMode = .byTruncatingMiddle
        frameView.frame = NSRect(x: 0, y: 26, width: Self.size.width, height: Self.size.height - 26)
        picture.frame = frameView.frame.insetBy(dx: 8, dy: 8)
        label.frame = NSRect(x: 0, y: 2, width: Self.size.width, height: 18)
        [frameView, picture, badge, label].forEach(view.addSubview)
        self.view = view
        updateSelection()
    }

    func show(_ image: ImagePage, thumbnail: NSImage?, pages: ClosedRange<Int>?) {
        if picture.image !== thumbnail { picture.image = thumbnail }
        label.stringValue = image.name
        view.toolTip = "\(image.name)\n\(Int(image.editedSize.width)) × \(Int(image.editedSize.height))"
        let text = pages.map { $0.count == 1 ? "\($0.lowerBound)" : "\($0.lowerBound)–\($0.upperBound)" }
        badge.text = text
        badge.setFrameOrigin(NSPoint(x: Self.size.width - badge.frame.width - 6, y: Self.size.height - badge.frame.height - 6))
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.image)
        view.setAccessibilityLabel(image.name + (text.map { "，第 \($0) 页" } ?? ""))
    }

    override var isSelected: Bool { didSet { updateSelection() } }
    override var highlightState: NSCollectionViewItem.HighlightState { didSet { updateSelection() } }

    private func updateSelection() {
        let isOn = isSelected || highlightState == .forSelection
        frameView.fillColor = isOn ? .controlAccentColor.withAlphaComponent(0.16) : .quaternarySystemFill
        frameView.borderColor = isOn ? .controlAccentColor : .clear
        frameView.borderWidth = isOn ? 2 : 0
        label.textColor = isOn ? .labelColor : .secondaryLabelColor
    }
}

/// 缩略图右上角的页码。
private final class PageBadge: NSView {
    private static let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.white]

    var text: String? {
        didSet {
            isHidden = text == nil
            guard let text else { return }
            let size = (text as NSString).size(withAttributes: Self.attributes)
            setFrameSize(NSSize(width: max(20, size.width.rounded(.up) + 10), height: 18))
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let text = text as NSString? else { return }
        NSColor.black.withAlphaComponent(0.62).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()
        let size = text.size(withAttributes: Self.attributes)
        text.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2), withAttributes: Self.attributes)
    }
}
