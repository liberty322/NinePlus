// Copyright (c) 2026 shaun071212-cell <https://github.com/shaun071212-cell>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation

// @ninebot-theme
// id: lightdots
// swiftCase: lightDots
// kotlinCase: LIGHT_DOTS
// tier: community
// order: 1061
// name: 光点
// shortTag: 金色光点环
// subtitle: 光点阵列 · 0.32 秒恒定脉冲 · 整瓦功率
// description: 黑底点阵画布上，居中的金色光点环以固定 0.32 秒节拍向外扩散冲击波，静止待命显示 READY，起步后切换为大车速；下方整瓦功率/纵向 G 共用读数，底部无框排布时间、电压、里程、电量与续航，导航时地图自动让位。
// author: @shaun071212-cell
// authorUrl: https://github.com/shaun071212-cell
// appearance: dark
// brands: all
// screens: all
// tags: minimal, pixel
// entry: drawLightDotsTheme
// reactive: true
// navigation: true
// mapBackdrop: true
// continuousDynamic: true

// MARK: - Community Theme: Light Dots 光点 (pure vector, Spec v3.2 reactive source)
// Auto-synced to Android Kotlin via `Tools/sync_themes.py`.
// Stateless beat: the pulse phase is derived from the snapshot clock, so every frame is reproducible.

private func makeDotsPalette() -> DashThemePalette {
    return DashThemePalette(
        isDark: true,
        bgPrimary: rgba(0.0, 0.0, 0.0),
        surfaceFill: rgba(20.0, 19.0, 37.0),
        surfaceStroke: rgba(255.0, 255.0, 255.0, 0.12),
        trackFill: rgba(70.0, 70.0, 86.0),
        textPrimary: rgba(255.0, 255.0, 255.0),
        textSecondary: rgba(226.0, 224.0, 240.0),
        textMuted: rgba(170.0, 168.0, 196.0),
        accentPrimary: rgba(255.0, 196.0, 60.0),
        accentSecondary: rgba(197.0, 139.0, 255.0),
        accentWarn: rgba(255.0, 150.0, 40.0),
        accentDanger: rgba(255.0, 80.0, 80.0),
        accentRegen: rgba(87.0, 214.0, 64.0)
    )
}

private func dotsGauss(_ z: Double) -> Double {
    return dExp(-z * z)
}

/// Euclidean distance via Newton iteration (the shared helper set has no sqrt).
private func dotsDist(_ dx: Double, _ dy: Double) -> Double {
    let ax = dAbs(dx)
    let ay = dAbs(dy)
    let v = ax * ax + ay * ay
    if v <= 0.0 {
        return 0.0
    }
    var x = dMax(ax, ay) + 0.4 * dMin(ax, ay)
    var i = 0
    while i < 5 {
        x = 0.5 * (x + v / x)
        i += 1
    }
    return x
}

private func dotsWave(_ r: Double, _ age: Double, _ ringR: Double, _ travel: Double, _ width: Double) -> Double {
    let waveSec = 0.56
    if age < 0.0 || age >= waveSec {
        return 0.0
    }
    let a = age / waveSec
    let radius = ringR + travel * 0.2 + travel * (1.0 - (1.0 - a) * (1.0 - a))
    return 0.8 * (1.0 - a) * dotsGauss((r - radius) / width)
}

private func dotsHeadColor(_ h: Double) -> DashColor {
    if h < 0.5 {
        return mixColor(rgba(226.0, 128.0, 30.0), rgba(255.0, 196.0, 60.0), h / 0.5)
    }
    return mixColor(rgba(255.0, 196.0, 60.0), rgba(255.0, 246.0, 196.0), (h - 0.5) / 0.5)
}

