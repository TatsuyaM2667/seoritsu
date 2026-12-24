package main

// Launch animation of the AI panel, ported from Kuraokami (src/claude_panel.odin, agent_icon.odin):
// wipe -> the logo draws itself -> its name appears beside it -> particles -> greeting -> fade.
// Everything is a function of the seconds since the start, so there is no state to keep.
// The logos and product names are trademarks of their owners.

import "base:runtime"
import "core:c/libc"
import "core:fmt"
import "core:image/png"
import "core:math"
import "core:os"

SPLASH_LEN :: 8.4
SPLASH_WIPE :: 0.6 // the backdrop is there
SPLASH_SLIDE :: 1.7 // the logo makes room for the name
SPLASH_NAME := [AI_Kind]f32{.Claude = 2.1, .Copilot = 2.1, .Opencode = 2.5, .Agy = 2.4}
SPLASH_NAME_IN :: 1.1
SPLASH_HELLO :: 6.1 // name out, greeting in

LOGO_PNG := [AI_Kind][]u8 {
	.Claude   = #load("../assets/logos/claude.png"),
	.Copilot  = #load("../assets/logos/copilot.png"),
	.Opencode = #load("../assets/logos/opencode.png"),
	.Agy      = #load("../assets/logos/antigravity.png"),
}

@(private = "file")
Logo_Key :: struct {
	kind: AI_Kind,
	n:    int,
}
@(private = "file")
logos: map[Logo_Key][]Color

// ---------- small drawing helpers ----------

@(private = "file")
ease_out :: proc(p: f32) -> f32 {
	q := 1 - clamp(p, 0, 1)
	return 1 - q * q * q
}

// Phase 0..1 of a step starting at start and lasting dur; io starts slowly too.
@(private = "file")
ph :: proc(s, start, dur: f32) -> f32 {return ease_out((s - start) / dur)}
@(private = "file")
io :: proc(s, start, dur: f32) -> f32 {
	t := clamp((s - start) / dur, 0, 1)
	return t * t * (3 - 2 * t)
}

@(private = "file")
fade :: proc(c: Color, a: f32) -> Color {return {c.r, c.g, c.b, u8(clamp(a, 0, 1) * 255)}}

@(private = "file")
mix :: proc(a, b: Color, t: f32) -> Color {
	o: Color = 255
	for i in 0 ..< 3 do o[i] = u8(f32(a[i]) * (1 - t) + f32(b[i]) * t)
	return o
}

@(private = "file")
polar :: proc(c: [2]f32, r, deg: f32) -> [2]f32 {
	a := deg * math.PI / 180
	return c + {r * math.cos(a), r * math.sin(a)}
}

@(private = "file")
disc :: proc(c: [2]f32, r: f32, col: Color) {rrect({c.x - r, c.y - r, 2 * r, 2 * r}, r, col)}

// A disc that fades from col at the center to transparent at the rim.
@(private = "file")
glow :: proc(c: [2]f32, r: f32, col: Color) {
	if r <= 0 || col.a == 0 do return
	for y in max(i32(c.y - r), cv.clip[1]) ..< min(i32(c.y + r) + 1, cv.clip[3]) {
		dy := f32(y) + 0.5 - c.y
		for x in max(i32(c.x - r), cv.clip[0]) ..< min(i32(c.x + r) + 1, cv.clip[2]) {
			dx := f32(x) + 0.5 - c.x
			if k := 1 - math.sqrt(dx * dx + dy * dy) / r; k > 0 do blend(&cv.px[y * cv.stride + x], col, u32(k * 255))
		}
	}
}

