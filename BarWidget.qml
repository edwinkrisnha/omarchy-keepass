import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui

BarWidget {
  id: root
  moduleName: "edwin.keepass"

  readonly property bool opened: panel.opened
  readonly property bool unlocked: panel.unlocked
  readonly property string databaseName: panel.databaseName

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  function open() { panel.open() }
  function close() { panel.close() }
  function toggle() { panel.toggle() }
  function lock() { panel.lock() }

  // A single icon, so it spans the bar's thickness either way: full height
  // on a horizontal bar, full width on a vertical (left/right) one. The
  // icon's own slot sets the other dimension.
  implicitWidth: root.vertical ? Math.max(root.barSize, button.implicitWidth) : button.implicitWidth
  implicitHeight: root.vertical ? button.implicitHeight : Math.max(root.barSize, button.implicitHeight)

  // The panel itself (KeePassPanel.qml, beside this file). It draws its own
  // popup card, so the item stays hidden in the bar.
  KeePassPanel {
    id: panel
    visible: false
    bar: root.bar
    anchorItem: button
    host: root
  }

  // omarchy-shell edwin.keepass toggle|open|close|lock
  // Untyped on purpose: Quickshell registers these as (): void all the same,
  // and return-type annotations on IPC functions make qmllint abort.
  Commons.ShellIpc {
    target: "edwin.keepass"

    function open() { root.open() }
    function close() { root.close() }
    function toggle() { root.toggle() }
    function lock() { root.broadcast("lock") }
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

    // Unlocked marker, placed from the icon's center (the button centers its
    // icon) rather than the widget's corner: on a vertical bar the widget is
    // as wide as the bar, and a corner dot would sit far from the icon.
    Rectangle {
      visible: root.unlocked
      width: Style.space(7)
      height: Style.space(7)
      radius: width / 2
      x: Math.round(parent.width / 2 + Style.space(3))
      y: Math.round(parent.height / 2 - Style.space(10))
      color: Commons.Color.accent
      border.color: Commons.Color.popups.background
      border.width: 1
    }
  }
}
