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
  // Group path -> true for expanded groups in the tree view.
  property var expanded: ({})

  readonly property int maxResults: 500
  readonly property int rowHeight: Style.space(30)
  readonly property int indentStep: Style.space(16)
  readonly property string helperPath: decodeURIComponent(String(Qt.resolvedUrl("kp-helper")).replace(/^file:\/\//, ""))
  readonly property string pickerPath: decodeURIComponent(String(Qt.resolvedUrl("pick-database")).replace(/^file:\/\//, ""))
  readonly property string stateFile: (Quickshell.env("XDG_STATE_HOME") || (Quickshell.env("HOME") + "/.local/state")) + "/omarchy-keepass/database"
  readonly property string databaseName: {
    var p = root.databasePath.replace(/\/+$/, "")
    return p.slice(p.lastIndexOf("/") + 1)
  }

  readonly property color foreground: bar ? bar.foreground : Color.foreground
  readonly property color muted: Util.alpha(foreground, 0.72)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  readonly property bool searching: filterText.trim() !== ""

  // ── Tree (browsing) ──────────────────────────────────────────────────
  function compareText(a, b) {
    return a.localeCompare(b, undefined, { sensitivity: "base", numeric: true })
  }

  readonly property var tree: {
    var top = { groups: {}, entries: [], count: 0 }
    for (var i = 0; i < root.entries.length; i++) {
      var e = root.entries[i]
      var node = top
      var path = ""
      var parts = e.group === "" ? [] : e.group.split("/")
      top.count++
      for (var j = 0; j < parts.length; j++) {
        path = path === "" ? parts[j] : path + "/" + parts[j]
        if (!node.groups[parts[j]])
          node.groups[parts[j]] = { name: parts[j], path: path, groups: {}, entries: [], count: 0 }
        node = node.groups[parts[j]]
        node.count++
      }
      node.entries.push(e)
    }
    return top
  }

  function flattenTree(node, depth, out) {
    var names = Object.keys(node.groups).sort(root.compareText)
    for (var i = 0; i < names.length; i++) {
      var g = node.groups[names[i]]
      var open = root.expanded[g.path] === true
      out.push({ kind: "group", depth: depth, path: g.path, name: g.name, count: g.count, open: open })
      if (open) root.flattenTree(g, depth + 1, out)
    }
    var items = node.entries.slice().sort(function(a, b) {
      return root.compareText(a.title, b.title) || root.compareText(a.username, b.username)
    })
    for (var k = 0; k < items.length; k++)
      out.push({ kind: "entry", depth: depth, entry: items[k], showGroup: false })
    return out
  }

  // ── Search (flat, ranked) ────────────────────────────────────────────
  readonly property var searchRows: {
    if (!root.searching) return []
    var q = root.filterText.trim().toLowerCase()
    var terms = q.split(/\s+/)
    var scored = []
    for (var i = 0; i < root.entries.length; i++) {
      var e = root.entries[i]
      var title = e.title.toLowerCase()
      var hay = title + "\n" + e.username.toLowerCase() + "\n" + e.url.toLowerCase() + "\n" + e.group.toLowerCase()
      var ok = true
      for (var t = 0; t < terms.length; t++) if (hay.indexOf(terms[t]) === -1) { ok = false; break }
      if (!ok) continue
      // Title matches rank above username/URL/group matches.
      var score = title === q ? 0 : title.indexOf(q) === 0 ? 1 : title.indexOf(q) !== -1 ? 2 : 3
      scored.push({ score: score, entry: e })
    }
    scored.sort(function(a, b) {
      return a.score - b.score || root.compareText(a.entry.title, b.entry.title)
        || root.compareText(a.entry.group, b.entry.group) || root.compareText(a.entry.username, b.entry.username)
    })
    var out = []
    for (var k = 0; k < scored.length; k++)
      out.push({ kind: "entry", depth: 0, entry: scored[k].entry, showGroup: true })
    return out
  }

  readonly property var rows: searching
    ? (searchRows.length > maxResults ? searchRows.slice(0, maxResults) : searchRows)
    : flattenTree(tree, 0, [])
  readonly property var selectedRow: rows.length > 0 ? rows[Math.min(selectedIndex, rows.length - 1)] : null
  readonly property var selectedEntry: selectedRow && selectedRow.kind === "entry" ? selectedRow.entry : null
  readonly property bool allExpanded: {
    var any = false
    for (var i = 0; i < rows.length; i++) {
      if (rows[i].kind !== "group") continue
      any = true
      if (!rows[i].open) return false
    }
    return any
  }

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  onConfiguredDatabaseChanged: if (configuredDatabase !== "" && !unlocked) databasePath = configuredDatabase
  onFilterTextChanged: { selectedIndex = 0; entryList.positionViewAtBeginning() }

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

  // ── Tree navigation ──────────────────────────────────────────────────
  // Replacing the rows array resets the ListView, so keep its scroll
  // position across a fold/unfold.
  function setExpanded(path, open) {
    var next = {}
    for (var k in root.expanded) next[k] = root.expanded[k]
    if (open) next[path] = true
    else delete next[path]
    var y = entryList.contentY
    root.expanded = next
    entryList.contentY = Math.max(0, Math.min(y, entryList.contentHeight - entryList.height))
  }

  function toggleGroup(path) {
    root.touch()
    root.setExpanded(path, root.expanded[path] !== true)
  }

  function setAllExpanded(open) {
    root.touch()
    var next = {}
    if (open) {
      (function walk(node) {
        for (var name in node.groups) {
          next[node.groups[name].path] = true
          walk(node.groups[name])
        }
      })(root.tree)
    }
    root.expanded = next
    // Keep the selection on a row that still exists.
    root.selectedIndex = Math.min(root.selectedIndex, Math.max(0, root.rows.length - 1))
  }

  function parentPath(row) {
    if (!row) return ""
    if (row.kind === "entry") return row.entry.group
    var i = row.path.lastIndexOf("/")
    return i === -1 ? "" : row.path.slice(0, i)
  }

  function selectGroup(path) {
    for (var i = 0; i < root.rows.length; i++) {
      if (root.rows[i].kind === "group" && root.rows[i].path === path) {
        root.select(i)
        return
      }
    }
  }

  function select(index) {
    if (root.rows.length === 0) return
    root.selectedIndex = Math.max(0, Math.min(root.rows.length - 1, index))
    entryList.positionViewAtIndex(root.selectedIndex, ListView.Contain)
  }

  // Right: open a group, or step into it. Left: close a group, or step out
  // to the parent group.
  function expandSelected() {
    var row = root.selectedRow
    if (!row || row.kind !== "group") return
    if (!row.open) root.toggleGroup(row.path)
    else root.select(root.selectedIndex + 1)
  }

  function collapseSelected() {
    var row = root.selectedRow
    if (!row) return
    if (row.kind === "group" && row.open) {
      root.toggleGroup(row.path)
      return
    }
    var parent = root.parentPath(row)
    if (parent !== "") {
      root.setExpanded(parent, false)
      root.selectGroup(parent)
    }
  }

  function activate(row, shift) {
    if (!row) return
    if (row.kind === "group") root.toggleGroup(row.path)
    else root.copy(row.entry, shift ? "username" : "password")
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

  // Display label for an entry: "Email (bob@work.com)" in notifications,
  // since many entries can share a title.
  function entryLabel(e) {
    return e.username !== "" ? e.title + " (" + e.username + ")" : e.title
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
        // A database whose entries all live in one top-level group (common:
        // everything under "General") opens with that group expanded.
        var top = Object.keys(root.tree.groups)
        root.expanded = top.length === 1 && root.tree.entries.length === 0
          ? (function() { var o = {}; o[root.tree.groups[top[0]].path] = true; return o })()
          : ({})
        root.selectedIndex = 0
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
    Qt.callLater(root.focusInput)
  }

  function lock() {
    var wasUnlocked = root.unlocked
    root.masterPassword = ""
    root.unlocked = false
    root.entries = []
    root.expanded = ({})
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
  property string pendingLabel: ""

  function copy(entry, attr) {
    if (!entry || entry.uuid === "" || copyProc.running) return
    root.touch()
    root.errorText = ""
    root.pendingAttr = attr
    root.pendingLabel = root.entryLabel(entry)
    copyProc.command = ["/usr/bin/timeout", "30", "/usr/bin/bash", root.helperPath, "copy", attr]
    copyProc.environment = root.helperEnv({ KP_UUID: entry.uuid })
    copyProc.running = true
  }

  function finishCopy(exitCode) {
    copyProc.environment = ({})
    var label = strings.t("attr." + root.pendingAttr)
    if (exitCode !== 0) {
      var detail = String(copyErr.text || "").trim().split("\n")[0].slice(0, 200)
      root.errorText = strings.t("error.copy").arg(
        exitCode === 5 && detail !== "" ? detail : root.errorFor(exitCode, copyErr.text))
      return
    }
    var secret = root.pendingAttr === "password" || root.pendingAttr === "totp"
    root.notify(strings.t("notify.copied").arg(label),
      secret && root.clipboardSeconds > 0
        ? strings.t("notify.clears").arg(root.pendingLabel).arg(root.clipboardSeconds)
        : root.pendingLabel)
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

  // ── Processes ────────────────────────────────────────────────────────
  Process {
    id: listProc
    command: ["/usr/bin/timeout", "60", "/usr/bin/bash", root.helperPath, "list"]
    stdout: SplitParser {
      onRead: data => {
        if (root.pendingEntries.length >= 5000) return
        try {
          var e = JSON.parse(data)
          if (!e || typeof e.title !== "string" || typeof e.uuid !== "string") return
          root.pendingEntries.push({
            uuid: e.uuid.slice(0, 64),
            title: String(e.title).slice(0, 300),
            username: String(e.username || "").slice(0, 300),
            url: String(e.url || "").slice(0, 300),
            group: String(e.group || "").slice(0, 300),
            totp: e.totp === true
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
    contentWidth: popupPanel.fittedContentWidth(Style.space(480))
    contentHeight: popupPanel.fittedContentHeight(column.implicitHeight, Style.space(640))

    Column {
      id: column
      anchors.left: parent.left
      anchors.right: parent.right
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
              visible: !root.searching && Object.keys(root.tree.groups).length > 0
              iconText: root.allExpanded ? "" : ""
              tooltipText: root.allExpanded ? strings.t("action.collapseAll") : strings.t("action.expandAll")
              foreground: root.foreground
              onClicked: root.setAllExpanded(!root.allExpanded)
            }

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
            color: root.muted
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
          color: root.muted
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

      // ── Unlocked: search + tree/results ──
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
            if (root.searching) root.filterText = ""
            else root.close()
          } else if (event.key === Qt.Key_Down || (ctrl && (event.key === Qt.Key_J || event.key === Qt.Key_N))) {
            root.select(root.selectedIndex + 1)
          } else if (event.key === Qt.Key_Up || (ctrl && (event.key === Qt.Key_K || event.key === Qt.Key_P))) {
            root.select(root.selectedIndex - 1)
          } else if (event.key === Qt.Key_PageDown) {
            root.select(root.selectedIndex + Math.max(1, Math.floor(entryList.height / root.rowHeight) - 1))
          } else if (event.key === Qt.Key_PageUp) {
            root.select(root.selectedIndex - Math.max(1, Math.floor(entryList.height / root.rowHeight) - 1))
          } else if (!root.searching && event.key === Qt.Key_Right) {
            root.expandSelected()
          } else if (!root.searching && event.key === Qt.Key_Left) {
            root.collapseSelected()
          } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
            root.activate(root.selectedRow, shift)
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
        color: root.muted
      }

      PlainText {
        visible: root.unlocked && root.searching && root.searchRows.length === 0
        width: parent.width
        topPadding: Style.space(16)
        bottomPadding: Style.space(16)
        horizontalAlignment: Text.AlignHCenter
        wrapMode: Text.WordWrap
        text: strings.t("empty.nomatch").arg(root.filterText)
        color: root.muted
      }

      PlainText {
        visible: root.unlocked && root.searching && root.searchRows.length > 0
        width: parent.width
        text: root.searchRows.length > root.maxResults
          ? strings.tn("results.capped", root.searchRows.length).arg(Commons.I18n.formatNumber(root.maxResults)).arg(Commons.I18n.formatNumber(root.searchRows.length))
          : strings.tn("results", root.searchRows.length).arg(Commons.I18n.formatNumber(root.searchRows.length))
        color: root.muted
        font.pixelSize: Style.font.caption
      }

      ListView {
        id: entryList
        visible: root.unlocked && root.rows.length > 0
        width: parent.width
        height: Math.min(root.rows.length * root.rowHeight, Style.space(440))
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        model: root.unlocked ? root.rows : []
        delegate: rowDelegate
        cacheBuffer: root.rowHeight * 10
      }

      PlainText {
        visible: root.unlocked && root.entries.length > 0
        width: parent.width
        horizontalAlignment: Text.AlignHCenter
        wrapMode: Text.WordWrap
        text: root.searching ? strings.t("hint.search") : strings.t("hint.tree")
        color: root.muted
        font.pixelSize: Style.font.caption
      }
    }
  }

  Component {
    id: rowDelegate

    Item {
      id: rowItem
      required property var modelData
      required property int index

      readonly property bool isGroup: modelData.kind === "group"
      readonly property var entry: isGroup ? null : modelData.entry
      readonly property bool selected: index === Math.min(root.selectedIndex, root.rows.length - 1)
      readonly property bool hot: rowHover.hovered
      readonly property bool showActions: !isGroup && (selected || hot)

      width: ListView.view ? ListView.view.width : 0
      height: root.rowHeight

      Rectangle {
        anchors.fill: parent
        anchors.topMargin: 1
        anchors.bottomMargin: 1
        radius: Style.cornerRadius
        color: rowItem.selected ? Util.alpha(Color.accent, 0.22)
          : rowItem.hot ? Util.alpha(root.foreground, 0.08) : "transparent"

        Rectangle {
          visible: rowItem.selected
          width: Style.space(3)
          height: parent.height - Style.space(8)
          radius: width / 2
          color: Color.accent
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
        }
      }

      HoverHandler { id: rowHover }

      MouseArea {
        anchors.fill: parent
        cursorShape: Qt.PointingHandCursor
        onClicked: {
          root.selectedIndex = rowItem.index
          root.activate(rowItem.modelData, false)
        }
      }

      RowLayout {
        anchors.fill: parent
        anchors.leftMargin: Style.space(8) + rowItem.modelData.depth * root.indentStep
        anchors.rightMargin: Style.space(4)
        spacing: Style.space(6)

        // Chevron for groups; a blank slot for entries keeps titles aligned
        // with their group's name.
        PlainText {
          Layout.preferredWidth: Style.space(12)
          horizontalAlignment: Text.AlignHCenter
          text: rowItem.isGroup ? (rowItem.modelData.open ? "" : "") : ""
          color: root.muted
          font.pixelSize: Style.font.caption
        }

        PlainText {
          Layout.preferredWidth: Style.space(16)
          horizontalAlignment: Text.AlignHCenter
          text: rowItem.isGroup ? (rowItem.modelData.open ? "" : "") : ""
          color: rowItem.isGroup ? Color.accent : root.muted
          font.pixelSize: Style.font.body
        }

        // Group: name + count. Entry: title, then username (and group when
        // searching) — the username is what tells same-titled entries apart.
        PlainText {
          id: primaryText
          Layout.maximumWidth: implicitWidth
          Layout.minimumWidth: Math.min(implicitWidth, Style.space(140))
          Layout.fillWidth: true
          text: rowItem.isGroup ? rowItem.modelData.name : rowItem.entry.title
          font.pixelSize: Style.font.subtitle
          font.bold: rowItem.isGroup
          elide: Text.ElideRight
        }

        PlainText {
          Layout.fillWidth: true
          text: rowItem.isGroup
            ? String(rowItem.modelData.count)
            : [rowItem.entry.username,
               rowItem.modelData.showGroup && rowItem.entry.group !== "" ? "← " + rowItem.entry.group : ""]
              .filter(function(s) { return s !== "" }).join("  ")
          color: root.muted
          font.pixelSize: Style.font.body
          elide: Text.ElideRight
        }

        Row {
          visible: rowItem.showActions
          spacing: Style.space(1)
          Layout.alignment: Qt.AlignVCenter

          PanelActionButton {
            visible: rowItem.entry !== null && rowItem.entry.url !== ""
            iconText: ""
            tooltipText: strings.t("action.openUrl")
            foreground: root.foreground
            onClicked: root.openUrl(rowItem.entry)
          }

          PanelActionButton {
            visible: rowItem.entry !== null && rowItem.entry.totp
            iconText: ""
            tooltipText: strings.t("action.copyTotp")
            foreground: root.foreground
            enabled: !copyProc.running
            onClicked: root.copy(rowItem.entry, "totp")
          }

          PanelActionButton {
            visible: rowItem.entry !== null && rowItem.entry.username !== ""
            iconText: ""
            tooltipText: strings.t("action.copyUsername")
            foreground: root.foreground
            enabled: !copyProc.running
            onClicked: root.copy(rowItem.entry, "username")
          }

          PanelActionButton {
            iconText: ""
            tooltipText: strings.t("action.copyPassword")
            foreground: root.foreground
            enabled: !copyProc.running
            onClicked: root.copy(rowItem.entry, "password")
          }
        }
      }
    }
  }
}
