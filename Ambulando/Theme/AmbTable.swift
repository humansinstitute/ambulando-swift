import SwiftUI

#if os(macOS)
/// Mac content tables (Tasks, Files, Docs), ported from the UX lab's table pattern onto the current theme tokens: a
/// toolbar of search, sort and group menus; a labels row; group rows (fold, mark, name, count, optional +); one-line
/// rows with edge-to-edge rules and hover and selected fills; a ••• menu that right-click repeats; and a bar that
/// floats at the bottom while rows are ticked. Sizes follow the app text size (`TextScale`), and columns give way
/// before the title does.
extension Amb {
    @MainActor enum ListLayout {
        private static var scale: CGFloat { TextScale.shared.factor }
        static let leading: CGFloat = 20
        static let trailing: CGFloat = 16
        static let sectionTop: CGFloat = 18
        static let sectionBottom: CGFloat = 6
        static var rowHeight: CGFloat { 38 * scale }
        static let rowGap: CGFloat = 10
        static var sizeColumn: CGFloat { 88 * scale }
        static var placeColumn: CGFloat { 120 * scale }
        static var personColumn: CGFloat { 140 * scale }
        static var statusColumn: CGFloat { 116 * scale }
        static var timeColumn: CGFloat { 84 * scale }
        static var kindColumn: CGFloat { 96 * scale }
        static var actionColumn: CGFloat { 28 }
        /// Left of a row's tick box.
        static let dragMargin: CGFloat = 20
    }
}

@MainActor enum AmbTable {
    /// Left of a row's tick box; group rows and labels start here too.
    static let gutter: CGFloat = Amb.ListLayout.dragMargin
    /// From the tick box to a row's title: past the group's name, so a row reads as inside its group.
    static var titleIndent: CGFloat { 48 }
    /// The title column never gets narrower than this; other columns give way first.
    static var titleMinimum: CGFloat { 200 }

    /// The columns that fit in `width`, keeping the title at its minimum: columns leave in `dropOrder` until the rest
    /// fit. Without a width yet (0), every column shows.
    static func fitting<Column: Hashable>(_ columns: [(Column, CGFloat)], dropOrder: [Column], width: CGFloat,
                                         titleIndent: CGFloat = AmbTable.titleIndent) -> Set<Column> {
        var shown = columns
        guard width > 0 else { return Set(shown.map(\.0)) }
        let fixed = gutter + 16 + titleIndent + titleMinimum + Amb.ListLayout.rowGap + Amb.ListLayout.actionColumn + Amb.ListLayout.trailing
        func needed() -> CGFloat { fixed + shown.reduce(0) { $0 + $1.1 + Amb.ListLayout.rowGap } }
        for column in dropOrder where needed() > width { shown.removeAll { $0.0 == column } }
        return Set(shown.map(\.0))
    }
}

private struct AmbRowHoveredKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var ambRowHovered: Bool {
        get { self[AmbRowHoveredKey.self] }
        set { self[AmbRowHoveredKey.self] = newValue }
    }
}

private struct AmbHoverFill: ViewModifier {
    let radius: CGFloat
    @State private var hovered = false
    func body(content: Content) -> some View {
        content
            .background(hovered ? Amb.hoverFill : Color.clear, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .onHover { hovered = $0 }
    }
}

private struct AmbHoverRow: ViewModifier {
    let radius: CGFloat
    @State private var hovered = false
    func body(content: Content) -> some View {
        content
            .environment(\.ambRowHovered, hovered)
            .background(hovered ? Amb.hoverFill : Color.clear, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .onHover { hovered = $0 }
    }
}

extension View {
    /// A hover fill behind this view.
    func ambHover(radius: CGFloat = Amb.radiusControl) -> some View { modifier(AmbHoverFill(radius: radius)) }
    /// A whole row's hover fill.
    func ambHoverRow(radius: CGFloat = Amb.radiusControl) -> some View { modifier(AmbHoverRow(radius: radius)) }
}

/// A short time for a table's Updated column: the time today, else the day ("24 Oct", with the year when it is not this one).
enum TableTime {
    nonisolated(unsafe) private static let time: DateFormatter = { let f = DateFormatter(); f.timeStyle = .short; f.dateStyle = .none; return f }()
    nonisolated(unsafe) private static let day: DateFormatter = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("d MMM"); return f }()
    nonisolated(unsafe) private static let dayYear: DateFormatter = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("d MMM yyyy"); return f }()

