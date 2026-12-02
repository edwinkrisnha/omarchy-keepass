import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

BarWidget {
  id: root
  moduleName: "edwin.keepass"

  readonly property bool opened: panelLoader.item ? panelLoader.item.opened === true : false
  readonly property bool unlocked: panelLoader.item ? panelLoader.item.unlocked === true : false
  readonly property string databaseName: panelLoader.item ? panelLoader.item.databaseName : ""

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  function injectPanel() {
    var target = panelLoader.item
    if (!target) return
    if ("bar" in target) target.bar = root.bar
    if ("anchorItem" in target) target.anchorItem = button
    if ("host" in target) target.host = root
  }

  function open() {
    if (panelLoader.item && panelLoader.item.open) panelLoader.item.open()
  }

  function close() {
    if (panelLoader.item && panelLoader.item.close) panelLoader.item.close()
  }

  function toggle() {
    if (panelLoader.item && panelLoader.item.toggle) panelLoader.item.toggle()
  }

  function lock() {
    if (panelLoader.item && panelLoader.item.lock) panelLoader.item.lock()
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  onBarChanged: injectPanel()

  Loader {
    id: panelLoader
    active: true
    source: Qt.resolvedUrl("Panel.qml")
    visible: false
    onLoaded: {
      root.injectPanel()
      Qt.callLater(root.injectPanel)
    }
  }

  // omarchy-shell edwin.keepass toggle|open|close|lock
  ShellIpc {
    target: "edwin.keepass"

    function open(): void { root.open() }
    function close(): void { root.close() }
    function toggle(): void { root.toggle() }
    function lock(): void { root.broadcast("lock") }
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.unlocked ? "" : ""
    useActiveColor: false
    tooltipText: root.unlocked
      ? strings.t("tooltip.unlocked").arg(root.databaseName)
      : strings.t("tooltip.locked")
    onPressed: root.toggle()

    Rectangle {
      visible: root.unlocked
      width: Style.space(7)
      height: Style.space(7)
      radius: width / 2
      color: Color.accent
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.rightMargin: Style.space(2)
      anchors.topMargin: Style.space(2)
      border.color: Color.popups.background
      border.width: 1
    }
  }
}
