import QtQuick 2.0
import QtQuick.Controls 2.2

Item {
    function onSessionCreated(appName, session) {
        var component = Qt.createComponent("StreamSegue.qml")
        var segue = component.createObject(stackView, {
            "appName": appName,
            "session": session,
            "quitAfter": true,
            "managedByMeetDesk": true
        })
        stackView.push(segue)
    }

    StackView.onActivated: {
        if (!launcher.isExecuted()) {
            toolBar.visible = false
            launcher.sessionCreated.connect(onSessionCreated)
            launcher.execute()
        }
    }

    BusyIndicator {
        anchors.centerIn: parent
        running: visible
    }
}
