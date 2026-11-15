pragma Singleton
import QtQuick
import Quickshell
import Quickshell.Io

Singleton {
    id: root

    property string status: "Stopped"
    property string title: ""
    property string artist: ""
    property string album: ""
    property string art: ""
    property real duration: 0
    property string durationFmt: "00:00"
    property real position: 0
    property string positionFmt: "00:00"
    property bool seeking: false

    // Set by MusicPopup while it is on screen. Position is only displayed
    // inside the popup, so the per-second `playerctl position` poll runs
    // only then instead of forking a process every second for as long as
    // any media is playing.
    property bool popupOpen: false

    readonly property bool playing: status === "Playing"
    readonly property bool active: status === "Playing" || status === "Paused"

    // Name of the mpris player currently driving the popup. All controls
    // (play/pause/next/prev/seek/position-poll) target this explicitly.
    property string activePlayerName: ""

    // Per-player live state, keyed by playerctl's playerName.
    // { status, title, artist, album, art, duration, ts }
    property var _players: ({})

    // Art cache keyed by playerName+title+artist: some MPRIS bridges
    // (plasma-browser-integration) emit a blank mpris:artUrl mid-track.
    property var _artCache: ({})

    readonly property string _sep: "\x1f"

    // ---- Local-file art (mpv) -------------------------------------------
    // Shown when a local track has no art of its own.
    readonly property string placeholderArt: "file://" + Quickshell.env("HOME") + "/.config/icons/music-placeholder.png"

    // Embedded covers are extracted here once per track, then reused.
    readonly property string artCacheDir: (Quickshell.env("XDG_CACHE_HOME") || (Quickshell.env("HOME") + "/.cache")) + "/quickshell-music-art"

    // path -> "file://<art>" or "" (checked, nothing found). A missing key
    // means "not looked up yet".
    property var _localArt: ({})

    // metadata lines parked until their track's art lookup finishes:
    // [{ path, line }]
    property var _artQueue: []

    // Lookup order: embedded cover (ffmpeg) -> image named like the track
    // (track.jpg/png/webp, e.g. yt-dlp --write-thumbnail) -> folder art
    // (cover/folder/front/album/thumb.*). Prints the image path, or nothing.
    readonly property string _artScript: [
        'f="$1"; cache="$2"',
        '[ -f "$f" ] || exit 0',
        'mkdir -p -- "$cache"',
        'out="$cache/$(printf %s "$f" | md5sum | cut -c1-32).png"',
        'if [ ! -s "$out" ] && command -v ffmpeg >/dev/null; then',
        '  tmp="$out.$$.png"',
        '  timeout 8 ffmpeg -v error -y -i "$f" -an -map 0:v:0 -frames:v 1 -vf "scale=\'min(512,iw)\':-2" "$tmp" </dev/null 2>/dev/null && [ -s "$tmp" ] && mv -f -- "$tmp" "$out"',
        '  rm -f -- "$tmp"',
        'fi',
        '[ -s "$out" ] && { printf %s "$out"; exit 0; }',
        'shopt -s nullglob',
        'd="${f%/*}"; b="${f##*/}"; bl="${b%.*}"; bl="${bl,,}"',
        'for p in "$d"/*; do',
        '  n="${p##*/}"; n="${n,,}"',
        '  case "$n" in "$bl".jpg|"$bl".jpeg|"$bl".png|"$bl".webp) printf %s "$p"; exit 0;; esac',
        'done',
        'for p in "$d"/*; do',
        '  n="${p##*/}"; n="${n,,}"',
        '  case "$n" in cover.*|folder.*|front.*|album.*|albumart*.*|thumb.*|thumbnail.*)',
        '    case "$n" in *.jpg|*.jpeg|*.png|*.webp) printf %s "$p"; exit 0;; esac;;',
        '  esac',
        'done',
        'exit 0'
    ].join("\n")

    function fmt(secs) {
        secs = Math.max(0, Math.floor(secs))
        const m = Math.floor(secs / 60)
        const s = secs % 60
        return (m < 10 ? "0" + m : m) + ":" + (s < 10 ? "0" + s : s)
    }

    function playPause() { if (root.activePlayerName !== "") ctl.run(["playerctl", "--player=" + root.activePlayerName, "play-pause"]) }
    function next()      { if (root.activePlayerName !== "") ctl.run(["playerctl", "--player=" + root.activePlayerName, "next"]) }
    function previous()  { if (root.activePlayerName !== "") ctl.run(["playerctl", "--player=" + root.activePlayerName, "previous"]) }

    // percent: 0-100, mirrors music-seek.sh
    function seek(percent) {
        if (duration <= 0 || root.activePlayerName === "") return
            const target = (percent / 100.0) * duration
            root.position = target
            root.positionFmt = fmt(target)
            ctl.run(["playerctl", "--player=" + root.activePlayerName, "position", target.toFixed(2)])
    }

    function _stationThumb(url) {
        const u = String(url || "").trim()
        if (u === "") return ""
            const list = MusicPicker.radio
            for (let i = 0; i < list.length; i++)
                if (list[i].url === u && list[i].thumb) return "file://" + list[i].thumb
                    return ""
    }

    // "file:///home/me/My%20Song.mp3" -> "/home/me/My Song.mp3"; "" for non-files
    function _localPath(url) {
        const u = String(url || "").trim()
        if (!u.startsWith("file://")) return ""
            try { return decodeURIComponent(u.slice(7)) } catch (e) { return "" }
    }

    function _queueArt(path, line) {
        root._artQueue.push({ path: path, line: line })
        if (!artProc.running) root._nextArt()
    }

    function _nextArt() {
        if (root._artQueue.length === 0) return
            artProc.path = root._artQueue[0].path
            artProc.command = ["bash", "-c", root._artScript, "_", artProc.path, root.artCacheDir]
            artProc.running = true
    }

    // Art lookup for `path` finished: remember it, then replay the parked
    // lines for that track (they now hit the cache) and move on.
    function _artDone(path, found) {
        root._localArt[path] = found !== "" ? "file://" + found : ""

        const replay = []
        const rest = []
        for (const it of root._artQueue) {
            if (it.path === path) replay.push(it.line)
                else rest.push(it)
        }
        root._artQueue = rest
        for (const l of replay) root._handleLine(l)
            root._nextArt()
    }

    function _reset() {
        root.status           = "Stopped"
        root.title            = ""
        root.artist           = ""
        root.album            = ""
        root.art              = ""
        root.duration         = 0
        root.durationFmt      = "00:00"
        root.position         = 0
        root.positionFmt      = "00:00"
        root.activePlayerName = ""
    }

    // A Playing player always wins over a Paused one. Among ties the
    // most recently-updated one wins, so starting playback on a second
    // source takes over immediately.
    function _pickActivePlayer() {
        let bestName = ""
        let bestTs = -1

        for (const name in root._players) {
            const p = root._players[name]
            if (p.status === "Playing" && p.ts > bestTs) {
                bestName = name
                bestTs = p.ts
            }
        }

        if (bestName === "") {
            for (const name in root._players) {
                const p = root._players[name]
                if (p.status === "Paused" && p.ts > bestTs) {
                    bestName = name
                    bestTs = p.ts
                }
            }
        }

        if (bestName === "") {
            root._reset()
            return
        }

        const p = root._players[bestName]
        root.activePlayerName = bestName
        root.status      = p.status
        root.title       = p.title
        root.artist      = p.artist
        root.album       = p.album
        root.art         = p.art
        root.duration    = p.duration
        root.durationFmt = root.fmt(p.duration)
        // position/positionFmt are refreshed by the poll timer below.
    }

    // One metadata line from `playerctl -a --follow`.
    function _handleLine(line) {
        const parts = line.split(root._sep)
        if (parts.length < 8) return

            const playerName = parts[0]
            if (playerName.trim() === "") return

                const status = parts[1]

                // plasma-browser-integration periodically emits a blank line
                // mid-track — skip it instead of clobbering good data
                if (parts[2].trim() === "") return

                    // local file? make sure its art is looked up before committing
                    // the line, so the popup swaps once, straight to the right image
                    const localPath = root._localPath(parts[7])
                    let localArt = ""
                    if (localPath !== "") {
                        const c = root._localArt[localPath]
                        if (c === undefined) {
                            root._queueArt(localPath, line)
                            return
                        }
                        localArt = c
                    }

                    // strip the "- YouTube" suffix some browser bridges flap the
                    // title with, so it doesn't look like a track change
                    const normalizedTitle = parts[2].replace(/\s*-\s*YouTube\s*$/i, "").trim()
                    const cacheKey = playerName + root._sep + normalizedTitle + root._sep + parts[3]
                    const newArt = parts[5]

                    let resolvedArt
                    if (newArt !== "") {
                        root._artCache[cacheKey] = newArt
                        resolvedArt = newArt
                    } else if (root._artCache[cacheKey]) {
                        resolvedArt = root._artCache[cacheKey]
                    } else {
                        resolvedArt = ""
                    }

                    // A saved Radio link always shows its own thumbnail
                    const stationThumb = root._stationThumb(parts[7])
                    if (stationThumb !== "") {
                        resolvedArt = stationThumb
                    } else if (localPath !== "") {
                        // local track: own art > whatever mpris gave > placeholder
                        resolvedArt = localArt !== "" ? localArt
                        : (resolvedArt !== "" ? resolvedArt : root.placeholderArt)
                    }

                    const lenUs = parseFloat(parts[6])
                    const durationSecs = (!isNaN(lenUs) && lenUs > 0) ? lenUs / 1_000_000.0 : 0

                    root._players[playerName] = {
                        status: status,
                        title: parts[2],
                        artist: parts[3],
                        album: parts[4],
                        art: resolvedArt,
                        duration: durationSecs,
                        ts: Date.now()
                    }

                    // a player that stopped/exited shouldn't keep "winning" the pick
                    if (status !== "Playing" && status !== "Paused") {
                        delete root._players[playerName]
                    }

                    pickSettleTimer.restart()
    }

    // Debounce _pickActivePlayer(): several players' lines can arrive in
    // quick succession; restart on every line, pick once it settles.
    Timer {
        id: pickSettleTimer
        interval: 150
        onTriggered: root._pickActivePlayer()
    }

    // fire-and-forget control commands (play-pause, next, previous, seek)
    Process {
        id: ctl
        function run(cmd) {
            ctl.command = cmd
            ctl.running = true
        }
    }

    // Cover lookup for one local file at a time.
    Process {
        id: artProc
        property string path: ""
        stdout: StdioCollector {
            onStreamFinished: root._artDone(artProc.path, text.trim())
        }
    }

    // Single follow process covering every MPRIS player at once (-a).
    Process {
        id: metaFollow
        command: ["playerctl", "-a", "--follow", "metadata", "--format",
        "{{playerName}}" + root._sep + "{{status}}" + root._sep + "{{title}}" + root._sep +
        "{{artist}}" + root._sep + "{{album}}" + root._sep + "{{mpris:artUrl}}" + root._sep +
        "{{mpris:length}}" + root._sep + "{{xesam:url}}"]
        running: true

        stdout: SplitParser {
            onRead: line => root._handleLine(line)
        }

        onExited: (code, status) => metaRestart.start()
    }

    Timer {
        id: metaRestart
        interval: 1500
        onTriggered: metaFollow.running = true
    }

    // playerctl -a --follow never emits a final line when a player just
    // closes — poll the live player list and drop anything no longer there.
    Process {
        id: playerListProc
        command: ["playerctl", "-l"]
        stdout: StdioCollector {
            onStreamFinished: {
                const live = text.split("\n").map(s => s.trim()).filter(s => s.length > 0)
                let changed = false
                for (const name in root._players) {
                    if (live.indexOf(name) === -1) {
                        delete root._players[name]
                        changed = true
                    }
                }
                if (changed) pickSettleTimer.restart()
            }
        }
    }

    Timer {
        interval: 5000
        running: root.active
        repeat: true
        onTriggered: playerListProc.running = true
    }

    // Position polling for the active player, only while the popup is
    // open. Skipped while the user is dragging the seek bar.
    Timer {
        interval: 1000
        running: root.active && root.popupOpen
        repeat: true
        triggeredOnStart: true
        onTriggered: if (!root.seeking && root.activePlayerName !== "" && !posProc.running) posProc.running = true
    }

    Process {
        id: posProc
        command: root.activePlayerName !== "" ? ["playerctl", "--player=" + root.activePlayerName, "position"] : []

        stdout: StdioCollector {
            onStreamFinished: {
                const val = parseFloat(text)
                if (!isNaN(val) && !root.seeking) {
                    root.position = val
                    root.positionFmt = root.fmt(val)
                }
            }
        }
    }
}
