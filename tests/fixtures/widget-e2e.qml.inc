    // Loaded only in the isolated test package.
    property int e2eStep: 0
    property bool e2eActionStarted: false
    property bool e2eSawWaveform: false
    property int e2ePolls: 0

    function e2eFail(reason) {
        console.error("XM_E2E_FAIL step " + e2eStep + ": " + reason)
        e2eTimer.stop()
    }

    Timer {
        id: e2eTimer
        interval: 25
        repeat: true
        running: true
        onTriggered: {
            var view = root.fullRepresentationItem
            if (!view || !view.testPopup)
                return
            var popup = view.testPopup
            var steps = [
                [function () {}, function () { return root.info.device === "Fixture headset" && !root.pending }],
                [function () {
                    root.refreshInfo()
                    var snapshot = root.pending
                    root.refreshInfo()
                    root.refreshStatus()
                    if (!snapshot || root.pending !== snapshot)
                        root.e2eFail("background polling replaced the active snapshot")
                }, function () { return !root.pending }],
                [function () { popup.callRequested() }, function () { return root.info.state === "hfp" && !root.pending }],
                [function () {
                    for (var n = 20; n <= 60; n++)
                        popup.volumeRequested("speaker", n)
                    popup.volumeRequested("mic", 35)
                    popup.muteRequested("speaker", true)
                }, function () { return !root.volumeInFlight() && !root.pending }],
                [function () { popup.musicRequested() }, function () { return root.info.state === "a2dp" && !root.pending }],
                [function () { popup.testRequested() }, function () {
                    if (root.testing && root.liveLevels.length > 0)
                        root.e2eSawWaveform = true
                    if (!root.testResult)
                        return false
                    if (!root.e2eSawWaveform || root.testResult.verdict !== "live") {
                        root.e2eFail("missing waveform or verdict")
                        return false
                    }
                    return !root.pending
                }],
                [function () { popup.connectionRequested() }, function () { return root.info.state === "none" && !root.pending }],
                [function () { popup.connectionRequested() }, function () { return root.info.state === "a2dp" && !root.pending }],
                [function () { popup.reconnectRequested() }, function () { return root.message === "Headset link reset." && !root.pending }],
                [function () { popup.fixRequested() }, function () { return root.info.state === "hfp" && !root.pending }],
                [function () { popup.restoreRequested() }, function () { return root.confirmVisible }],
                [function () { popup.confirmCancelled() }, function () { return !root.confirmVisible }],
                [function () { popup.restoreRequested() }, function () { return root.confirmVisible }],
                [function () { popup.confirmAccepted() }, function () {
                    return root.message === "WirePlumber defaults restored." && !root.pending
                }],
                [function () { popup.volumeRequested("speaker", 99) }, function () {
                    return root.message === "Fixture volume failure" && !root.volumeInFlight() && !root.pending
                        && root.info.speaker_volume === 60
                }],
                [function () {
                    // Single transient status failure must not flicker to error;
                    // a second consecutive failure must.
                    root.recordStatusFailure()
                    if (root.headsetState === "error")
                        root.e2eFail("single status failure flickered to error")
                    root.recordStatusFailure()
                    if (root.headsetState !== "error")
                        root.e2eFail("two consecutive status failures did not enter error")
                    root.refreshInfo()
                }, function () {
                    return root.headsetState === "hfp" && root.statusFailCount === 0 && !root.pending
                }],
                [function () {
                    // Closing the popup mid-mic-test must cancel pending and leave controls ready.
                    root.expanded = true
                    popup.testRequested()
                }, function () {
                    if (!root.testing || !root.pending)
                        return false
                    root.expanded = false
                    if (root.pending !== null || root.testing || !root.ableToRun) {
                        root.e2eFail("closing popup mid-test left pending command or testing active")
                        return false
                    }
                    return true
                }],
                [function () {
                    // External OS volume changes must sync automatically while expanded.
                    root.expanded = true
                    liveMeter.connectedSources = [root.quotePath(root.xmBin) + " e2e-external-volume 42 88 #cleanup=ext"]
                }, function () {
                    return root.info.speaker_volume === 42 && root.info.mic_volume === 88 && !root.pending
                }],
                [function () {
                    // Plasma never forgets a source name, so polling must reuse them.
                    root.expanded = false
                    root.e2ePolls = 0
                }, function () {
                    if (root.pending)
                        return false
                    if (root.e2ePolls < 40) {
                        root.e2ePolls++
                        root.refreshInfo()
                        return false
                    }
                    var names = Object.keys(runner.data).filter(function (name) {
                        return name.indexOf(" info --json ") >= 0
                    })
                    if (names.length < 1 || names.length > root.commandSlots) {
                        root.e2eFail("40 polls left " + names.length + " info source names")
                        return false
                    }
                    return true
                }]
            ]
            if (root.e2eStep === steps.length) {
                console.log("XM_E2E_PASS")
                stop()
                return
            }
            var step = steps[root.e2eStep]
            if (!root.e2eActionStarted) {
                root.e2eActionStarted = true
                console.log("XM_E2E_STEP", root.e2eStep)
                step[0]()
            }
            if (step[1]()) {
                root.e2eStep++
                root.e2eActionStarted = false
            }
        }
    }
