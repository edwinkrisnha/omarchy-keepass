import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Hyprland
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
  // `omarchy bar set` stores plain values as strings, so "true"/"false"
  // count too.
  function settingBool(name, fallback) {
    let v = setting(name, fallback)
    return v === true || v === "true"
  }
  readonly property bool closeOnCopy: settingBool("closeOnCopy", true)
  readonly property bool lockWithScreen: settingBool("lockWithScreen", true)

  // Saves one setting into this widget's shell.json entry with the public
  // `omarchy bar set` command. The bar pushes the new value back through
  // host.settings without rebuilding the widget, so the lock state survives.
  // Saves run one at a time; a value changed again meanwhile is queued, and
  // only its latest value is written.
  property var pendingSettings: ({})

  function saveSetting(key, value) {
    let next = {}
    for (let k in root.pendingSettings) next[k] = root.pendingSettings[k]
    next[key] = value
    root.pendingSettings = next
    root.flushSettings()
  }

  function flushSettings() {
    if (settingProc.running) return
    let keys = Object.keys(root.pendingSettings)
    if (keys.length === 0) return
    let key = keys[0]
    let value = root.pendingSettings[key]
    let rest = {}
    for (let i = 1; i < keys.length; i++) rest[keys[i]] = root.pendingSettings[keys[i]]
    root.pendingSettings = rest
    settingProc.command = ["/usr/bin/omarchy-bar", "set", root.moduleId, key, JSON.stringify(value), "--json"]
    settingProc.running = true
  }

  readonly property string moduleId: host && host.moduleName ? host.moduleName : "edwin.keepass"

  Process {
    id: settingProc
    stderr: StdioCollector { id: settingErr }
    onExited: function(exitCode) {
      if (exitCode !== 0)
        root.errorText = strings.t("settings.saveError").arg(String(settingErr.text || "").trim().split("\n")[0].slice(0, 200) || ("exit " + exitCode))
      root.flushSettings()
    }
  }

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

  // Details view. Notes and unprotected custom fields load when it opens;
  // the password only when revealed. All of it is dropped when the view
  // closes, the panel closes, or the database locks.
  property var detailEntry: null
  property var detailData: null
  property string detailError: ""
  property string revealedPassword: ""
  property bool confirmDelete: false
  readonly property bool showingDetails: unlocked && detailEntry !== null && !showingSettings && !showingEditor && !showingGroupForm
  property bool showingSettings: false
  property bool showingEditor: false
  readonly property bool showingList: unlocked && !showingSettings && !showingDetails && !showingEditor && !showingGroupForm
  // Every group (including empty ones) as {uuid, path}, for the editor.
  property var groups: []
  property var pendingGroups: []

  readonly property int maxResults: 500
  readonly property int rowHeight: Style.space(30)
  readonly property int indentStep: Style.space(16)
  readonly property string helperPath: decodeURIComponent(String(Qt.resolvedUrl("kp-helper")).replace(/^file:\/\//, ""))
  readonly property string pickerPath: decodeURIComponent(String(Qt.resolvedUrl("pick-database")).replace(/^file:\/\//, ""))
  readonly property string stateFile: (Quickshell.env("XDG_STATE_HOME") || (Quickshell.env("HOME") + "/.local/state")) + "/omarchy-keepass/database"
  readonly property string databaseName: {
    let p = root.databasePath.replace(/\/+$/, "")
    return p.slice(p.lastIndexOf("/") + 1)
  }

  readonly property color foreground: bar ? bar.foreground : Commons.Color.foreground
  readonly property color muted: Util.alpha(foreground, 0.72)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  readonly property bool searching: filterText.trim() !== ""

  // ── Tree (browsing) ──────────────────────────────────────────────────
  function compareText(a, b) {
    return a.localeCompare(b, undefined, { sensitivity: "base", numeric: true })
  }

  readonly property var tree: {
    let top = { groups: {}, entries: [], count: 0 }
    for (let i = 0; i < root.entries.length; i++) {
      let e = root.entries[i]
      let node = top
      let path = ""
      let parts = e.group === "" ? [] : e.group.split("/")
      top.count++
      for (let j = 0; j < parts.length; j++) {
        path = path === "" ? parts[j] : path + "/" + parts[j]
        if (!node.groups[parts[j]])
          node.groups[parts[j]] = { name: parts[j], path: path, groups: {}, entries: [], count: 0 }
        node = node.groups[parts[j]]
        node.count++
      }
      node.entries.push(e)
    }
    // Groups with no entries come from the group list.
    for (let g = 0; g < root.groups.length; g++) {
      let gparts = root.groups[g].path === "" ? [] : root.groups[g].path.split("/")
      let gnode = top
      let gpath = ""
      for (let k = 0; k < gparts.length; k++) {
        gpath = gpath === "" ? gparts[k] : gpath + "/" + gparts[k]
        if (!gnode.groups[gparts[k]])
          gnode.groups[gparts[k]] = { name: gparts[k], path: gpath, groups: {}, entries: [], count: 0 }
        gnode = gnode.groups[gparts[k]]
      }
    }
    return top
  }

  function flattenTree(node, depth, out) {
    let names = Object.keys(node.groups).sort(root.compareText)
    for (let i = 0; i < names.length; i++) {
      let g = node.groups[names[i]]
      let open = root.expanded[g.path] === true
      out.push({ kind: "group", depth: depth, path: g.path, name: g.name, count: g.count, open: open })
      if (open) root.flattenTree(g, depth + 1, out)
    }
    let items = node.entries.slice().sort(function(a, b) {
      return root.compareText(a.title, b.title) || root.compareText(a.username, b.username)
    })
    for (let k = 0; k < items.length; k++)
      out.push({ kind: "entry", depth: depth, entry: items[k], showGroup: false })
    return out
  }

  // ── Search (flat, ranked) ────────────────────────────────────────────
  readonly property var searchRows: {
    if (!root.searching) return []
    let q = root.filterText.trim().toLowerCase()
    let terms = q.split(/\s+/)
    let scored = []
    for (let i = 0; i < root.entries.length; i++) {
      let e = root.entries[i]
      let title = e.title.toLowerCase()
      let hay = title + "\n" + e.username.toLowerCase() + "\n" + e.url.toLowerCase() + "\n" + e.group.toLowerCase()
      let ok = true
      for (let t = 0; t < terms.length; t++) if (hay.indexOf(terms[t]) === -1) { ok = false; break }
      if (!ok) continue
      // Title matches rank above username/URL/group matches.
      let score = title === q ? 0 : title.indexOf(q) === 0 ? 1 : title.indexOf(q) !== -1 ? 2 : 3
      scored.push({ score: score, entry: e })
    }
    scored.sort(function(a, b) {
      return a.score - b.score || root.compareText(a.entry.title, b.entry.title)
        || root.compareText(a.entry.group, b.entry.group) || root.compareText(a.entry.username, b.entry.username)
    })
    let out = []
    for (let k = 0; k < scored.length; k++)
      out.push({ kind: "entry", depth: 0, entry: scored[k].entry, showGroup: true })
    return out
  }

  readonly property var rows: searching
    ? (searchRows.length > maxResults ? searchRows.slice(0, maxResults) : searchRows)
    : flattenTree(tree, 0, [])
  readonly property var selectedRow: rows.length > 0 ? rows[Math.min(selectedIndex, rows.length - 1)] : null
  readonly property var selectedEntry: selectedRow && selectedRow.kind === "entry" ? selectedRow.entry : null
  readonly property bool allExpanded: {
    let any = false
    for (let i = 0; i < rows.length; i++) {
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
    root.showingSettings = false
    if (root.showingEditor) root.closeEditor()
    root.showingGroupForm = false
    root.confirmGroup = null
    root.closeDetails()
  }

  function toggleSettings() {
    root.touch()
    root.errorText = ""
    root.showingSettings = !root.showingSettings
    Qt.callLater(root.focusInput)
  }

  function toggle() {
    if (root.opened) root.close()
    else root.open()
  }

  function focusInput() {
    if (!root.opened) return
    if (root.showingSettings) settingsKeys.forceActiveFocus()
    else if (root.showingEditor) titleField.forceActiveFocus()
    else if (root.showingGroupForm) groupNameField.forceActiveFocus()
    else if (root.showingDetails) detailKeys.forceActiveFocus()
    else if (root.unlocked) filterField.forceActiveFocus()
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
    let next = {}
    for (let k in root.expanded) next[k] = root.expanded[k]
    if (open) next[path] = true
    else delete next[path]
    let y = entryList.contentY
    root.expanded = next
    entryList.contentY = Math.max(0, Math.min(y, entryList.contentHeight - entryList.height))
  }

  function toggleGroup(path) {
    root.touch()
    root.setExpanded(path, root.expanded[path] !== true)
  }

  function setAllExpanded(open) {
    root.touch()
    let next = {}
    if (open) {
      (function walk(node) {
        for (let name in node.groups) {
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
    let i = row.path.lastIndexOf("/")
    return i === -1 ? "" : row.path.slice(0, i)
  }

  function selectGroup(path) {
    for (let i = 0; i < root.rows.length; i++) {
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
    let row = root.selectedRow
    if (!row) return
    if (row.kind === "entry") { root.openDetails(row.entry); return }
    if (!row.open) root.toggleGroup(row.path)
    else root.select(root.selectedIndex + 1)
  }

  function collapseSelected() {
    let row = root.selectedRow
    if (!row) return
    if (row.kind === "group" && row.open) {
      root.toggleGroup(row.path)
      return
    }
    let parent = root.parentPath(row)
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

  // ── Editor (add / edit) ──────────────────────────────────────────────
  // Saves go through kp-helper save: the change is applied to an export,
  // imported into a temporary database, and merged back by UUID.
  property string editorMode: "add"
  property string editorGroup: ""
  property string editorUuid: ""
  property bool editorPasswordTouched: false
  property bool editorShowPassword: false
  property bool editorNotesTruncated: false
  property string editorError: ""
  // The values the form opened with; an edit only sends what changed, so a
  // field reference ({REF:...}) that wasn't touched stays a reference.
  property var editorOriginal: ({})
  property string pendingSelectUuid: ""

  readonly property string backupName: {
    let name = root.databaseName
    return /\.kdbx$/i.test(name) ? name.replace(/\.kdbx$/i, ".old.kdbx") : name + ".old"
  }

  function groupUuidForPath(path) {
    for (let i = 0; i < root.groups.length; i++)
      if (root.groups[i].path === path) return root.groups[i].uuid
    return ""
  }

  function fillEditor(values) {
    titleField.text = values.title
    usernameField.text = values.username
    passwordEditField.text = ""
    urlField.text = values.url
    notesEdit.text = values.notes
    root.editorOriginal = values
    root.editorPasswordTouched = false
    root.editorShowPassword = false
    root.editorError = ""
  }

  function openAdd() {
    if (!root.unlocked) return
    root.touch()
    // Default to the group of whatever is selected.
    let row = root.selectedRow
    let path = !row ? "" : row.kind === "group" ? row.path : row.entry.group
    root.editorMode = "add"
    root.editorUuid = ""
    root.editorGroup = root.groupUuidForPath(path) || root.groupUuidForPath("")
    root.editorNotesTruncated = false
    root.fillEditor({ title: "", username: "", url: "", notes: "" })
    root.showingEditor = true
    Qt.callLater(root.focusInput)
  }

  function openEdit() {
    let e = root.detailEntry
    if (!e || !root.detailData) return
    root.touch()
    root.editorMode = "edit"
    root.editorUuid = e.uuid
    // Details cap notes at 20000 characters; editing a cut-off copy would
    // lose the rest, so such notes are shown read-only.
    root.editorNotesTruncated = root.detailData.notes.length >= 20000
    root.fillEditor({ title: e.title, username: e.username, url: e.url, notes: root.detailData.notes })
    root.showingEditor = true
    Qt.callLater(root.focusInput)
  }

  function closeEditor() {
    root.showingEditor = false
    passwordEditField.text = ""
    notesEdit.text = ""
    root.editorShowPassword = false
    root.editorError = ""
    saveProc.environment = ({})
    Qt.callLater(root.focusInput)
  }

  function generatePassword() {
    if (generateProc.running) return
    root.touch()
    generateProc.running = true
  }

  function saveEditor() {
    if (saveProc.running || !root.showingEditor) return
    root.touch()
    let title = titleField.text
    if (title.trim() === "") { root.editorError = strings.t("editor.titleRequired"); return }
    let change
    if (root.editorMode === "add") {
      if (root.editorGroup === "") { root.editorError = strings.t("editor.groupRequired"); return }
      change = {
        mode: "add", group: root.editorGroup, title: title, username: usernameField.text,
        password: passwordEditField.text, url: urlField.text, notes: notesEdit.text
      }
    } else {
      change = { mode: "edit", uuid: root.editorUuid }
      let o = root.editorOriginal
      if (title !== o.title) change.title = title
      if (usernameField.text !== o.username) change.username = usernameField.text
      if (urlField.text !== o.url) change.url = urlField.text
      if (!root.editorNotesTruncated && notesEdit.text !== o.notes) change.notes = notesEdit.text
      if (root.editorPasswordTouched) change.password = passwordEditField.text
      if (Object.keys(change).length === 2) { root.closeEditor(); return }
    }
    root.editorError = ""
    root.runHelper(saveProc, {}, change)
  }

  function finishSave(exitCode) {
    saveProc.environment = ({})
    if (exitCode !== 0) {
      let detail = String(saveErr.text || "").trim().split("\n")[0].slice(0, 300)
      root.editorError = strings.t("editor.saveFailed").arg(
        exitCode === 2 || exitCode === 3 || exitCode === 4 || exitCode === 124 ? root.errorFor(exitCode, saveErr.text) : (detail || ("exit " + exitCode)))
      return
    }
    let uuid = String(saveOut.text || "").trim().split("\n")[0].slice(0, 64)
    root.notify(root.editorMode === "add" ? strings.t("notify.added") : strings.t("notify.saved"),
      titleField.text + (usernameField.text !== "" ? " (" + usernameField.text + ")" : ""))
    root.closeEditor()
    // Reload, then show the saved entry's details.
    root.pendingSelectUuid = uuid
    root.loadEntries()
  }

  HelperProcess {
    id: saveProc
    command: ["/usr/bin/timeout", "120", "/usr/bin/bash", root.helperPath, "save"]
    stdout: StdioCollector { id: saveOut }
    stderr: StdioCollector { id: saveErr }
    onExited: function(exitCode) { root.finishSave(exitCode) }
  }

  Process {
    id: generateProc
    command: ["/usr/bin/timeout", "10", "/usr/bin/bash", root.helperPath, "generate"]
    stdout: StdioCollector { id: generateOut }
    onExited: function(exitCode) {
      let pw = String(generateOut.text || "").replace(/\n+$/, "")
      if (exitCode === 0 && pw !== "" && root.showingEditor) {
        passwordEditField.text = pw.slice(0, 4096)
        root.editorPasswordTouched = true
        root.editorShowPassword = true
      }
    }
  }

  // ── Groups: add / rename / delete ────────────────────────────────────
  property bool showingGroupForm: false
  property string groupFormMode: "add"      // "add" | "rename"
  property string groupFormUuid: ""         // parent (add) or the group (rename)
  property string groupFormPath: ""         // parent path (add) or the group's path (rename)
  property string groupFormError: ""
  property var confirmGroup: null           // group row awaiting delete confirmation
  property string pendingSelectGroupPath: ""

  function groupByPath(path) {
    for (let i = 0; i < root.groups.length; i++)
      if (root.groups[i].path === path) return root.groups[i]
    return null
  }

  function parentOfPath(path) {
    let i = path.lastIndexOf("/")
    return i === -1 ? "" : path.slice(0, i)
  }

  function openGroupAdd(parentPath) {
    let parent = root.groupByPath(parentPath || "")
    if (!root.unlocked || !parent) return
    root.touch()
    root.confirmGroup = null
    root.groupFormMode = "add"
    root.groupFormUuid = parent.uuid
    root.groupFormPath = parent.path
    root.groupFormError = ""
    groupNameField.text = ""
    root.showingGroupForm = true
    Qt.callLater(root.focusInput)
  }

  function openGroupRename(path) {
    let g = root.groupByPath(path)
    if (!root.unlocked || !g || g.path === "") return
    root.touch()
    root.confirmGroup = null
    root.groupFormMode = "rename"
    root.groupFormUuid = g.uuid
    root.groupFormPath = g.path
    root.groupFormError = ""
    groupNameField.text = g.path.slice(g.path.lastIndexOf("/") + 1)
    groupNameField.selectAll()
    root.showingGroupForm = true
    Qt.callLater(root.focusInput)
  }

  function closeGroupForm() {
    root.showingGroupForm = false
    root.groupFormError = ""
    Qt.callLater(root.focusInput)
  }

  function saveGroupForm() {
    if (groupSaveProc.running || !root.showingGroupForm) return
    root.touch()
    let name = groupNameField.text
    if (name.trim() === "") { root.groupFormError = strings.t("group.nameRequired"); return }
    if (name.indexOf("/") !== -1) { root.groupFormError = strings.t("group.noSlash"); return }
    let change = root.groupFormMode === "add"
      ? { mode: "group-add", parent: root.groupFormUuid, name: name }
      : { mode: "group-rename", uuid: root.groupFormUuid, name: name }
    if (root.groupFormMode === "rename" && name === root.groupFormPath.slice(root.groupFormPath.lastIndexOf("/") + 1)) {
      root.closeGroupForm()
      return
    }
    root.groupFormError = ""
    root.runHelper(groupSaveProc, {}, change)
  }

  function finishGroupSave(exitCode) {
    groupSaveProc.environment = ({})
    if (exitCode !== 0) {
      let detail = String(groupSaveErr.text || "").trim().split("\n")[0].slice(0, 300)
      root.groupFormError = strings.t("editor.saveFailed").arg(
        exitCode === 2 || exitCode === 3 || exitCode === 4 || exitCode === 124 ? root.errorFor(exitCode, groupSaveErr.text) : (detail || ("exit " + exitCode)))
      return
    }
    let name = groupNameField.text
    let next = {}
    let k
    if (root.groupFormMode === "add") {
      let parentPath = root.groupFormPath
      let newPath = parentPath === "" ? name : parentPath + "/" + name
      for (k in root.expanded) next[k] = root.expanded[k]
      if (parentPath !== "") next[parentPath] = true
      root.pendingSelectGroupPath = newPath
      root.notify(strings.t("notify.groupAdded"), newPath)
    } else {
      // Carry expanded state over to the renamed paths.
      let oldPath = root.groupFormPath
      let renamed = root.parentOfPath(oldPath) === "" ? name : root.parentOfPath(oldPath) + "/" + name
      for (k in root.expanded) {
        if (k === oldPath) next[renamed] = true
        else if (k.indexOf(oldPath + "/") === 0) next[renamed + k.slice(oldPath.length)] = true
        else next[k] = root.expanded[k]
      }
      root.pendingSelectGroupPath = renamed
      root.notify(strings.t("notify.groupRenamed"), renamed)
    }
    root.expanded = next
    root.closeGroupForm()
    root.loadEntries()
  }

  function askDeleteGroup(path) {
    let g = root.groupByPath(path)
    if (!g || g.path === "" || groupDeleteProc.running) return
    root.touch()
    let node = root.tree
    let parts = g.path.split("/")
    for (let i = 0; i < parts.length && node; i++) node = node.groups[parts[i]]
    root.confirmGroup = { uuid: g.uuid, path: g.path, method: g.deleteMethod, reason: g.deleteReason, count: node ? node.count : 0 }
  }

  function deleteGroup() {
    let g = root.confirmGroup
    if (!g || g.method === "refuse" || groupDeleteProc.running) return
    root.touch()
    // The helper only acts if the plan still matches what was confirmed.
    root.runHelper(groupDeleteProc, { KP_UUID: g.uuid, KP_EXPECT: g.method })
  }

  function finishGroupDelete(exitCode) {
    groupDeleteProc.environment = ({})
    let g = root.confirmGroup
    root.confirmGroup = null
    if (exitCode === 6) {
      root.loadEntries()
      root.errorText = strings.t("delete.changed")
      return
    }
    if (exitCode !== 0) {
      let detail = String(groupDeleteErr.text || "").trim().split("\n")[0].slice(0, 300)
      root.errorText = strings.t("delete.failed").arg(
        exitCode === 2 || exitCode === 3 || exitCode === 4 || exitCode === 124 ? root.errorFor(exitCode, groupDeleteErr.text) : (detail || ("exit " + exitCode)))
      return
    }
    let result = String(groupDeleteOut.text || "").trim()
    root.notify(result === "deleted" ? strings.t("notify.groupDeleted") : strings.t("notify.groupRecycled"), g ? g.path : "")
    if (g) root.pendingSelectGroupPath = root.parentOfPath(g.path)
    root.loadEntries()
  }

  HelperProcess {
    id: groupSaveProc
    command: ["/usr/bin/timeout", "120", "/usr/bin/bash", root.helperPath, "save"]
    stderr: StdioCollector { id: groupSaveErr }
    onExited: function(exitCode) { root.finishGroupSave(exitCode) }
  }

  HelperProcess {
    id: groupDeleteProc
    command: ["/usr/bin/timeout", "120", "/usr/bin/bash", root.helperPath, "delete-group"]
    stdout: StdioCollector { id: groupDeleteOut }
    stderr: StdioCollector { id: groupDeleteErr }
    onExited: function(exitCode) { root.finishGroupDelete(exitCode) }
  }

  // ── Details view ─────────────────────────────────────────────────────
  function openDetails(entry) {
    if (!entry) return
    root.touch()
    root.closeDetails()
    root.detailEntry = entry
    root.errorText = ""
    detailProc.running = false
    root.runHelper(detailProc, { KP_UUID: entry.uuid })
    Qt.callLater(root.focusInput)
  }

  function closeDetails() {
    root.confirmDelete = false
    root.detailEntry = null
    root.detailData = null
    root.detailError = ""
    root.revealedPassword = ""
    detailProc.environment = ({})
    revealProc.environment = ({})
    revealTimer.stop()
    Qt.callLater(root.focusInput)
  }

  function finishDetails(exitCode) {
    detailProc.environment = ({})
    if (!root.detailEntry) return
    if (exitCode !== 0) {
      let detail = String(detailErr.text || "").trim().split("\n")[0].slice(0, 200)
      root.detailError = exitCode === 5 && detail !== "" ? detail : root.errorFor(exitCode, detailErr.text)
      return
    }
    try {
      let d = JSON.parse(String(detailOut.text || "").trim().split("\n")[0])
      let fields = Array.isArray(d.fields) ? d.fields.slice(0, 50) : []
      root.detailData = {
        notes: String(d.notes || "").slice(0, 20000),
        modified: String(d.modified || ""),
        attachments: Array.isArray(d.attachments) ? d.attachments.slice(0, 50).map(function(a) { return String(a).slice(0, 300) }) : [],
        deleteMethod: d.delete && typeof d.delete.method === "string" ? d.delete.method : "refuse",
        deleteReason: d.delete && typeof d.delete.reason === "string" ? d.delete.reason : "",
        fields: fields.map(function(f) {
          return { key: String(f.key || "").slice(0, 300), protected: f.protected === true, value: String(f.value || "").slice(0, 1200) }
        })
      }
    } catch (e) {
      root.detailError = strings.t("details.error")
    }
  }

  // ── Delete ───────────────────────────────────────────────────────────
  // kp-helper delete moves the entry to the Recycle Bin by UUID when there
  // is one, or uses keepassxc-cli rm on a unique path (which recycles, or
  // deletes for good when the bin is off). details carries the plan so the
  // confirmation can say which.
  function askDelete() {
    if (!root.detailData || deleteProc.running) return
    root.touch()
    root.errorText = ""
    root.confirmDelete = true
  }

  function deleteEntry() {
    let e = root.detailEntry
    if (!e || deleteProc.running || !root.detailData || root.detailData.deleteMethod === "refuse") return
    root.touch()
    // The helper only acts if the plan still matches what was confirmed.
    root.runHelper(deleteProc, {
      KP_UUID: e.uuid,
      KP_EXPECT: root.detailData.deleteMethod
    })
  }

  function finishDelete(exitCode) {
    deleteProc.environment = ({})
    root.confirmDelete = false
    let label = root.detailEntry ? root.entryLabel(root.detailEntry) : ""
    if (exitCode === 6) {
      // The plan changed (e.g. the Recycle Bin was turned off): reload the
      // details so the next confirmation says what would really happen.
      if (root.detailEntry) root.openDetails(root.detailEntry)
      root.errorText = strings.t("delete.changed")
      return
    }
    if (exitCode !== 0) {
      let detail = String(deleteErr.text || "").trim().split("\n")[0].slice(0, 300)
      root.errorText = strings.t("delete.failed").arg(
        exitCode === 2 || exitCode === 3 || exitCode === 4 || exitCode === 124 ? root.errorFor(exitCode, deleteErr.text) : (detail || ("exit " + exitCode)))
      return
    }
    let result = String(deleteOut.text || "").trim()
    root.notify(result === "deleted" ? strings.t("notify.deleted") : strings.t("notify.recycled"), label)
    root.closeDetails()
    root.loadEntries()
  }

  function toggleReveal() {
    if (!root.detailEntry) return
    root.touch()
    if (root.revealedPassword !== "") {
      root.revealedPassword = ""
      revealTimer.stop()
      return
    }
    if (revealProc.running) return
    root.runHelper(revealProc, { KP_UUID: root.detailEntry.uuid })
  }

  function finishReveal(exitCode) {
    revealProc.environment = ({})
    let value = String(revealOut.text || "")
    if (exitCode === 0 && root.detailEntry) {
      root.revealedPassword = value.slice(0, 1000)
      revealTimer.restart()
    } else if (exitCode !== 0) {
      root.detailError = exitCode === 5 ? strings.t("details.noPassword") : root.errorFor(exitCode, revealErr.text)
    }
  }

  function formatModified(iso) {
    let d = new Date(iso)
    if (isNaN(d.getTime())) return ""
    return d.toLocaleString(Qt.locale(Commons.I18n.formatLocale), Locale.ShortFormat)
  }

  // ── Helpers ──────────────────────────────────────────────────────────
  // Fills %1, %2, ... in one pass. Chained .arg() calls would substitute
  // again inside earlier values, so a group named "Old%2" would show the
  // next value in its place, e.g. in a delete confirmation.
  function fmt(template) {
    let args = Array.prototype.slice.call(arguments, 1)
    return String(template).replace(/%(\d+)/g, function(m, n) {
      let v = args[Number(n) - 1]
      return v === undefined ? m : String(v)
    })
  }

  function escapeMarkup(s) {
    return String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
  }

  // Omarchy renders notification bodies as markup (summaries as plain
  // text), and the body carries entry titles from the database.
  function notify(title, body) {
    // "--" ends the options: an entry title like "--version" stays text.
    Quickshell.execDetached(["/usr/bin/notify-send", "-a", "KeePass", "-u", "low", "--",
      title, root.escapeMarkup(body || "")])
  }

  // Non-secret inputs for kp-helper. Secrets never go in the environment
  // (readable through /proc and inherited by every child process); runHelper
  // writes them to the helper's stdin instead.
  function helperEnv(extra) {
    let env = {
      KP_DB: root.databasePath,
      KP_KEYFILE: root.keyFile,
      KP_CLEAR_SECONDS: String(root.clipboardSeconds)
    }
    for (let k in extra) env[k] = extra[k]
    return env
  }

  // Starts a HelperProcess: non-secret env, plus the master password and an
  // optional change (one line of JSON) on stdin.
  function runHelper(proc, extraEnv, change) {
    proc.environment = root.helperEnv(extraEnv || {})
    proc.payload = root.masterPassword + "\n" + (change ? JSON.stringify(change) : "") + "\n"
    proc.stdinEnabled = true
    proc.running = true
  }

  function errorFor(exitCode, stderrText) {
    let detail = String(stderrText || "").trim().split("\n")[0].slice(0, 200)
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
  // target: "unlock" (the unlock form's path), "database" or "keyFile"
  // (the settings view, which saves the choice).
  property string pickTarget: "unlock"

  function pickDatabase(target) {
    target = target || "unlock"
    if (pickProc.running || root.busy) return
    if (target === "unlock" && root.unlocked) return
    root.errorText = ""
    root.pickTarget = target
    // Hide without leaving the settings view, so it's still there after.
    root.opened = false
    pickProc.environment = ({
      KP_DB: target === "keyFile" ? root.keyFile : root.databasePath,
      KP_PICK_KIND: target === "keyFile" ? "keyfile" : "database"
    })
    pickProc.running = true
  }

  function finishPick(exitCode) {
    let picked = String(pickOut.text || "").trim().split("\n")[0].slice(0, 4096)
    if (exitCode === 0 && picked !== "") {
      if (root.pickTarget === "keyFile") {
        root.saveSetting("keyFile", picked)
      } else if (root.pickTarget === "database") {
        root.setDefaultDatabase(picked)
      } else {
        root.databasePath = picked
      }
    } else if (exitCode === 2) {
      root.errorText = strings.t("error.picker")
    }
    root.opened = true
    root.touch()
    Qt.callLater(root.focusInput)
  }

  // A different database can't stay unlocked under the old password.
  function setDefaultDatabase(path) {
    if (root.unlocked && path !== root.databasePath) root.lock()
    root.saveSetting("database", path)
    if (path !== "" && !root.unlocked) root.databasePath = path
  }

  // ── Unlock / reload / lock ───────────────────────────────────────────
  function unlock() {
    if (root.busy) return
    let path = root.databasePath.trim()
    if (path === "") { root.errorText = strings.t("error.noDatabase"); return }
    root.databasePath = path
    root.masterPassword = passwordField.text
    root.loadEntries()
  }

  // Bumped by every lock. An unlock or reload remembers the value it started
  // with and throws its result away if a lock happened while it ran.
  property int lockGeneration: 0
  property int listGeneration: 0

  function loadEntries() {
    if (root.busy) return
    root.busy = true
    root.listGeneration = root.lockGeneration
    root.errorText = ""
    root.pendingEntries = []
    root.pendingGroups = []
    root.runHelper(listProc, {})
  }

  function finishList(exitCode) {
    root.busy = false
    listProc.environment = ({})
    // Locked while this was running (the screen locked mid-unlock, say):
    // the result belongs to a session that has ended.
    if (root.listGeneration !== root.lockGeneration) {
      root.pendingEntries = []
      root.pendingGroups = []
      root.pendingSelectUuid = ""
      root.pendingSelectGroupPath = ""
      return
    }
    // And never finish an unlock behind a locked screen, whichever way the
    // lock was noticed (or not).
    if (exitCode === 0 && root.lockWithScreen && root.screenLocked()) {
      root.pendingEntries = []
      root.pendingGroups = []
      root.lock()
      return
    }
    if (exitCode === 0) {
      root.entries = root.pendingEntries
      root.pendingEntries = []
      root.groups = root.pendingGroups.slice().sort(function(a, b) { return root.compareText(a.path, b.path) })
      root.pendingGroups = []
      let wasUnlocked = root.unlocked
      root.unlocked = true
      passwordField.text = ""
      autoLockTimer.restart()
      if (!wasUnlocked) {
        // A database whose entries all live in one top-level group (common:
        // everything under "General") opens with that group expanded.
        let top = Object.keys(root.tree.groups)
        root.expanded = top.length === 1 && root.tree.entries.length === 0
          ? (function() { let o = {}; o[root.tree.groups[top[0]].path] = true; return o })()
          : ({})
        root.selectedIndex = 0
        rememberProc.environment = ({ KP_DB: root.databasePath })
        rememberProc.running = true
      }
      if (root.pendingSelectGroupPath !== "") {
        let wantedPath = root.pendingSelectGroupPath
        root.pendingSelectGroupPath = ""
        root.filterText = ""
        root.selectGroup(wantedPath)
      }
      if (root.pendingSelectUuid !== "") {
        let wanted = root.pendingSelectUuid
        root.pendingSelectUuid = ""
        for (let i = 0; i < root.entries.length; i++) {
          if (root.entries[i].uuid === wanted) { root.openDetails(root.entries[i]); break }
        }
      }
      Qt.callLater(root.focusInput)
      return
    }
    root.pendingEntries = []
    root.pendingGroups = []
    root.pendingSelectUuid = ""
    let message = root.errorFor(exitCode, listErr.text)
    // A failed reload (password changed, file moved) locks rather than
    // keep showing a state we can no longer act on.
    root.lock()
    root.errorText = message
    Qt.callLater(root.focusInput)
  }

  function lock() {
    let wasUnlocked = root.unlocked
    root.lockGeneration++
    root.masterPassword = ""
    root.unlocked = false
    root.entries = []
    root.groups = []
    root.expanded = ({})
    root.closeEditor()
    root.showingGroupForm = false
    root.confirmGroup = null
    root.closeDetails()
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

  property string pendingField: ""

  // attr: password|username|url|notes|totp, or "field" with the custom
  // attribute's name in `field`.
  function copy(entry, attr, field) {
    if (!entry || entry.uuid === "" || copyProc.running) return
    root.touch()
    root.errorText = ""
    root.pendingAttr = attr
    root.pendingField = field || ""
    root.pendingLabel = root.entryLabel(entry)
    copyProc.command = ["/usr/bin/timeout", "30", "/usr/bin/bash", root.helperPath, "copy", attr]
    root.runHelper(copyProc, { KP_UUID: entry.uuid, KP_FIELD: field || "" })
  }

  function finishCopy(exitCode) {
    copyProc.environment = ({})
    let label = root.pendingAttr === "field" ? root.pendingField : strings.t("attr." + root.pendingAttr)
    if (exitCode !== 0) {
      let detail = String(copyErr.text || "").trim().split("\n")[0].slice(0, 200)
      root.errorText = strings.t("error.copy").arg(
        exitCode === 5 && detail !== "" ? detail : root.errorFor(exitCode, copyErr.text))
      return
    }
    let secret = root.pendingAttr === "password" || root.pendingAttr === "totp" || root.pendingAttr === "field"
    root.notify(strings.t("notify.copied").arg(label),
      secret && root.clipboardSeconds > 0
        ? root.fmt(strings.t("notify.clears"), root.pendingLabel, root.clipboardSeconds)
        : root.pendingLabel)
    if (root.closeOnCopy) root.close()
  }

  function openUrl(entry) {
    if (!entry) return
    root.touch()
    let url = String(entry.url).trim()
    if (/^https?:\/\//i.test(url)) {
      Qt.openUrlExternally(url)
      if (root.closeOnCopy) root.close()
    } else if (url !== "") {
      root.copy(entry, "url")
    }
  }

  // ── Processes ────────────────────────────────────────────────────────
  HelperProcess {
    id: listProc
    command: ["/usr/bin/timeout", "60", "/usr/bin/bash", root.helperPath, "list"]
    stdout: SplitParser {
      onRead: data => {
        try {
          let e = JSON.parse(data)
          if (e && e.kind === "group") {
            if (root.pendingGroups.length < 5000 && typeof e.uuid === "string")
              root.pendingGroups.push({
                uuid: e.uuid.slice(0, 64),
                path: String(e.path || "").slice(0, 300),
                deleteMethod: typeof e.delete === "string" ? e.delete : "refuse",
                deleteReason: typeof e.reason === "string" ? e.reason : ""
              })
            return
          }
          if (root.pendingEntries.length >= 5000) return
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

  HelperProcess {
    id: copyProc
    stderr: StdioCollector { id: copyErr }
    onExited: function(exitCode) { root.finishCopy(exitCode) }
  }

  HelperProcess {
    id: detailProc
    command: ["/usr/bin/timeout", "60", "/usr/bin/bash", root.helperPath, "details"]
    stdout: StdioCollector { id: detailOut }
    stderr: StdioCollector { id: detailErr }
    onExited: function(exitCode) { root.finishDetails(exitCode) }
  }

  HelperProcess {
    id: deleteProc
    command: ["/usr/bin/timeout", "120", "/usr/bin/bash", root.helperPath, "delete"]
    stdout: StdioCollector { id: deleteOut }
    stderr: StdioCollector { id: deleteErr }
    onExited: function(exitCode) { root.finishDelete(exitCode) }
  }

  HelperProcess {
    id: revealProc
    command: ["/usr/bin/timeout", "60", "/usr/bin/bash", root.helperPath, "reveal"]
    stdout: StdioCollector { id: revealOut }
    stderr: StdioCollector { id: revealErr }
    onExited: function(exitCode) { root.finishReveal(exitCode) }
  }

  // A revealed password hides itself again after 30s.
  Timer {
    id: revealTimer
    interval: 30000
    onTriggered: root.revealedPassword = ""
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

  // ── Lock along with the desktop ──────────────────────────────────────
  // The screensaver is a terminal window with this class; Hyprland reports
  // it opening ("openwindow>>ADDRESS,WORKSPACE,CLASS,TITLE").
  readonly property string screensaverClass: "org.omarchy.screensaver"

  Connections {
    target: Hyprland
    enabled: root.unlocked && root.lockWithScreen
    function onRawEvent(event) {
      if (String(event && event.name) !== "openwindow") return
      let parts = String(event.data || "").split(",")
      if (parts.length > 2 && parts[2] === root.screensaverClass) root.lock()
    }
  }

  // The lock screen raises no event, so while the database is unlocked,
  // read the compositor's own lock state: Hyprland lists "LOCK" in a
  // monitor's solitaryBlockedBy while an ext-session-lock is held (what
  // omarchy-hyprland-session-locked checks). This works whatever lock screen
  // is in use and needs nothing from another plugin. It also catches
  // suspend, which Omarchy locks the screen for first.
  function sessionLocked() {
    let monitors = Hyprland.monitors ? Hyprland.monitors.values : []
    for (let i = 0; i < monitors.length; i++) {
      let ipc = monitors[i] ? monitors[i].lastIpcObject : null
      if (ipc && Array.isArray(ipc.solitaryBlockedBy) && ipc.solitaryBlockedBy.indexOf("LOCK") !== -1) return true
    }
    return false
  }

  // Omarchy 4.6+ tells bar plugins about the session lock through the bar
  // API (PluginBarApi.sessionLocked): react the moment it turns on.
  readonly property bool barReportsLock: !!root.bar && ("sessionLocked" in root.bar)

  // Whether the screen is locked right now, from the bar API when the shell
  // provides it, or from Hyprland's last-reported state otherwise.
  function screenLocked() {
    if (root.barReportsLock) return root.bar.sessionLocked === true
    return root.sessionLocked()
  }

  // Watched while unlocked and while an unlock or reload is running, so a
  // lock that lands mid-unlock still cancels it (lock() bumps
  // lockGeneration, which makes finishList discard the result).
  readonly property bool watchScreenLock: root.lockWithScreen && (root.unlocked || root.busy)

  Connections {
    target: root.barReportsLock ? root.bar : null
    enabled: root.watchScreenLock
    ignoreUnknownSignals: true
    function onSessionLockedChanged() {
      if (root.bar && root.bar.sessionLocked) root.lock()
    }
  }

  // Older shells don't report it, so poll Hyprland's state instead.
  Timer {
    interval: 2000
    repeat: true
    running: root.watchScreenLock && !root.barReportsLock
    // Fresh state as soon as watching starts, so the first check (or the
    // one when an unlock finishes) doesn't read a stale cache.
    onRunningChanged: if (running) Hyprland.refreshMonitors()
    onTriggered: {
      // Reads the state from the previous refresh, then asks for a new one.
      if (root.sessionLocked()) root.lock()
      else Hyprland.refreshMonitors()
    }
  }

  Timer {
    id: autoLockTimer
    interval: Math.max(1, root.autoLockMinutes) * 60000
    repeat: false
    running: false
    onTriggered: if (root.autoLockMinutes > 0) root.lock()
  }

  // A kp-helper run that gets its secrets on stdin: once started, it writes
  // the payload and closes stdin, so nothing secret sits in its
  // environment or argv.
  component HelperProcess: Process {
    property string payload: ""
    stdinEnabled: true
    onStarted: {
      write(payload)
      payload = ""
      stdinEnabled = false
    }
  }

  // ── UI ───────────────────────────────────────────────────────────────
  component PlainText: Text {
    textFormat: Text.PlainText
    color: root.foreground
    font.family: root.fontFamily
    font.pixelSize: Style.font.body
  }

  component EditorLabel: Text {
    textFormat: Text.PlainText
    width: parent ? parent.width : 0
    topPadding: Style.space(2)
    color: root.muted
    font.family: root.fontFamily
    font.pixelSize: Style.font.caption
  }

  // One settings line: label and a short description on the left, the
  // control (children) on the right.
  component SettingRow: Item {
    id: settingRow
    property string label: ""
    property string description: ""
    property int descriptionElide: Text.ElideRight
    default property alias control: settingControl.data

    width: parent ? parent.width : 0
    implicitHeight: Math.max(settingText.implicitHeight, settingControl.implicitHeight) + Style.space(10)

    Column {
      id: settingText
      anchors.left: parent.left
      anchors.leftMargin: Style.space(4)
      anchors.right: settingControl.left
      anchors.rightMargin: Style.space(10)
      anchors.verticalCenter: parent.verticalCenter
      spacing: Style.space(1)

      PlainText {
        width: parent.width
        text: settingRow.label
        font.pixelSize: Style.font.subtitle
        elide: Text.ElideRight
      }
      PlainText {
        width: parent.width
        visible: text !== ""
        text: settingRow.description
        color: root.muted
        font.pixelSize: Style.font.caption
        elide: settingRow.descriptionElide
      }
    }

    Row {
      id: settingControl
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      spacing: Style.space(2)
    }
  }

  // One "Label  value  [buttons]" line of the details view. Children
  // become the row's action buttons.
  component DetailRow: Item {
    id: detailRow
    property string label: ""
    property string value: ""
    property bool dim: false
    default property alias actions: detailActions.data

    width: parent ? parent.width : 0
    implicitHeight: Math.max(root.rowHeight, detailValue.implicitHeight + Style.space(10))
    height: visible ? implicitHeight : 0

    Rectangle {
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      height: 1
      color: Util.alpha(root.foreground, 0.08)
    }

    RowLayout {
      anchors.fill: parent
      anchors.leftMargin: Style.space(4)
      spacing: Style.space(8)

      PlainText {
        Layout.preferredWidth: Style.space(96)
        Layout.alignment: Qt.AlignVCenter
        text: detailRow.label
        color: root.muted
        elide: Text.ElideRight
      }

      PlainText {
        id: detailValue
        Layout.fillWidth: true
        Layout.alignment: Qt.AlignVCenter
        text: detailRow.value !== "" ? detailRow.value : "\u2014"
        color: detailRow.dim || detailRow.value === "" ? root.muted : root.foreground
        font.pixelSize: Style.font.subtitle
        wrapMode: Text.WrapAnywhere
        maximumLineCount: 3
        elide: Text.ElideRight
      }

      Row {
        id: detailActions
        Layout.alignment: Qt.AlignVCenter
        spacing: Style.space(1)
      }
    }
  }

  KeyboardPanel {
    id: popupPanel
    anchorItem: root.anchorItem
    owner: root.host || root
    bar: root.bar
    open: root.opened
    focusTarget: root.showingSettings ? settingsKeys
      : root.showingEditor ? titleField
      : root.showingGroupForm ? groupNameField
      : root.showingDetails ? detailKeys : (root.unlocked ? filterField : passwordField)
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
            spacing: Style.space(2)

            PanelActionButton {
              visible: root.showingList
              iconText: "\uf067"
              tooltipText: strings.t("editor.add")
              foreground: root.foreground
              enabled: root.groups.length > 0
              onClicked: root.openAdd()
            }

            PanelActionButton {
              visible: root.showingList
              iconText: "\uea80"
              tooltipText: strings.t("group.addTopLevel")
              foreground: root.foreground
              enabled: root.groups.length > 0
              onClicked: root.openGroupAdd("")
            }

            PanelActionButton {
              visible: root.showingList && !root.searching && Object.keys(root.tree.groups).length > 0
              iconText: root.allExpanded ? "" : ""
              tooltipText: root.allExpanded ? strings.t("action.collapseAll") : strings.t("action.expandAll")
              foreground: root.foreground
              onClicked: root.setAllExpanded(!root.allExpanded)
            }

            PanelActionButton {
              iconText: ""
              tooltipText: strings.t("action.refresh")
              visible: root.unlocked && !root.showingSettings && !root.showingEditor
              foreground: root.foreground
              enabled: !root.busy
              onClicked: { root.touch(); root.loadEntries() }
            }

            PanelActionButton {
              iconText: ""
              tooltipText: strings.t("action.lock")
              visible: root.unlocked
              foreground: root.foreground
              hoverColor: Commons.Color.urgent
              onClicked: root.lock()
            }

            PanelActionButton {
              iconText: root.showingSettings ? "\uf00d" : "\uf013"
              tooltipText: root.showingSettings ? strings.t("settings.close") : strings.t("settings.open")
              foreground: root.foreground
              onClicked: root.toggleSettings()
            }
          }
        }
      }

      // ── Locked: unlock form ──
      Column {
        visible: !root.unlocked && !root.showingSettings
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
        color: Commons.Color.urgent
        wrapMode: Text.WordWrap
        font.pixelSize: Style.font.bodySmall
      }

      // ── Unlocked: search + tree/results ──
      TextField {
        id: filterField
        visible: root.showingList
        width: parent.width
        text: root.filterText
        placeholderText: strings.t("field.filter")
        onTextEdited: { root.filterText = text; root.touch() }
        Keys.onPressed: function(event) {
          let ctrl = (event.modifiers & Qt.ControlModifier) !== 0
          let shift = (event.modifiers & Qt.ShiftModifier) !== 0
          if (event.key === Qt.Key_Escape) {
            if (root.confirmGroup) root.confirmGroup = null
            else if (root.searching) root.filterText = ""
            else root.close()
          } else if (event.key === Qt.Key_Delete && filterField.text === "" && root.selectedRow && root.selectedRow.kind === "group") {
            root.askDeleteGroup(root.selectedRow.path)
          } else if (event.key === Qt.Key_F2 && root.selectedRow && root.selectedRow.kind === "group") {
            root.openGroupRename(root.selectedRow.path)
          } else if (event.key === Qt.Key_Down || (ctrl && (event.key === Qt.Key_J || event.key === Qt.Key_N))) {
            root.select(root.selectedIndex + 1)
          } else if (event.key === Qt.Key_Up || (ctrl && (event.key === Qt.Key_K || event.key === Qt.Key_P))) {
            root.select(root.selectedIndex - 1)
          } else if (event.key === Qt.Key_PageDown) {
            root.select(root.selectedIndex + Math.max(1, Math.floor(entryList.height / root.rowHeight) - 1))
          } else if (event.key === Qt.Key_PageUp) {
            root.select(root.selectedIndex - Math.max(1, Math.floor(entryList.height / root.rowHeight) - 1))
          } else if (event.key === Qt.Key_Tab) {
            if (root.selectedEntry) root.openDetails(root.selectedEntry)
            else if (root.selectedRow) root.toggleGroup(root.selectedRow.path)
          } else if (event.key === Qt.Key_Right && (!root.searching || filterField.cursorPosition === filterField.text.length)) {
            root.expandSelected()
          } else if (!root.searching && event.key === Qt.Key_Left) {
            root.collapseSelected()
          } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
            root.activate(root.selectedRow, shift)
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
        visible: root.showingList && root.entries.length === 0 && !root.busy
        width: parent.width
        topPadding: Style.space(16)
        bottomPadding: Style.space(16)
        horizontalAlignment: Text.AlignHCenter
        text: strings.t("empty.none")
        color: root.muted
      }

      PlainText {
        visible: root.showingList && root.searching && root.searchRows.length === 0
        width: parent.width
        topPadding: Style.space(16)
        bottomPadding: Style.space(16)
        horizontalAlignment: Text.AlignHCenter
        wrapMode: Text.WordWrap
        text: strings.t("empty.nomatch").arg(root.filterText)
        color: root.muted
      }

      PlainText {
        visible: root.showingList && root.searching && root.searchRows.length > 0
        width: parent.width
        text: root.searchRows.length > root.maxResults
          ? strings.tn("results.capped", root.searchRows.length).arg(Commons.I18n.formatNumber(root.maxResults)).arg(Commons.I18n.formatNumber(root.searchRows.length))
          : strings.tn("results", root.searchRows.length).arg(Commons.I18n.formatNumber(root.searchRows.length))
        color: root.muted
        font.pixelSize: Style.font.caption
      }

      // Group delete confirmation (list view).
      Rectangle {
        visible: root.showingList && root.confirmGroup !== null
        width: parent.width
        implicitHeight: groupConfirmRow.implicitHeight + Style.space(16)
        height: visible ? implicitHeight : 0
        radius: Style.cornerRadius
        color: Util.alpha(Commons.Color.urgent, 0.12)
        border.color: Util.alpha(Commons.Color.urgent, 0.5)
        border.width: 1

        RowLayout {
          id: groupConfirmRow
          anchors.fill: parent
          anchors.margins: Style.space(8)
          spacing: Style.space(8)

          PlainText {
            Layout.fillWidth: true
            wrapMode: Text.WordWrap
            text: {
              let g = root.confirmGroup
              if (!g) return ""
              if (g.method === "refuse")
                return g.reason === "disabled" ? strings.t("group.refuseDisabled") : strings.t("group.refuseMissing")
              let what = strings.tn("group.entries", g.count).arg(Commons.I18n.formatNumber(g.count))
              return root.fmt(strings.t("group.confirmRecycle"), g.path, what)
            }
          }

          Button {
            text: strings.t("delete.cancel")
            bordered: true
            foreground: root.foreground
            enabled: !groupDeleteProc.running
            onClicked: root.confirmGroup = null
          }

          Button {
            visible: root.confirmGroup !== null && root.confirmGroup.method !== "refuse"
            text: groupDeleteProc.running ? strings.t("delete.deleting")
              : strings.t("delete.confirmButton")
            iconText: groupDeleteProc.running ? "" : ""
            iconSpinning: groupDeleteProc.running
            bordered: true
            foreground: Commons.Color.urgent
            enabled: !groupDeleteProc.running
            onClicked: root.deleteGroup()
          }
        }
      }

      ListView {
        id: entryList
        visible: root.showingList && root.rows.length > 0
        width: parent.width
        height: Math.min(root.rows.length * root.rowHeight, Style.space(440))
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        model: root.unlocked ? root.rows : []
        delegate: rowDelegate
        cacheBuffer: root.rowHeight * 10
      }

      // ── Settings view ──
      Column {
        id: settingsView
        visible: root.showingSettings
        width: parent.width
        spacing: Style.space(4)

        Keys.onEscapePressed: root.toggleSettings()

        Item {
          id: settingsKeys
          width: 0
          height: 0
          Keys.onPressed: function(event) {
            if (event.key === Qt.Key_Escape || event.key === Qt.Key_Backspace) {
              root.toggleSettings()
              event.accepted = true
            }
          }
        }

        PanelSectionHeader {
          width: parent.width
          text: strings.t("settings.section.database")
          foreground: root.foreground
          fontFamily: root.fontFamily
        }

        SettingRow {
          label: strings.t("settings.database")
          description: root.configuredDatabase !== "" ? root.configuredDatabase : strings.t("settings.databaseUnset")
          descriptionElide: Text.ElideMiddle

          PanelActionButton {
            iconText: ""
            tooltipText: strings.t("settings.choose")
            foreground: root.foreground
            enabled: !pickProc.running
            onClicked: root.pickDatabase("database")
          }
          PanelActionButton {
            visible: root.configuredDatabase !== ""
            iconText: ""
            tooltipText: strings.t("settings.clear")
            foreground: root.foreground
            onClicked: root.setDefaultDatabase("")
          }
        }

        SettingRow {
          label: strings.t("settings.keyFile")
          description: root.keyFile !== "" ? root.keyFile : strings.t("settings.keyFileUnset")
          descriptionElide: Text.ElideMiddle

          PanelActionButton {
            iconText: ""
            tooltipText: strings.t("settings.choose")
            foreground: root.foreground
            enabled: !pickProc.running
            onClicked: root.pickDatabase("keyFile")
          }
          PanelActionButton {
            visible: root.keyFile !== ""
            iconText: ""
            tooltipText: strings.t("settings.clear")
            foreground: root.foreground
            onClicked: root.saveSetting("keyFile", "")
          }
        }

        PanelSectionHeader {
          width: parent.width
          text: strings.t("settings.section.security")
          foreground: root.foreground
          fontFamily: root.fontFamily
        }

        SettingRow {
          label: strings.t("settings.autoLock")
          description: root.autoLockMinutes === 0 ? strings.t("settings.autoLockOff") : strings.t("settings.autoLockHint")

          NumberField {
            from: 0
            to: 1440
            value: root.autoLockMinutes
            foreground: root.foreground
            fontFamily: root.fontFamily
            onModified: function(v) { root.saveSetting("autoLockMinutes", v) }
          }
        }

        SettingRow {
          label: strings.t("settings.clipboard")
          description: root.clipboardSeconds === 0 ? strings.t("settings.clipboardOff") : strings.t("settings.clipboardHint")

          NumberField {
            from: 0
            to: 600
            stepSize: 5
            value: root.clipboardSeconds
            foreground: root.foreground
            fontFamily: root.fontFamily
            onModified: function(v) { root.saveSetting("clipboardSeconds", v) }
          }
        }

        SettingRow {
          label: strings.t("settings.lockWithScreen")
          description: strings.t("settings.lockWithScreenHint")

          ToggleSwitch {
            checked: root.lockWithScreen
            foreground: root.foreground
            onToggled: root.saveSetting("lockWithScreen", !root.lockWithScreen)
          }
        }

        PanelSectionHeader {
          width: parent.width
          text: strings.t("settings.section.behavior")
          foreground: root.foreground
          fontFamily: root.fontFamily
        }

        SettingRow {
          label: strings.t("settings.closeOnCopy")
          description: strings.t("settings.closeOnCopyHint")

          ToggleSwitch {
            checked: root.closeOnCopy
            foreground: root.foreground
            onToggled: root.saveSetting("closeOnCopy", !root.closeOnCopy)
          }
        }

        PlainText {
          width: parent.width
          topPadding: Style.space(6)
          wrapMode: Text.WordWrap
          text: strings.t("settings.footer")
          color: root.muted
          font.pixelSize: Style.font.caption
        }
      }

      // ── Editor (add / edit) ──
      Column {
        id: editorView
        visible: root.showingEditor
        width: parent.width
        spacing: Style.space(6)

        Keys.onPressed: function(event) {
          let ctrl = (event.modifiers & Qt.ControlModifier) !== 0
          if (event.key === Qt.Key_Escape) {
            root.closeEditor()
          } else if (ctrl && event.key === Qt.Key_S) {
            root.saveEditor()
          } else {
            return
          }
          event.accepted = true
        }

        RowLayout {
          width: parent.width
          spacing: Style.space(8)

          PanelActionButton {
            iconText: ""
            tooltipText: strings.t("editor.cancel")
            foreground: root.foreground
            onClicked: root.closeEditor()
          }

          PlainText {
            Layout.fillWidth: true
            text: root.editorMode === "add" ? strings.t("editor.addTitle") : strings.t("editor.editTitle")
            font.pixelSize: Style.font.title
            font.bold: true
            elide: Text.ElideRight
          }
        }

        EditorLabel { text: strings.t("editor.group") }

        SearchableDropdown {
          visible: root.editorMode === "add"
          width: parent.width
          showLabel: false
          options: root.groups.map(function(g) {
            return { value: g.uuid, label: g.path !== "" ? g.path : strings.t("details.topLevel") }
          })
          value: root.editorGroup
          placeholderText: strings.t("editor.groupSearch")
          foreground: root.foreground
          fontFamily: root.fontFamily
          onChanged: function(v) { root.editorGroup = v }
        }

        PlainText {
          visible: root.editorMode === "edit"
          width: parent.width
          text: root.detailEntry && root.detailEntry.group !== "" ? root.detailEntry.group : strings.t("details.topLevel")
          color: root.muted
          elide: Text.ElideMiddle
        }

        EditorLabel { text: strings.t("editor.title") }
        TextField {
          id: titleField
          width: parent.width
          placeholderText: strings.t("editor.titlePlaceholder")
          maximumLength: 1000
          enabled: !saveProc.running
          onTextEdited: root.touch()
        }

        EditorLabel { text: strings.t("attr.username") }
        TextField {
          id: usernameField
          width: parent.width
          maximumLength: 1000
          enabled: !saveProc.running
          onTextEdited: root.touch()
        }

        EditorLabel { text: strings.t("attr.password") }
        RowLayout {
          width: parent.width
          spacing: Style.space(2)

          TextField {
            id: passwordEditField
            Layout.fillWidth: true
            password: !root.editorShowPassword
            maximumLength: 4096
            enabled: !saveProc.running
            placeholderText: root.editorMode === "edit" ? strings.t("editor.passwordUnchanged") : ""
            onTextEdited: { root.editorPasswordTouched = true; root.touch() }
          }

          PanelActionButton {
            iconText: root.editorShowPassword ? "" : ""
            tooltipText: root.editorShowPassword ? strings.t("details.hide") : strings.t("editor.show")
            foreground: root.foreground
            onClicked: root.editorShowPassword = !root.editorShowPassword
          }

          PanelActionButton {
            iconText: generateProc.running ? "" : ""
            tooltipText: strings.t("editor.generate")
            foreground: root.foreground
            enabled: !generateProc.running && !saveProc.running
            onClicked: root.generatePassword()
          }
        }

        EditorLabel { text: strings.t("attr.url") }
        TextField {
          id: urlField
          width: parent.width
          maximumLength: 4096
          placeholderText: "https://"
          enabled: !saveProc.running
          onTextEdited: root.touch()
        }

        EditorLabel { text: strings.t("attr.notes") }
        Rectangle {
          width: parent.width
          height: Math.min(Math.max(notesEditFlick.contentHeight + Style.space(12), Style.space(64)), Style.space(140))
          radius: Style.cornerRadius
          color: Util.alpha(root.foreground, notesEdit.activeFocus ? 0.08 : 0.05)
          border.color: notesEdit.activeFocus ? Commons.Color.accent : Util.alpha(root.foreground, 0.15)
          border.width: 1

          Flickable {
            id: notesEditFlick
            anchors.fill: parent
            anchors.margins: Style.space(6)
            contentWidth: width
            contentHeight: notesEdit.implicitHeight
            clip: true
            boundsBehavior: Flickable.StopAtBounds

            TextEdit {
              id: notesEdit
              width: notesEditFlick.width
              textFormat: TextEdit.PlainText
              wrapMode: TextEdit.Wrap
              selectByMouse: true
              activeFocusOnTab: true
              readOnly: saveProc.running || root.editorNotesTruncated
              color: root.foreground
              selectionColor: Util.alpha(Commons.Color.accent, 0.35)
              selectedTextColor: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
              onTextChanged: if (activeFocus) root.touch()
              onCursorRectangleChanged: {
                if (cursorRectangle.y < notesEditFlick.contentY) notesEditFlick.contentY = cursorRectangle.y
                else if (cursorRectangle.y + cursorRectangle.height > notesEditFlick.contentY + notesEditFlick.height)
                  notesEditFlick.contentY = cursorRectangle.y + cursorRectangle.height - notesEditFlick.height
              }
            }
          }
        }

        PlainText {
          visible: root.editorNotesTruncated
          width: parent.width
          wrapMode: Text.WordWrap
          text: strings.t("editor.notesTooLong")
          color: root.muted
          font.pixelSize: Style.font.caption
        }

        PlainText {
          visible: root.editorError !== ""
          width: parent.width
          wrapMode: Text.WordWrap
          text: root.editorError
          color: Commons.Color.urgent
          font.pixelSize: Style.font.bodySmall
        }

        RowLayout {
          width: parent.width
          spacing: Style.space(8)

          PlainText {
            Layout.fillWidth: true
            wrapMode: Text.WordWrap
            text: strings.t("editor.backupNote").arg(root.backupName)
            color: root.muted
            font.pixelSize: Style.font.caption
          }

          Button {
            text: strings.t("editor.cancel")
            bordered: true
            foreground: root.foreground
            enabled: !saveProc.running
            onClicked: root.closeEditor()
          }

          Button {
            text: saveProc.running ? strings.t("editor.saving") : strings.t("editor.save")
            iconText: saveProc.running ? "" : ""
            iconSpinning: saveProc.running
            bordered: true
            foreground: root.foreground
            enabled: !saveProc.running && titleField.text.trim() !== "" && (root.editorMode === "edit" || root.editorGroup !== "")
            onClicked: root.saveEditor()
          }
        }
      }

      // ── Group form (add / rename) ──
      Column {
        id: groupFormView
        visible: root.showingGroupForm
        width: parent.width
        spacing: Style.space(6)

        Keys.onPressed: function(event) {
          if (event.key === Qt.Key_Escape) root.closeGroupForm()
          else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) root.saveGroupForm()
          else return
          event.accepted = true
        }

        RowLayout {
          width: parent.width
          spacing: Style.space(8)

          PanelActionButton {
            iconText: ""
            tooltipText: strings.t("editor.cancel")
            foreground: root.foreground
            onClicked: root.closeGroupForm()
          }

          PlainText {
            Layout.fillWidth: true
            text: root.groupFormMode === "add" ? strings.t("group.addTitle") : strings.t("group.renameTitle")
            font.pixelSize: Style.font.title
            font.bold: true
          }
        }

        EditorLabel { text: root.groupFormMode === "add" ? strings.t("group.inside") : strings.t("group.renaming") }
        PlainText {
          width: parent.width
          text: root.groupFormMode === "add"
            ? (root.groupFormPath !== "" ? root.groupFormPath : strings.t("details.topLevel"))
            : root.groupFormPath
          color: root.muted
          elide: Text.ElideMiddle
        }

        EditorLabel { text: strings.t("group.name") }
        TextField {
          id: groupNameField
          width: parent.width
          maximumLength: 255
          placeholderText: strings.t("group.namePlaceholder")
          enabled: !groupSaveProc.running
          onTextEdited: root.touch()
        }

        PlainText {
          visible: root.groupFormError !== ""
          width: parent.width
          wrapMode: Text.WordWrap
          text: root.groupFormError
          color: Commons.Color.urgent
          font.pixelSize: Style.font.bodySmall
        }

        RowLayout {
          width: parent.width
          spacing: Style.space(8)

          Item { Layout.fillWidth: true }

          Button {
            text: strings.t("editor.cancel")
            bordered: true
            foreground: root.foreground
            enabled: !groupSaveProc.running
            onClicked: root.closeGroupForm()
          }

          Button {
            text: groupSaveProc.running ? strings.t("editor.saving")
              : root.groupFormMode === "add" ? strings.t("group.create") : strings.t("group.rename")
            iconText: groupSaveProc.running ? "" : ""
            iconSpinning: groupSaveProc.running
            bordered: true
            foreground: root.foreground
            enabled: !groupSaveProc.running && groupNameField.text.trim() !== ""
            onClicked: root.saveGroupForm()
          }
        }
      }

      // ── Details view ──
      Column {
        id: detailView
        visible: root.showingDetails
        width: parent.width
        spacing: Style.space(8)

        readonly property var entry: root.detailEntry || ({ uuid: "", title: "", username: "", url: "", group: "", totp: false })
        readonly property bool webUrl: /^https?:\/\//i.test(String(entry.url).trim())

        // Invisible key target: the details view has no text field to own
        // the keyboard.
        Item {
          id: detailKeys
          width: 0
          height: 0
          Keys.onPressed: function(event) {
            let ctrl = (event.modifiers & Qt.ControlModifier) !== 0
            let shift = (event.modifiers & Qt.ShiftModifier) !== 0
            let entry = root.detailEntry
            if (root.confirmDelete && event.key === Qt.Key_Escape) {
              root.confirmDelete = false
            } else if (event.key === Qt.Key_Delete) {
              root.askDelete()
            } else if (event.key === Qt.Key_Escape || event.key === Qt.Key_Left || event.key === Qt.Key_Backspace) {
              root.closeDetails()
            } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
              root.copy(entry, shift ? "username" : "password")
            } else if (ctrl && event.key === Qt.Key_O) {
              root.openUrl(entry)
            } else if (ctrl && event.key === Qt.Key_R) {
              root.toggleReveal()
            } else if (!ctrl && event.key === Qt.Key_E) {
              root.openEdit()
            } else if (ctrl && event.key === Qt.Key_L) {
              root.lock()
            } else if (event.key === Qt.Key_Down || event.key === Qt.Key_J) {
              detailFlick.contentY = Math.min(detailFlick.contentY + root.rowHeight, Math.max(0, detailFlick.contentHeight - detailFlick.height))
            } else if (event.key === Qt.Key_Up || event.key === Qt.Key_K) {
              detailFlick.contentY = Math.max(0, detailFlick.contentY - root.rowHeight)
            } else {
              return
            }
            event.accepted = true
          }
        }

        RowLayout {
          width: parent.width
          spacing: Style.space(8)

          PanelActionButton {
            iconText: "\uf060"
            tooltipText: strings.t("details.back")
            foreground: root.foreground
            onClicked: root.closeDetails()
          }

          Column {
            Layout.fillWidth: true
            spacing: Style.space(1)

            PlainText {
              width: parent.width
              text: detailView.entry.title
              font.pixelSize: Style.font.title
              font.bold: true
              elide: Text.ElideRight
            }

            PlainText {
              width: parent.width
              text: "\uf07b  " + (detailView.entry.group !== "" ? detailView.entry.group : strings.t("details.topLevel"))
              color: root.muted
              font.pixelSize: Style.font.caption
              elide: Text.ElideMiddle
            }
          }

          // Needs the loaded notes, which the editor starts from.
          PanelActionButton {
            iconText: ""
            tooltipText: strings.t("editor.edit")
            foreground: root.foreground
            enabled: root.detailData !== null && !saveProc.running
            onClicked: root.openEdit()
          }

          PanelActionButton {
            iconText: "\uf1f8"
            tooltipText: strings.t("delete.button")
            foreground: root.foreground
            hoverColor: Commons.Color.urgent
            enabled: root.detailData !== null && !deleteProc.running && !saveProc.running
            onClicked: root.askDelete()
          }
        }

        // Delete confirmation.
        Rectangle {
          visible: root.confirmDelete && root.detailData !== null
          width: parent.width
          implicitHeight: confirmRow.implicitHeight + Style.space(16)
          height: implicitHeight
          radius: Style.cornerRadius
          color: Util.alpha(Commons.Color.urgent, 0.12)
          border.color: Util.alpha(Commons.Color.urgent, 0.5)
          border.width: 1

          RowLayout {
            id: confirmRow
            anchors.fill: parent
            anchors.margins: Style.space(8)
            spacing: Style.space(8)

            PlainText {
              Layout.fillWidth: true
              wrapMode: Text.WordWrap
              text: !root.detailData ? ""
                : root.detailData.deleteMethod === "refuse"
                  ? (root.detailData.deleteReason === "disabled" ? strings.t("delete.refuseDisabled") : strings.t("delete.refuseMissing"))
                : strings.t("delete.confirmRecycle").arg(root.entryLabel(detailView.entry))
            }

            Button {
              text: strings.t("delete.cancel")
              bordered: true
              foreground: root.foreground
              enabled: !deleteProc.running
              onClicked: root.confirmDelete = false
            }

            Button {
              visible: root.detailData !== null && root.detailData.deleteMethod !== "refuse"
              text: deleteProc.running ? strings.t("delete.deleting")
                : strings.t("delete.confirmButton")
              iconText: deleteProc.running ? "\uf110" : ""
              iconSpinning: deleteProc.running
              bordered: true
              foreground: Commons.Color.urgent
              enabled: !deleteProc.running
              onClicked: root.deleteEntry()
            }
          }
        }

        Flickable {
          id: detailFlick
          width: parent.width
          height: Math.min(detailFields.implicitHeight, Style.space(420))
          contentWidth: width
          contentHeight: detailFields.implicitHeight
          clip: true
          boundsBehavior: Flickable.StopAtBounds
          interactive: contentHeight > height

          Column {
            id: detailFields
            width: detailFlick.width
            spacing: 0

            DetailRow {
              label: strings.t("attr.username")
              value: detailView.entry.username

              PanelActionButton {
                visible: detailView.entry.username !== ""
                iconText: "\uf0c5"
                tooltipText: strings.t("action.copyUsername")
                foreground: root.foreground
                enabled: !copyProc.running
                onClicked: root.copy(root.detailEntry, "username")
              }
            }

            DetailRow {
              label: strings.t("attr.password")
              value: root.revealedPassword !== "" ? root.revealedPassword
                : revealProc.running ? "\u2026" : "\u2022\u2022\u2022\u2022\u2022\u2022\u2022\u2022\u2022\u2022"
              dim: root.revealedPassword === ""

              PanelActionButton {
                iconText: root.revealedPassword !== "" ? "\uf070" : "\uf06e"
                tooltipText: root.revealedPassword !== "" ? strings.t("details.hide") : strings.t("details.reveal")
                foreground: root.foreground
                enabled: !revealProc.running
                onClicked: root.toggleReveal()
              }

              PanelActionButton {
                iconText: "\uf0c5"
                tooltipText: strings.t("action.copyPassword")
                foreground: root.foreground
                enabled: !copyProc.running
                onClicked: root.copy(root.detailEntry, "password")
              }
            }

            DetailRow {
              visible: detailView.entry.totp
              label: strings.t("attr.totp")
              value: strings.t("details.totpHint")
              dim: true

              PanelActionButton {
                iconText: "\uf0c5"
                tooltipText: strings.t("action.copyTotp")
                foreground: root.foreground
                enabled: !copyProc.running
                onClicked: root.copy(root.detailEntry, "totp")
              }
            }

            DetailRow {
              label: strings.t("attr.url")
              value: detailView.entry.url

              PanelActionButton {
                visible: detailView.webUrl
                iconText: "\uf0ac"
                tooltipText: strings.t("action.openUrl")
                foreground: root.foreground
                onClicked: root.openUrl(root.detailEntry)
              }

              PanelActionButton {
                visible: detailView.entry.url !== ""
                iconText: "\uf0c5"
                tooltipText: strings.t("details.copyUrl")
                foreground: root.foreground
                enabled: !copyProc.running
                onClicked: root.copy(root.detailEntry, "url")
              }
            }

            Repeater {
              model: root.detailData ? root.detailData.fields : []

              DetailRow {
                id: fieldRow
                required property var modelData
                label: fieldRow.modelData.key
                value: fieldRow.modelData.protected ? "\u2022\u2022\u2022\u2022\u2022\u2022" : fieldRow.modelData.value
                dim: fieldRow.modelData.protected

                PanelActionButton {
                  visible: fieldRow.modelData.protected || fieldRow.modelData.value !== ""
                  iconText: "\uf0c5"
                  tooltipText: strings.t("details.copyField").arg(fieldRow.modelData.key)
                  foreground: root.foreground
                  enabled: !copyProc.running
                  onClicked: root.copy(root.detailEntry, "field", fieldRow.modelData.key)
                }
              }
            }

            DetailRow {
              visible: root.detailData !== null && root.detailData.attachments.length > 0
              label: strings.t("details.attachments")
              value: root.detailData ? root.detailData.attachments.join(", ") : ""
            }

            // Notes: selectable, multi-line, plain text.
            Item {
              width: parent.width
              height: Style.space(8)
            }

            RowLayout {
              width: parent.width
              spacing: Style.space(6)

              PlainText {
                Layout.fillWidth: true
                text: strings.t("attr.notes")
                color: root.muted
                font.pixelSize: Style.font.body
              }

              PanelActionButton {
                visible: root.detailData !== null && root.detailData.notes !== ""
                iconText: "\uf0c5"
                tooltipText: strings.t("details.copyNotes")
                foreground: root.foreground
                enabled: !copyProc.running
                onClicked: root.copy(root.detailEntry, "notes")
              }
            }

            Rectangle {
              width: parent.width
              implicitHeight: notesText.implicitHeight + Style.space(12)
              height: implicitHeight
              radius: Style.cornerRadius
              color: Util.alpha(root.foreground, 0.05)
              border.color: Util.alpha(root.foreground, 0.10)
              border.width: 1

              TextEdit {
                id: notesText
                anchors.fill: parent
                anchors.margins: Style.space(6)
                readOnly: true
                selectByMouse: true
                textFormat: TextEdit.PlainText
                wrapMode: TextEdit.Wrap
                text: root.detailError !== "" ? root.detailError
                  : root.detailData === null ? strings.t("details.loading")
                  : root.detailData.notes !== "" ? root.detailData.notes
                  : strings.t("details.noNotes")
                color: root.detailError !== "" ? Commons.Color.urgent
                  : root.detailData !== null && root.detailData.notes !== "" ? root.foreground : root.muted
                selectionColor: Util.alpha(Commons.Color.accent, 0.35)
                selectedTextColor: root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.body
                Keys.onEscapePressed: root.closeDetails()
              }
            }

            PlainText {
              visible: root.detailData !== null && root.formatModified(root.detailData.modified) !== ""
              width: parent.width
              topPadding: Style.space(6)
              text: root.detailData ? strings.t("details.modified").arg(root.formatModified(root.detailData.modified)) : ""
              color: root.muted
              font.pixelSize: Style.font.caption
            }
          }
        }
      }

      PlainText {
        visible: root.unlocked && !root.showingSettings && (root.entries.length > 0 || root.showingEditor || root.showingGroupForm || root.groups.length > 1)
        width: parent.width
        horizontalAlignment: Text.AlignHCenter
        wrapMode: Text.WordWrap
        text: root.showingGroupForm ? strings.t("hint.groupForm")
          : root.showingEditor ? strings.t("hint.editor")
          : root.showingDetails ? strings.t("hint.details")
          : root.searching ? strings.t("hint.search") : strings.t("hint.tree")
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
        color: rowItem.selected ? Util.alpha(Commons.Color.accent, 0.22)
          : rowItem.hot ? Util.alpha(root.foreground, 0.08) : "transparent"

        Rectangle {
          visible: rowItem.selected
          width: Style.space(3)
          height: parent.height - Style.space(8)
          radius: width / 2
          color: Commons.Color.accent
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
          if (rowItem.isGroup) root.toggleGroup(rowItem.modelData.path)
          else root.openDetails(rowItem.entry)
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
          color: rowItem.isGroup ? Commons.Color.accent : root.muted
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

        // Group actions, on the selected or hovered group.
        Row {
          visible: rowItem.isGroup && (rowItem.selected || rowItem.hot)
          spacing: Style.space(1)
          Layout.alignment: Qt.AlignVCenter

          PanelActionButton {
            iconText: ""
            tooltipText: strings.t("group.addEntryHere")
            foreground: root.foreground
            onClicked: { root.selectedIndex = rowItem.index; root.openAdd() }
          }

          PanelActionButton {
            iconText: ""
            tooltipText: strings.t("group.addSubgroup")
            foreground: root.foreground
            onClicked: root.openGroupAdd(rowItem.modelData.path)
          }

          PanelActionButton {
            iconText: ""
            tooltipText: strings.t("group.renameButton")
            foreground: root.foreground
            onClicked: root.openGroupRename(rowItem.modelData.path)
          }

          PanelActionButton {
            iconText: ""
            tooltipText: strings.t("group.deleteButton")
            foreground: root.foreground
            hoverColor: Commons.Color.urgent
            enabled: !groupDeleteProc.running
            onClicked: { root.selectedIndex = rowItem.index; root.askDeleteGroup(rowItem.modelData.path) }
          }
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