private func drawDotsField(canvas: DashCanvas, ctx: DashThemeContext, stage: ResponsiveStage, cx: Double, cy: Double, ringR: Double) {
    let m = ctx.metrics
    let sp = ctx.screen
    let wr = stage.workRect
    let now = ctx.now

    let beat = 0.32
    let age0 = dRem(now, beat)
    let age1 = age0 + beat
    // The 0.32 s pulse keeps beating at a standstill too (continuousDynamic keeps it smooth at red lights).
    let flash = dExp(-age0 / 0.17)
    let ringGain = 0.62 + 0.38 * flash
    let gap = mPx(m, 19.0)
    let travel = mPx(m, 200.0)
    // Bright dots fade out above the tire-pressure / metrics band so the numbers stay clean.
    let maskY = stage.lowerLeftSlot.rect.minY
    let maskFade = gap * 2.5
    let edgeFade = gap * 2.5
    let waveW = mPx(m, 24.0)

    var xs: [Double] = []
    var ys: [Double] = []
    var hs: [Double] = []
    var rs: [Double] = []

    let faint = rgba(235.0, 232.0, 255.0, 0.55)
    let navOn = stage.navSlot.alpha > 0.5
    var row = 0
    var y = wr.minY + gap * 0.5
    while y < wr.maxY {
        var col = 0
        var x = wr.minX + gap * 0.5
        while x < wr.maxX {
            var hidden = false
            if let fk = sp.floatingKeepout {
                if x >= fk.minX - 2.0 && x <= fk.maxX + 2.0 && y >= fk.minY - 2.0 && y <= fk.maxY + 2.0 {
                    hidden = true
                }
            }
            if navOn {
                let nr = stage.navSlot.rect
                if x >= nr.minX && x <= nr.maxX && y >= nr.minY && y <= nr.maxY {
                    hidden = true
                }
            }
            if !hidden {
                let dx = x - cx
                let dy = y - cy
                let r = dMax(1.0, dotsDist(dx, dy))
                // Soft edges: fade toward the top keep-out, the native overlay and the metrics band,
                // so nothing ends in a hard cut on the pure-black canvas.
                var edge = dClamp((y - wr.minY) / edgeFade, 0.0, 1.0)
                edge = dMin(edge, dClamp((maskY - y) / maskFade, 0.0, 1.0))
                if let fk = sp.floatingKeepout {
                    let ox = dMax(fk.minX - x, x - fk.maxX)
                    let oy = dMax(fk.minY - y, y - fk.maxY)
                    edge = dMin(edge, dClamp(dMax(ox, oy) / edgeFade, 0.0, 1.0))
                }
                // Background grid only around the ring (no full-screen dot field: keeps H.264 bitrate low).
                let near = 1.0 - dClamp((r - ringR * 1.5) / (ringR * 1.3), 0.0, 1.0)
                let faintA = 0.45 * near * edge
                if faintA > 0.03 {
                    canvas.fillRect(rect: DashRect(x: x - 0.8, y: y - 0.8, width: 1.6, height: 1.6), color: withAlpha(faint, faintA))
                }
                let z = r < ringR ? (ringR - r) / (ringR * 0.23) : (r - ringR) / (ringR * 0.41)
                let ring = dotsGauss(z)
                let wave = dMax(dotsWave(r, age0, ringR, travel, waveW), dotsWave(r, age1, ringR, travel, waveW))
                var h = dMin(1.0, dMax(ring * ringGain, wave)) * edge
                h = h * (0.9 + 0.1 * dSin(hashUnit(row * 64 + col, 7) * DASH_PI * 2.0 + dRem(now, 1000.0) * 3.2))
                if h > 0.06 {
                    xs.append(x)
                    ys.append(y)
                    hs.append(h)
                    rs.append(r)
                }
            }
            x += gap
            col += 1
        }
        y += gap
        row += 1
    }

    let maxRadius = gap / 3.0
    var i = 0
    while i < hs.count {
        let h = hs[i]
        let px = xs[i]
        let py = ys[i]
        let ux = (px - cx) / rs[i]
        let uy = (py - cy) / rs[i]
        let radius = 1.0 + (maxRadius - 1.0) * h
        let length = mPx(m, 8.0 + 36.0 * h) * (0.5 + rs[i] / mPx(m, 480.0))
        let w0 = radius * 0.42
        let ex = px + ux * length
        let ey = py + uy * length
        let beam = DashPath()
        beam.moveTo(px - uy * w0, py + ux * w0)
        beam.lineTo(ex - uy * 0.6, ey + ux * 0.6)
        beam.lineTo(ex + uy * 0.6, ey - ux * 0.6)
        beam.lineTo(px + uy * w0, py - ux * w0)
        beam.close()
        canvas.fillPath(path: beam, color: rgba(236.0, 132.0, 30.0, 0.22 + 0.45 * h))
        i += 1
    }
    i = 0
    while i < hs.count {
        let h = hs[i]
        let radius = 1.0 + (maxRadius - 1.0) * h
        if h >= 0.2 {
            canvas.fillCircle(cx: xs[i], cy: ys[i], radius: radius * 1.5, color: rgba(255.0, 150.0, 40.0, 0.12 * h))
        }
        canvas.fillCircle(cx: xs[i], cy: ys[i], radius: radius, color: dotsHeadColor(h))
        i += 1
    }
}

