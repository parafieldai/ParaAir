import SwiftUI
import AppKit

// ParaAir's interface language, "Air", built from the system's own parts. Controls are native: Liquid Glass on macOS 26
// and later, the standard bordered controls before it. Glass is only for what floats and acts (a view's main buttons, the
// toolbar, the menu bar panel's menu); content sits on plain grouped cards, as Apple's materials guidance asks. Text uses
// the system's label colours, so it stays legible on glass and follows Increase Contrast. Two things are ParaAir's own:
// the paper airplane over its valley (AirScene), whose weather is the drive's state, and the mark's sage as the tint.
// docs/app-design.md describes the system; this file is its only source of values.

// MARK: - Tokens

enum Air {
    // Surfaces and text, all the system's.
    static let paper = Color(nsColor: .windowBackgroundColor)
    static let ink = Color.primary
    static let quiet = Color.secondary
    /// A card of rows on the window.
    static let card = adaptive(dark: (0xFFFFFF, 0.055), light: (0x000000, 0.035))
    /// A row or control under the pointer.
    static let muted = adaptive(dark: (0xFFFFFF, 0.09), light: (0x000000, 0.06))
    /// The empty part of a meter.
    static let track = adaptive(dark: (0xFFFFFF, 0.14), light: (0x000000, 0.1))
    /// The edge of a field, found by its outline.
    static let controlEdge = adaptive(dark: (0xFFFFFF, 0.28), light: (0x000000, 0.26))
    static let cardEdge = adaptive(dark: (0xFFFFFF, 0.08), light: (0x000000, 0.07))
    static let fieldFill = adaptive(dark: (0xFFFFFF, 0.05), light: (0xFFFFFF, 1))

    /// The tint: the mark's sage. White on it is 6.1:1 in light mode and 5.0:1 in dark.
    static let accent = adaptive(dark: 0x4A7A66, light: 0x3F6B5A)
    /// The mark's green itself (BrandIconGeometry.palette[2]).
    static let markGreen = adaptive(dark: 0x9AC7B4, light: 0x7DB49D)

    // Status tones, for symbols.
    static let good = adaptive(dark: 0x9AC7B4, light: 0x3F6B5A)
    static let attention = adaptive(dark: 0xF0B95C, light: 0x9A5B00)
    static let problem = adaptive(dark: 0xFF8A78, light: 0xB3261E)

    // Spacing on a 4-point scale, and the corner radii.
    enum Space {
        static let xs: CGFloat = 4, sm: CGFloat = 8, md: CGFloat = 12, lg: CGFloat = 16, xl: CGFloat = 24, xxl: CGFloat = 32
        /// The window's margin and the gap between sections.
        static let page: CGFloat = 28, section: CGFloat = 28
    }
    enum Radius {
        /// A card inside a window, nested boxes inside a card, and fields.
        static let sheet: CGFloat = 16, inset: CGFloat = 10, field: CGFloat = 7
    }
    enum Size {
        static let hero: CGFloat = 28, title: CGFloat = 22, figure: CGFloat = 32
    }

    // MARK: Colour helpers

    private static func ns(_ rgb: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: alpha)
    }

    private static func dynamic(dark: NSColor, light: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }

    static func adaptive(dark: UInt32, light: UInt32) -> Color { dynamic(dark: ns(dark), light: ns(light)) }
    static func adaptive(dark: (UInt32, CGFloat), light: (UInt32, CGFloat)) -> Color {
        dynamic(dark: ns(dark.0, dark.1), light: ns(light.0, light.1))
    }
}

// MARK: - Motion

/// Springs without bounce, so anything under way can be reversed from where it is. Nothing loops.
enum AirMotion {
    /// Content arriving or a layout settling.
    static let settle = Animation.smooth(duration: 0.35)
    /// Hover and press.
    static let hover = Animation.easeOut(duration: 0.12)
}

/// The snapshot harness turns this off: captures show a still frame, with bordered buttons where the app has Liquid Glass,
/// which an offscreen bitmap can't draw (the whole view would come out empty).
private struct AirAmbientMotionKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    var airAmbientMotion: Bool {
        get { self[AirAmbientMotionKey.self] }
        set { self[AirAmbientMotionKey.self] = newValue }
    }
}

