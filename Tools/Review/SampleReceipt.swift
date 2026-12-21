// Synthetic receipt for checking the same targets on Mac and iPhone.
#if os(macOS) || (DEBUG && targetEnvironment(simulator))
import SwiftUI

struct SampleReceipt: View {
    private var artwork: Image {
        #if os(macOS)
        Image(nsImage: ClipAssets.printImage!)
        #else
        Image(uiImage: ClipAssets.printImage ?? UIImage())
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack {
                KRNLWordmark(dark: false, width: 76)
                Spacer()
                Text("STUDIO   /   04").font(.fact(15))
            }
            HStack(spacing: 24) {
                artwork.resizable().scaledToFill()
                    .frame(width: 148, height: 116).clipped().cornerRadius(9)
                VStack(alignment: .leading, spacing: 9) {
                    Text("Night Shift").font(.label(33)).tracking(-1.3)
                    Text("Saturday · Doors at 18:30").font(.read(19)).foregroundStyle(K.copy)
                    Text("Studio 04 · Admit one").font(.read(18)).foregroundStyle(K.copy)
                }
            }
            Rectangle().fill(K.line).frame(height: 1)
            receiptLine("Guest", "Sam Patel")
            receiptLine("Contact", "sam@example.com")
            receiptLine("Booking", "LX 2048 604")
        }
        .padding(34).frame(width: 618).background(K.sheet).foregroundStyle(K.ink)
    }
    private func receiptLine(_ key: String, _ value: String) -> some View {
        HStack {
            Text(key).foregroundStyle(K.copy)
            Spacer()
            Text(value)
        }.font(.read(19))
    }
}
#endif