private func dotsMetricCx(_ x0: Double, _ span: Double, _ i: Int, _ n: Int) -> Double {
    return x0 + span * (toDouble(i) + 0.5) / toDouble(n)
}

private func drawDotsMetric(
    canvas: DashCanvas, m: DashScaleMetrics, cx: Double, top: Double,
    label: String, value: String, unit: String, color: DashColor, bar: Double, pal: DashThemePalette
) {
    canvas.drawText(
        text: label, x: cx, y: top + mHy(m, 8.0),
        size: mSp(m, 12.5), weight: DashFontWeight.bold, color: pal.accentPrimary, align: DashTextAlign.center
    )
    let line = unit.isEmpty ? value : "\(value) \(unit)"
    canvas.drawText(
        text: line, x: cx, y: top + mHy(m, 32.0),
        size: mSp(m, 24.0), weight: DashFontWeight.heavy, color: color, align: DashTextAlign.center,
        monoDigits: true, glowColor: rgba(0.0, 0.0, 0.0, 0.8)
    )
    if bar >= 0.0 {
        let bw = mWx(m, 74.0)
        let by = top + mHy(m, 54.0)
        canvas.drawLine(x1: cx - bw * 0.5, y1: by, x2: cx + bw * 0.5, y2: by, color: pal.trackFill, width: mLine(m, 5.0), cap: DashLineCap.round)
        if bar > 0.01 {
            canvas.drawLine(x1: cx - bw * 0.5, y1: by, x2: cx - bw * 0.5 + bw * dClamp(bar, 0.0, 1.0), y2: by, color: color, width: mLine(m, 5.0), cap: DashLineCap.round)
        }
    }
}

