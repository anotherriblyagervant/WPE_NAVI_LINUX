import QtQuick
import QtWebEngine

/*
 * Letterbox is done in scene.js from the WebEngine widget size (DOM).
 * QML Item.scale / zoomFactor do not affect this wallpaper host.
 * ?v= busts QtWebEngine cache on package upgrades.
 * A dead render process is recreated by the parent. A live page is left alone:
 * tearing the view down after a game is what turned a freeze into a black desktop.
 *
 * MPRIS now-playing is pushed into the page via MprisBridge → __coplandSetMedia.
 * Sysinfo LOG feed via SysinfoBridge → __coplandSetSysinfo.
 */
Item {
    id: root
    anchors.fill: parent

    signal recreateRequested(string reason)
    signal healthy()

    readonly property string sceneRev: "2.1"
    readonly property url sceneUrl: Qt.resolvedUrl("scene/index.html") + "?v=" + root.sceneRev

    readonly property int heartbeatIntervalMs: 20000
    readonly property int heartbeatStaleMs: 75000
    readonly property int probeTimeoutMs: 8000

    property bool probeWaiting: false
    property double probeSentAt: 0
    property bool pageReady: false

    function ensureActiveLifecycle() {
        if (web.lifecycleState !== WebEngineView.LifecycleState.Active)
            web.lifecycleState = WebEngineView.LifecycleState.Active
    }

    function onProbeResult(beat) {
        root.probeWaiting = false
        var n = Number(beat) || 0
        if (n <= 0) {
            root.recreateRequested("missing heartbeat")
            return
        }
        if (Date.now() - n > root.heartbeatStaleMs) {
            root.recreateRequested("stale heartbeat")
            return
        }
        root.healthy()
    }

    function checkHeartbeat() {
        if (!root.pageReady || web.loading)
            return
        var now = Date.now()
        // A hung renderer never invokes the runJavaScript callback.
        if (root.probeWaiting) {
            if (now - root.probeSentAt >= root.probeTimeoutMs) {
                root.probeWaiting = false
                console.warn("Copland scene javascript probe timed out")
                root.recreateRequested("javascript probe timed out")
            }
            return
        }
        root.probeWaiting = true
        root.probeSentAt = now
        web.runJavaScript(
            "(function(){ try { return window.__coplandBeat || 0; } catch (e) { return 0; } })()",
            root.onProbeResult
        )
    }

    // Local scene only. No disk cache, so a reused ?v= cannot replay an older page.
    WebEngineProfile {
        id: sceneProfile
        storageName: "copland-lain-scene"
        httpCacheType: WebEngineProfile.NoCache
        persistentCookiesPolicy: WebEngineProfile.NoPersistentCookies
    }

    Rectangle {
        anchors.fill: parent
        color: "#040017"
        z: 0
    }

    WebEngineView {
        id: web
        anchors.fill: parent
        z: 1
        profile: sceneProfile
        backgroundColor: "#040017"
        url: root.sceneUrl
        settings.localContentCanAccessFileUrls: true
        // Album art often uses https:// or http:// mpris:artUrl values.
        settings.localContentCanAccessRemoteUrls: true
        settings.javascriptEnabled: true

        Component.onCompleted: {
            console.warn("Copland scene view created rev=" + root.sceneRev)
            root.ensureActiveLifecycle()
        }

        onRecommendedStateChanged: {
            // Keep the view alive (games used to black the desktop), but pause
            // sysinfo polling when Qt recommends Frozen (typical under fullscreen).
            sysinfoBridge.externalPaused =
                recommendedState !== WebEngineView.LifecycleState.Active
            if (recommendedState === WebEngineView.LifecycleState.Active)
                root.ensureActiveLifecycle()
        }

        onLifecycleStateChanged: {
            if (visible && lifecycleState !== WebEngineView.LifecycleState.Active)
                root.ensureActiveLifecycle()
        }

        onLoadingChanged: function (request) {
            if (request.status === WebEngineView.LoadSucceededStatus) {
                root.pageReady = true
                root.probeWaiting = false
                root.ensureActiveLifecycle()
                root.healthy()
                // pageReady is bound into bridges; force a re-push after reload.
                mprisBridge.flush()
                sysinfoBridge.syncPauseOptionFromPage()
                sysinfoBridge.flush()
                console.warn("Copland scene loaded")
                return
            }
            if (request.status === WebEngineView.LoadFailedStatus) {
                console.warn("Copland scene load failed:", request.errorString, request.url)
                root.pageReady = false
                root.recreateRequested("load failed")
            }
        }

        onRenderProcessTerminated: function (terminationStatus, exitCode) {
            console.warn("Copland scene render process terminated:", terminationStatus, exitCode)
            root.pageReady = false
            root.recreateRequested("render process terminated")
        }
    }

    MprisBridge {
        id: mprisBridge
        webView: web
        pageReady: root.pageReady
    }

    SysinfoBridge {
        id: sysinfoBridge
        webView: web
        pageReady: root.pageReady
        externalPaused: web.recommendedState !== WebEngineView.LifecycleState.Active
    }

    Timer {
        id: heartbeatTimer
        interval: root.heartbeatIntervalMs
        running: true
        repeat: true
        onTriggered: root.checkHeartbeat()
    }

    Connections {
        target: Qt.application
        function onStateChanged() {
            if (Qt.application.state === Qt.ApplicationActive)
                root.ensureActiveLifecycle()
        }
    }
}
