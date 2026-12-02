import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

Item {
  id: root

  property var anchorItem: null
  property var host: null
  property var bar: null
  property bool opened: false

  // ── Settings (inline keys on this widget's entry in shell.json) ──────
  function setting(name, fallback) {
    return host && typeof host.setting === "function" ? host.setting(name, fallback) : fallback
  }
  readonly property string configuredDatabase: String(setting("database", ""))
  readonly property string keyFile: String(setting("keyFile", ""))
  readonly property int autoLockMinutes: Math.max(0, Number(setting("autoLockMinutes", 10)) || 0)
  readonly property int clipboardSeconds: Math.max(0, Number(setting("clipboardSeconds", 20)) || 0)
  readonly property bool closeOnCopy: setting("closeOnCopy", true) === true

  // ── State ────────────────────────────────────────────────────────────
  property string databasePath: ""
  // Held only while unlocked; every keepassxc-cli call re-opens the
  // database with it. Wiped on lock (manual, auto-lock, or reload failure).
  property string masterPassword: ""
  property bool unlocked: false
  property bool busy: false
  property string errorText: ""
  property var entries: []
  property var pendingEntries: []
  property string filterText: ""
  property int selectedIndex: 0

  readonly property int maxShown: 100
  readonly property string helperPath: decodeURIComponent(String(Qt.resolvedUrl("kp-helper")).replace(/^file:\/\//, ""))
  readonly property string pickerPath: decodeURIComponent(String(Qt.resolvedUrl("pick-database")).replace(/^file:\/\//, ""))
  readonly property string stateFile: (Quickshell.env("XDG_STATE_HOME") || (Quickshell.env("HOME") + "/.local/state")) + "/omarchy-keepass/database"
  readonly property string databaseName: {
    var p = root.databasePath.replace(/\/+$/, "")
    return p.slice(p.lastIndexOf("/") + 1)
  }

  readonly property color foreground: bar ? bar.foreground : Color.foreground
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  readonly property var matches: {
    var terms = root.filterText.toLowerCase().split(/\s+/).filter(function(t) { return t !== "" })
    if (terms.length === 0) return root.entries
    return root.entries.filter(function(e) {
      var hay = (e.title + "\n" + e.username + "\n" + e.url + "\n" + e.group).toLowerCase()
      for (var i = 0; i < terms.length; i++) if (hay.indexOf(terms[i]) === -1) return false
      return true
    })
  }
  readonly property var shown: matches.length > maxShown ? matches.slice(0, maxShown) : matches
  readonly property var selectedEntry: shown.length > 0 ? shown[Math.min(selectedIndex, shown.length - 1)] : null

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  onConfiguredDatabaseChanged: if (configuredDatabase !== "" && !unlocked) databasePath = configuredDatabase
  onFilterTextChanged: selectedIndex = 0

  // Last-used database, so the path field is pre-filled next time.
  FileView {
    id: rememberedFile
    path: root.stateFile
    printErrors: false
    blockLoading: true
    onLoaded: {
      if (root.configuredDatabase === "" && root.databasePath === "")
        root.databasePath = String(text()).trim().slice(0, 4096)
    }
  }

  Component.onCompleted: {
    if (configuredDatabase !== "") databasePath = configuredDatabase
  }

  // ── Panel control ────────────────────────────────────────────────────
  function open() {
    root.opened = true
    root.filterText = ""
    root.selectedIndex = 0
    root.touch()
    Qt.callLater(root.focusInput)
  }

  function close() {
    root.opened = false
  }

  function toggle() {
    if (root.opened) root.close()
    else root.open()
  }

  function focusInput() {
    if (!root.opened) return
    if (root.unlocked) filterField.forceActiveFocus()
    else if (root.databasePath === "") databaseField.forceActiveFocus()
    else passwordField.forceActiveFocus()
  }

  // Any activity pushes the auto-lock back.
  function touch() {
    if (root.unlocked && autoLockTimer.running) autoLockTimer.restart()
  }

  // ── Helpers ──────────────────────────────────────────────────────────
  function escapeMarkup(s) {
    return String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
  }

  // Omarchy renders notification bodies as markup (summaries as plain
  // text), and the body carries entry titles from the database.
  function notify(title, body) {
    Quickshell.execDetached(["/usr/bin/notify-send", "-a", "KeePass", "-u", "low",
      title, root.escapeMarkup(body || "")])
  }

  function helperEnv(extra) {
    var env = {
      KP_DB: root.databasePath,
      KP_KEYFILE: root.keyFile,
      KP_PASSWORD: root.masterPassword,
      KP_CLEAR_SECONDS: String(root.clipboardSeconds)
    }
    for (var k in extra) env[k] = extra[k]
    return env
  }

  function errorFor(exitCode, stderrText) {
    var detail = String(stderrText || "").trim().split("\n")[0].slice(0, 200)
    if (exitCode === 2) return strings.t("error.credentials")
    if (exitCode === 3) return strings.t("error.notFound")
    if (exitCode === 4) return strings.t("error.keyfile")
    if (exitCode === 124) return strings.t("error.timeout")
    if (exitCode === 127 || detail.indexOf("keepassxc-cli: command not found") !== -1) return strings.t("error.missingCli")
    return strings.t("error.generic").arg(detail || ("exit " + exitCode))
  }

  // ── Database picker ──────────────────────────────────────────────────
  // The panel holds keyboard focus, so it steps aside while the portal's
  // file chooser is up and comes back when it closes.
  function pickDatabase() {
    if (pickProc.running || root.busy || root.unlocked) return
    root.errorText = ""
    root.close()
    pickProc.environment = ({ KP_DB: root.databasePath })
    pickProc.running = true
  }

  function finishPick(exitCode) {
    var picked = String(pickOut.text || "").trim().split("\n")[0].slice(0, 4096)
    if (exitCode === 0 && picked !== "") {
      root.databasePath = picked
    } else if (exitCode === 2) {
      root.errorText = strings.t("error.picker")
    }
    root.open()
  }

  // ── Unlock / reload / lock ───────────────────────────────────────────
  function unlock() {
    if (root.busy) return
    var path = root.databasePath.trim()
    if (path === "") { root.errorText = strings.t("error.noDatabase"); return }
    root.databasePath = path
    root.masterPassword = passwordField.text
    root.loadEntries()
  }

  function loadEntries() {
    if (root.busy) return
    root.busy = true
    root.errorText = ""
    root.pendingEntries = []
    listProc.environment = root.helperEnv({})
    listProc.running = true
  }

  function finishList(exitCode) {
    root.busy = false
    listProc.environment = ({})
    if (exitCode === 0) {
      root.entries = root.pendingEntries
      root.pendingEntries = []
      var wasUnlocked = root.unlocked
      root.unlocked = true
      passwordField.text = ""
      autoLockTimer.restart()
      if (!wasUnlocked) {
        rememberProc.environment = ({ KP_DB: root.databasePath })
        rememberProc.running = true
      }
      Qt.callLater(root.focusInput)
      return
    }
    root.pendingEntries = []
    var message = root.errorFor(exitCode, listErr.text)
    // A failed reload (password changed, file moved) locks rather than
    // keep showing a state we can no longer act on.
    root.lock()
    root.errorText = message
    passwordField.selectAll()
    Qt.callLater(root.focusInput)
  }

  function lock() {
    var wasUnlocked = root.unlocked
    root.masterPassword = ""
    root.unlocked = false
    root.entries = []
    root.filterText = ""
    root.errorText = ""
    passwordField.text = ""
    listProc.environment = ({})
    copyProc.environment = ({})
    autoLockTimer.stop()
    if (wasUnlocked && !root.opened) root.notify(strings.t("notify.locked"), root.databaseName)
    Qt.callLater(root.focusInput)
  }

  // ── Copy actions ─────────────────────────────────────────────────────
  property string pendingAttr: ""
  property string pendingTitle: ""

  function copy(entry, attr) {
    if (!entry || !entry.addressable || copyProc.running) return
    root.touch()
    root.errorText = ""
    root.pendingAttr = attr
    root.pendingTitle = entry.title
    copyProc.command = ["/usr/bin/timeout", "30", "/usr/bin/bash", root.helperPath, "copy", attr]
    copyProc.environment = root.helperEnv({ KP_ENTRY: entry.path })
    copyProc.running = true
  }

  function finishCopy(exitCode) {
    copyProc.environment = ({})
    var label = strings.t("attr." + root.pendingAttr)
    if (exitCode !== 0) {
      root.errorText = strings.t("error.copy").arg(
        exitCode === 2 ? strings.t("error.credentials") : root.errorFor(exitCode, copyErr.text))
      return
    }
    var secret = root.pendingAttr === "password" || root.pendingAttr === "totp"
    root.notify(strings.t("notify.copied").arg(label),
      secret && root.clipboardSeconds > 0
        ? strings.t("notify.clears").arg(root.pendingTitle).arg(root.clipboardSeconds)
        : root.pendingTitle)
    if (root.closeOnCopy) root.close()
  }

  function openUrl(entry) {
    if (!entry) return
    root.touch()
    var url = String(entry.url).trim()
    if (/^https?:\/\//i.test(url)) {
      Qt.openUrlExternally(url)
      if (root.closeOnCopy) root.close()
    } else if (url !== "") {
      root.copy(entry, "url")
    }
  }

  function moveSelection(delta) {
    if (root.shown.length === 0) return
    root.selectedIndex = Math.max(0, Math.min(root.shown.length - 1, root.selectedIndex + delta))
    var item = entryRepeater.itemAt(root.selectedIndex)
    if (item) {
      var y = item.y + column.y
      if (y < flick.contentY) flick.contentY = y
      else if (y + item.height > flick.contentY + flick.height) flick.contentY = y + item.height - flick.height
    }
  }

  // ── Processes ────────────────────────────────────────────────────────
  Process {
    id: listProc
    command: ["/usr/bin/timeout", "60", "/usr/bin/bash", root.helperPath, "list"]
    stdout: SplitParser {
      onRead: data => {
        if (root.pendingEntries.length >= 5000) return
        try {
          var e = JSON.parse(data)
          if (!e || typeof e.title !== "string") return
          root.pendingEntries.push({
            title: String(e.title).slice(0, 300),
            username: String(e.username || "").slice(0, 300),
            url: String(e.url || "").slice(0, 300),
            group: String(e.group || "").slice(0, 300),
            path: String(e.path || "").slice(0, 4096),
            totp: e.totp === true,
            addressable: e.addressable === true,
            duplicate: e.duplicate === true
          })
        } catch (err) {}
      }
    }
    stderr: StdioCollector { id: listErr }
    onExited: function(exitCode) { root.finishList(exitCode) }
  }

  Process {
    id: copyProc
    stderr: StdioCollector { id: copyErr }
    onExited: function(exitCode) { root.finishCopy(exitCode) }
  }

  Process {
    id: pickProc
    command: ["/usr/bin/python3", "-I", root.pickerPath]
    stdout: StdioCollector { id: pickOut }
    onExited: function(exitCode) { root.finishPick(exitCode) }
  }

  Process {
    id: rememberProc
    command: ["/usr/bin/bash", root.helperPath, "remember"]
  }

  Timer {
    id: autoLockTimer
    interval: Math.max(1, root.autoLockMinutes) * 60000
    repeat: false
    running: false
    onTriggered: if (root.autoLockMinutes > 0) root.lock()
  }

  // ── UI ───────────────────────────────────────────────────────────────
  component PlainText: Text {
    textFormat: Text.PlainText
    color: root.foreground
    font.family: root.fontFamily
    font.pixelSize: Style.font.body
  }

  KeyboardPanel {
    id: popupPanel
    anchorItem: root.anchorItem
    owner: root.host || root
    bar: root.bar
    open: root.opened
    focusTarget: root.unlocked ? filterField : passwordField
    contentWidth: popupPanel.fittedContentWidth(Style.space(440))
    contentHeight: popupPanel.fittedContentHeight(column.implicitHeight, Style.space(560))

    Flickable {
      id: flick
      anchors.fill: parent
      contentWidth: width
      contentHeight: column.implicitHeight
      clip: true
      boundsBehavior: Flickable.StopAtBounds
      interactive: contentHeight > height

      Column {
        id: column
        width: parent.width
        spacing: Style.space(10)

        PanelHero {
          width: parent.width
          title: strings.t("title")
          meta: root.unlocked
            ? root.databaseName + " · " + strings.tn("meta.entries", root.entries.length).arg(Commons.I18n.formatNumber(root.entries.length))
            : strings.t("meta.locked")
          foreground: root.foreground
          fontFamily: root.fontFamily
          iconComponent: Component {
            Text {
              textFormat: Text.PlainText
              text: root.unlocked ? "" : ""
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.display
            }
          }
          trailingControl: Component {
            Row {
              visible: root.unlocked
              spacing: Style.space(2)

              PanelActionButton {
                iconText: ""
                tooltipText: strings.t("action.refresh")
                foreground: root.foreground
                enabled: !root.busy
                onClicked: { root.touch(); root.loadEntries() }
              }

              PanelActionButton {
                iconText: ""
                tooltipText: strings.t("action.lock")
                foreground: root.foreground
                hoverColor: Color.urgent
                onClicked: root.lock()
              }
            }
          }
        }

        // ── Locked: unlock form ──
        Column {
          visible: !root.unlocked
          width: parent.width
          spacing: Style.space(8)

          // Read-only: a click (or Enter/Space) opens the file chooser.
          TextField {
            id: databaseField
            width: parent.width
            readOnly: true
            text: root.databasePath
            placeholderText: strings.t("field.database")
            enabled: !root.busy
            rightPadding: horizontalPadding + folderGlyph.width + Style.space(8)
            Keys.onReturnPressed: root.pickDatabase()
            Keys.onEnterPressed: root.pickDatabase()
            Keys.onSpacePressed: root.pickDatabase()
            Keys.onEscapePressed: root.close()

            Text {
              id: folderGlyph
              textFormat: Text.PlainText
              text: ""
              color: Util.alpha(root.foreground, 0.7)
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
              anchors.right: parent.right
              anchors.rightMargin: Style.space(8)
              anchors.verticalCenter: parent.verticalCenter
            }

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.PointingHandCursor
              onClicked: root.pickDatabase()
            }

            PanelToolTip {
              visible: databaseHover.hovered && root.databasePath !== ""
              text: strings.t("field.databaseTooltip")
              fontFamily: root.fontFamily
            }
            HoverHandler { id: databaseHover }
          }

          PlainText {
            visible: root.keyFile !== ""
            width: parent.width
            text: strings.t("keyfile").arg(root.keyFile)
            color: Util.alpha(root.foreground, 0.65)
            font.pixelSize: Style.font.caption
            elide: Text.ElideMiddle
          }

          RowLayout {
            width: parent.width
            spacing: Style.space(8)

            TextField {
              id: passwordField
              Layout.fillWidth: true
              password: true
              placeholderText: strings.t("field.password")
              enabled: !root.busy
              Keys.onReturnPressed: root.unlock()
              Keys.onEnterPressed: root.unlock()
              Keys.onEscapePressed: root.close()
            }

            Button {
              text: root.busy ? strings.t("button.unlocking") : strings.t("button.unlock")
              iconText: root.busy ? "" : ""
              iconSpinning: root.busy
              bordered: true
              foreground: root.foreground
              enabled: !root.busy
              onClicked: root.unlock()
            }
          }
        }

        PlainText {
          visible: root.errorText !== ""
          width: parent.width
          text: root.errorText
          color: Color.urgent
          wrapMode: Text.WordWrap
          font.pixelSize: Style.font.bodySmall
        }

        // ── Unlocked: search + entries ──
        TextField {
          id: filterField
          visible: root.unlocked
          width: parent.width
          text: root.filterText
          placeholderText: strings.t("field.filter")
          onTextEdited: { root.filterText = text; root.touch() }
          Keys.onPressed: function(event) {
            var ctrl = (event.modifiers & Qt.ControlModifier) !== 0
            var shift = (event.modifiers & Qt.ShiftModifier) !== 0
            if (event.key === Qt.Key_Escape) {
              root.close()
            } else if (event.key === Qt.Key_Down || (ctrl && event.key === Qt.Key_J) || (ctrl && event.key === Qt.Key_N)) {
              root.moveSelection(1)
            } else if (event.key === Qt.Key_Up || (ctrl && event.key === Qt.Key_K) || (ctrl && event.key === Qt.Key_P)) {
              root.moveSelection(-1)
            } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
              root.copy(root.selectedEntry, shift ? "username" : "password")
            } else if (ctrl && event.key === Qt.Key_T) {
              if (root.selectedEntry && root.selectedEntry.totp) root.copy(root.selectedEntry, "totp")
            } else if (ctrl && event.key === Qt.Key_O) {
              root.openUrl(root.selectedEntry)
            } else if (ctrl && event.key === Qt.Key_L) {
              root.lock()
            } else {
              return
            }
            event.accepted = true
          }
        }

        PlainText {
          visible: root.unlocked && root.entries.length === 0 && !root.busy
          width: parent.width
          topPadding: Style.space(16)
          bottomPadding: Style.space(16)
          horizontalAlignment: Text.AlignHCenter
          text: strings.t("empty.none")
          color: Util.alpha(root.foreground, 0.7)
        }

        PlainText {
          visible: root.unlocked && root.entries.length > 0 && root.matches.length === 0
          width: parent.width
          topPadding: Style.space(16)
          bottomPadding: Style.space(16)
          horizontalAlignment: Text.AlignHCenter
          wrapMode: Text.WordWrap
          text: strings.t("empty.nomatch").arg(root.filterText)
          color: Util.alpha(root.foreground, 0.7)
        }

        Repeater {
          id: entryRepeater
          model: root.unlocked ? root.shown : []
          delegate: entryDelegate
        }

        PlainText {
          visible: root.unlocked && root.matches.length > root.maxShown
          width: parent.width
          horizontalAlignment: Text.AlignHCenter
          text: strings.tn("more", root.matches.length - root.maxShown).arg(Commons.I18n.formatNumber(root.matches.length - root.maxShown))
          color: Util.alpha(root.foreground, 0.6)
          font.pixelSize: Style.font.caption
        }

        PlainText {
          visible: root.unlocked && root.entries.length > 0
          width: parent.width
          horizontalAlignment: Text.AlignHCenter
          wrapMode: Text.WordWrap
          text: strings.t("hint")
          color: Util.alpha(root.foreground, 0.45)
          font.pixelSize: Style.font.caption
        }
      }
    }
  }

  Component {
    id: entryDelegate

    Rectangle {
      id: card
      required property var modelData
      required property int index
      readonly property bool selected: index === Math.min(root.selectedIndex, root.shown.length - 1)
      readonly property bool usable: modelData.addressable && !copyProc.running

      width: column.width
      implicitHeight: row.implicitHeight + Style.space(12)
      radius: Style.cornerRadius
      color: Util.alpha(root.foreground, selected ? 0.10 : (cardHover.hovered ? 0.06 : 0.03))
      border.color: selected ? Color.accent : Util.alpha(root.foreground, 0.12)
      border.width: 1

      HoverHandler { id: cardHover }

      MouseArea {
        anchors.fill: parent
        cursorShape: card.usable ? Qt.PointingHandCursor : Qt.ArrowCursor
        onClicked: {
          root.selectedIndex = card.index
          root.copy(card.modelData, "password")
        }
      }

      RowLayout {
        id: row
        anchors.fill: parent
        anchors.margins: Style.space(6)
        anchors.leftMargin: Style.space(10)
        spacing: Style.space(8)

        Column {
          Layout.fillWidth: true
          spacing: Style.space(2)

          Row {
            width: parent.width
            spacing: Style.space(6)

            PlainText {
              id: titleText
              text: card.modelData.title
              font.bold: true
              font.pixelSize: Style.font.subtitle
              elide: Text.ElideRight
              width: Math.min(implicitWidth, parent.width - (warnGlyph.visible ? warnGlyph.width + Style.space(6) : 0))
            }

            PlainText {
              id: warnGlyph
              visible: !card.modelData.addressable || card.modelData.duplicate
              text: ""
              color: Color.urgent
              font.pixelSize: Style.font.bodySmall
              anchors.verticalCenter: parent.verticalCenter

              PanelToolTip {
                visible: warnMouse.containsMouse
                text: !card.modelData.addressable ? strings.t("action.unreachable") : strings.t("duplicate")
                fontFamily: root.fontFamily
              }
              MouseArea {
                id: warnMouse
                anchors.fill: parent
                hoverEnabled: true
              }
            }
          }

          PlainText {
            width: parent.width
            text: [card.modelData.username, card.modelData.group].filter(function(s) { return s !== "" }).join(" · ")
            visible: text !== ""
            color: Util.alpha(root.foreground, 0.65)
            font.pixelSize: Style.font.caption
            elide: Text.ElideRight
          }
        }

        Row {
          spacing: Style.space(2)
          Layout.alignment: Qt.AlignVCenter

          PanelActionButton {
            iconText: ""
            tooltipText: strings.t("action.openUrl")
            foreground: root.foreground
            opacity: card.modelData.url !== "" ? 1 : 0
            enabled: card.modelData.url !== ""
            onClicked: root.openUrl(card.modelData)
          }

          PanelActionButton {
            iconText: ""
            tooltipText: strings.t("action.copyTotp")
            foreground: root.foreground
            opacity: card.modelData.totp ? 1 : 0
            enabled: card.modelData.totp && card.usable
            onClicked: root.copy(card.modelData, "totp")
          }

          PanelActionButton {
            iconText: ""
            tooltipText: strings.t("action.copyUsername")
            foreground: root.foreground
            enabled: card.modelData.username !== "" && card.usable
            onClicked: root.copy(card.modelData, "username")
          }

          PanelActionButton {
            iconText: ""
            tooltipText: strings.t("action.copyPassword")
            foreground: root.foreground
            enabled: card.usable
            onClicked: root.copy(card.modelData, "password")
          }
        }
      }
    }
  }
}
