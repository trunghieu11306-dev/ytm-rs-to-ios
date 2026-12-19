import SwiftUI

struct ContentView: View {
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "music.note.list")
                .font(.system(size: 60))
                .foregroundColor(.red)
            Text("MyYTM")
                .font(.largeTitle)
                .fontWeight(.bold)
            Text("Built from Windows via GitHub Actions")
                .foregroundColor(.secondary)
        }
        .padding()
    }
}