private struct AirAnimationModifier<Value: Equatable>: ViewModifier {
    let animation: Animation
    let value: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View { content.animation(reduceMotion ? nil : animation, value: value) }
}

private struct AirArrival: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content.transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -6)))
    }
}

extension View {
    /// A row, notice or detail arriving from under what opened it; under Reduce Motion it only fades.
    func airArrival() -> some View { modifier(AirArrival()) }
    /// Animates changes to `value` on `animation`; under Reduce Motion the change is immediate.
    func airAnimation<Value: Equatable>(_ animation: Animation = AirMotion.settle, value: Value) -> some View {
        modifier(AirAnimationModifier(animation: animation, value: value))
    }
}

// MARK: - Type

extension View {
    /// Display type: San Francisco semibold, tracked in a little as it grows.
    func airDisplay(_ size: CGFloat, weight: Font.Weight = .semibold) -> some View {
        font(.system(size: size, weight: weight)).tracking(-size * 0.018)
    }
    /// A section's name above its card.
    func airHeading() -> some View { font(.headline).foregroundStyle(Air.ink) }
}

extension Font {
    /// The figure beside a plan or a size ("1 TB"), in tabular digits.
    static let airFigure = Font.system(size: Air.Size.figure, weight: .semibold).monospacedDigit()
}

// MARK: - Surfaces

/// A box that holds a choice or a longer text: a flat card with a hairline edge.
struct AirSurface: View {
    var radius: CGFloat = Air.Radius.sheet

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(Air.card)
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Air.cardEdge, lineWidth: 1))
            .accessibilityHidden(true)
    }
}

extension View {
    /// The styles every ParaAir view shares. `paper` paints the window's background behind it; the menu bar panel leaves
    /// it out, so the system's own material shows.
    func airSurface(paper: Bool = true) -> some View {
        buttonStyle(.airOutline)
            .toggleStyle(.airSwitch)
            .disclosureGroupStyle(.air)
            .labeledContentStyle(.air)
            .tint(Air.accent)
            .foregroundStyle(Air.ink)
            .background { if paper { Air.paper.ignoresSafeArea() } }
    }
}

/// A group of rows on one card, its name above and a note below, as System Settings groups them. With no rows only the
/// name and note show.
struct AirSection<Content: View, Header: View, Footer: View>: View {
    @ViewBuilder let content: Content
    @ViewBuilder let header: Header
    @ViewBuilder let footer: Footer

    init(@ViewBuilder content: () -> Content, @ViewBuilder header: () -> Header = { EmptyView() },
         @ViewBuilder footer: () -> Footer = { EmptyView() }) {
        self.content = content(); self.header = header(); self.footer = footer()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Air.Space.sm) {
            header.airHeading().padding(.horizontal, AirRows<Content>.inset)
            AirRows { content }
            footer.font(.callout).foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, AirRows<Content>.inset)
        }
        .accessibilityElement(children: .contain)
    }
}

/// Something that matters on this page, in a card above everything else: what it is, why, and what to do about it.
struct AirNotice<Fix: View>: View {
    let tone: HomePresentation.Tone
    let title: String
    var text: String?
    @ViewBuilder let fix: Fix

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            AirRowSymbol(name: StatusLabel.symbol(tone), color: StatusLabel.color(tone)).padding(.top, 1)
            VStack(alignment: .leading, spacing: Air.Space.sm) {
                Text(title).fontWeight(.medium).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if let text { Text(text).foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
                Group(subviews: fix) { buttons in
                    if !buttons.isEmpty { HStack(spacing: 10) { ForEach(buttons) { $0 } }.padding(.top, Air.Space.sm) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(18)
        .background(AirSurface())
    }
}

/// One task in a sheet, as tall as it needs to be: a title, its content, and the buttons that end it.
struct AirSheet<Content: View, Actions: View>: View {
    let title: String
    var width: CGFloat = 440
    @ViewBuilder let content: Content
    @ViewBuilder let actions: Actions

    var body: some View {
        VStack(alignment: .leading, spacing: Air.Space.xl) {
            Text(title).airDisplay(Air.Size.title).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            content
            HStack(spacing: 10) { actions }.controlSize(.large).frame(maxWidth: .infinity, alignment: .trailing).padding(.top, Air.Space.xs)
        }
        .padding(Air.Space.page)
        .frame(width: width, alignment: .leading)
        .airSurface()
    }
}

/// Rows on one card, with a hairline between them that starts at the text.
struct AirRows<Content: View>: View {
    static var inset: CGFloat { 18 }
    /// Where the hairlines start: at the text, so past a row's symbol when it has one (`AirRowSymbol`).
    private let separatorInset: CGFloat
    private let content: Content

    init(symbols: Bool = false, @ViewBuilder content: () -> Content) {
        separatorInset = Self.inset + (symbols ? AirRowSymbol.column : 0); self.content = content()
    }

    var body: some View {
        Group(subviews: content) { rows in
            if !rows.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        if index > 0 { AirHairline().padding(.leading, separatorInset) }
                        row.padding(.vertical, 13).padding(.horizontal, Self.inset)
                            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                    }
                }
                .background(Air.card, in: .rect(cornerRadius: Air.Radius.sheet, style: .continuous))
            }
        }
    }
}

