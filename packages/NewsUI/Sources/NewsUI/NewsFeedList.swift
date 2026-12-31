import PlatformServices
import Foundation
import LoomCore
import LoomUI
import NewsRules
import SwiftSignalKit

func newsAfter(_ seconds: Double, _ action: @escaping () -> Void) -> Disposable {
    (Signal<Void, NoError>.single(Void()) |> delay(seconds, queue: .mainQueue())).startStrict(next: { _ in action() })
}

final class NewsLoomSurface {
    weak var view: LoomView?
    let maximumWidth: CGFloat?
    let contentInset: CGFloat

    init(maximumWidth: CGFloat? = nil, contentInset: CGFloat = 0) {
        self.maximumWidth = maximumWidth
        self.contentInset = contentInset
    }

    var bounds: NSRect {
        var bounds = view?.bounds ?? .zero
        if let maximumWidth { bounds.size.width = min(bounds.width, maximumWidth) }
        return bounds
    }
}

final class NewsFeedList {
    private static let placementWatchDuration: CFTimeInterval = 0.6
    private static let placementWatchInterval: Double = 1.0 / 60.0
    private static let settleAfterWake: CFTimeInterval = 0.05
    private static let userMomentumWindow: CFTimeInterval = 1.5

    let rows: NewsFeedRows
    let scrollId: String
    let surface: NewsLoomSurface
    var insetsChanged: (() -> Void)?
    var restoreReading: NewsFeedModeAnchor?

    private var layout = NewsListRows()
    private(set) var isDormant = false
    private(set) var isUnloaded = false
    private(set) var isRestoring = false
    private(set) var republishCount = 0
    private var lastModeSwitch: CFTimeInterval = -1

    private var keys: Value = .list([])
    private var publish: ((Value) -> Void)?
    private lazy var sticky = NewsStickyAvatarCoordinator(rows: rows)
    private var insets = NSEdgeInsets()
    private var scrollListeners: [() -> Void] = []
    private var rangeListeners: [() -> Void] = []
    private var edgeHandler: ((NewsListEdge) -> Void)?
    private var lastRange = NSMakeRange(NSNotFound, 0)
    private var lastOffset: CGFloat = 0
    private var edges = NewsListEdges()
    private var liveObserver: (view: LoomView, id: Int)?
    private var liveStarted: [() -> Void] = []
    private var liveEnded: [() -> Void] = []
    private var publishedWidth: CGFloat = 0
    private var heldDocumentOffset: CGFloat?
    private var avatarsRigid = false
    private var avatarsRigidGeneration = 0
    private var placedViewportTop: CGFloat?
    private var shiftingProgrammatically = false
    private var placementWatchUntil: CFTimeInterval = 0
    private var republishPending = false
    private var pacing = NewsListPacing()
    private var parked = NewsParkedUpdates()
    private var parkedApplyScheduled = false
    private var restoreAnchor: LoomView.LoomScrollPosition?
    private var restoreOffset: CGFloat?
    private var restoreHeld = false
    private var scrollReason: (reason: String, at: CFTimeInterval)?
    private var userScrollUntil: CFTimeInterval = 0
    private var userScrollStarted: CFTimeInterval = 0
    private var loggedUnknownMove = false
    private var speed = NewsScrollSpeed()
    private var momentumMerges = NewsWaitingUpdates()
    private var absorbsScrollShift = false

    private lazy var republishTimer = NewsDeadlineTimer { [weak self] in self?.flushRepublish() }
    private lazy var placementTimer: NewsDeadlineTimer = NewsDeadlineTimer { [weak self] in
        guard let self else { return }
        self.resyncWithDrawnOffset()
        if ProcessInfo.processInfo.systemUptime < self.placementWatchUntil {
            self.placementTimer.scheduleIfIdle(after: Self.placementWatchInterval)
        }
    }
    private lazy var momentumTimer: NewsDeadlineTimer = NewsDeadlineTimer { [weak self] in
        guard let self, self.momentumMerges.count > 0 else { return }
        if self.isMoving {
            self.momentumTimer.scheduleIfIdle(after: 0.1)
            return
        }
        self.applyMomentumMerges()
    }
    private lazy var holdTimer = NewsDeadlineTimer { [weak self] in self?.didScroll() }

    init(scope: Int, scrollId: String, surface: NewsLoomSurface, keyOffset: Int = 0) {
        rows = NewsFeedRows(scope: scope, scrollId: scrollId, keyOffset: keyOffset)
        self.scrollId = scrollId
        self.surface = surface
        rows.scrolled = { [weak self] in self?.didScroll() }
        rows.republish = { [weak self] in self?.republishRows() }
        rows.galleryMoved = { [weak self] in self?.refreshStickyAvatars() }
    }

    deinit {
        if let liveObserver { liveObserver.view.removeLiveScrollObserver(liveObserver.id) }
    }

    func quietRows(adding added: Set<AnyHashable>, removing removed: Set<AnyHashable>) {
        setQuietRows(rows.quietRows.subtracting(removed).union(added))
    }

    func clearQuietRows() { setQuietRows([]) }

    private func setQuietRows(_ next: Set<AnyHashable>) {
        guard next != rows.quietRows else { return }
        rows.quietRows = next
        republishRows()
    }

    var headersOnly = false {
        didSet {
            guard headersOnly != oldValue else { return }
            rows.headersOnly = headersOnly
            NewsFeedTrace.log("\(scrollId) headers only \(headersOnly)")
            republishRows()
        }
    }

