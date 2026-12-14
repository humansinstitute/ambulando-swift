import SwiftUI
import AmbulandoCore

/// Ambulando visual foundations: Phase 1 of the UX lab (`andymdavid/ambulando-swift` @ db8c30a), final values with the
/// accessibility corrections recorded in docs/visual-foundations.md, matching the Android tokens.
enum Amb {
    fileprivate static func dynamicUI(_ light: UInt32, _ dark: UInt32) -> PlatformColor { .dynamic(light, dark) }
    private static func dynamic(_ light: UInt32, _ dark: UInt32) -> Color { Color(dynamicUI(light, dark)) }

    /// Page surface and cards: white in light, near-black in dark.
    static let background = dynamic(0xFFFFFF, 0x0F1011)
    static let card = dynamic(0xFFFFFF, 0x141516)
    /// Unified Deck surfaces: soft white / near-black page, raised neutral briefing card, and subtle hairlines.
    static let deckPage = dynamic(0xFAFAFB, 0x0E0E10)
    static let deckBriefing = dynamic(0xF2F2F5, 0x1D1D20)
    static let deckDivider = dynamic(0xE6E6EA, 0x242427)
    /// Recessed chrome: the sidebar, nested grouping.
    static let canvas = dynamic(0xF7F7F8, 0x08090A)
    static let sidebar = canvas
    /// Menus and popovers.
    static let raised = dynamic(0xFFFFFF, 0x1C1C1F)
    /// Secondary-button and chip fill.
    static let muted = dynamic(0xF0F0F2, 0x191A1B)
    /// Selected row: ink text on this fill, no colour.
    static let selectedFill = dynamic(0xE9E9ED, 0x232326)

    /// Ink: content and headings. Four text levels: ink, secondary, muted, faint.
    static let foreground = dynamic(ChatTextPalette.foreground(false), ChatTextPalette.foreground(true))
    static let secondaryForeground = dynamic(ChatTextPalette.secondary(false), ChatTextPalette.secondary(true))
    static let mutedForeground = dynamic(ChatTextPalette.muted(false), ChatTextPalette.muted(true))
    /// Hints and placeholders. Never the only carrier of information.
    static let faint = dynamic(ChatTextPalette.faint(false), ChatTextPalette.faint(true))

    static let border = dynamic(0xEBEBEE, 0x23252A)
    /// Focused fields and popover edges.
    static let borderStrong = dynamic(0xDCDCE1, 0x34343A)

    /// The single interaction accent: tint, focus, cursor, mentions, unread dots, non-text marks. Not for body text
    /// in dark (4.4:1); use `primaryText` there.
    static let primary = dynamic(0x6E56CF, 0x7C6AE6)
    /// Filled primary button background (dark is darker than `primary` so the white label reaches about 5:1).
    static let primaryButton = dynamic(0x6E56CF, 0x6E5BDC)
    static let primaryForeground = Color(PlatformColor(hex: 0xFFFFFF))
    /// Accent used as text or a glyph on a surface.
    static let primaryText = dynamic(0x6E56CF, 0xC6BBFF)
    /// Soft accent fill (mention pill, drop target) and its text.
    static let accent = dynamic(0xF0EDFC, 0x24203A)
    static let accentForeground = dynamic(0x5A43B8, 0xC6BBFF)
    /// Headings are ink, never accent.
    static let itemHeading = foreground
    /// Fallback avatars and property chips: neutral, not the accent.
    static let monogram = dynamic(0xE4E4E8, 0x2A2B30)
    static let monogramForeground = dynamic(0x3A3B40, 0xD0D1D6)
    /// Pointer hover / pressed overlay.
    static let hoverFill = dynamic(0xF5F5F6, 0x1B1C1D)

