import QtQuick

// Procedural monochrome container-ship emblem that scales crisply at any HiDPI bar size
// and follows Omarchy theme colors live.
Canvas {
  id: root
  property color iconColor: "#ffffff"

  implicitWidth: 16
  implicitHeight: 16
  antialiasing: true
  renderStrategy: Canvas.Cooperative

  onIconColorChanged: requestPaint()
  onWidthChanged: requestPaint()
  onHeightChanged: requestPaint()

  function _drawBlock(ctx, x, y, w, h, r) {
    ctx.beginPath()
    ctx.moveTo(x + r, y)
    ctx.lineTo(x + w - r, y)
    ctx.quadraticCurveTo(x + w, y, x + w, y + r)
    ctx.lineTo(x + w, y + h - r)
    ctx.quadraticCurveTo(x + w, y + h, x + w - r, y + h)
    ctx.lineTo(x + r, y + h)
    ctx.quadraticCurveTo(x, y + h, x, y + h - r)
    ctx.lineTo(x, y + r)
    ctx.quadraticCurveTo(x, y, x + r, y)
    ctx.closePath()
    ctx.fill()
  }

  onPaint: {
    var ctx = getContext("2d")
    ctx.reset()
    var w = width
    var h = height
    if (w <= 0 || h <= 0) return

    var s = Math.min(w, h)
    var ox = (w - s) / 2
    var oy = (h - s) / 2
    var bw = s * 0.165
    var bh = s * 0.145
    var gap = s * 0.045
    var rad = Math.max(0.8, s * 0.03)

    ctx.fillStyle = iconColor

    // Bottom row: 3 container blocks
    var row2Y = oy + s * 0.37
    var startX = ox + s * 0.14
    _drawBlock(ctx, startX, row2Y, bw, bh, rad)
    _drawBlock(ctx, startX + (bw + gap), row2Y, bw, bh, rad)
    _drawBlock(ctx, startX + 2 * (bw + gap), row2Y, bw, bh, rad)

    // Top row: 2 container blocks
    var row1Y = row2Y - bh - gap
    _drawBlock(ctx, startX + (bw + gap) * 0.5, row1Y, bw, bh, rad)
    _drawBlock(ctx, startX + (bw + gap) * 1.5, row1Y, bw, bh, rad)

    // Sleek container-vessel hull below
    ctx.beginPath()
    ctx.moveTo(ox + s * 0.09, oy + s * 0.57)
    ctx.lineTo(ox + s * 0.77, oy + s * 0.57)
    ctx.quadraticCurveTo(ox + s * 0.84, oy + s * 0.54, ox + s * 0.91, oy + s * 0.45)
    ctx.quadraticCurveTo(ox + s * 0.92, oy + s * 0.62, ox + s * 0.80, oy + s * 0.74)
    ctx.quadraticCurveTo(ox + s * 0.66, oy + s * 0.85, ox + s * 0.42, oy + s * 0.85)
    ctx.quadraticCurveTo(ox + s * 0.16, oy + s * 0.85, ox + s * 0.09, oy + s * 0.64)
    ctx.closePath()
    ctx.fill()
  }
}
