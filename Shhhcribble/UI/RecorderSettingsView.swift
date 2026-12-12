import SwiftUI
import ShhhcribbleCore

/// Settings › Recorder. Where the user's own mailbox is, and what happens to
/// the audio it delivers.
struct RecorderSettingsView: View {
    @ObservedObject var inbox: RecorderInbox

    @AppStorage(RecorderInbox.urlKey) private var address = ""
    @AppStorage(RecorderInbox.keepAudioKey) private var keepAudio = true
    @State private var token = ""
    @State private var tokenIsSaved = Keychain.mailboxToken != nil
    @State private var result: String?

    var body: some View {
        Form {
            Section {
                TextField("Mailbox address", text: $address, prompt: Text("https://your-mailbox.workers.dev"))
                    .textContentType(.URL)
                    .onSubmit { MailboxLogin.publish() }
                HStack {
                    SecureField("Receiver token", text: $token,
                                prompt: Text(tokenIsSaved ? "Saved in your Keychain" : "Paste the token"))
                    Button("Save") {
                        Keychain.mailboxToken = token
                        tokenIsSaved = Keychain.mailboxToken != nil
                        token = ""
                        MailboxLogin.publish()
                    }
                    .disabled(token.isEmpty)
                    if tokenIsSaved {
                        Button("Forget") {
                            MailboxLogin.forget()
                            tokenIsSaved = false
                        }
                    }
                }
                HStack {
                    Button("Test Connection") {
                        Task { result = await inbox.testConnection() }
                    }
                    Button("Check Now") {
                        Task {
                            await inbox.check(force: true)
                            result = inbox.lastMessage
                        }
                    }
                    .disabled(!inbox.isConfigured || inbox.checking)
                }
                if let result {
                    Label(result, systemImage: "info.circle")
                        .font(.callout)
                }
            } header: {
                Text("Pocket recorder").font(.sectionTitle)
            } footer: {
                Text("The recorder uploads to a mailbox you run on your own Cloudflare account. Shhhcribble looks there every few minutes, "
                     + "transcribes each recording on this Mac, files it in your library and then deletes it from the mailbox. "
                     + "The address and token are kept in your Keychain, which shares them with Shhhcribble on your iPhone.")
            }

            Section {
                Toggle("Keep recorder audio for 30 days", isOn: $keepAudio)
            } header: {
                Text("Audio").font(.sectionTitle)
            } footer: {
                Text("Kept on this Mac only, so a transcript can be checked against what was said. It never syncs and is not in backups. "
                     + "With this off, the audio is deleted as soon as its note is saved.")
            }
        }
        .formStyle(.grouped)
        // An address edited without pressing Return is shared on the way out.
        .onDisappear { MailboxLogin.publish() }
    }
}
