import SwiftUI

// A tiny app minirun's CI builds, launches and taps to prove the whole loop works.
@main
struct HelloApp: App {
    // For `minirun ci launch`, which has to notice both.
    init() {
        if CommandLine.arguments.contains("--crash") { fatalError("crashed on purpose") }
        if CommandLine.arguments.contains("--crash-later") {
            // Late enough for a slow CI runner to have seen the first screen.
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { fatalError("crashed on purpose, later") }
        }
    }

    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct ContentView: View {
    @State private var count = 0
    @State private var name = ""
    /// How many times it has opened with this data, to show that an update keeps it.
    @State private var opens: Int = {
        let opens = UserDefaults.standard.integer(forKey: "opens") + 1
        UserDefaults.standard.set(opens, forKey: "opens")
        return opens
    }()

    var body: some View {
        VStack(spacing: 24) {
            Text("Taps: \(count)")
                .font(.largeTitle)
                .accessibilityIdentifier("countLabel")
            Text("Opens: \(opens)")
            Button("Tap me") { count += 1 }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("tapButton")
            TextField("Name", text: $name)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("nameField")
                .padding(.horizontal, 40)
            Text(name.isEmpty ? "Hello!" : "Hello, \(name)!")
                .accessibilityIdentifier("greeting")
        }
    }
}
