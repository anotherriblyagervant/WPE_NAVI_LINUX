import QtQuick

/*
 * Bridges /proc sysinfo into the WebEngine scene via __coplandSetSysinfo.
 * pauseOnFullscreen defaults true; synced once from COPLAND_SCENE_OPTIONS.
 */
Item {
    id: root

    property var webView: null
    property bool pageReady: false
    property bool pauseOnFullscreen: true
    property bool externalPaused: false

    property string lastFingerprint: ""
    property var pendingPayload: ({ paused: false })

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

    function pushToPage(payload) {
        root.pendingPayload = payload || root.pendingPayload
        if (!root.webView || !root.pageReady)
            return
        var fp = root.fingerprint(root.pendingPayload)
        if (fp && fp === root.lastFingerprint)
            return
        var json
        try {
            json = JSON.stringify(root.pendingPayload)
        } catch (e) {
            json = '{"paused":false}'
        }
        root.lastFingerprint = fp || json
        root.webView.runJavaScript(
            "(function(){try{if(window.__coplandSetSysinfo)window.__coplandSetSysinfo("
            + json
            + ");}catch(e){}})()"
        )
    }

    function flush() {
        root.lastFingerprint = ""
        root.pushToPage(root.pendingPayload)
    }

    function syncPauseOptionFromPage() {
        if (!root.webView || !root.pageReady)
            return
        root.webView.runJavaScript(
            "(function(){try{var o=window.COPLAND_SCENE_OPTIONS;if(!o)return true;if(o.logPauseOnFullscreen===false||o.logPauseOnFullscreen===0)return false;return true;}catch(e){return true;}})()",
            function (v) {
                root.pauseOnFullscreen = (v !== false && v !== 0 && v !== "false")
                poller.pauseOnFullscreen = root.pauseOnFullscreen
            }
        )
    }

    SysinfoPoller {
        id: poller
        pauseOnFullscreen: root.pauseOnFullscreen
        externalPaused: root.externalPaused
        onSysinfoUpdated: root.pushToPage
    }
}
