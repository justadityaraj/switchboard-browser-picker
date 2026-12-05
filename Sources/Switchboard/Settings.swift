import AppKit
import ServiceManagement
import SwiftUI
import SwitchboardCore
import UniformTypeIdentifiers

extension Notification.Name {
    static let menuBarIconSettingChanged = Notification.Name("SwitchboardMenuBarIconSettingChanged")
}

@MainActor
final class CursorTracker {
    private enum PushedCursor: Equatable {
        case openHand, closedHand
    }

    private var pushedCursor: PushedCursor?
    private var hovering = false
    private var activeDropRows = Set<String>()
    private(set) var sessionActive = false

    var acceptsTargetUpdates: Bool { sessionActive }

    func hover(_ active: Bool) {
        hovering = active
        update()
    }

    // Returns true when this row exit ends the active section drag session.
    @discardableResult
    func drag(_ active: Bool, rowID: String) -> Bool {
        if active {
            guard (NSEvent.pressedMouseButtons & 1) != 0 else { return false }
            sessionActive = true
            activeDropRows.insert(rowID)
            update()
            return false
        }

        guard sessionActive else { return false }
        activeDropRows.remove(rowID)
        guard activeDropRows.isEmpty else {
            update()
            return false
        }
        endDrag()
        return true
    }

    func endDrag() {
        sessionActive = false
        activeDropRows.removeAll()
        hovering = false
        update()
    }

    func reset() {
        endDrag()
    }

    private func update() {
        let requested: PushedCursor? = !activeDropRows.isEmpty ? .closedHand : (hovering ? .openHand : nil)
        guard requested != pushedCursor else { return }
        if pushedCursor != nil { NSCursor.pop() }
        pushedCursor = nil
        guard let requested else { return }
        switch requested {
        case .openHand: NSCursor.openHand.push()
        case .closedHand: NSCursor.closedHand.push()
        }
        pushedCursor = requested
    }
}

@MainActor
final class SettingsModel: ObservableObject {
    let cursorTracker = CursorTracker()
    @Published var config: Config {
        didSet {
            if loadError == nil, config != oldValue {
                ConfigStore.save(config)
                if config.showMenuBarIcon != oldValue.showMenuBarIcon {
                    NotificationCenter.default.post(name: .menuBarIconSettingChanged, object: nil)
                }
            }
        }
    }
    @Published private(set) var loadError: String?
    @Published private(set) var options: [BrowserOption] = []
    @Published private(set) var isDefaultBrowser = false
    @Published private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled

    init() {
        let loaded = ConfigStore.load()
        config = loaded.config
        loadError = loaded.error
        refreshEnvironment()
    }

    func reload() {
        let loaded = ConfigStore.load()
        loadError = loaded.error
        if loaded.error == nil, loaded.config != config { config = loaded.config }
        refreshEnvironment()
    }