/// A row's leading symbol in its fixed column, so text lines up from row to row and card to card.
struct AirRowSymbol: View {
    static let width: CGFloat = 20, gap: CGFloat = 10
    static var column: CGFloat { width + gap }
    let name: String
    var color: Color = Air.quiet

    var body: some View {
        Image(systemName: name).foregroundStyle(color).frame(width: Self.width).padding(.trailing, Self.gap).accessibilityHidden(true)
    }
}

/// One hairline across its container, the system's own: a whole pixel on every display.
struct AirHairline: View {
    var body: some View { Divider().accessibilityHidden(true) }
}

/// A label and its value on one row: the label's first line in ink and any further lines quiet under it, the value
/// trailing in the quiet tone, as a settings form sets them.
struct AirLabeledContentStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Air.Space.lg) {
            Group(subviews: configuration.label) { lines in
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                        if index == 0 {
                            line.foregroundStyle(Air.ink)
                        } else {
                            line.font(.callout).foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .layoutPriority(1)
            Spacer(minLength: Air.Space.md)
            configuration.content
                .foregroundStyle(Air.quiet)
                .multilineTextAlignment(.trailing)
        }
    }
}

extension LabeledContentStyle where Self == AirLabeledContentStyle {
    static var air: AirLabeledContentStyle { AirLabeledContentStyle() }
}

// MARK: - Flow

/// Lays its views out left to right and starts a new line when the next one would cross the edge, so a row of
/// buttons wraps instead of widening its window.
struct AirFlow: Layout {
    var spacing: CGFloat = Air.Space.sm - 2
    var lineSpacing: CGFloat = Air.Space.sm - 2

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let limit = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > limit { x = 0; y += line + lineSpacing; line = 0 }
            widest = max(widest, x + size.width)
            x += size.width + spacing
            line = max(line, size.height)
        }
        return CGSize(width: min(widest, limit), height: y + line)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, line: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX { x = bounds.minX; y += line + lineSpacing; line = 0 }
            view.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(size))
            x += size.width + spacing
            line = max(line, size.height)
        }
    }
}

// MARK: - Buttons

/// A view's one main action: prominent Liquid Glass in the tint, or the prominent bordered button before macOS 26.
/// A destructive one takes the problem tone.
struct AirProminentButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View { AirFloatingButton(configuration: configuration, prominent: true) }
}

/// A floating action beside the main one, on clear Liquid Glass. Only where nothing else is glass behind it.
struct AirGlassButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View { AirFloatingButton(configuration: configuration, prominent: false) }
}

private struct AirFloatingButton: View {
    let configuration: PrimitiveButtonStyleConfiguration
    let prominent: Bool
    @Environment(\.airAmbientMotion) private var live
    @Environment(\.appearsActive) private var active
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        // The tint belongs to the main action; glass beside it stays clear.
        let tint: Color? = !prominent ? nil : configuration.role == .destructive ? Air.problemFill : Air.accent
        let button = Button(configuration).tint(tint)
        if #available(macOS 26.0, *), live {
            if let tint {
                // Behind another window the system greys the main button until its label can't be read, and ParaAir is often
                // read there, beside Finder. So there it is drawn flat in its colour; the glass, hidden, keeps its size. The
                // swap can't lose a click: the one that brings the window forward isn't a button's (SwiftUI's default,
                // `allowsWindowActivationEvents`).
                if active || !enabled {
                    button.buttonStyle(.glassProminent)
                } else {
                    button.buttonStyle(.glassProminent).hidden().overlay { Button(configuration).buttonStyle(AirFlatFill(fill: tint)) }
                }
            } else {
                button.buttonStyle(.glass)
            }
        } else if prominent {
            button.buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
        } else {
            button.buttonStyle(.bordered)
        }
    }
}