// Anti-aliased line of width w: walks the longer axis, a few pixels across at each step.
@(private = "file")
seg :: proc(a, b: [2]f32, w: f32, col: Color) {
	d := b - a
	k := 0 if abs(d.x) >= abs(d.y) else 1 // the longer axis
	o := 1 - k
	if d[k] == 0 do return
	slope := d[o] / d[k]
	half := w / 2 * math.sqrt(1 + slope * slope)
	lo, hi := min(a[k], b[k]), max(a[k], b[k])
	for i in max(i32(math.round(lo)), cv.clip[k]) ..< min(i32(math.round(hi)), cv.clip[k + 2]) {
		m := a[o] + (f32(i) + 0.5 - a[k]) * slope
		for j in max(i32(math.floor(m - half - 1)), cv.clip[o]) ..< min(i32(math.ceil(m + half + 1)), cv.clip[o + 2]) {
			cov := clamp(half + 0.5 - abs(f32(j) + 0.5 - m), 0, 1)
			at := j * cv.stride + i if k == 0 else i * cv.stride + j
			if cov > 0 do blend(&cv.px[at], col, u32(cov * 255))
		}
	}
}

// Google's blue -> green -> yellow -> red, t in 0..1.
@(private = "file")
google_color :: proc(t: f32) -> Color {
	stops := [4]u32{0x3186FF, 0x08B962, 0xFBBC04, 0xF94543}
	x := clamp(t, 0, 1) * 3
	i := min(int(x), 2)
	return mix(hex(stops[i]), hex(stops[i + 1]), x - f32(i))
}

// The logo box-filtered to n x n (colors weighted by alpha), decoded once per size.
@(private = "file")
logo_px :: proc(kind: AI_Kind, n: int) -> []Color {
	if px, ok := logos[{kind, n}]; ok do return px
	context.allocator = runtime.heap_allocator() // outlives the caller's allocator, like the glyph cache
	out: []Color
	if img, err := png.load_from_bytes(LOGO_PNG[kind], {.alpha_add_if_missing}, context.temp_allocator); err == nil && img.channels == 4 && img.depth == 8 {
		src, w, h := img.pixels[:], img.width, img.height
		out = make([]Color, n * n)
		for y in 0 ..< n do for x in 0 ..< n {
			sum: [4]int
			cnt := 0
			for sy in y * h / n ..< max((y + 1) * h / n, y * h / n + 1) do for sx in x * w / n ..< max((x + 1) * w / n, x * w / n + 1) {
				p := src[(sy * w + sx) * 4:]
				a := int(p[3])
				sum += {int(p[0]) * a, int(p[1]) * a, int(p[2]) * a, a}
				cnt += 1
			}
			o := &out[y * n + x]
			if sum[3] > 0 do for k in 0 ..< 3 do o[k] = u8(sum[k] / sum[3])
			o[3] = u8(sum[3] / cnt)
		}
	}
	logos[{kind, n}] = out
	return out
}

// The logo in a box of half-size r around c. scale stretches the bitmap, cut {x0, y0, x1, y1} (0..1)
// shows only that part of it. opencode's and Copilot's have one color: they are drawn in the text color.
draw_logo :: proc(kind: AI_Kind, c: [2]f32, r, a: f32, scale := [2]f32{1, 1}, cut := [4]f32{0, 0, 1, 1}) {
	n := int(2 * r + 0.5)
	if n < 1 || a <= 0 do return
	px := logo_px(kind, n)
	if px == nil do return
	w := scale * f32(n)
	o := c - w / 2
	if scale == {1, 1} do o = {math.round(o.x), math.round(o.y)} // sharp: texels on pixels
	ink := col("text")
	for y in max(i32(math.round(o.y + cut[1] * w.y)), cv.clip[1]) ..< min(i32(math.round(o.y + cut[3] * w.y)), cv.clip[3]) {
		v := (f32(y) + 0.5 - o.y) / scale.y - 0.5
		for x in max(i32(math.round(o.x + cut[0] * w.x)), cv.clip[0]) ..< min(i32(math.round(o.x + cut[2] * w.x)), cv.clip[2]) {
			u := (f32(x) + 0.5 - o.x) / scale.x - 0.5
			iu, iv := int(math.floor(u)), int(math.floor(v))
			fu, fv := u - f32(iu), v - f32(iv)
			sum: [4]f32 // bilinear, premultiplied
			for k in 0 ..< 4 {
				tx, ty := iu + k & 1, iv + k >> 1
				if tx < 0 || ty < 0 || tx >= n || ty >= n do continue
				t := px[ty * n + tx]
				f := (fu if k & 1 == 1 else 1 - fu) * (fv if k >> 1 == 1 else 1 - fv) * f32(t.a)
				sum += {f32(t.r) * f, f32(t.g) * f, f32(t.b) * f, f}
			}
			if sum[3] < 0.5 do continue
			p := ink if kind == .Opencode || kind == .Copilot else Color{u8(sum[0] / sum[3]), u8(sum[1] / sum[3]), u8(sum[2] / sum[3]), 255}
			p.a = 255
			blend(&cv.px[y * cv.stride + x], p, u32(min(sum[3], 255) * clamp(a, 0, 1)))
		}
	}
}