    func refreshEnvironment() {
        options = Browsers.options(hiding: [], profilesHidden: [], order: config.browserOrder)
        isDefaultBrowser = DefaultBrowser.isSwitchboard
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            enabled ? try service.register() : try service.unregister()
        } catch {
            NSAlert(error: error).runModal()
        }
        launchAtLogin = service.status == .enabled
    }

    func makeDefault() {
        DefaultBrowser.request { [weak self] in self?.refreshEnvironment() }
    }

    func startFresh() {
        loadError = nil
        config = .empty
        ConfigStore.save(config)
    }

    func title(for target: Target) -> String {
        let id = BrowserOption.id(for: Target(browser: target.browser, profile: target.profile))
        let base = options.first { $0.id == id }?.title
            ?? [InstalledApps.name(for: target.browser), target.profile].compactMap { $0 }.joined(separator: " · ")
        return target.privateWindow == true ? "\(base) (private)" : base
    }

    func icon(for target: Target) -> NSImage? {
        options.first { $0.target.browser == target.browser }?.smallIcon ?? InstalledApps.icon(for: target.browser)
    }

    func save(_ draft: RuleDraft) {
        guard let rule = draft.rule(options: options) else { return }
        if let index = draft.index, config.rules.indices.contains(index) {
            config.rules[index] = rule
        } else {
            config.rules.append(rule)
        }
    }

    func moveRule(at index: Int, by offset: Int) {
        let destination = index + offset
        guard config.rules.indices.contains(index), config.rules.indices.contains(destination) else { return }
        config.rules.swapAt(index, destination)
    }

    func hiddenBinding(for bundleID: String) -> Binding<Bool> {
        Binding(
            get: { !self.config.hiddenBrowsers.contains(bundleID) },
            set: { visible in
                if visible {
                    self.config.hiddenBrowsers.removeAll { $0 == bundleID }
                } else if !self.config.hiddenBrowsers.contains(bundleID) {
                    self.config.hiddenBrowsers.append(bundleID)
                }
            }
        )
    }

    func hiddenProfileBinding(for optionID: String) -> Binding<Bool> {
        Binding(
            get: { !self.config.hiddenProfiles.contains(optionID) },
            set: { visible in
                if visible {
                    self.config.hiddenProfiles.removeAll { $0 == optionID }
                } else if !self.config.hiddenProfiles.contains(optionID) {
                    self.config.hiddenProfiles.append(optionID)
                }
            }
        )
    }

    var browserGroups: [BrowserGroup] {
        var groupsByID = [String: BrowserGroup]()
        var ids = [String]()
        for option in options {
            if groupsByID[option.target.browser] == nil {
                ids.append(option.target.browser)
                groupsByID[option.target.browser] = BrowserGroup(
                    id: option.target.browser,
                    appName: option.appName,
                    icon: option.icon,
                    options: []
                )
            }
            groupsByID[option.target.browser]?.options.append(option)
        }
        return ids.compactMap { groupsByID[$0] }
    }

    func moveBrowser(id: String, to destination: Int) {
        var ids = browserGroups.map(\.id)
        guard let source = ids.firstIndex(of: id), (0...ids.count).contains(destination) else { return }
        ids.remove(at: source)
        let insertionIndex = destination > source ? destination - 1 : destination
        guard ids.indices.contains(insertionIndex), insertionIndex != source else { return }
        ids.insert(id, at: insertionIndex)
        config.browserOrder = ids
        refreshEnvironment()
    }

    func moveBrowser(at index: Int, by offset: Int) {
        let destination = offset < 0 ? index + offset : index + offset + 1
        guard browserGroups.indices.contains(index), (0...browserGroups.count).contains(destination) else { return }
        moveBrowser(id: browserGroups[index].id, to: destination)
    }

    var defaultTargetID: Binding<String> {
        Binding(
            get: { self.config.defaultTarget.map(BrowserOption.id(for:)) ?? "" },
            set: { id in self.config.defaultTarget = self.options.first { $0.id == id }?.target }
        )
    }
}

struct RuleDraft: Identifiable {
    let id = UUID()
    var index: Int?
    var sites = ""
    var sourceApps: [String] = []
    var urlPattern = ""
    var targetID = ""
    var privateWindow = false

    init(index: Int? = nil, rule: Rule? = nil, fallbackTargetID: String = "") {
        self.index = index
        targetID = fallbackTargetID
        guard let rule else { return }
        sites = (rule.hosts ?? []).joined(separator: ", ")
        sourceApps = rule.sourceApps ?? []
        urlPattern = rule.urlPattern ?? ""
        targetID = BrowserOption.id(for: Target(browser: rule.open.browser, profile: rule.open.profile))
        privateWindow = rule.open.privateWindow == true
    }

    var hosts: [String] {
        sites.split(whereSeparator: { $0 == "," || $0.isWhitespace }).compactMap { Rule.normalizedHost(String($0)) }
    }

    var problem: String? {
        if hosts.isEmpty, sourceApps.isEmpty, urlPattern.isEmpty { return "Add at least one site, app or pattern." }
        if !urlPattern.isEmpty, (try? NSRegularExpression(pattern: urlPattern)) == nil { return "The pattern isn't a valid regular expression." }
        if targetID.isEmpty { return "Pick a browser." }
        return nil
    }