private struct AirFlatFill: ButtonStyle {
    let fill: Color

    func makeBody(configuration: Configuration) -> some View {
        Capsule().fill(fill).overlay { configuration.label.foregroundStyle(.white) }
            .opacity(configuration.isPressed ? 0.8 : 1).contentShape(Capsule())
    }
}

/// Every action that sits among content: the system's bordered capsule.
struct AirOutlineButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button(configuration).buttonStyle(.bordered).buttonBorderShape(.capsule).tint(nil)
            .foregroundStyle(configuration.role == .destructive ? AnyShapeStyle(Air.problem) : AnyShapeStyle(.primary))
    }
}

/// A button in one or two words, with a symbol where it helps. Its full name is its tooltip and VoiceOver's hint, so a short
/// label never leaves anyone guessing; its spoken name starts with the word on it, so Voice Control's "Click Open" finds it.
struct AirButton: View {
    let name: String
    let label: String
    var symbol: String?
    var role: ButtonRole?
    var fills = false
    let action: () -> Void

    init(_ name: String, label: String, symbol: String? = nil, role: ButtonRole? = nil, fills: Bool = false, action: @escaping () -> Void) {
        self.name = name; self.label = label; self.symbol = symbol; self.role = role; self.fills = fills; self.action = action
    }

    var body: some View {
        Button(role: role, action: action) {
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol).imageScale(.medium) }
                Text(label)
            }
            .fixedSize()
            .frame(maxWidth: fills ? .infinity : nil)
        }
        .help(name)
        .accessibilityLabel(spokenName)
        .accessibilityHint(spokenName == name ? "" : name)
    }

    /// The full name when it starts with the visible word ("Open in Finder" for Open), else the visible word.
    var spokenName: String { name.lowercased().hasPrefix(label.lowercased()) ? name : label }
}

/// Text only, quiet until hovered: for small actions beside a heading.
struct AirTextButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { AirTextButton(configuration: configuration) }
}

extension PrimitiveButtonStyle where Self == AirProminentButtonStyle { static var airProminent: AirProminentButtonStyle { .init() } }
extension PrimitiveButtonStyle where Self == AirGlassButtonStyle { static var airGlass: AirGlassButtonStyle { .init() } }
extension PrimitiveButtonStyle where Self == AirOutlineButtonStyle { static var airOutline: AirOutlineButtonStyle { .init() } }
extension ButtonStyle where Self == AirTextButtonStyle { static var airText: AirTextButtonStyle { .init() } }

extension Air {
    /// The fill of a destructive main button: white on it is 5:1 or more in both appearances.
    static let problemFill = adaptive(dark: 0xC2382C, light: 0xB3261E)
}

private struct AirTextButton: View {
    let configuration: ButtonStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        configuration.label
            .foregroundStyle(hovering && isEnabled ? Air.ink : Air.quiet)
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.5)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .animation(AirMotion.hover, value: hovering)
    }
}

/// A whole row that acts, as the last row of a Control Center module does: it fills under the pointer and deepens on press.
struct AirRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { AirRowButton(configuration: configuration) }
}

extension ButtonStyle where Self == AirRowButtonStyle { static var airRow: AirRowButtonStyle { .init() } }

private struct AirRowButton: View {
    let configuration: ButtonStyleConfiguration
    @State private var hovering = false

    var body: some View {
        configuration.label
            .padding(.horizontal, Air.Space.sm)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .background(Air.muted.opacity(configuration.isPressed ? 1 : hovering ? 0.65 : 0), in: .rect(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .animation(AirMotion.hover, value: hovering)
    }
}

/// A card that is one button: it lights under the pointer and gives a little on press.
struct AirCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { AirCardButton(configuration: configuration) }
}

extension ButtonStyle where Self == AirCardButtonStyle { static var airCard: AirCardButtonStyle { .init() } }

private struct AirCardButton: View {
    let configuration: ButtonStyleConfiguration
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Air.Radius.sheet, style: .continuous)
        configuration.label
            .padding(Air.Space.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(hovering || configuration.isPressed ? Air.muted : Air.card, in: shape)
            .contentShape(shape)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
            .onHover { hovering = $0 }
            .animation(AirMotion.hover, value: hovering)
            .animation(AirMotion.hover, value: configuration.isPressed)
    }
}

