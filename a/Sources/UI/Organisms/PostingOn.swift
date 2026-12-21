// a

import SwiftUI

struct PostingOn: View {
  let addresses: [String]
  @Binding var selectedOptions: Set<String>
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      List {
        if addresses.isEmpty {
          ContentUnavailableView("No Relays Available", systemImage: "antenna.radiowaves.left.and.right")
        } else {
          ForEach(addresses, id: \.self) { address in
            Toggle(isOn: Binding(
              get: { selectedOptions.contains(address) },
              set: { isOn in
                if isOn {
                  selectedOptions.insert(address)
                } else {
                  selectedOptions.remove(address)
                }
              }
            )) {
              Text(address.replacingOccurrences(of: "wss://", with: "", options: .anchored))
                .lineLimit(2)
            }
          }
        }
      }
      .navigationTitle("Posting Relays")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
    .presentationDetents([.medium, .large])
  }
}