public func drawLightDotsTheme(
    canvas: DashCanvas,
    powerFX: PowerFXState,
    reactiveFX: ReactiveThemeState,
    s: TelemetrySnapshot
) {
    let ctx = beginReactiveThemeFrame(
        themeKey: "lightdots",
        canvas: canvas,
        state: reactiveFX,
        powerFX: powerFX,
        s: s
    )
    let pal = makeDotsPalette()
    let stage = resolveResponsiveStage(ctx: ctx, policy: UpperLayoutPolicy.expandHeroWhenNoNav)
    let m = ctx.metrics
    let sp = ctx.screen

    canvas.fillRect(rect: DashRect(x: 0.0, y: 0.0, width: sp.width, height: sp.height), color: pal.bgPrimary)
    canvas.save()
    canvas.clipOutKeepouts()

    // Pure black canvas (no tinted work area): keep-outs blend in and the stream stays cheap to encode.
    let hero = stage.upperHeroSlot.rect
    let cx = hero.midX
    let cy = hero.midY + mHy(m, 12.0)
    // Keep the visible ring glow (~1.45 R) below the top keep-out.
    let headroom = cy - stage.workRect.minY - mHy(m, 4.0)
    let ringR = dMax(mPx(m, 44.0), dMin(dMin(hero.height * 0.40, hero.width * 0.34), headroom / 1.45))

    drawDotsField(canvas: canvas, ctx: ctx, stage: stage, cx: cx, cy: cy, ringR: ringR)

    let glow = rgba(0.0, 0.0, 0.0, 0.8)
    let started = s.speedKmh >= 1.0 || s.maxSpeedKmh >= 1.0
    if started {
        let spStr = "\(iMax(0, roundInt(s.speedKmh)))"
        canvas.drawText(
            text: spStr, x: cx, y: cy - mHy(m, 4.0),
            size: mSp(m, strLen(spStr) >= 3 ? 92.0 : 104.0), weight: DashFontWeight.heavy, color: pal.textPrimary,
            align: DashTextAlign.center, monoDigits: true, glowColor: glow
        )
        canvas.drawText(
            text: "km/h", x: cx, y: cy + ringR * 0.62,
            size: mSp(m, 15.0), weight: DashFontWeight.bold, color: rgba(255.0, 255.0, 255.0, 0.72), align: DashTextAlign.center
        )
    } else {
        canvas.drawText(
            text: "READY", x: cx, y: cy,
            size: mSp(m, 40.0), weight: DashFontWeight.heavy, color: pal.textPrimary,
            align: DashTextAlign.center, glowColor: glow
        )
    }

    // Navigation viewport (collapses to zero pixels when not navigating).
    drawNavViewportWidget(
        canvas: canvas,
        slot: stage.navSlot,
        slideOffsetX: stage.navSlideOffsetX,
        ctx: ctx,
        pal: pal,
        frameStyle: NavFrameStyle.seamlessVignette
    )

    // Shared motor power (integer W) <-> longitudinal G readout.
    drawSharedLoadReadoutWidget(canvas: canvas, slot: stage.midLoadSlot, ctx: ctx, pal: pal, skew: 0.0, showSubtitle: false)

    // Bottom row: clock, voltage, trip, battery, range, with compact frameless tire pressure above.
    let bx0 = stage.lowerLeftSlot.rect.minX
    let bx1 = stage.lowerRightSlot.rect.maxX
    let span = dMax(120.0, bx1 - bx0)
    var rowTop = stage.lowerLeftSlot.rect.minY + mHy(m, 6.0)
    if hasPriorityTirePressure(ctx) {
        let tpW = dMin(span, mWx(m, 300.0))
        let tpRect = DashRect(x: bx0 + (span - tpW) * 0.5, y: rowTop, width: tpW, height: mHy(m, 24.0))
        drawTirePressureWidget(canvas: canvas, rect: tpRect, ctx: ctx, pal: pal, showFrame: false)
        rowTop += mHy(m, 28.0)
    }

    let bat = ctx.battery
    let hasVolt = bat.voltageVolts != nil
    let hasPct = bat.percent != nil
    let hasRange = s.vehicleRangeKm != nil
    var n = 2
    if hasVolt {
        n += 1
    }
    if hasPct {
        n += 1
    }
    if hasRange {
        n += 1
    }
    var idx = 0

    let clock = formatSingleMetric(kind: MetricKind.clock, ctx: ctx, pal: pal)
    drawDotsMetric(canvas: canvas, m: m, cx: dotsMetricCx(bx0, span, idx, n), top: rowTop, label: clock.label, value: clock.value, unit: clock.unit, color: pal.textPrimary, bar: -1.0, pal: pal)
    idx += 1
    if hasVolt {
        let v = formatSingleMetric(kind: MetricKind.batteryVoltage, ctx: ctx, pal: pal)
        drawDotsMetric(canvas: canvas, m: m, cx: dotsMetricCx(bx0, span, idx, n), top: rowTop, label: v.label, value: v.value + v.unit, unit: "", color: pal.textPrimary, bar: -1.0, pal: pal)
        idx += 1
    }
    let trip = formatSingleMetric(kind: MetricKind.tripDistance, ctx: ctx, pal: pal)
    drawDotsMetric(canvas: canvas, m: m, cx: dotsMetricCx(bx0, span, idx, n), top: rowTop, label: trip.label, value: trip.value, unit: trip.unit, color: pal.textPrimary, bar: -1.0, pal: pal)
    idx += 1
    if hasPct {
        let b = formatSingleMetric(kind: MetricKind.vehicleBattery, ctx: ctx, pal: pal)
        drawDotsMetric(canvas: canvas, m: m, cx: dotsMetricCx(bx0, span, idx, n), top: rowTop, label: b.label, value: b.value, unit: b.unit, color: b.color, bar: ctx.fx.batFrac, pal: pal)
        idx += 1
    }
    if hasRange {
        let r = formatSingleMetric(kind: MetricKind.vehicleRange, ctx: ctx, pal: pal)
        drawDotsMetric(canvas: canvas, m: m, cx: dotsMetricCx(bx0, span, idx, n), top: rowTop, label: r.label, value: r.value, unit: r.unit, color: pal.textPrimary, bar: -1.0, pal: pal)
        idx += 1
    }

    canvas.restore()
}
