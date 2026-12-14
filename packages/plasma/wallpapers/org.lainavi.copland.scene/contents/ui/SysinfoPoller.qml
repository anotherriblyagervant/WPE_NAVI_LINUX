import QtQuick
import org.kde.plasma.plasma5support as Plasma5Support

/*
 * Poll sysinfo via bundled sysinfo-snapshot.sh (/proc + top procs).
 * Busy: ~1.5s. Quiet desktop: ~4s. Paused: ~4s without spawning when
 * externalPaused; --force when pauseOnFullscreen is false.
 */
Item {
    id: root

    signal sysinfoUpdated(var payload)

    property bool pauseOnFullscreen: true
    property bool externalPaused: false

    readonly property int activeIntervalMs: 1500
    readonly property int idleIntervalMs: 4000
    readonly property int pausedIntervalMs: 4000
    // Below these → treat desktop as quiet and slow the poller.
    readonly property real idleCpuPct: 8.0
    readonly property real idleProcCpuPct: 8.0

    property string lastFingerprint: ""
    property bool lastPaused: false

    readonly property string scriptPath: {
        var u = Qt.resolvedUrl("sysinfo-snapshot.sh").toString()
        if (u.indexOf("file://") === 0) {
            var path = decodeURIComponent(u.substring(7))
            if (path.charAt(0) !== "/")
                path = "/" + path
            return path
        }
        return "sysinfo-snapshot.sh"
    }

    function shellQuote(s) {
        return "'" + String(s).replace(/'/g, "'\\''") + "'"
    }

    function snapshotCmd() {
        var args = "bash " + shellQuote(root.scriptPath)
        if (!root.pauseOnFullscreen)
            args += " --force"
        return args
    }

    // Content identity for dedupe — ignore volatile ts.
    function fingerprint(payload) {
        if (!payload)
            return ""
        if (payload.paused)
            return "paused"
        try {
            var copy = JSON.parse(JSON.stringify(payload))
            delete copy.ts
            return JSON.stringify(copy)
        } catch (e) {
            return ""
        }
    }

    function isBusyPayload(payload) {
        if (!payload || payload.paused)
            return false
        var cpu = Number(payload.cpuPct)
        if (isFinite(cpu) && cpu >= root.idleCpuPct)
            return true
        var procs = payload.procs
        if (!procs || procs.length === undefined)
            return false
        for (var i = 0; i < procs.length; i++) {
            var p = procs[i]
            var pc = p && Number(p.cpu)
            if (isFinite(pc) && pc >= root.idleProcCpuPct)
                return true
        }
        return false
    }

    function requestSnapshot() {
        if (root.pauseOnFullscreen && root.externalPaused) {
            root.emitPaused()
            pollTimer.interval = root.pausedIntervalMs
            return
        }
        var cmd = root.snapshotCmd()
        if (exec.connectedSources.indexOf(cmd) !== -1)
            exec.disconnectSource(cmd)
        exec.connectSource(cmd)
    }

    function emitPaused() {
        var fp = "paused"
        if (fp === root.lastFingerprint)
            return
        root.lastFingerprint = fp
        root.lastPaused = true
        root.sysinfoUpdated({ paused: true })
    }

    function parseAndEmit(raw) {
        var text = String(raw || "").trim()
        if (!text) {
            // Keep last good frame; do not push zeros.
            return
        }
        try {
            var payload = JSON.parse(text)
            var fp = root.fingerprint(payload)
            root.lastPaused = !!(payload && payload.paused)
            if (root.lastPaused) {
                pollTimer.interval = root.pausedIntervalMs
            } else {
                pollTimer.interval = root.isBusyPayload(payload)
                        ? root.activeIntervalMs
                        : root.idleIntervalMs
            }
            if (fp && fp === root.lastFingerprint)
                return
            root.lastFingerprint = fp
            root.sysinfoUpdated(payload)
        } catch (e) {
            // Invalid JSON — keep last good payload / interval.
        }
    }

    Plasma5Support.DataSource {
        id: exec
        engine: "executable"
        connectedSources: []
        interval: 0

        onNewData: function (sourceName, data) {
            var out = data["stdout"] !== undefined ? data["stdout"] : data["output"]
            root.parseAndEmit(out)
            disconnectSource(sourceName)
        }
    }

    Timer {
        id: pollTimer
        interval: root.activeIntervalMs
        running: true
        repeat: true
        triggeredOnStart: true
        onTriggered: root.requestSnapshot()
    }

    onExternalPausedChanged: {
        if (root.pauseOnFullscreen && root.externalPaused) {
            root.emitPaused()
            pollTimer.interval = root.pausedIntervalMs
        } else {
            pollTimer.interval = root.activeIntervalMs
            root.requestSnapshot()
        }
    }

    onPauseOnFullscreenChanged: {
        root.lastFingerprint = ""
        root.requestSnapshot()
    }
}