    static func label(_ iso: String, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let date = ChatTime.date(iso) else { return "" }
        if calendar.isDate(date, inSameDayAs: now) { return time.string(from: date) }
        return calendar.isDate(date, equalTo: now, toGranularity: .year) ? day.string(from: date) : dayYear.string(from: date)
    }
}

/// Compact Mac buttons for table toolbars, bars and composers (the shared styles keep a 44pt touch target).
struct AmbCompactButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, ghost, icon }
    let kind: Kind
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let scale = TextScale.shared.factor
        configuration.label
            .font(.amb(.footnote).weight(.medium))
            .padding(.horizontal, kind == .icon ? 6 : 12)
            .frame(minWidth: kind == .icon ? 28 * scale : nil, minHeight: 28 * scale)
            .foregroundStyle(foreground)
            .background(fill(configuration.isPressed), in: RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous))
            .overlay { if kind == .secondary { RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous).stroke(Amb.borderStrong) } }
            .opacity(enabled ? 1 : 0.45)
            .contentShape(RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous))
            .onHover { hovered = $0 }
    }

    private var foreground: Color {
        switch kind {
        case .primary: Amb.primaryForeground
        case .secondary: Amb.foreground
        case .ghost: Amb.secondaryForeground
        case .icon: hovered ? Amb.foreground : Amb.mutedForeground
        }
    }

    private func fill(_ pressed: Bool) -> Color {
        switch kind {
        case .primary: Amb.primaryButton.opacity(pressed ? 0.85 : 1)
        case .secondary: pressed ? Amb.selectedFill : (hovered ? Amb.hoverFill : Amb.muted)
        case .ghost, .icon: pressed ? Amb.selectedFill : (hovered ? Amb.hoverFill : .clear)
        }
    }
}

extension ButtonStyle where Self == AmbCompactButtonStyle {
    static var ambCompactPrimary: AmbCompactButtonStyle { .init(kind: .primary) }
    static var ambCompactSecondary: AmbCompactButtonStyle { .init(kind: .secondary) }
    static var ambCompactGhost: AmbCompactButtonStyle { .init(kind: .ghost) }
    static var ambCompactIcon: AmbCompactButtonStyle { .init(kind: .icon) }
}

/// A table row's hover and selected fills and the hairline under it, all edge to edge, so the fills sit flush between
/// the rules and a group's last row is closed off too.
struct AmbTableRule: ViewModifier {
    var selected = false
    func body(content: Content) -> some View {
        content
            .background(selected ? Amb.selectedFill : .clear)
            .ambHoverRow(radius: 0)
            .overlay(alignment: .bottom) {
                Rectangle().fill(Amb.border).frame(height: 1).accessibilityHidden(true)
            }
    }
}

/// The ••• menu's items as a SwiftUI menu, for right-click.
struct AmbTableMenuItems: View {
    let items: [NativeMessageAction]
    var body: some View {
        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
            if item.children.isEmpty {
                Button { item.perform?() } label: { label(item) }
            } else {
                Menu { AmbTableMenuItems(items: item.children) } label: { label(item) }
            }
        }
    }
    @ViewBuilder private func label(_ item: NativeMessageAction) -> some View {
        if item.symbol.isEmpty { Text(item.title) } else { Label(item.title, systemImage: item.symbol) }
    }
}