    private var isParked: Bool { isDormant && view?.window == nil }
    var publishedRecords: [Value] { keys.asList ?? [] }
    var view: LoomView? { surface.view }
    var feedScroll: Element? { view?.scrollElement(id: scrollId) }
    var allItems: [NewsRow] { layout.items }
    var documentSize: NSSize { NSSize(width: frame.width, height: layout.totalHeight) }
    var count: Int { layout.items.count }
    private var listFrame: NewsListFrame { NewsListFrame(height: frame.height, topInset: insets.top, bottomInset: insets.bottom) }
    private var currentVelocity: CGFloat { speed.velocity(at: PlatformClock.now) }

    var frame: NSRect {
        var frame = surface.bounds
        if surface.maximumWidth != nil, let scroll = feedScroll, scroll.frame.height > 0 {
            frame.size.height = scroll.frame.height
            frame.size.width = max(0, scroll.frame.width - surface.contentInset * 2)
        }
        return frame
    }

    var documentOffset: NSPoint {
        NSPoint(x: 0, y: (feedScroll?.scrollOffset.y ?? 0) - insets.top)
    }

    var contentInsets: NSEdgeInsets {
        get { insets }
        set {
            guard newValue.top != insets.top || newValue.bottom != insets.bottom else { return }
            insets = newValue
            insetsChanged?()
            if !updateFillingRows(), syncStickyAvatars() { view?.updateNow() }
        }
    }

    @discardableResult
    private func publishKeys(_ records: [Value], onlyIfChanged: Bool = false, traced: Bool = true) -> Bool {
        let updated = Value.list(records)
        if onlyIfChanged, updated == keys { return false }
        keys = updated
        if traced { NewsFeedTrace.section("publish") { publish?(keys) } } else { publish?(keys) }
        return true
    }

    @discardableResult
    private func publishRefreshedAvatars(_ ids: Set<AnyHashable>) -> Bool {
        guard !ids.isEmpty, let refreshed = NewsFeedTrace.section("avatars", { rows.refreshAvatars(ids) }) else { return false }
        publishKeys(refreshed)
        return true
    }

    private func clearRestoreState(releaseHold: Bool = false) {
        if releaseHold, restoreHeld, let view, let held = feedScroll {
            view.setScrollPosition(nil, in: held, updateImmediately: false)
        }
        restoreHeld = false
        isRestoring = false
        restoreAnchor = nil
        restoreOffset = nil
    }

    private func clearParkedState() {
        parked = NewsParkedUpdates()
        republishPending = false
    }

    private func placedRow(key: Int) -> (item: NewsRow, top: CGFloat, bottom: CGFloat)? {
        guard let item = rows.row(forKey: key), let top = layout.top(stableId: item.stableId) else { return nil }
        return (item, top, top + item.height)
    }

    func setDormant(_ dormant: Bool) {
        guard dormant != isDormant else { return }
        isDormant = dormant
        NewsFeedTrace.log("\(scrollId) dormant \(dormant) pending \(republishPending) parked \(parked.count)")
        guard !dormant else {
            rows.releaseRows()
            return
        }
        if parked.count > 0 { applyParked() } else { flushRepublish() }
    }

    func noteProgrammaticScroll(_ reason: String) {
        scrollReason = (reason, ProcessInfo.processInfo.systemUptime)
    }

    func takeSnapshot() -> NewsFeedListSnapshot? {
        guard !isUnloaded, let view, let scroll = feedScroll else { return nil }
        let taken = rows.snapshot()
        let anchor = view.scrollPosition(of: scroll)
        let top = anchor.flatMap { $0.key.asInt }.flatMap { rows.row(forKey: $0) }?.feedPost?.identity
        return NewsFeedListSnapshot(records: taken.records, avatars: sticky.overlayValue, retained: taken.retained, keyMap: taken.keyMap, nextKey: taken.nextKey, anchor: anchor, scrollOffset: scroll.scrollOffset.y, topIdentity: top)
    }

    func unload(retaining retained: [Int: NewsRow]) {
        _ = momentumMerges.take()
        clearParkedState()
        if let liveObserver { liveObserver.view.removeLiveScrollObserver(liveObserver.id) }
        liveObserver = nil
        layout.removeAll()
        keys = .list([])
        lastRange = NSMakeRange(NSNotFound, 0)
        lastOffset = 0
        heldDocumentOffset = nil
        placedViewportTop = nil
        speed = NewsScrollSpeed()
        publishedWidth = 0
        sticky.reset()
        rows.unload(retaining: retained)
        isUnloaded = true
        clearRestoreState()
        NewsFeedTrace.log("\(scrollId) unload restore unloaded retained \(retained.count)")
    }

    func restore(_ snapshot: NewsFeedListSnapshot?) {
        isUnloaded = false
        guard let snapshot else { return }
        rows.restore(snapshot)
        sticky.reset(overlay: snapshot.avatars)
        restoreAnchor = snapshot.anchor
        restoreOffset = snapshot.scrollOffset
        isRestoring = true
        publishKeys(snapshot.records, traced: false)
        NewsFeedTrace.log("\(scrollId) unload restore snapshot shown records \(snapshot.records.count) top \(snapshot.topIdentity ?? "-")")
    }

