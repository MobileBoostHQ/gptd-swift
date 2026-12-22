import SwiftUI

@main
struct TypingApp: App {
    var body: some Scene {
        WindowGroup { TypingView() }
    }
}

struct TypingView: View {
    @State private var plain = ""
    @State private var secure = ""

    var body: some View {
        VStack(spacing: 30) {
            TextField("Plain", text: $plain)
                .accessibilityIdentifier("plain")
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
            SecureField("Secure", text: $secure)
                .accessibilityIdentifier("secure")
            // Lets the test check what the secure field received without showing it.
            Text(String(secure.reversed()))
                .accessibilityIdentifier("reversed")
        }
        .padding()
    }
}