    func rule(options: [BrowserOption]) -> Rule? {
        guard problem == nil, let option = options.first(where: { $0.id == targetID }) else { return nil }
        var target = option.target
        target.privateWindow = privateWindow ? true : nil
        return Rule(
            hosts: hosts.isEmpty ? nil : hosts,
            urlPattern: urlPattern.isEmpty ? nil : urlPattern,
            sourceApps: sourceApps.isEmpty ? nil : sourceApps,
            open: target
        )
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @State private var draft: RuleDraft?

    var body: some View {
        Form {
            Section {
                if model.isDefaultBrowser {
                    Label("Switchboard is your default browser", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    HStack {
                        Label("Switchboard isn't your default browser yet", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Make Default") { model.makeDefault() }
                    }
                }
                Toggle(isOn: $model.config.cleanLinks) {
                    Text("Clean links")
                    Text("Remove tracking parameters like utm_source and fbclid, and unwrap Outlook, Google, Facebook and Slack redirect links before opening.")
                }
                Toggle(isOn: $model.config.showMenuBarIcon) {
                    Text("Menu-bar icon")
                    Text("If you hide it, open Switchboard again to get back here.")
                }
                Toggle(isOn: Binding(
                    get: { model.launchAtLogin },
                    set: { model.setLaunchAtLogin($0) }
                )) {
                    Text("Launch at login")
                    Text("Start Switchboard automatically when you log in.")
                }
                Picker("Links without a rule", selection: model.defaultTargetID) {
                    Text("Ask me every time").tag("")
                    Divider()
                    ForEach(model.options) { option in
                        Label { Text(option.title) } icon: { Image(nsImage: option.smallIcon) }.tag(option.id)
                    }
                }
            }

            if let error = model.loadError {
                Section {
                    HStack {
                        Label(error, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                        Spacer()
                        Button("Start Fresh") { model.startFresh() }
                    }
                }
            }

            Section {
                if model.config.rules.isEmpty {
                    Text("No rules yet. Add one, or hold ⌘ while picking a browser to always use it for that site.")
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(model.config.rules.enumerated()), id: \.offset) { index, rule in
                    RuleRow(rule: rule, model: model, isFirst: index == 0, isLast: index == model.config.rules.count - 1) { action in
                        switch action {
                        case .edit: draft = RuleDraft(index: index, rule: rule)
                        case .moveUp: model.moveRule(at: index, by: -1)
                        case .moveDown: model.moveRule(at: index, by: 1)
                        case .delete: model.config.rules.remove(at: index)
                        }
                    }
                }
            } header: {
                HStack {
                    Text("Rules")
                    Spacer()
                    Button {
                        draft = RuleDraft(fallbackTargetID: model.options.first?.id ?? "")
                    } label: {
                        Label("Add Rule", systemImage: "plus")
                    }
                    .disabled(model.loadError != nil)
                }
            } footer: {
                Text("Rules are checked top to bottom; the first match wins. Hold Shift when clicking a link to see the picker anyway.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                ForEach(Array(model.browserGroups.enumerated()), id: \.element.id) { index, group in
                    BrowserGroupRow(
                        group: group,
                        index: index,
                        isFirst: index == 0,
                        isLast: index == model.browserGroups.count - 1,
                        model: model,
                        isExpanded: expansion(for: group.id),
                        dropTarget: $dropTarget
                    )
                    if group.hasProfiles, expandedGroups.contains(group.id) {
                        ForEach(group.options) { option in
                            BrowserProfileRow(
                                option: option,
                                appName: group.appName,
                                model: model,
                                visible: !model.config.hiddenBrowsers.contains(group.id),
                                groupIndex: index,
                                dropTarget: $dropTarget
                            )
                        }
                    }
                }
            } header: {
                Text("Browsers")
            } footer: {
                Text("Drag a row or use the ⋯ menu to reorder. The picker follows this order. Hide a browser or profile to keep it out of the picker.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560)
        .frame(minHeight: 520)
        .sheet(item: $draft) { draft in
            RuleEditor(draft: draft, model: model) { saved in
                model.save(saved)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.reload()
        }
        .onDisappear { model.cursorTracker.reset() }
    }

    @State private var expandedGroups: Set<String> = []
    @State private var dropTarget: BrowserDropTarget?

    private func expansion(for id: String) -> Binding<Bool> {
        Binding(
            get: { expandedGroups.contains(id) },
            set: {
                if $0 { expandedGroups.insert(id) } else { expandedGroups.remove(id) }
            }
        )
    }
}

struct BrowserGroupRow: View {
    let group: BrowserGroup
    let index: Int
    let isFirst: Bool
    let isLast: Bool
    @ObservedObject var model: SettingsModel
    @Binding var isExpanded: Bool
    @Binding var dropTarget: BrowserDropTarget?

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Group {
                    if group.hasProfiles {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                    } else {
                        Color.clear
                    }
                }
                .frame(width: 16)
                if let icon = group.icon {
                    Image(nsImage: icon)
                        .resizable()
                        .frame(width: 16, height: 16)
                }
                Text(group.appName)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if group.hasProfiles {
                    withAnimation(.easeInOut(duration: 0.15)) { isExpanded.toggle() }
                }
            }
            Spacer()
            Menu {
                Button("Move Up") { model.moveBrowser(at: index, by: -1) }.disabled(isFirst)
                Button("Move Down") { model.moveBrowser(at: index, by: 1) }.disabled(isLast)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            Toggle("Show in picker", isOn: model.hiddenBinding(for: group.id))
                .labelsHidden()
                .fixedSize()
        }
        .contentShape(Rectangle())
        .onHover { model.cursorTracker.hover($0) }
        .opacity(visible ? 1 : 0.55)
        .modifier(BrowserDropTargetModifier(
            rowID: group.id,
            groupIndex: index,
            model: model,
            dropTarget: $dropTarget
        ))
        .onDrag {
            NSItemProvider(object: group.id as NSString)
        } preview: {
            HStack(spacing: 8) {
                if let icon = group.icon {
                    Image(nsImage: icon)
                        .resizable()
                        .frame(width: 16, height: 16)
                }
                Text(group.appName)
            }
            .padding(8)
        }
    }

    private var visible: Bool {
        !model.config.hiddenBrowsers.contains(group.id)
    }
}

struct BrowserProfileRow: View {
    let option: BrowserOption
    let appName: String
    @ObservedObject var model: SettingsModel
    let visible: Bool
    let groupIndex: Int
    @Binding var dropTarget: BrowserDropTarget?

    var body: some View {
        HStack(spacing: 10) {
            Color.clear.frame(width: 16)
            Color.clear.frame(width: 16)
            Text(title)
                .lineLimit(1)
            Spacer()
            Toggle("Show in picker", isOn: model.hiddenProfileBinding(for: option.id))
                .labelsHidden()
                .fixedSize()
                .disabled(!visible)
        }
        .opacity(visible ? 1 : 0.55)
        .modifier(BrowserDropTargetModifier(
            rowID: option.id,
            groupIndex: groupIndex,
            model: model,
            dropTarget: $dropTarget
        ))
    }

    private var title: String {
        guard option.title.hasPrefix("\(appName) · ") else { return option.title }
        return String(option.title.dropFirst(appName.count + 3))
    }
}

struct BrowserDropTarget: Equatable, Sendable {
    enum Edge: Sendable {
        case before, after
    }

    let rowID: String
    let insertionIndex: Int
    let edge: Edge
}

@MainActor
private struct BrowserDropTargetModifier: ViewModifier {
    let rowID: String
    let groupIndex: Int
    let model: SettingsModel
    @Binding var dropTarget: BrowserDropTarget?

    func body(content: Content) -> some View {
        content
            .background {
                GeometryReader { geometry in
                    Color.clear
                        .frame(height: geometry.size.height + 16)
                        .contentShape(Rectangle())
                        .onDrop(of: [UTType.text], delegate: BrowserDropDelegate(
                            rowID: rowID,
                            groupIndex: groupIndex,
                            rowHeight: geometry.size.height,
                            model: model,
                            cursorTracker: model.cursorTracker,
                            dropTarget: $dropTarget
                        ))
                        .offset(y: -8)
                        .overlay(alignment: dropTarget?.rowID == rowID && dropTarget?.edge == .before ? .top : .bottom) {
                            Rectangle()
                                .fill(Color.accentColor)
                                .frame(height: 3)
                                .padding(.horizontal, 20)
                                .opacity(dropTarget?.rowID == rowID ? 1 : 0)
                                .allowsHitTesting(false)
                        }
                }
            }
            .animation(.easeOut(duration: 0.12), value: dropTarget)
    }
}

@MainActor
private struct BrowserDropDelegate: DropDelegate {
    let rowID: String
    let groupIndex: Int
    let rowHeight: CGFloat
    let model: SettingsModel
    let cursorTracker: CursorTracker
    @Binding var dropTarget: BrowserDropTarget?

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [UTType.text])
    }

    func dropEntered(info: DropInfo) {
        cursorTracker.drag(true, rowID: rowID)
        guard cursorTracker.acceptsTargetUpdates else { return }
        updateTarget(for: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        cursorTracker.drag(true, rowID: rowID)
        guard cursorTracker.acceptsTargetUpdates else { return DropProposal(operation: .move) }
        updateTarget(for: info)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        let endedSession = cursorTracker.drag(false, rowID: rowID)
        if endedSession || dropTarget?.rowID == rowID { clearTarget() }
    }

    func performDrop(info: DropInfo) -> Bool {
        cursorTracker.endDrag()
        guard let provider = info.itemProviders(for: [UTType.text.identifier]).first else {
            clearTarget()
            return false
        }
        let insertionIndex = target(for: info).insertionIndex
        clearTarget()
        provider.loadObject(ofClass: NSString.self) { item, _ in
            guard let item = item as? NSString else { return }
            let browserID = String(item)
            Task { @MainActor in
                model.moveBrowser(id: browserID, to: insertionIndex)
            }
        }
        return true
    }

    private func updateTarget(for info: DropInfo) {
        guard cursorTracker.acceptsTargetUpdates else { return }
        let newTarget = target(for: info)
        if dropTarget != newTarget { dropTarget = newTarget }
    }

    private func clearTarget() {
        if dropTarget != nil { dropTarget = nil }
    }

    private func target(for info: DropInfo) -> BrowserDropTarget {
        let edge: BrowserDropTarget.Edge = info.location.y < rowHeight / 2 ? .before : .after
        return BrowserDropTarget(
            rowID: rowID,
            insertionIndex: groupIndex + (edge == .after ? 1 : 0),
            edge: edge
        )
    }
}

struct BrowserGroup: Identifiable {
    let id: String
    let appName: String
    let icon: NSImage?
    var options: [BrowserOption]

    var hasProfiles: Bool {
        options.contains { $0.target.profile != nil }
    }
}

enum RuleAction {
    case edit, moveUp, moveDown, delete
}

struct RuleRow: View {
    let rule: Rule
    @ObservedObject var model: SettingsModel
    let isFirst: Bool
    let isLast: Bool
    let perform: (RuleAction) -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(conditionSummary).lineLimit(1)
                HStack(spacing: 4) {
                    Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary)
                    if let icon = model.icon(for: rule.open) { Image(nsImage: icon) }
                    Text(model.title(for: rule.open)).foregroundStyle(.secondary)
                }
                .font(.callout)
            }
            Spacer()
            Button("Edit") { perform(.edit) }
            Menu {
                Button("Move Up") { perform(.moveUp) }.disabled(isFirst)
                Button("Move Down") { perform(.moveDown) }.disabled(isLast)
                Divider()
                Button("Delete", role: .destructive) { perform(.delete) }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { perform(.edit) }
    }

    private var conditionSummary: String {
        var parts: [String] = []
        if let hosts = rule.hosts { parts.append(hosts.joined(separator: ", ")) }
        if let pattern = rule.urlPattern { parts.append("matches \(pattern)") }
        if let apps = rule.sourceApps { parts.append("from \(apps.map(InstalledApps.name(for:)).joined(separator: ", "))") }
        return parts.joined(separator: "  ·  ")
    }
}

struct RuleEditor: View {
    @State var draft: RuleDraft
    @ObservedObject var model: SettingsModel
    let onSave: (RuleDraft) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var showsAdvanced = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("When a link") {
                    TextField("is on", text: $draft.sites, prompt: Text("github.com, notion.so"))
                    LabeledContent("was clicked in") {
                        VStack(alignment: .trailing, spacing: 6) {
                            ForEach(draft.sourceApps, id: \.self) { bundleID in
                                HStack(spacing: 6) {
                                    if let icon = InstalledApps.icon(for: bundleID) { Image(nsImage: icon) }
                                    Text(InstalledApps.name(for: bundleID))
                                    Button {
                                        draft.sourceApps.removeAll { $0 == bundleID }
                                    } label: {
                                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            if draft.sourceApps.isEmpty {
                                Text("any app").foregroundStyle(.secondary)
                            }
                            Button(draft.sourceApps.isEmpty ? "Choose App…" : "Add Another…") { chooseApp() }
                        }
                    }
                    DisclosureGroup("Advanced", isExpanded: $showsAdvanced) {
                        TextField("matches pattern", text: $draft.urlPattern, prompt: Text("github\\.com/acme"))
                            .font(.body.monospaced())
                    }
                }
                Section("Open it in") {
                    Picker("Browser", selection: $draft.targetID) {
                        ForEach(model.options) { option in
                            Label { Text(option.title) } icon: { Image(nsImage: option.smallIcon) }.tag(option.id)
                        }
                    }
                    Toggle("Private window", isOn: $draft.privateWindow)
                        .disabled(!supportsPrivateWindow)
                }
                if let problem = draft.problem {
                    Text(problem).font(.callout).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(draft.index == nil ? "Add Rule" : "Save") {
                    onSave(draft)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draft.problem != nil)
            }
            .padding(12)
        }
        .frame(width: 480)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { showsAdvanced = !draft.urlPattern.isEmpty }
    }

    private var supportsPrivateWindow: Bool {
        guard let browser = model.options.first(where: { $0.id == draft.targetID })?.target.browser else { return false }
        return BrowserFamily.isChromium(browser) || BrowserFamily.firefoxBundleIDs.contains(browser)
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url, let bundleID = Bundle(url: url)?.bundleIdentifier else { return }
        if !draft.sourceApps.contains(bundleID) { draft.sourceApps.append(bundleID) }
    }
}
