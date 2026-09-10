import SwiftUI

/// Simple list of user-owned playlists. Each row pushes `PlaylistScreen` for the playlist's
/// detail view (videos + actions). Reuses `PlaylistRow` so the visual matches search/channel.
@available(iOS 17.0, *)
struct UserPlaylistsScreen: View {
    let playlists: [Playlist]

    var body: some View {
        Group {
            if playlists.isEmpty {
                EmptyStateView(
                    systemImage: "rectangle.stack",
                    title: "No playlists",
                    message: "Playlists you create on YouTube will appear here."
                )
            } else {
                List {
                    ForEach(playlists) { playlist in
                        NavigationLink {
                            PlaylistScreen(playlistID: playlist.id)
                        } label: {
                            PlaylistRow(playlist: playlist, showsMoreMenu: true)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle("Playlists")
        .navigationBarTitleDisplayMode(.inline)
    }
}