    func placeRestored() {
        guard isRestoring, let view, let scroll = feedScroll else { return }
        noteProgrammaticScroll("restore placement")
        view.updateNow()
        if let anchor = restoreAnchor {
            view.setScrollPosition(anchor, in: scroll, updateImmediately: true)
            if let offset = restoreOffset, abs(scroll.scrollOffset.y - offset) < 0.5 {
                view.setScrollPosition(nil, in: scroll, updateImmediately: false)
            } else {
                restoreHeld = true
                NewsFeedTrace.log("\(scrollId) restore anchor held \(anchor.key) \(anchor.offset) at \(scroll.scrollOffset.y) wanted \(restoreOffset ?? -1)")
                observeLiveScroll()
            }
        } else if let offset = restoreOffset {
            view.scroll(scroll, toOffset: offset, animated: false)
        }
        restoreAnchor = nil
        restoreOffset = nil
        lastOffset = documentOffset.y
    }

    func firstRow(endingAfter y: CGFloat) -> Int { layout.firstRow(endingAfter: y) }

    func republishRows() {
        republishPending = true
        guard !isParked else { return }
        republishTimer.scheduleIfIdle(after: pacing.republishDelay(at: ProcessInfo.processInfo.systemUptime))
    }

    private func flushRepublish() {
        guard republishPending, !isParked else { return }
        republishPending = false
        republishCount += 1
        let started = ProcessInfo.processInfo.systemUptime
        NewsFeedTrace.section("republish") {
            recomputeOffsets()
            let rowsChanged = applyRows()
            let stickyChanged = NewsFeedTrace.section("sticky") { syncStickyAvatars() }
            if rowsChanged || stickyChanged { NewsViewUpdates.shared.request(view) }
        }
        pacing.republished(from: started, to: ProcessInfo.processInfo.systemUptime)
    }

    private var layoutDocumentY: CGFloat { heldDocumentOffset ?? documentOffset.y }

    private func applyRows() -> Bool {
        if isParked {
            republishPending = true
            return false
        }
        guard !isRestoring, !isUnloaded else { return false }
        let records = NewsFeedTrace.section("records") { rows.update(allItems, width: frame.width) }
        publishedWidth = frame.width
        recomputeOffsets()
        return publishKeys(records, onlyIfChanged: true)
    }

    @discardableResult
    private func syncStickyAvatars() -> Bool {
        syncOffsetsIfNeeded()
        let change = placeStickyAvatars(rebuildsOverlay: true)
        return publishRefreshedAvatars(change.changedRowIds) || change.overlay
    }