    // Semantic states are unchanged and never flattened into the accent.
    static let destructive = dynamic(0xB42318, 0xFCA59D)
    static let destructiveBackground = dynamic(0xFEECEB, 0x411710)
    static let success = dynamic(0x25613E, 0xA4D1B5)
    static let successBackground = dynamic(0xE6F2E9, 0x203D2C)
    static let warning = dynamic(0x805400, 0xF3CF80)
    static let warningBackground = dynamic(0xFFF3D6, 0x40331C)
    static let info = dynamic(0x215C85, 0xADD2F0)
    static let infoBackground = dynamic(0xE8F1F9, 0x20384C)
    /// Web addresses in messages and documents: a clear blue, always underlined, so a link never reads as plain text.
    static let link = dynamic(ChatTextPalette.link(false), ChatTextPalette.link(true))
    static let selectedForeground = foreground
    /// Around a document's white page: a neutral grey in both appearances (what sits on it is drawn light too).
    static let paperSurround = Color(PlatformColor(hex: 0xF4F4F6))
    /// Ink on the white document page in both appearances.
    static let paperInk = Color(PlatformColor(hex: 0x10162B))
    static let brandOrange = Color(PlatformColor(hex: 0xBF4D0D))
    static let brandNavy = Color(PlatformColor(hex: 0x10162B))

    /// Spacing scale; new and reworked views use these instead of literal paddings.
    enum Space {
        static let xxs: CGFloat = 2, xs: CGFloat = 4, sm: CGFloat = 8, md: CGFloat = 12
        static let lg: CGFloat = 16, xl: CGFloat = 24, xxl: CGFloat = 32
    }

    static let radiusPanel: CGFloat = 10      // --radius-panel 0.625rem
    static let radiusControl: CGFloat = 6     // --radius-control 0.375rem
    static let touchTarget: CGFloat = 44      // --touch-target 2.75rem

    // Computed so they follow the app text size (`TextScale`).
    @MainActor static var editorial: Font { .amb(.title2, design: .serif) }   // Geist semibold (was the editorial serif)
    /// The document title keeps its serif; document content is outside the Geist adoption.
    @MainActor static var documentTitle: Font { .ambSystem(.title2, design: .serif).weight(.semibold) }
    @MainActor static var heading: Font { .amb(.headline) }
    @MainActor static var code: Font { .amb(.footnote, design: .monospaced) }
}

extension Amb {
    /// Segmented controls as the web's active tab (`.chat-channel-tab-item.active`): solid primary, white label.
    static func applyControlAppearance() {
        #if os(iOS)
        let control = UISegmentedControl.appearance()
        control.selectedSegmentTintColor = dynamicUI(0x6E56CF, 0x6E5BDC)          // primaryButton
        control.setTitleTextAttributes([.foregroundColor: dynamicUI(0xFFFFFF, 0xFFFFFF)], for: .selected)   // primaryForeground
        control.setTitleTextAttributes([.foregroundColor: dynamicUI(ChatTextPalette.foreground(false), ChatTextPalette.foreground(true))], for: .normal)
        control.backgroundColor = dynamicUI(0xF0F0F2, 0x191A1B)                    // muted
        #endif
    }
}

/// Approved passage artwork on its original white backing (never recoloured or clipped).
struct PassageMark: View {
    var size: CGFloat = 32
    var body: some View {
        Image("PassageMark")
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.18, style: .continuous))
            .accessibilityLabel("Ambulando")
    }
}

struct BrandHeader: View {
    var subtitle: String?
    var body: some View {
        VStack(spacing: 12) {
            PassageMark(size: 64)
            Text(Product.name).font(.amb(.largeTitle, design: .serif)).foregroundStyle(Amb.foreground)
            if let subtitle { Text(subtitle).font(.amb(.subheadline)).foregroundStyle(Amb.mutedForeground).multilineTextAlignment(.center) }
        }
        .frame(maxWidth: .infinity)
    }
}

/// Pointer hover, only where a pointer exists (the Mac and iPad); a no-op on touch-only devices.
private struct HoverFill: ViewModifier {
    let radius: CGFloat
    @State private var hovering = false
    func body(content: Content) -> some View {
        content
            .background(hovering ? Amb.hoverFill : Color.clear, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .onHover { hovering = $0 }
    }
}

/// Filled accent button, white label.
struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.amb(.body).weight(.medium))
            .frame(maxWidth: .infinity, minHeight: Amb.touchTarget)
            .foregroundStyle(Amb.primaryForeground)
            .background(Amb.primaryButton.opacity(enabled ? (configuration.isPressed ? 0.85 : 1) : 0.45),
                        in: RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous))
    }
}

