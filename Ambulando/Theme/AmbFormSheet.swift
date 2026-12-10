import SwiftUI

/// The one modal-form layout (docs/modal-forms.md), shared with Android's `AmbFormDialog`.
///
/// On the Mac a sheet is sized to its content: 24pt inside, a semibold title, an optional one-line explanation, fields
/// with their label above, errors under the fields, then Cancel (Escape) and one filled primary action (Return),
/// bottom-right. A `NavigationStack` with toolbar items in a Mac sheet draws an empty title band, puts each label beside
/// an edge-to-edge field and the actions under a divider, which is what this replaces.
///
/// The iPhone and iPad keep their native sheet: a `NavigationStack` with an inline title, a `Form` and Cancel/confirm in
/// the toolbar, exactly as before.
struct AmbFormSheet<Fields: View>: View {
    let title: String
    var message: String? = nil
    let confirmTitle: String
    var confirmEnabled = true
    /// Locks both actions and shows progress on the primary one; fields keep what was typed.
    var working = false
    var destructive = false
    /// A save or validation failure, shown under the fields and announced.
    var error: String? = nil
    var errorIdentifier: String? = nil
    var confirmIdentifier: String? = nil
    var cancelIdentifier: String? = nil
    var cancelTitle = "Cancel"
    /// Mac width; long forms can ask for more.
    var width: CGFloat = 440
    /// Long forms scroll their fields on the Mac (up to `maxFieldsHeight`) instead of growing past the window.
    var scrolls = false
    var maxFieldsHeight: CGFloat = 520
    let onCancel: () -> Void
    let onConfirm: () -> Void
    @ViewBuilder let fields: () -> Fields

    var body: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.amb(.title2).weight(.semibold))
                .foregroundStyle(Amb.foreground)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let message, !message.isEmpty {
                Text(message)
                    .font(.amb(.subheadline))
                    .foregroundStyle(Amb.secondaryForeground)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, Amb.Space.sm)
            }
            Group {
                if scrolls {
                    ScrollView { fieldStack.padding(.trailing, Amb.Space.xs) }.frame(maxHeight: maxFieldsHeight).fixedSize(horizontal: false, vertical: true)
                } else {
                    fieldStack
                }
            }
            .padding(.top, 20)
            if let error, !error.isEmpty {
                Text(error)
                    .font(.amb(.footnote))
                    .foregroundStyle(Amb.destructive)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, Amb.Space.md)
                    .accessibilityIdentifier(errorIdentifier ?? "form.error")
            }
            HStack(spacing: Amb.Space.sm) {
                Spacer(minLength: 0)
                Button(cancelTitle, action: onCancel)
                    .buttonStyle(AmbSheetButtonStyle(kind: .secondary))
                    .keyboardShortcut(.cancelAction)
                    .disabled(working)
                    .accessibilityIdentifier(cancelIdentifier ?? "form.cancel")
                Button(action: confirm) {
                    HStack(spacing: Amb.Space.sm) {
                        if working { ProgressView().controlSize(.small).tint(Amb.primaryForeground) }
                        Text(confirmTitle)
                    }
                }
                .buttonStyle(AmbSheetButtonStyle(kind: destructive ? .destructive : .primary))
                .keyboardShortcut(.defaultAction)
                .disabled(!confirmEnabled || working)
                .accessibilityIdentifier(confirmIdentifier ?? "form.confirm")
            }
            .padding(.top, Amb.Space.xl)
        }
        .padding(Amb.Space.xl)
        .frame(width: width)
        .fixedSize(horizontal: false, vertical: true)
        .background(Amb.raised)
        .interactiveDismissDisabled(working)
        .onChange(of: error) { _, error in
            if let error, !error.isEmpty { AccessibilityNotification.Announcement(error).post() }
        }
        #else
        NavigationStack {
            Form {
                if let message, !message.isEmpty { Section { Text(message).font(.amb(.subheadline)).foregroundStyle(Amb.secondaryForeground) } }
                fields()
                if let error, !error.isEmpty {
                    Text(error).font(.amb(.footnote)).foregroundStyle(Amb.destructive).accessibilityIdentifier(errorIdentifier ?? "form.error")
                }
            }
            .navigationTitle(title)
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(cancelTitle, action: onCancel).disabled(working).accessibilityIdentifier(cancelIdentifier ?? "form.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: confirm) { if working { ProgressView().controlSize(.small) } else { Text(confirmTitle) } }
                        .disabled(!confirmEnabled || working)
                        .accessibilityIdentifier(confirmIdentifier ?? "form.confirm")
                }
            }
        }
        .interactiveDismissDisabled(working)
        #endif
    }

    private var fieldStack: some View {
        VStack(alignment: .leading, spacing: Amb.Space.lg) { fields() }
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Return reaches the default button and the field's submit; both land here, so it cannot save twice or bypass validation.
    private func confirm() {
        guard confirmEnabled, !working else { return }
        onConfirm()
    }
}