// The logo's entrance and rest at time s: c is its place, box the area, a the opacity.
@(private = "file")
splash_logo :: proc(kind: AI_Kind, c: [2]f32, r, a, s: f32, box: Rect, light: bool) {
	S := app.S
	switch kind {
	case .Claude, .Copilot: // rays from outside turn into the center and focus into the mark
		orange := hex(AI_INFO[kind].accent)
		far := math.sqrt(box.w * box.w + box.h * box.h) / 2
		for k in 0 ..< 12 {
			q := io(s, f32(k % 4) * 0.06, 1.12)
			if q <= 0 || q >= 1 do continue
			deg := f32(k) * 30 + 150 * (1 - q)
			d := far * (1 - q)
			seg(polar(c, d, deg), polar(c, d + far * 0.35 * (1 - q) + r * 0.3, deg - 6 * (1 - q)), 1.5 * S, fade(orange, a * min(q * 4, 1)))
		}
		if f := io(s, 0.9, 0.4) * (1 - io(s, 1.3, 0.7)); f > 0 {
			white := orange if light else hex(0xFFFFFF)
			glow(c, r * 2.6, fade(white, 0.7 * f * a))
			glow(c, r * 1.1, fade(white, 0.9 * f * a))
		}
		q := ph(s, 1.2, 0.7)
		if q >= 1 do draw_logo(kind, c, r, a)
		else if q > 0 do draw_logo(kind, c, r, a * min(q * 2, 1), scale = 1.35 - 0.35 * q)
	case .Opencode: // the frame in one stroke, clockwise from the upper left, then gray rises in it like water
		if s >= 1.6 {
			draw_logo(kind, c, r, a)
			return
		}
		g := clamp((s - 0.1) / 1.0, 0, 1) * 14 // the mark is 4 x 5 squares, 14 of them the frame
		order := [14][2]f32{{0, 0}, {1, 0}, {2, 0}, {3, 0}, {3, 1}, {3, 2}, {3, 3}, {3, 4}, {2, 4}, {1, 4}, {0, 4}, {0, 3}, {0, 2}, {0, 1}}
		for q, k in order {
			f := clamp(g - f32(k), 0, 1)
			if f <= 0 do break
			x0, y0 := (4.5 + 4 * q.x) / 25, (2.5 + 4 * q.y) / 25
			x1, y1 := x0 + 0.16, y0 + 0.16
			switch {
			case k < 4: x1 = x0 + 0.16 * f
			case k < 8: y1 = y0 + 0.16 * f
			case k < 11: x0 = x1 - 0.16 * f
			case: y0 = y1 - 0.16 * f
			}
			draw_logo(kind, c, r, a, cut = {x0, y0, x1, y1})
		}
		if f := io(s, 1.1, 0.5); f > 0 do draw_logo(kind, c, r, a, cut = {8.5 / 25, (18.5 - 8 * f) / 25, 16.5 / 25, 18.5 / 25})
	case .Agy: // floats in from below and keeps drifting
		q := io(s, 0.1, 2.0)
		from := box.y + box.h + r * 1.2
		y := from + (c.y - from) * q + math.sin((s - 2.1) * 1.8) * r * 0.08 * io(s, 2.1, 0.8)
		draw_logo(kind, {c.x, y}, r, a, scale = 1.0001) // drawn between pixels: rounding would make a slow drift jump
	}
}

