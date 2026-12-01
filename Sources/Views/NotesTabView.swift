import SwiftUI

/// Inspector tab holding free-form notes for one playlist item: a single
/// large text box that fills the pane. Notes are saved with the playlist.
struct NotesTabView: View {
    let itemIndex: Int
    let itemID: UUID

    @EnvironmentObject var store: PlaylistStore
    @FocusState private var focused: Bool

    private var notes: Binding<String> {
        Binding(
            get: { store.items[safe: itemIndex]?.notes ?? "" },
            set: { newValue in
                guard let item = store.items[safe: itemIndex], item.id == itemID,
                      item.notes != newValue else { return }
                store.items[itemIndex].notes = newValue
            }
        )
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: notes)
                .font(.body)
                .focused($focused)
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(nsColor: .textBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color(nsColor: .separatorColor))
                )

            if notes.wrappedValue.isEmpty && !focused {
                Text("Notes for this track…")
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 8)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
        // One undo step per editing session, matching the name field.
        .onChange(of: focused) { _, isFocused in
            if isFocused { store.pushUndo() }
        }
    }
}