    func holdAvatarsWithRows(until time: CFTimeInterval) {
        avatarsRigid = true
        avatarsRigidGeneration += 1
        let generation = avatarsRigidGeneration
        publishRefreshedAvatars(sticky.suspend())
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, time - ProcessInfo.processInfo.systemUptime)) { [weak self] in
            self?.releaseAvatars(generation)
        }
    }

    private func releaseAvatars(_ generation: Int) {
        guard avatarsRigid, generation == avatarsRigidGeneration else { return }
        avatarsRigid = false
        recomputeOffsets()
        let change = placeStickyAvatars(rebuildsOverlay: true)
        publishRefreshedAvatars(change.changedRowIds)
        if change.any {
            withoutLayerActions { view?.updateNow() }
        }
    }

    private func placeStickyAvatars(rebuildsOverlay: Bool = false) -> NewsStickyAvatarCoordinator.Change {
        if isRestoring || isUnloaded || avatarsRigid || headersOnly {
            return NewsStickyAvatarCoordinator.Change(rows: false, overlay: false)
        }
        let viewportTop = layoutDocumentY + insets.top
        placedViewportTop = viewportTop
        return sticky.update(items: allItems, revision: layout.revision, itemById: { [weak self] id in self?.item(stableId: id) }, viewportTop: viewportTop, viewportInset: insets.top, viewportHeight: frame.height, rebuildsOverlay: rebuildsOverlay)
    }

    private func watchPlacement() {
        placementWatchUntil = ProcessInfo.processInfo.systemUptime + Self.placementWatchDuration
        placementTimer.scheduleIfIdle(after: Self.placementWatchInterval)
    }

    private func resyncWithDrawnOffset() {
        guard view?.window != nil else { return }
        correctHeightDrift()
        if documentOffset.y != lastOffset {
            didScroll()
        } else if let placed = placedViewportTop, abs(documentOffset.y + insets.top - placed) > 0.5 {
            refreshStickyAvatars()
        }
    }

    private func refreshStickyAvatars() {
        let change = placeStickyAvatars()
        guard change.any else { return }
        publishRefreshedAvatars(change.changedRowIds)
        NewsViewUpdates.shared.request(view)
    }

    func playLens(stableIds: [AnyHashable], delay: Double, stagger: Double, landing: Bool = false) {
        let runs = layout.runs(of: stableIds, startingBefore: landing ? nil : frame.height)
        rows.markFresh(runs, now: PlatformClock.now, delay: delay, stagger: stagger, landing: landing)
        republishRows()
    }

    func playCascade(stagger: Double, maxIndex: Int) {
        let topInset = insets.top
        let viewport = NSMakeRect(0, documentOffset.y + topInset, frame.width, frame.height - topInset)
        let cascading: [NewsRow] = visibleItems(inset: topInset).filter { rectOf(item: $0).intersects(viewport) }
        rows.markCascade(cascading, now: PlatformClock.now, stagger: stagger, maxIndex: maxIndex)
        republishRows()
    }

    func closeRevealedRows() { rows.closeReveal() }

    func viewAttached() {
        rows.view = view
        observeLiveScroll()
    }

    func subscribe(view: LoomView?, update: @escaping (Value) -> Void) -> () -> Void {
        if let view {
            surface.view = view
            viewAttached()
        }
        publish = update
        update(keys)
        return { [weak self] in self?.publish = nil }
    }

    func subscribeAvatars(update: @escaping (Value) -> Void) -> () -> Void { sticky.subscribe(update: update) }
    func item(at index: Int) -> NewsRow? { allItems.indices.contains(index) ? allItems[index] : nil }
    func item(stableId: AnyHashable) -> NewsRow? { layout.item(stableId: stableId) }
    var shimmer: NewsShimmerRowItem? { item(stableId: NewsEntry.loadingStableId) as? NewsShimmerRowItem }
    func index(of item: NewsRow) -> Int? { layout.index(of: item) }

    func rectOf(index: Int) -> NSRect {
        allItems.indices.contains(index) ? NSMakeRect(0, layout.offsets[index], frame.width, allItems[index].height) : .zero
    }

    func rectOf(item: NewsRow) -> NSRect {
        index(of: item).map(rectOf(index:)) ?? .zero
    }

    func visibleRows(_ inset: CGFloat = 0) -> NSRange {
        layout.visible(from: documentOffset.y - inset, to: documentOffset.y + frame.height + inset)
    }

    func isVisible(_ item: NewsRow) -> Bool {
        index(of: item).map { NSLocationInRange($0, visibleRows()) } ?? false
    }

    func visibleItems(inset: CGFloat = 0) -> ArraySlice<NewsRow> {
        Range(visibleRows(inset)).map { allItems[$0] } ?? []
    }

    func visible() -> NewsFeedRows.Visible? {
        guard view != nil else { return nil }
        let inset = insets.top
        let viewport = CGRect(x: 0, y: documentOffset.y + inset, width: frame.width, height: max(0, frame.height - inset))
        let shown = visibleItems().map { item -> (item: NewsRow, frame: CGRect) in
            if let post = item as? NewsPostRowItem { rows.syncGalleryOffset(post) }
            return (item, rectOf(item: item))
        }
        return NewsFeedRows.Visible(viewport: viewport, rows: shown)
    }

    func addScroll(_ listener: @escaping () -> Void) { scrollListeners.append(listener) }
    func addVisibleRangeListener(_ listener: @escaping () -> Void) { rangeListeners.append(listener) }
    func setEdgeHandler(_ handler: @escaping (NewsListEdge) -> Void) { edgeHandler = handler }

    func addLiveScroll(started: @escaping () -> Void, ended: @escaping () -> Void) {
        liveStarted.append(started)
        liveEnded.append(ended)
        observeLiveScroll()
    }

    func scrollToTop(animated: Bool) { scroll(toDocumentY: -insets.top, animated: animated) }

    func scroll(toDocumentY y: CGFloat, animated: Bool) {
        noteProgrammaticScroll("scroll to \(Int(y))")
        guard let view else { return }
        view.updateNow()
        guard let scroll = feedScroll else { return }
        view.scroll(scroll, toOffset: y + insets.top, animated: animated)
    }

    func scroll(to target: NewsFeedScroll) {
        switch target {
        case .top: scrollToTop(animated: false)
        case let .bottom(id):
            guard let item = item(stableId: id) else { return }
            scroll(toDocumentY: rectOf(item: item).maxY - max(0, frame.height - insets.bottom), animated: false)
        case .keep, .saveVisible: break
        }
    }

    func noteHeightOfRow(_ index: Int) {
        guard item(at: index) != nil else { return }
        recomputeOffsets()
        republishRows()
    }

    func screenTop(stableId: AnyHashable) -> CGFloat? { layout.screenTop(stableId: stableId, documentOffset: documentOffset.y) }

    func modeAnchor(stableId: AnyHashable, line: CGFloat, shown: CGFloat = 0, keepsTop: Bool) -> NewsFeedModeAnchor? {
        layout.modeAnchor(stableId: stableId, line: line, shown: shown, keepsTop: keepsTop, documentOffset: documentOffset.y)
    }

    private func readingLineAnchor(_ view: LoomView, scroll: Element) -> LoomView.LoomScrollPosition? {
        guard let visible = view.scrollPosition(of: scroll) else { return nil }
        guard let list = newsLazyList(in: view, scroll: scroll), let first = view.rowIndex(of: visible.key, in: list, hint: nil) else { return visible }
        let frame = NewsListFrame(height: scroll.frame.height, topInset: insets.top, bottomInset: insets.bottom)
        guard let (index, offset) = NewsListHold.readingRow(from: first, shownAt: visible.offset, offsets: list.rowOffsets, heights: list.rowHeightList, in: frame) else { return visible }
        let key: Value?
        if let slots = list.lazyRows, index < slots.count, let row = slots[index] {
            key = view.rowKey(of: row)
        } else if case let .record(record)? = publishedRecords.indices.contains(index) ? publishedRecords[index] : nil {
            key = record["key"]
        } else {
            key = nil
        }
        return key.map { LoomView.LoomScrollPosition(key: $0, offset: offset) } ?? visible
    }

    private func holdScrollPosition(revealing revealed: AnyHashable? = nil) -> LoomView.LoomScrollPosition? {
        guard let view, let held = feedScroll else { return nil }
        let anchor: LoomView.LoomScrollPosition?
        if let revealed, let item = item(stableId: revealed), let key = rows.key(of: item) {
            anchor = LoomView.LoomScrollPosition(key: .int(key), offset: insets.top)
        } else {
            anchor = readingLineAnchor(view, scroll: held)
        }
        if let anchor { view.setScrollPosition(anchor, in: held, updateImmediately: false) }
        return anchor
    }

    private func heldOffset(_ anchor: LoomView.LoomScrollPosition) -> CGFloat? {
        guard let row = anchor.key.asInt.flatMap(placedRow) else { return nil }
        return layout.documentOffset(showing: row.top, at: anchor.offset, in: listFrame)
    }

    private func releaseIfPlaced(_ anchor: LoomView.LoomScrollPosition) {
        guard let view, let held = feedScroll else { return }
        let key = anchor.key.asInt
        let placed = view.scrollPosition(of: held).flatMap { $0.key == anchor.key ? $0.offset : nil }
        if NewsListHold.ends(wanted: anchor.offset, placed: placed, rowTop: key.flatMap { rows.rowTop(key: $0) }, isGone: key.map { rows.row(forKey: $0) == nil } ?? false,
                             scrollOffset: held.scrollOffset.y, maxOffset: held.contentSize.height - held.frame.height) {
            view.setScrollPosition(nil, in: held, updateImmediately: false)
        }
    }

    @discardableResult
    private func syncStickyAvatars(holding anchor: LoomView.LoomScrollPosition?) -> Bool {
        heldDocumentOffset = anchor.flatMap(heldOffset)
        defer { heldDocumentOffset = nil }
        return syncStickyAvatars()
    }

    private func finishLayoutPass(anchor: LoomView.LoomScrollPosition?, afterMerge: Bool) {
        if documentOffset.y != lastOffset {
            didScroll()
        } else {
            if afterMerge { lastRange = visibleRows() }
            if anchor != nil { refreshStickyAvatars() }
        }
        watchPlacement()
    }

    func merge(_ transition: NewsFeedUpdate, revealing revealed: AnyHashable? = nil) {
        if revealed == nil, !transition.changesRows, case .keep = transition.scroll { return }
        if revealed == nil, momentumMerges.holds(transition, moves: isMoving, touches: layout.touches(transition, shown: visibleRows())) {
            momentumMerges.add(transition, at: PlatformClock.now)
            NewsFeedTrace.log("\(scrollId) merge waits for the scroll to settle, \(momentumMerges.count) waiting")
            momentumTimer.scheduleIfIdle(after: 0.1)
            return
        }
        applyMerge(transition, revealing: revealed, label: "merge")
    }

    func mergeKeepingTop(_ transitions: [NewsFeedUpdate], line: CGFloat? = nil) {
        let changes = transitions.filter(\.changesRows)
        guard let last = changes.last else { return }
        if isParked || isRestoring || isUnloaded {
            changes.forEach { merge($0) }
            return
        }
        let preset = layout.anchor(through: changes, line: line, documentOffset: documentOffset.y, topInset: insets.top, key: rows.key(of:)).map {
            LoomView.LoomScrollPosition(key: .int($0.key), offset: $0.offset)
        }
        noteProgrammaticScroll("merge kept top")
        NewsFeedTrace.section("merge") { applyMergeNow(last, revealing: nil, label: "merge kept top \(changes.count)", preset: preset, applyingFirst: Array(changes.dropLast())) }
    }

    private var isMoving: Bool {
        if speed.hasMomentum(at: PlatformClock.now) || isTouchedRecently { return true }
        guard let view, let scroll = feedScroll else { return false }
        return view.isGliding(scroll)
    }

    private var isTouchedRecently: Bool {
        guard let view, let scroll = feedScroll, view.isScrollTouched(scroll) else { return false }
        return momentumMerges.isTouched(scrolledAt: speed.sampledAt, at: PlatformClock.now)
    }

    private func applyMomentumMerges() {
        momentumMerges.take().forEach { applyMerge($0, revealing: nil, label: "merge after scroll") }
    }

    private func applyMerge(_ transition: NewsFeedUpdate, revealing revealed: AnyHashable?, label: String) {
        if isParked {
            NewsFeedTrace.section("park") { park(transition) }
            return
        }
        if revealed == nil, NewsFeedTrace.section("headers", { patchHeaders(transition) }) { return }
        NewsFeedTrace.section("merge") { applyMergeNow(transition, revealing: revealed, label: label) }
    }

    private func patchHeaders(_ transition: NewsFeedUpdate) -> Bool {
        guard headersOnly, !isUnloaded else { return false }
        guard transition.changesRows else { return true }
        if isRestoring { clearRestoreState(releaseHold: true) }
        layout.apply(transition)
        recomputeOffsets()
        publishKeys(NewsFeedTrace.section("records") { rows.update(allItems, width: frame.width) }, onlyIfChanged: true, traced: false)
        if NewsFeedTrace.enabled {
            NewsFeedTrace.log("\(scrollId) headers deleted \(transition.deleted.count) inserted \(transition.inserted.count) updated \(transition.updated.count) rows \(allItems.count)")
        }
        return true
    }

    private func park(_ transition: NewsFeedUpdate) {
        parked.add(transition.scroll, rows: layout, documentOffset: documentOffset.y, topInset: insets.top)
        layout.apply(transition)
        recomputeOffsets()
        guard !parkedApplyScheduled else { return }
        parkedApplyScheduled = true
        NewsIdlePasses.run("\(scrollId).parked", [{ [weak self] in
            guard let self else { return }
            self.parkedApplyScheduled = false
            guard self.isParked, self.parked.count > 0, !self.isUnloaded, !self.isRestoring || self.headersOnly else { return }
            NewsFeedTrace.section("parked.idle") { self.applyParked() }
        }])
    }

    private func applyParked() {
        if headersOnly, !isUnloaded {
            if isRestoring { clearRestoreState(releaseHold: true) }
            clearParkedState()
            let records = NewsFeedTrace.section("records") { rows.update(allItems, width: frame.width) }
            recomputeOffsets()
            publishKeys(records, onlyIfChanged: true)
            return
        }
        let (count, landing, saved) = parked.take()
        let anchor: LoomView.LoomScrollPosition? = saved.flatMap { saved in
            item(stableId: saved.stableId).flatMap { rows.key(of: $0) }.map { LoomView.LoomScrollPosition(key: .int($0), offset: saved.offset) }
        }
        clearParkedState()
        NewsFeedTrace.section("merge") {
            applyMergeNow(NewsFeedUpdate(deleted: [], inserted: [], updated: [], scroll: landing), revealing: nil, label: "wake parked \(count)", preset: anchor)
        }
        pacing.settlesAt = ProcessInfo.processInfo.systemUptime + Self.settleAfterWake
    }

    private static func restoresPanelPosts(_ changes: [NewsFeedUpdate], items: [NewsRow]) -> Bool {
        let panels = Set(changes.flatMap(\.deleted).compactMap { $0 < items.count ? (items[$0] as? NewsPostFeedbackRowItem)?.post.identity : nil })
        guard !panels.isEmpty else { return false }
        return changes.contains { $0.inserted.contains { ($0.1 as? NewsPostRowItem).map { panels.contains($0.post.identity) } ?? false } }
    }

    private func applyMergeNow(_ transition: NewsFeedUpdate, revealing revealed: AnyHashable?, label: String, preset: LoomView.LoomScrollPosition? = nil, applyingFirst earlier: [NewsFeedUpdate] = []) {
        let absorbing = absorbsScrollShift
        absorbsScrollShift = true
        defer {
            absorbsScrollShift = absorbing
        }
        let changes = earlier + [transition]
        var anchor: LoomView.LoomScrollPosition?
        let offsetBefore = documentOffset.y
        if isRestoring || isUnloaded {
            NewsFeedTrace.log("\(scrollId) unload restore live landed rows \(transition.inserted.count) held \(restoreHeld)")
            noteProgrammaticScroll("restore landing")
        }
        let restoresPosts = Self.restoresPanelPosts(changes, items: allItems)
        let releasesRestoreHold = restoreHeld
        let reading = isRestoring ? restoreReading : nil
        restoreReading = nil
        isUnloaded = false
        clearRestoreState()
        NewsFeedTrace.section("hold") {
            if let reading, let view, let held = feedScroll,
               let row = (transition.inserted + transition.updated).first(where: { $0.1.stableId == reading.stableId })?.1 ?? item(stableId: reading.stableId),
               let key = rows.key(of: row) {
                anchor = LoomView.LoomScrollPosition(key: .int(key), offset: reading.top(height: row.height))
                view.setScrollPosition(anchor, in: held, updateImmediately: false)
            } else if let preset, let view, let held = feedScroll {
                anchor = preset
                view.setScrollPosition(preset, in: held, updateImmediately: false)
            } else if revealed != nil || (NewsListHold.holds(transition.scroll, scrollOffset: documentOffset.y + insets.top) && layout.changesHeights(transition)) {
                anchor = holdScrollPosition(revealing: revealed)
            }
        }
        if let anchor, NewsFeedTrace.enabled { noteProgrammaticScroll("\(label) anchor \(anchor.key) \(anchor.offset)") }
        NewsFeedTrace.section("structure") {
            changes.forEach { layout.apply($0) }
            updateFillingRows(remeasure: false)
        }
        let items = allItems
        let measureWidth = frame.width
        let remeasured = changes.reduce(0) { total, change in total + (change.inserted + change.updated).reduce(0) { $0 + ($1.1.width != measureWidth ? 1 : 0) } }
        let rowsStarted = ProcessInfo.processInfo.systemUptime
        let records = NewsFeedTrace.section("records") { rows.update(items, width: frame.width) }
        publishedWidth = frame.width
        recomputeOffsets()
        publishKeys(records, onlyIfChanged: headersOnly)
        NewsFeedTrace.section("sticky") { syncStickyAvatars(holding: anchor) }
        let layoutStarted = ProcessInfo.processInfo.systemUptime
        if restoresPosts { NewsFeedTrace.log("\(scrollId) merge restores a hidden post: no appear fade") }
        NewsFeedTrace.section("layout") { view?.updateNow(quietAppears: restoresPosts) }
        let layoutEnded = ProcessInfo.processInfo.systemUptime
        NewsFeedTrace.section("land") {
            observeLiveScroll()
            if let anchor {
                releaseIfPlaced(anchor)
            } else {
                if releasesRestoreHold, let view, let held = feedScroll { view.setScrollPosition(nil, in: held, updateImmediately: false) }
                scroll(to: transition.scroll)
            }
        }
        NewsFeedTrace.log("\(label) \(scrollId)\(headersOnly ? " header list" : "") \(transition.scroll) deleted \(transition.deleted.count) inserted \(transition.inserted.count) updated \(transition.updated.count) anchor \(anchor.map { "\($0.key) \($0.offset)" } ?? "none") offset \(offsetBefore) -> \(documentOffset.y) rows \(allItems.count) remeasured \(remeasured) records \(NewsFeedTrace.ms(from: rowsStarted, to: layoutStarted, digits: 2)) ms layout \(NewsFeedTrace.ms(from: layoutStarted, to: layoutEnded, digits: 2)) ms")
        finishLayoutPass(anchor: anchor, afterMerge: true)
    }

    func switchMode(_ transition: NewsFeedUpdate, anchor: NewsFeedModeAnchor?) {
        applyMomentumMerges()
        guard !isParked, !isRestoring, !isUnloaded, let view, let scroll = feedScroll, frame.height > 0, layout.isPlaced,
              transition.onlyUpdates else {
            merge(transition)
            return
        }
        let started = ProcessInfo.processInfo.systemUptime
        let offsetBefore = documentOffset.y
        rows.beginModeSwitch()
        NewsFeedTrace.section("structure") {
            layout.apply(transition)
            updateFillingRows(remeasure: false)
        }
        let position = layout.landing(on: anchor, key: rows.key(of:)).map { LoomView.LoomScrollPosition(key: .int($0.key), offset: $0.offset) }
        let built = rows.recordsBuilt
        let records = NewsFeedTrace.section("records") { rows.update(allItems, width: frame.width) }
        publishedWidth = frame.width
        recomputeOffsets()
        publishKeys(records)
        NewsFeedTrace.section("sticky") { syncStickyAvatars(holding: position) }
        if let position { view.anchorNextUpdate(position, in: scroll) }
        shiftingProgrammatically = true
        NewsFeedTrace.section("layout") { view.updateNow(movingRows: NewsMorphMotion.modeDuration) }
        shiftingProgrammatically = false
        absorbProgrammaticShift()
        pacing.settle(until: ProcessInfo.processInfo.systemUptime + NewsMorphMotion.modeDuration)
        let elapsed = (ProcessInfo.processInfo.systemUptime - started) * 1000
        lastModeSwitch = ProcessInfo.processInfo.systemUptime
        NewsFeedTrace.log("\(scrollId) mode switch rows \(allItems.count) built \(rows.recordsBuilt - built) anchor \(position.map { "\($0.key) \($0.offset)" } ?? "none") offset \(offsetBefore) -> \(documentOffset.y) \(String(format: "%.2f", elapsed)) ms")
        lastRange = visibleRows()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scrolledNow(sampling: false)
            self.watchPlacement()
        }
    }

    @discardableResult
    private func updateFillingRows(remeasure: Bool = true) -> Bool {
        var y: CGFloat = 0
        var hasSkeleton = false
        for item in allItems {
            if let shimmer = item as? NewsShimmerRowItem {
                hasSkeleton = true
                if shimmer.fills {
                    shimmer.hostedRemainingHeight = max(0, (frame.height > 0 ? frame.height : shimmer.initialSize.height) - insets.top - y)
                }
            }
            y += item.height
        }
        recomputeOffsets()
        guard remeasure, hasSkeleton || publishedWidth != frame.width else { return false }
        _ = applyRows()
        syncStickyAvatars()
        return true
    }

    private func correctHeightDrift() {
        guard rows.takeHeightChange() else { return }
        recomputeOffsets()
        NewsFeedTrace.log("\(scrollId) height drift corrected")
    }

    private func syncOffsetsIfNeeded() {
        if layout.isPlaced { correctHeightDrift() } else { recomputeOffsets() }
    }

    private func recomputeOffsets() {
        _ = rows.takeHeightChange()
        _ = layout.place()
    }

    func layoutChanged() {
        updateFillingRows()
        DispatchQueue.main.async { [weak self] in self?.recomputeOffsets() }
    }

    func remeasureOffscreenRows() {
        let anchor = holdScrollPosition()
        updateFillingRows(remeasure: false)
        let rowsChanged = applyRows()
        if syncStickyAvatars(holding: anchor) || rowsChanged || anchor != nil { view?.updateNow() }
        if let anchor { releaseIfPlaced(anchor) }
        finishLayoutPass(anchor: anchor, afterMerge: false)
    }

    private func didScroll() {
        NewsFeedTrace.section("scroll") { scrolledNow() }
    }

    private func forEachVisibleLazyRow(_ body: (Element?) -> Void) -> LoomView? {
        guard let view, let scroll = feedScroll, let list = newsLazyList(in: view, scroll: scroll), let slots = list.lazyRows else { return nil }
        let offsets = list.rowOffsets
        let heights = list.rowHeightList
        let count = min(offsets.count, slots.count, heights.count)
        let parent = list.layoutParent?.frame.minY ?? 0
        let top = scroll.scrollOffset.y
        let bottom = top + scroll.frame.height
        for index in 0 ..< count {
            let rowTop = offsets[index] + parent
            guard rowTop < bottom, rowTop + heights[index] > top, heights[index] > 0.5 else { continue }
            body(slots[index])
        }
        return view
    }

    func laidOutTop(index: Int) -> CGFloat? {
        guard allItems.indices.contains(index), let view, let scroll = feedScroll, let key = rows.key(of: allItems[index]),
              let list = newsLazyList(in: view, scroll: scroll), let row = view.rowIndex(of: .int(key), in: list, hint: index),
              row < list.rowOffsets.count else { return nil }
        return list.rowOffsets[row] + (list.layoutParent?.frame.minY ?? 0)
    }

    func unrealizedVisibleRows() -> Int {
        var missing = 0
        _ = forEachVisibleLazyRow { row in if row == nil { missing += 1 } }
        return missing
    }

    @discardableResult
    func renderUnrenderedVisibleRows() -> Int {
        var repaired = 0
        let view = forEachVisibleLazyRow { row in
            guard let row, self.view?.hasDrawing(in: row) == false else { return }
            row.invalidateLayout()
            repaired += 1
        }
        if repaired > 0 { view?.updateNow() }
        return repaired
    }

    func holdWork(until time: CFTimeInterval) {
        pacing.settle(until: time)
        holdTimer.extend(until: pacing.settlesAt)
    }

    private var isHoldingWork: Bool { holdTimer.isArmed && ProcessInfo.processInfo.systemUptime < pacing.settlesAt }

    private func absorbProgrammaticShift() {
        speed.shift(by: documentOffset.y - lastOffset)
        lastOffset = documentOffset.y
    }

    private func scrolledNow(sampling: Bool = true) {
        if shiftingProgrammatically {
            absorbProgrammaticShift()
            return
        }
        if sampling {
            let offset = documentOffset.y
            if absorbsScrollShift { speed.shift(by: offset - lastOffset) } else { speed.sample(offset, at: PlatformClock.now) }
        }
        if isHoldingWork {
            syncOffsetsIfNeeded()
            lastOffset = documentOffset.y
            return
        }
        syncOffsetsIfNeeded()
        refreshStickyAvatars()
        observeLiveScroll()
        scrollListeners.forEach { $0() }
        let range = visibleRows()
        if !NSEqualRanges(range, lastRange) {
            lastRange = range
            rangeListeners.forEach { $0() }
        }
        let offset = documentOffset.y
        if abs(offset - lastOffset) > frame.height * 2, !shiftingProgrammatically, !isHoldingWork, count > 0 {
            let now = ProcessInfo.processInfo.systemUptime
            let programmatic = scrollReason.flatMap { now - $0.at < 1 ? $0 : nil }
            var reason = programmatic?.reason ?? "unknown"
            if now < userScrollUntil, programmatic.map({ $0.at < userScrollStarted }) ?? true {
                reason = "user scroll"
            } else if lastModeSwitch >= 0, now - lastModeSwitch < 0.5, let scroll = feedScroll {
                reason = "after a mode switch, model content \(Int(insets.top + layout.totalHeight + insets.bottom)) laid out \(Int(scroll.contentSize.height))"
            }
            NewsFeedTrace.log("\(scrollId)\(headersOnly ? " header list" : "") offset moved \(Int(lastOffset)) -> \(Int(offset)) without a switch or jump, last programmatic scroll: \(reason)")
            if reason == "unknown", !loggedUnknownMove {
                loggedUnknownMove = true
                NewsFeedTrace.log("\(scrollId) unknown move stack: \(Thread.callStackSymbols.dropFirst().prefix(16).joined(separator: " < "))")
            }
        }
        let previous = lastOffset
        lastOffset = offset
        guard let edgeHandler, let edge = edges.reached(from: previous, to: offset, shown: range, count: count, at: ProcessInfo.processInfo.systemUptime) else { return }
        edgeHandler(edge)
    }

    private func cancelRestoreHoldForUser() {
        guard restoreHeld, let view, let scroll = feedScroll else { return }
        restoreHeld = false
        view.setScrollPosition(nil, in: scroll, updateImmediately: false)
        NewsFeedTrace.log("\(scrollId) unload restore hold cancelled by user at \(scroll.scrollOffset.y)")
    }

    private func observeLiveScroll() {
        guard !liveStarted.isEmpty || restoreHeld, let view, liveObserver?.view !== view else { return }
        if let liveObserver { liveObserver.view.removeLiveScrollObserver(liveObserver.id) }
        let id = view.addLiveScrollObserver { [weak self] element, started in
            guard let self, element.style.id == self.scrollId else { return }
            if started {
                self.userScrollUntil = .infinity
                self.userScrollStarted = ProcessInfo.processInfo.systemUptime
                self.cancelRestoreHoldForUser()
                self.liveStarted.forEach { $0() }
            } else {
                self.userScrollUntil = ProcessInfo.processInfo.systemUptime + Self.userMomentumWindow
                self.liveEnded.forEach { $0() }
            }
        }
        liveObserver = (view, id)
    }
}

func newsIsInsideLayout(_ element: Element, _ ancestor: Element) -> Bool {
    var current = element.layoutParent
    while let candidate = current {
        if candidate === ancestor { return true }
        current = candidate.layoutParent
    }
    return false
}

func newsLazyList(in view: LoomView, scroll: Element) -> Element? {
    view.pageLists.first { newsIsInsideLayout($0, scroll) }
}