/// Muted fill, ink label. `destructive` turns the label red; it never fills red.
struct SecondaryButtonStyle: ButtonStyle {
    var destructive = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.amb(.body).weight(.medium))
            .frame(maxWidth: .infinity, minHeight: Amb.touchTarget)
            .foregroundStyle(destructive ? Amb.destructive : Amb.foreground)
            .background(configuration.isPressed ? Amb.selectedFill : Amb.muted,
                        in: RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous).stroke(Amb.borderStrong, lineWidth: 1))
            .opacity(enabled ? 1 : 0.45)
            .contentShape(RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous))
            .modifier(HoverFill(radius: Amb.radiusControl))
    }
}

/// No fill; accent text. For tertiary actions beside a primary one.
struct GhostButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.amb(.body).weight(.medium))
            .frame(minHeight: Amb.touchTarget)
            .padding(.horizontal, Amb.Space.md)
            .foregroundStyle(Amb.primaryText)
            .background(configuration.isPressed ? Amb.hoverFill : Color.clear,
                        in: RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous))
            .opacity(enabled ? 1 : 0.45)
            .contentShape(RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous))
            .modifier(HoverFill(radius: Amb.radiusControl))
    }
}

/// A glyph-only control: muted glyph, a 44pt target, hover and press overlay.
struct IconButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Amb.mutedForeground)
            .frame(minWidth: Amb.touchTarget, minHeight: Amb.touchTarget)
            .background(configuration.isPressed ? Amb.hoverFill : Color.clear,
                        in: RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous))
            .opacity(enabled ? 1 : 0.45)
            .contentShape(Rectangle())
            .modifier(HoverFill(radius: Amb.radiusControl))
    }
}

extension ButtonStyle where Self == SecondaryButtonStyle {
    static var ambSecondary: SecondaryButtonStyle { .init() }
    static var ambDestructive: SecondaryButtonStyle { .init(destructive: true) }
}
extension ButtonStyle where Self == GhostButtonStyle { static var ambGhost: GhostButtonStyle { .init() } }
extension ButtonStyle where Self == IconButtonStyle { static var ambIcon: IconButtonStyle { .init() } }

struct CardModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(Amb.Space.lg)
            .background(Amb.card, in: RoundedRectangle(cornerRadius: Amb.radiusPanel, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Amb.radiusPanel, style: .continuous).stroke(Amb.border, lineWidth: 1))
    }
}

extension View {
    func ambCard() -> some View { modifier(CardModifier()) }
    /// Rows of a grouped list on the theme's card colour (the system grey clashes with the dark navy palette).
    func ambListRows() -> some View { listRowBackground(Amb.card) }
}

/// Inline notice using the semantic status palettes.
struct Notice: View {
    enum Tone { case info, warning, error, success }
    let tone: Tone
    let text: String

    var body: some View {
        let (fg, bg, icon): (Color, Color, String) = switch tone {
        case .info: (Amb.info, Amb.infoBackground, "info.circle")
        case .warning: (Amb.warning, Amb.warningBackground, "exclamationmark.triangle")
        case .error: (Amb.destructive, Amb.destructiveBackground, "xmark.octagon")
        case .success: (Amb.success, Amb.successBackground, "checkmark.circle")
        }
        Label(text, systemImage: icon)
            .font(.amb(.footnote))
            .foregroundStyle(fg)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(bg, in: RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous))
    }
}

enum AppearancePreference: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
    var colorScheme: ColorScheme? { switch self { case .system: nil; case .light: .light; case .dark: .dark } }
}


extension Amb {
    static func taskStatus(_ state: String) -> Color {
        Color(PlatformColor(hex: (TaskState(rawValue: state) ?? .new).statusRGB))
    }
}

/// A readable label in both themes; the dot and tint share the web status palette.
struct TaskStatusBadge: View {
    let state: String
    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(Amb.taskStatus(state)).frame(width: 8, height: 8).accessibilityHidden(true)
            Text(TaskState(rawValue: state)?.label ?? state)
        }
        .font(.amb(.caption)).foregroundStyle(Amb.foreground)
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(Amb.taskStatus(state).opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .combine)
    }
}