/// Groups glass buttons that sit together, so they are drawn in one pass and share their light.
struct AirGlassGroup<Content: View>: View {
    var spacing: CGFloat = Air.Space.sm
    @ViewBuilder let content: Content
    @Environment(\.airAmbientMotion) private var live

    var body: some View {
        if #available(macOS 26.0, *), live {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
    }
}

// MARK: - Switches

/// A toggle as a row: the label leading, the system's switch trailing.
struct AirSwitchToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        LabeledContent {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch).labelsHidden().controlSize(.mini).tint(Air.accent)
        } label: {
            configuration.label
        }
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch) }
    }
}

extension ToggleStyle where Self == AirSwitchToggleStyle { static var airSwitch: AirSwitchToggleStyle { .init() } }

// MARK: - Segmented control

/// The system's segmented picker over titled options.
struct AirSegmented<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [(value: Value, title: String)]

    init(_ title: String, selection: Binding<Value>, options: [(Value, String)]) {
        self.title = title; _selection = selection
        self.options = options.map { (value: $0.0, title: $0.1) }
    }

    var body: some View {
        Picker(title, selection: $selection) {
            ForEach(options, id: \.value) { Text($0.title).tag($0.value) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }
}

// MARK: - Menu picker

/// A pop-up choice on a bordered button: the chosen value and the system's own arrow. The menu lists the options with a
/// check beside the chosen one. VoiceOver and keyboard users get a standard pop-up button.
struct AirMenuPicker<Value: Hashable, Options: View>: View {
    let title: String
    @Binding var selection: Value
    let value: String
    @ViewBuilder let options: Options

    init(_ title: String, selection: Binding<Value>, value: String, @ViewBuilder options: () -> Options) {
        self.title = title; _selection = selection; self.value = value; self.options = options()
    }

    var body: some View {
        Menu {
            Picker(title, selection: $selection) { options }
                .pickerStyle(.inline)
                .labelsHidden()
        } label: {
            Text(value).lineLimit(1)
        }
        .menuStyle(.button)
        .buttonStyle(.airOutline)
        .fixedSize()
        .accessibilityRepresentation {
            Picker(title, selection: $selection) { options }.pickerStyle(.menu)
        }
    }
}

// MARK: - Disclosure

/// A disclosure row: the label, and a chevron that turns as the content opens under it.
struct AirDisclosureGroupStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View { AirDisclosure(configuration: configuration) }
}

extension DisclosureGroupStyle where Self == AirDisclosureGroupStyle { static var air: AirDisclosureGroupStyle { .init() } }

private struct AirDisclosure: View {
    let configuration: DisclosureGroupStyleConfiguration
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : AirMotion.settle) { configuration.isExpanded.toggle() }
            } label: {
                HStack(spacing: Air.Space.sm) {
                    configuration.label.foregroundStyle(Air.ink)
                    Spacer(minLength: 0)
                    AirChevron(open: configuration.isExpanded)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isExpanded ? "Expanded" : "Collapsed")
            .accessibilityHint(configuration.isExpanded ? "Hides the details" : "Shows the details")
            if configuration.isExpanded {
                configuration.content
                    .padding(.top, Air.Space.md)
                    .airArrival()
            }
        }
    }
}

/// The chevron of anything that opens in place.
struct AirChevron: View {
    let open: Bool
    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.tertiary)
            .rotationEffect(.degrees(open ? 90 : 0))
            .accessibilityHidden(true)
    }
}

// MARK: - Fields

/// A text or secure field: a well with a hairline edge, and the system focus ring while it has the keyboard.
private struct AirFieldModifier: ViewModifier {
    var width: CGFloat?
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Air.Radius.field, style: .continuous)
        content
            .textFieldStyle(.plain)
            .multilineTextAlignment(.leading)
            .focused($focused)
            .foregroundStyle(Air.ink)
            .padding(.horizontal, 10)
            .frame(width: width, height: 32)
            .frame(maxWidth: width == nil ? .infinity : nil)
            .background(shape.fill(Air.fieldFill))
            .overlay(shape.strokeBorder(Air.controlEdge, lineWidth: 1))
            .overlay(shape.inset(by: -3).strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 3)
                .opacity(focused ? 1 : 0).allowsHitTesting(false))
            // Focus shows at once; nothing about it animates.
            .opacity(isEnabled ? 1 : 0.55)
    }
}

