import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The card of every question a page asks. It lies over the page, so it says first that the page
/// asks; its line and its shadow set it apart, and the page around it keeps its colours. With
/// little height the content scrolls and the answers stay in view. No key answers it by itself.
struct BrowserPromptCard<Content: View, Buttons: View>: View {
    /// What the page does: it says something, or asks for something.
    let label: String
    let title: String
    let content: Content
    let buttons: Buttons
    @Environment(\.browserWords) private var words

    // The width of a small dialog.
    private static var width: Double { 400 }

    init(
        label: String, title: String, @ViewBuilder content: () -> Content,
        @ViewBuilder buttons: () -> Buttons
    ) {
        self.label = label
        self.title = title
        self.content = content()
        self.buttons = buttons()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.dialog, style: .continuous)
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            ViewThatFits(in: .vertical) {
                question
                // The ring of the keyboard focus reaches past a field.
                ScrollView { question.padding(Tokens.Spacing.xs) }
                    .padding(-Tokens.Spacing.xs)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Tokens.Spacing.s) { buttons }
                VStack(alignment: .trailing, spacing: Tokens.Spacing.s) { buttons }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .layoutPriority(1)
        }
        .padding(Tokens.Spacing.l)
        .frame(maxWidth: Self.width)
        .background { shape.fill(Color.av.bgPopover).floatingShadow() }
        .overlay(shape.strokeBorder(Color.av.separator, lineWidth: 1))
        .padding(Tokens.Spacing.s)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }

    private var question: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Label(words(label), systemImage: "globe")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                // Whole, on as many lines as it needs: the end of a host says whose it is.
                Text(verbatim: title)
                    .avStyle("dialogTitle")
                    .foregroundStyle(Color.av.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Words that come from the page, behind a line as a quote has, so nobody takes them for Aviary's.
struct BrowserPageWords: View {
    let text: String

    var body: some View {
        Text(verbatim: text)
            .avStyle("body")
            .foregroundStyle(Color.av.textPrimary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, Tokens.Spacing.m)
            .overlay(alignment: .leading) {
                Rectangle().fill(Color.av.fieldBorder).frame(width: 1)
            }
    }
}

/// A sentence of Aviary's own on such a card.
private struct BrowserCardLine: View {
    let text: String
    var style = "body"
    @Environment(\.browserWords) private var words

    var body: some View {
        Text(verbatim: words(text))
            .avStyle(style)
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The file chooser of a page. The person names paths in the run's VM, one per line:
/// the project folder or `/home/agent/Downloads`. The guest checks every path and refuses one
/// outside them. Everything from the VM is shown as plain text.
struct BrowserFileChooserSheet: View {
    let chooser: BrowserFileChooserRow
    let hostTitle: String
    let onAnswer: ([String]) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool
    @Environment(\.browserWords) private var words

    // Room for five paths.
    private static let pathsHeight = 96.0

    var body: some View {
        BrowserPromptCard(
            label: chooser.multiple ? "This page asks for files" : "This page asks for a file",
            title: hostTitle
        ) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                paths
                BrowserCardLine(
                    text: "Paths in the run's VM, one per line. Only the project folder and "
                        + "Downloads work.", style: "caption")
                if !chooser.accept.isEmpty {
                    BrowserCardLine(
                        text: "Accepts: " + String(chooser.accept.prefix(200)), style: "caption")
                }
            }
        } buttons: {
            Button(words("Cancel")) { onAnswer([]) }.buttonStyle(.secondaryPill)
            Button(words("Choose")) {
                onAnswer(BrowserChooserPaths.parse(text, multiple: chooser.multiple))
            }
            .buttonStyle(.primaryPill)
            .disabled(BrowserChooserPaths.parse(text).isEmpty)
        }
    }

    /// A field of several lines, with the look of the other fields.
    private var paths: some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.field, style: .continuous)
        return TextEditor(text: $text)
            .avStyle("mono")
            .foregroundStyle(Color.av.textPrimary)
            .scrollContentBackground(.hidden)
            .focused($focused)
            .padding(Tokens.Spacing.s)
            .frame(height: Self.pathsHeight)
            .background(Color.av.field, in: shape)
            .overlay(shape.strokeBorder(Color.av.fieldBorder, lineWidth: 1))
            .cardFocusRing(focused, radius: Tokens.Radius.field)
            .accessibilityLabel("Paths in the run's VM")
    }
}

/// The HTTP sign-in sheet. The password goes through the secret path: the page in the
/// VM gets a fake, the real value goes to the Keychain and the gateway. The host and realm come
/// from the VM and are shown as plain text.
struct BrowserSignInSheet: View {
    let auth: BrowserAuthRow
    let onSignIn: (String, String) -> Void
    let onCancel: () -> Void
    @State private var user = ""
    @State private var password = ""
    @Environment(\.browserWords) private var words

    var body: some View {
        BrowserPromptCard(label: "This site asks you to sign in", title: auth.host) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                TextField(words("User name"), text: $user).aviaryField()
                SecureField(words("Password"), text: $password).aviaryField()
                BrowserCardLine(text: RunBrowserText.signInShort, style: "caption")
            }
            BrowserCardLine(
                text: "The VM gets a stand-in. The password stays in your Keychain and is sent "
                    + "only to this site over https.", style: "caption")
            if !auth.realm.isEmpty {
                BrowserCardLine(text: "Realm: " + String(auth.realm.prefix(200)), style: "caption")
            }
        } buttons: {
            Button(words("Cancel")) {
                password = ""
                onCancel()
            }
            .buttonStyle(.secondaryPill)
            Button(words("Sign In")) {
                let typed = password
                password = ""
                onSignIn(user, typed)
            }
            .buttonStyle(.primaryPill)
            .disabled(password.utf8.count < 8)
        }
    }
}