// "opencode" in square pixels, like its own banner: 4 x 7 per letter, one hex digit per row.
@(private = "file")
OPENCODE_PIXELS := [8][7]u8 {
	{0, 15, 9, 9, 9, 15, 0}, // o
	{0, 15, 9, 9, 9, 15, 8}, // p
	{0, 15, 9, 15, 8, 15, 0}, // e
	{0, 15, 9, 9, 9, 9, 0}, // n
	{0, 15, 8, 8, 8, 15, 0}, // c
	{0, 15, 9, 9, 9, 15, 0}, // o
	{1, 15, 9, 9, 9, 15, 0}, // d
	{0, 15, 9, 15, 8, 15, 0}, // e
}

// The faint squares inside those letters.
@(private = "file")
OPENCODE_SHADOW := [8][7]u8 {
	{3 = 6, 4 = 6}, {3 = 6, 4 = 6}, {4 = 7}, {3 = 6, 4 = 6, 5 = 6}, {3 = 7, 4 = 7}, {3 = 6, 4 = 6}, {3 = 6, 4 = 6}, {4 = 7},
}

@(private = "file")
serif_width :: proc(s: string, size: i32) -> f32 {
	w: i32
	for r in s do w += serif_glyph(r, size).adv
	return f32(w)
}

// The frame at s seconds, over r.
splash_draw :: proc(kind: AI_Kind, r: Rect, s: f32) {
	S := app.S
	set_clip(r)
	defer reset_clip()
	title, accent, named := AI_INFO[kind].title, hex(AI_INFO[kind].accent), SPLASH_NAME[kind]
	x0, y0, x1, y1 := r.x, r.y, r.x + r.w, r.y + r.h
	c := [2]f32{(x0 + x1) / 2, (y0 + y1) / 2}
	out := 1 - io(s, SPLASH_LEN - 0.6, 0.6) // everything fades at the end
	// Dark themes get a darker backdrop with bright ink, light themes a whiter one with dark ink.
	theme_bg, fg := col("editor.background"), col("text")
	light := int(theme_bg.r) * 299 + int(theme_bg.g) * 587 + int(theme_bg.b) * 114 > 128 * 1000
	white, black := hex(0xFFFFFF), hex(0)
	bg := mix(theme_bg, white if light else black, 0.35)
	ink_end := black if light else white
	accent_ink := mix(accent, black, 0.35) if light else accent // readable as text and thin lines
	if s < SPLASH_WIPE && kind == .Opencode {
		// Blocks flip in from the left, each a little early or late: peach first, then the backdrop.
		b := math.round(36 * S)
		p := s / SPLASH_WIPE * 1.5
		for by, j := y0, 0; by < y1; by, j = by + b, j + 1 {
			for bx, i := x0, 0; bx < x1; bx, i = bx + b, i + 1 {
				q := p - (bx - x0) / (x1 - x0) - f32((i * 7 + j * 13) % 10) * 0.03
				if q > 0 do fill({bx, by, b, b}, accent if q < 0.12 else bg)
			}
		}
	} else if s < SPLASH_WIPE {
		// A colored band leads, the backdrop follows: diagonally from the lower left, or straight up.
		u := [2]f32{0, -1} if kind == .Agy else [2]f32{0.7071, -0.7071}
		half := (abs(u.x) * r.w + abs(u.y) * r.h) / 2 // the area's extent along u
		band := half * 0.5
		f := -half + io(s, 0, SPLASH_WIPE) * (2 * half + band)
		for y in cv.clip[1] ..< cv.clip[3] do for x in cv.clip[0] ..< cv.clip[2] {
			p := (f32(x) - c.x) * u.x + (f32(y) - c.y) * u.y
			if p >= f do continue
			k := bg
			if p >= f - band do k = google_color(f32(int((f - p) / band * 4)) / 3) if kind == .Agy else accent
			blend(&cv.px[y * cv.stride + x], k, 255)
		}
	} else do fill(r, fade(bg, out))

	// Dust drifting up behind everything; for Antigravity a stream of blue and gold.
	if da := io(s, SPLASH_WIPE * 0.5, 1.2) * out; da > 0 do for k in 0 ..< 40 {
		up := kind == .Agy
		u := math.mod(f32(k) * 0.618, 1)
		v := math.mod(f32(k) * 0.377 + s * (0.012 + 0.004 * f32(k % 5)) * (7 if up else 1), 1)
		tw := 0.5 + 0.5 * math.sin(s * (0.8 + 0.2 * f32(k % 4)) + f32(k) * 2.1)
		dust := accent_ink
		if up do dust = hex(0xFBBC04) if k % 3 == 0 else accent
		disc({x0 + u * r.w, y1 - v * r.h}, ((2.2 if up else 1) + 0.4 * f32(k % 3)) * S, fade(dust, ((1 - v) if up else 0.35 * tw) * da))
	}

	// Layout of the logo + title, shrunk to fit a narrow panel.
	size := i32(40 * S)
	R, gap, px, tw, total: f32
	for {
		R = f32(size) * 0.6
		gap = R * 0.6
		px = max(f32(int(R * 2 / 9)), 1) // opencode's title pixel
		tw = px * (5 * 8 - 1) if kind == .Opencode else serif_width(title, size)
		total = 2 * R + gap + tw
		if total <= r.w * 0.88 || size <= 12 do break
		size -= 2
	}
	lx := c.x + (R - total / 2) * io(s, SPLASH_SLIDE, 0.7)
	gone := 1 - io(s, SPLASH_HELLO, 0.6) // logo and title fade before the greeting

	if s > 0.6 { // glow around the logo, breathing slowly
		ga := io(s, 0.6, 1.2) * (1 - 0.6 * io(s, SPLASH_HELLO, 0.8)) * out * (0.85 + 0.15 * math.sin(s * 2.2))
		gr := min(r.w, r.h) * 0.45
		glow({lx, c.y}, gr, fade(accent, 0.12 * ga))
		glow({lx, c.y}, gr * 0.55, fade(accent, 0.12 * ga))
	}
	if gone > 0 do splash_logo(kind, {lx, c.y}, R, gone * out, s, r, light)

	// Title: the letters start one after the other and stay to be read while a band of light passes over them.
	if s > named && gone > 0 {
		LETTER :: 0.5 // seconds for one letter
		x := lx + R + gap // follows the logo, so they never overlap
		ink := mix(fg, ink_end, 0.3)
		band := x - tw * 0.3 + tw * 1.6 * io(s, named + SPLASH_NAME_IN + 0.4, 1.3)
		shine :: proc(x, band, w: f32) -> f32 {return max(0, 1 - abs(x - band) / w)}
		if kind == .Opencode {
			for rows, i in OPENCODE_PIXELS do for bits, j in rows do for k in 0 ..< 4 {
				bit := u8(8) >> uint(k)
				shade := OPENCODE_SHADOW[i][j] & bit != 0
				if !shade && bits & bit == 0 do continue
				// The pixels rain into place, the lower ones first.
				q := clamp((s - named - f32(6 - j) * 0.05 - f32((i * 11 + j * 3 + k * 7) % 13) * 0.02) / 0.45, 0, 1)
				if q <= 0 do continue
				qx := math.round(x) + px * f32(i * 5 + k)
				qy := math.round(c.y - px * 3.5) + px * f32(j) - (1 - q * q) * R * 5
				p := mix(fg, bg, 0.45) if i < 4 else ink // "open" dim, "code" strong
				p = mix(mix(p, accent_ink, 1 - q), accent_ink, 0.8 * shine(qx, band, tw * 0.2))
				fill({qx, qy, px, px}, fade(p, (0.25 if shade else 1) * min(q * 2, 1) * gone * out))
			}
		} else do for ch, i in title {
			q := clamp((s - named - (SPLASH_NAME_IN - LETTER) * f32(i) / f32(max(len(title) - 1, 1))) / LETTER, 0, 1)
			g := serif_glyph(ch, size)
			at, a := [2]f32{x, c.y + f32(size) * 0.34}, min(q * 2.5, 1)
			if kind == .Claude || kind == .Copilot { // the whole name slides out from behind the logo
				q = ph(s, named, 1.0)
				at.x -= (tw + gap) * (1 - q)
				a = clamp((at.x - lx - R) / (R * 0.5), 0, 1)
			} else do at.y += (1 - ease_out(q)) * R * 1.4
			if a > 0 {
				p := mix(mix(ink, accent_ink, 1 - q * q), accent_ink, 0.8 * shine(x + f32(g.adv) / 2, band, tw * 0.2))
				blit_glyph(g, i32(math.round(at.x)), i32(math.round(at.y)), fade(p, a * gone * out))
			}
			x += f32(g.adv)
		}
	}

	// As the title goes: streaks fly outward, pixels scatter, or sparks rise.
	if s > SPLASH_HELLO && s < SPLASH_HELLO + 1.3 {
		q := ph(s, SPLASH_HELLO, 1.3)
		far := min(r.w, r.h) * 0.6
		for k in 0 ..< 14 {
			deg := f32(k) * 25.7 + f32(k * k % 7) * 9
			d := R * 1.2 + q * far * (0.6 + 0.06 * f32(k % 7))
			switch kind {
			case .Opencode:
				p := polar(c, d, deg)
				p = {f32(int(p.x / px)) * px, f32(int(p.y / px)) * px} // stays on the pixel grid
				fill({p.x, p.y, px, px}, fade(accent_ink if k % 2 == 0 else fg, (1 - q) * 0.8))
			case .Agy:
				t := f32(k) / 13
				p := [2]f32{c.x + (t - 0.5) * total * 1.2, c.y + R - q * far * (0.5 + 0.1 * f32(k * 5 % 7))}
				seg(p, p + {0, far * 0.06}, 2.5 * S, fade(google_color(t), (1 - q) * 0.9))
			case .Claude, .Copilot:
				seg(polar(c, d, deg), polar(c, d + far * 0.12, deg), 1.5 * S, fade(mix(accent, ink_end, 0.4), (1 - q) * 0.8))
			}
		}
	}

	// Greeting.
	if a := io(s, SPLASH_HELLO + 0.35, 0.6) * out; a > 0 {
		greet, name := splash_greeting()
		gs := i32(22 * S)
		w: f32
		for {
			w = f32(gs) * 1.4 + f32(text_width(greet, gs, true) + text_width(name, gs, true))
			if w <= r.w * 0.92 || gs <= 10 do break
			gs -= 2
		}
		x := c.x - w / 2
		y := c.y + (1 - a) * f32(gs) * 0.5
		draw_logo(kind, {x + f32(gs) * 0.5, y}, f32(gs) * 0.5, a)
		x += f32(gs) * 1.4
		bl := baseline({x, y - f32(gs), w, f32(gs) * 2}, gs)
		x += text(x, bl, greet, gs, fade(fg, a))
		text(x, bl, name, gs, fade(accent_ink, a))
	}
}

@(private = "file")
splash_greeting :: proc() -> (greet, name: string) {
	now := libc.time(nil)
	hour := 12
	if tm := libc.localtime(&now); tm != nil do hour = int(tm.tm_hour)
	greet = "おはようございます" if hour >= 5 && hour < 11 else "こんにちは" if hour >= 11 && hour < 18 else "こんばんは"
	name = os.get_env("USER", context.temp_allocator)
	if name != "" do greet = fmt.tprintf("%s、", greet)
	return
}