extension View {
    /// Draws a TextField or SecureField as an Air field, `width` wide or filling the row.
    func airField(width: CGFloat? = nil) -> some View { modifier(AirFieldModifier(width: width)) }
}

/// A field with its label above it, as a form asks one thing after another: the label, the field across the form, and an
/// optional note under it.
struct AirFieldRow<Field: View>: View {
    let title: String
    var note: String?
    @ViewBuilder let field: Field

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.callout).foregroundStyle(Air.quiet)
            field.labelsHidden().airField()
            if let note { Text(note).font(.callout).foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true) }
        }
    }
}

// MARK: - Meter

/// A thin capsule filling to a fraction. The fill eases to a new value.
struct AirMeter: View {
    let fraction: Double
    var tone: Color = Air.accent

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule(style: .circular).fill(Air.track)
                // Nothing at zero; any other amount is at least a dot, so a little use still shows.
                let share = min(max(fraction, 0), 1)
                if share > 0 {
                    Capsule(style: .circular).fill(tone)
                        .frame(width: max(6, proxy.size.width * share))
                }
            }
        }
        .frame(height: 6)
        .airAnimation(value: fraction)
        .accessibilityHidden(true)
    }
}

// MARK: - Links and the mark

/// A web link in ink, underlined, with a tinted underline that turns ink on hover.
struct AirLink: View {
    let title: String
    let destination: URL
    @State private var hovering = false

    init(_ title: String, destination: URL) { self.title = title; self.destination = destination }

    var body: some View {
        Link(destination: destination) {
            Text(title).underline(color: hovering ? Air.ink : Air.quiet.opacity(0.6))
        }
        // A Link takes the surrounding button style; the window's bordered capsule would swallow it.
        .buttonStyle(.plain)
        .fixedSize()
        .pointerStyle(.link)
        .foregroundStyle(Air.ink)
        .tint(Air.ink)
        .onHover { inside in withAnimation(AirMotion.hover) { hovering = inside } }
        .help(destination.host ?? destination.absoluteString)
    }
}

/// ParaAir's mark from the shared polygon geometry. `badge` includes the charcoal square; without it the two flight
/// polygons render bare, in ink and the mark's green, or as one template shape.
struct ParaAirMark: View {
    var badge = true
    var template = false

    var body: some View {
        Canvas { context, size in
            let side = min(size.width, size.height)
            let origin = CGPoint(x: (size.width - side) / 2, y: (size.height - side) / 2)
            let polygons = badge ? [BrandIconGeometry.badge] + BrandIconGeometry.mark : BrandIconGeometry.mark
            let bounds = badge ? CGRect(x: 0, y: 0, width: 1024, height: 1024) : markBounds
            let scale = side / max(bounds.width, bounds.height)
            let inset = CGPoint(x: origin.x + (side - bounds.width * scale) / 2,
                                y: origin.y + (side - bounds.height * scale) / 2)
            for polygon in polygons {
                var path = Path()
                for (index, point) in polygon.points.enumerated() {
                    let mapped = CGPoint(x: inset.x + (point.x - bounds.minX) * scale,
                                         y: inset.y + (point.y - bounds.minY) * scale)
                    if index == 0 { path.move(to: mapped) } else { path.addLine(to: mapped) }
                }
                path.closeSubpath()
                let fill: Color
                if badge {
                    fill = [Self.brand(0), Self.brand(1), Self.brand(2)][polygon.color]
                } else if template {
                    fill = .primary
                } else {
                    fill = polygon.color == 1 ? Air.ink : Air.markGreen
                }
                context.fill(path, with: .color(fill))
            }
        }
        .accessibilityHidden(true)
    }

    private static func brand(_ index: Int) -> Color {
        let rgb = BrandIconGeometry.palette[index]
        return Color(.sRGB, red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }

    private var markBounds: CGRect {
        let points = BrandIconGeometry.mark.flatMap(\.points)
        let xs = points.map(\.x), ys = points.map(\.y)
        return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
    }
}
