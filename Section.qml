import QtQuick
import qs.Commons
import qs.Ui

// Every panel section is a Section, so every section collapses and the panel
// remembers it. It shows only on its `tab`; set `shown`, never `visible`.
// Header controls go in `trailing`, at the right edge.
Column {
  id: sec

  required property var panel
  required property string key
  required property string tab
  property bool shown: true
  property string title: ""
  property string help: ""
  property bool defaultOpen: true
  property bool separator: false
  readonly property bool open: panel.sectionOpen(key, defaultOpen)
  default property alias content: body.data
  property alias trailing: trail.data
  property alias bodySpacing: body.spacing

  visible: shown && panel.tab === tab
  width: parent ? parent.width : implicitWidth
  spacing: Style.space(6)

  PanelSeparator { visible: sec.separator; foreground: sec.panel.fg }
  Item {
    width: parent.width
    implicitHeight: Math.max(label.implicitHeight, info.visible ? info.implicitHeight : 0, trail.implicitHeight)

    MouseArea {
      anchors.fill: parent
      cursorShape: Qt.PointingHandCursor
      Accessible.role: Accessible.Button
      Accessible.name: (sec.open ? "Collapse " : "Expand ") + sec.title
      onClicked: sec.panel.toggleSection(sec.key, sec.defaultOpen)
    }
    PanelSectionHeader {
      id: label
      anchors.left: parent.left
      anchors.verticalCenter: parent.verticalCenter
      text: sec.title + (sec.open ? "  ▾" : "  ▸")
      foreground: sec.panel.fg
      fontFamily: sec.panel.fontFamily
    }
    PanelActionButton {
      id: info
      visible: sec.help !== ""
      anchors.left: label.right
      anchors.leftMargin: Style.space(6)
      anchors.verticalCenter: parent.verticalCenter
      iconText: "\uf05a"
      tooltipText: sec.help
      foreground: sec.panel.dim
      hoverColor: sec.panel.fg
      fontFamily: sec.panel.fontFamily
    }
    Row {
      id: trail
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      spacing: Style.space(6)
    }
  }

  Column {
    id: body
    visible: sec.open
    width: parent.width
    spacing: sec.spacing
  }
}