/// A labelled field for `AmbFormSheet`: on the Mac the label sits above a padded, rounded field that rings in the accent
/// when focused, with helper or error text under it; on the iPhone it is the plain `Form` row it was.
struct AmbFormTextField: View {
    let label: String
    @Binding var text: String
    var prompt: String? = nil
    var supporting: String? = nil
    var error: String? = nil
    var axis: Axis = .horizontal
    var lineLimit: ClosedRange<Int> = 1...1
    var identifier: String? = nil
    var focus: FocusState<Bool>.Binding
    var onSubmit: () -> Void = {}

    var body: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.amb(.callout).weight(.medium)).foregroundStyle(Amb.foreground)
            TextField(label, text: $text, prompt: prompt.map { Text($0).foregroundStyle(Amb.faint) }, axis: axis)
                .labelsHidden()
                .textFieldStyle(.plain)
                .font(.amb(.body))
                .lineLimit(lineLimit)
                .focused(focus)
                .onSubmit(onSubmit)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Amb.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(error != nil ? Amb.destructive : (focus.wrappedValue ? Amb.primary : Amb.borderStrong),
                                      lineWidth: focus.wrappedValue || error != nil ? 2 : 1)
                )
                .contentShape(Rectangle())
                .accessibilityLabel(label)
                .accessibilityIdentifier(identifier ?? label)
            if let below = error ?? supporting {
                Text(below)
                    .font(.amb(.footnote))
                    .foregroundStyle(error != nil ? Amb.destructive : Amb.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        #else
        TextField(label, text: $text, prompt: prompt.map { Text($0) }, axis: axis)
            .lineLimit(lineLimit)
            .focused(focus)
            .submitLabel(.done)
            .onSubmit(onSubmit)
            .accessibilityIdentifier(identifier ?? label)
        if let below = error ?? supporting {
            Text(below).font(.amb(.footnote)).foregroundStyle(error != nil ? Amb.destructive : Amb.mutedForeground)
        }
        #endif
    }
}

/// The label above a non-text control (picker, toggle group) in `AmbFormSheet` on the Mac, matching `AmbFormTextField`.
struct AmbFormLabel: View {
    let text: String
    var body: some View { Text(text).font(.amb(.callout).weight(.medium)).foregroundStyle(Amb.foreground) }
}

/// Compact Mac sheet buttons: content-width, 32pt tall, filled accent for the primary action, filled red for a
/// destructive one, muted with a hairline for Cancel.
struct AmbSheetButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, destructive }
    let kind: Kind
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous)
        configuration.label
            .font(.amb(.body).weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, Amb.Space.lg)
            .frame(minWidth: 84, minHeight: 32)
            .foregroundStyle(foreground)
            .background(background(pressed: configuration.isPressed), in: shape)
            .overlay(shape.strokeBorder(kind == .secondary ? Amb.borderStrong : .clear, lineWidth: 1))
            .opacity(enabled ? 1 : 0.45)
            .contentShape(shape)
    }

    private var foreground: Color {
        switch kind {
        case .primary: Amb.primaryForeground
        case .secondary: Amb.foreground
        case .destructive: Amb.destructiveBackground
        }
    }

    private func background(pressed: Bool) -> Color {
        switch kind {
        case .primary: Amb.primaryButton.opacity(pressed ? 0.85 : 1)
        case .secondary: pressed ? Amb.selectedFill : Amb.muted
        case .destructive: Amb.destructive.opacity(pressed ? 0.85 : 1)
        }
    }
}

/// A non-text control (picker, toggle, stepper) in `AmbFormSheet`. On the Mac its label sits above the control, which hides
/// its own; on the iPhone the control is the `Form` row it was, with its own label.
struct AmbFormRow<Control: View>: View {
    let label: String
    var supporting: String? = nil
    @ViewBuilder let control: () -> Control

    var body: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 6) {
            AmbFormLabel(text: label)
            control().labelsHidden().frame(maxWidth: .infinity, alignment: .leading)
            if let supporting {
                Text(supporting).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground).fixedSize(horizontal: false, vertical: true)
            }
        }
        #else
        control()
        if let supporting { Text(supporting).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground) }
        #endif
    }
}

/// A group of fields in `AmbFormSheet`: a `Form` section on the iPhone; on the Mac a quiet heading over its fields
/// (or just the fields when untitled), so a long form reads in parts without boxed rows.
struct AmbFormSection<Content: View>: View {
    var title: String? = nil
    var footer: String? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: Amb.Space.md) {
            if let title {
                Text(title).font(.amb(.footnote).weight(.semibold)).foregroundStyle(Amb.mutedForeground).accessibilityAddTraits(.isHeader)
            }
            content()
            if let footer {
                Text(footer).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground).fixedSize(horizontal: false, vertical: true)
            }
        }
        #else
        if let title {
            Section { content() } header: { Text(title) } footer: { if let footer { Text(footer) } }
        } else {
            Section { content() } footer: { if let footer { Text(footer) } }
        }
        #endif
    }
}
