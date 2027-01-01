import Combine
import Foundation
import WidgetKit

/// Keeps the Home Screen widgets and your friends up to date with what's playing: saves the song
/// and its cover to the App Group, reloads the Mini Pod, and tells the server for friends' widgets.
@MainActor
final class WidgetSync {
    private let player: PlayerController
    private let api: MusieAPI
    private var bag = Set<AnyCancellable>()
    private var lastSaved: NowPlayingSnapshot?
    private var artworkFor: String?
    private var lastShared: String?
    /// While true, friends hear nothing new about what's playing. (The Home Screen widgets on this
    /// phone still follow along.)
    private(set) var sharingPaused = false

    init(player: PlayerController, api: MusieAPI) {
        self.player = player
        self.api = api
        // Fires before a value changes, many times a second while playing; looked at once a second,
        // and only saved when the widget would actually look different.
        player.objectWillChange
            .throttle(for: .seconds(1), scheduler: DispatchQueue.main, latest: true)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.update() }
            .store(in: &bag)
    }

    func update() {
        guard let pick = player.current else {
            if lastSaved != nil {
                lastSaved = nil
                artworkFor = nil
                NowPlayingSnapshot.remove()
                reloadPod()
                share(nil)
            }
            return
        }
        let playing = player.state == .playing || player.state == .buffering
        var tint: [Double]?
        if let p = player.palette {
            tint = [p.primary.h, p.primary.s, p.primary.b, p.secondary.h, p.secondary.s, p.secondary.b]
        }
        let art = player.album?.artworkURL?.absoluteString ?? pick.track.thumbnailUrl
        let snapshot = NowPlayingSnapshot(
            videoId: pick.id,
            title: player.album?.title ?? pick.track.title,
            artist: player.album?.artist ?? AlbumMatch.cleanArtist(pick.track.channel),
            artworkURL: art,
            isPlaying: playing,
            elapsed: player.currentTime,
            duration: player.duration,
            savedAt: Date(),
            tint: tint
        )
        if let lastSaved, lastSaved.looksSame(as: snapshot) { return }
        snapshot.save()
        lastSaved = snapshot
        if artworkFor != art {
            artworkFor = art
            if let file = MusieShared.fileURL(NowPlayingSnapshot.artworkFile) { try? FileManager.default.removeItem(at: file) }
            if let art, let url = URL(string: art) {
                Task { [weak self] in
                    guard let data = await ArtworkCache.download(url) else { return }
                    guard let self, self.artworkFor == art, let file = MusieShared.fileURL(NowPlayingSnapshot.artworkFile) else { return }
                    try? data.write(to: file)
                    self.reloadPod()
                }
            }
        }
        reloadPod()
        share(snapshot)
    }

    /// Pauses or resumes sharing with friends. Pausing sends one last note that nothing is playing,
    /// so friends aren't left looking at a song marked as playing now; resuming sends the current song.
    func setSharingPaused(_ paused: Bool, announce: Bool = true) {
        guard paused != sharingPaused else { return }
        if paused {
            if announce, var last = lastSaved, last.isPlaying {
                last.isPlaying = false
                share(last)
            }
            sharingPaused = true
        } else {
            sharingPaused = false
            lastShared = nil
            share(lastSaved)
        }
    }

    /// The server only needs to hear when the song or play/pause changes.
    private func share(_ song: NowPlayingSnapshot?) {
        guard !sharingPaused else { return }
        let key = song.map { "\($0.videoId)|\($0.isPlaying)|\($0.title)" } ?? "none"
        guard key != lastShared else { return }
        lastShared = key
        let api = self.api
        Task { try? await api.shareNowPlaying(song) }
    }

    private func reloadPod() {
        WidgetCenter.shared.reloadTimelines(ofKind: MusieShared.nowPlayingKind)
    }

    static func reloadFriends() {
        WidgetCenter.shared.reloadTimelines(ofKind: MusieShared.friendsKind)
        WidgetCenter.shared.reloadTimelines(ofKind: MusieShared.nowPlayingKind)
    }
}