/// A square tick box in the accent when ticked (selection is an interaction: the accent's job).
struct AmbTableCheckbox: View {
    enum State { case off, on, mixed }
    let state: State
    let label: String
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            ZStack {
                RoundedRectangle(cornerRadius: 4, style: .continuous).fill(state == .off ? Color.clear : Amb.primaryButton)
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(state == .off ? Amb.mutedForeground : .clear, lineWidth: 1.25)
                if state == .on { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Amb.primaryForeground) }
                if state == .mixed { Capsule().fill(Amb.primaryForeground).frame(width: 8, height: 2) }
            }
            .frame(width: 16, height: 16)
            .opacity(enabled ? 1 : 0.4)
            .frame(width: 16, height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(state == .on ? "Selected" : state == .mixed ? "Some selected" : "Not selected")
    }
}

/// A group row: fold chevron, mark, name and count, an optional + (new item in this group), and a rule under it.
struct AmbTableGroupRow<Mark: View>: View {
    let id: String
    let title: String
    let count: Int
    let closed: Bool
    let toggle: () -> Void
    var addHelp: String? = nil
    var add: (() -> Void)? = nil
    @ViewBuilder let mark: () -> Mark

    var body: some View {
        HStack(spacing: Amb.Space.sm) {
            Button(action: toggle) {
                Image(systemName: closed ? "chevron.right" : "chevron.down").font(.amb(.caption).weight(.semibold))
                    .foregroundStyle(Amb.mutedForeground).frame(width: 16, height: 16).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(closed ? "Show" : "Hide") \(title)")
            .accessibilityIdentifier("table.group.toggle.\(id)")
            mark()
            Text(title).font(.amb(.subheadline).weight(.semibold)).foregroundStyle(Amb.foreground).lineLimit(1)
            Text("\(count)").font(.amb(.subheadline)).foregroundStyle(Amb.mutedForeground).monospacedDigit()
            if let add {
                Button(action: add) {
                    Image(systemName: "plus").font(.amb(.caption).weight(.semibold)).foregroundStyle(Amb.mutedForeground)
                        .frame(width: 20, height: 20).contentShape(Rectangle())
                }
                .buttonStyle(.plain).ambHover()
                .help(addHelp ?? "New")
                .accessibilityLabel(addHelp ?? "New")
                .accessibilityIdentifier("table.group.new.\(id)")
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, AmbTable.gutter).padding(.trailing, Amb.ListLayout.trailing)
        .padding(.top, Amb.ListLayout.sectionTop).padding(.bottom, Amb.Space.sm)
        .overlay(alignment: .bottom) { Rectangle().fill(Amb.border).frame(height: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isHeader)
    }
}

/// A quiet section label: an optional mark, the name and a count. Space above it, no rule.
struct AmbTableSectionLabel: View {
    let title: String
    var count: Int? = nil
    var body: some View {
        HStack(spacing: Amb.Space.sm) {
            Text(title).foregroundStyle(Amb.secondaryForeground)
            if let count { Text("\(count)").foregroundStyle(Amb.mutedForeground).monospacedDigit() }
        }
        .font(.amb(.footnote).weight(.medium))
        .padding(.leading, AmbTable.gutter).padding(.trailing, Amb.ListLayout.trailing)
        .padding(.top, Amb.ListLayout.sectionTop).padding(.bottom, Amb.ListLayout.sectionBottom)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// The floating bar for ticked rows: "N selected", the actions, and ✕ to clear.
struct AmbBulkBar<Actions: View>: View {
    let count: Int
    let identifier: String
    let clear: () -> Void
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: 2) {
            Text("\(count) selected").font(.amb(.footnote).weight(.semibold)).foregroundStyle(Amb.foreground)
                .monospacedDigit().padding(.horizontal, 10)
            AmbBulkBarDivider()
            actions()
            AmbBulkBarDivider()
            Button(action: clear) { Image(systemName: "xmark") }
                .buttonStyle(.ambCompactIcon).help("Clear selection (Esc)")
                .accessibilityLabel("Clear selection").accessibilityIdentifier("\(identifier).clear")
        }
        .font(.amb(.footnote))
        .padding(6)
        .background(Amb.raised, in: RoundedRectangle(cornerRadius: Amb.radiusPanel, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Amb.radiusPanel, style: .continuous).stroke(Amb.borderStrong))
        .shadow(color: .black.opacity(0.18), radius: 16, y: 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Bulk actions")
        .accessibilityIdentifier(identifier)
    }
}

struct AmbBulkBarDivider: View {
    var body: some View { Rectangle().fill(Amb.border).frame(width: 1, height: 18).padding(.horizontal, 4) }
}

/// A menu in the bulk bar (Status, Assignee…).
struct AmbBulkBarMenu<Items: View>: View {
    let title: String
    let symbol: String
    let identifier: String
    @ViewBuilder let items: () -> Items

    var body: some View {
        // A button-style menu draws its own label, so the label follows the app text size (a borderless one stays small).
        Menu { items() } label: { Label(title, systemImage: symbol).font(.amb(.footnote).weight(.medium)).fixedSize().contentShape(Rectangle()) }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .foregroundStyle(Amb.secondaryForeground)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .ambHover()
            .accessibilityIdentifier(identifier)
    }
}

/// A plain action in the bulk bar (Archive), styled like its menus.
struct AmbBulkBarButton: View {
    let title: String
    let symbol: String
    let identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) { Label(title, systemImage: symbol).font(.amb(.footnote).weight(.medium)).fixedSize() }
            .buttonStyle(.plain)
            .foregroundStyle(Amb.secondaryForeground)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .ambHover()
            .accessibilityIdentifier(identifier)
    }
}

/// The toolbar's search field.
struct AmbTableSearchField: View {
    let prompt: String
    @Binding var text: String
    let identifier: String
    var width: CGFloat = 240

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(Amb.mutedForeground).accessibilityHidden(true)
            TextField(prompt, text: $text).textFieldStyle(.plain).accessibilityIdentifier(identifier)
        }
        .font(.amb(.footnote))
        // Shrinks in a narrow window rather than pushing the toolbar wider than its pane; grows with the text size.
        .padding(.horizontal, 10).padding(.vertical, 5)
        .frame(minWidth: 100, idealWidth: width, maxWidth: width)
        .overlay(RoundedRectangle(cornerRadius: Amb.radiusControl).stroke(Amb.borderStrong))
    }
}

/// A toolbar menu reading "Sort: Updated" or "Group: Status", with the choices ticked.
struct AmbTableToolbarMenu<Value: Hashable>: View {
    let symbol: String
    let title: String
    let values: [Value]
    let label: (Value) -> String
    @Binding var selection: Value
    let identifier: String

    var body: some View {
        // Full "Sort: Updated"; at large text sizes the icon alone (the text is its tooltip and accessibility label).
        menu(compact: TextScale.shared.factor >= 1.3)
    }

    private func menu(compact: Bool) -> some View {
        Menu {
            ForEach(values, id: \.self) { value in
                Button { selection = value } label: {
                    if selection == value { Label(label(value), systemImage: "checkmark") } else { Text(label(value)) }
                }
            }
        } label: {
            Group {
                if compact {
                    Image(systemName: symbol)
                } else {
                    Label { Text(title + ": " + label(selection)) } icon: { Image(systemName: symbol) }
                }
            }
            .font(.amb(.footnote).weight(.medium)).padding(.horizontal, 6).padding(.vertical, 4).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .foregroundStyle(Amb.secondaryForeground)
        .help(title + ": " + label(selection))
        .accessibilityLabel(title + ": " + label(selection))
        .accessibilityIdentifier(identifier)
    }
}
#endif
