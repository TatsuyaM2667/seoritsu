package main

// Colors written in the code (#ff8800, rgb(255, 136, 0), hsl(32 100% 50%)): a line in that color under them.

import "core:math"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

Swatch :: struct {
	a, z:  int, // bytes in the line
	color: Color,
}

swatches_in :: proc(s: string, short: bool) -> []Swatch {
	out := make([dynamic]Swatch, context.temp_allocator)
	is_hex :: proc(c: u8) -> bool {return (c >= '0' && c <= '9') || (c | 0x20 >= 'a' && c | 0x20 <= 'f')}
	for i := 0; i < len(s); i += 1 {
		if s[i] == '#' && (i == 0 || (!is_word_byte(s[i - 1]) && s[i - 1] != '&')) {
			n := 0
			for i + 1 + n < len(s) && is_hex(s[i + 1 + n]) do n += 1
			if i + 1 + n < len(s) && (is_word_byte(s[i + 1 + n]) || s[i + 1 + n] == '-') do continue
			h := s[i + 1:][:n]
			// #add could be a word or an issue; only style sheets and strings use the short form
			if n == 3 || n == 4 {
				if !short && (i == 0 || strings.index_byte("\"'`", s[i - 1]) < 0) do continue
				long: [8]u8
				for c, k in transmute([]u8)h do long[2 * k], long[2 * k + 1] = c, c
				h = strings.clone(string(long[:2 * n]), context.temp_allocator)
			}
			if len(h) != 6 && len(h) != 8 do continue
			v, _ := strconv.parse_u64_of_base(h, 16)
			append(&out, Swatch{i, i + 1 + n, hex(u32(v)) if len(h) == 6 else hex(u32(v >> 8), u8(v))})
			i += n
			continue
		}
		if (s[i] != 'r' && s[i] != 'h') || (i > 0 && (is_word_byte(s[i - 1]) || s[i - 1] == '-')) do continue
		hsl := strings.has_prefix(s[i:], "hsl(") || strings.has_prefix(s[i:], "hsla(")
		if !hsl && !strings.has_prefix(s[i:], "rgb(") && !strings.has_prefix(s[i:], "rgba(") do continue
		open := i + strings.index_byte(s[i:], '(')
		close := strings.index_byte(s[open:], ')')
		if close < 0 do continue
		v: [4]f32 = {0, 0, 0, 1}
		pct: [4]bool
		k, ok := 0, true
		for w in strings.fields_proc(s[open + 1:][:close - 1], proc(r: rune) -> bool {return r == ',' || r == ' ' || r == '/'}, context.temp_allocator) {
			if k >= 4 {
				ok = false
				break
			}
			num := strings.trim_suffix(w, "deg")
			pct[k] = strings.has_suffix(num, "%")
			v[k], ok = strconv.parse_f32(strings.trim_suffix(num, "%"))
			if !ok do break
			k += 1
		}
		if !ok || k < 3 do continue
		alpha := clamp(v[3] / 100 if pct[3] else v[3], 0, 1)
		r, g, b: f32
		if hsl do r, g, b = hsl_rgb(v[0], v[1] / 100, v[2] / 100)
		else do r, g, b = v[0] / (100 if pct[0] else 255), v[1] / (100 if pct[1] else 255), v[2] / (100 if pct[2] else 255)
		to :: proc(x: f32) -> u32 {return u32(clamp(x, 0, 1) * 255 + 0.5)}
		append(&out, Swatch{i, open + close + 1, hex(to(r) << 16 | to(g) << 8 | to(b), u8(alpha * 255 + 0.5))})
		i = open + close
	}
	return out[:]
}

@(private = "file")
hsl_rgb :: proc(h, s, l: f32) -> (r, g, b: f32) {
	f :: proc(n, h, s, l: f32) -> f32 {
		k := math.mod(n + h / 30, 12)
		if k < 0 do k += 12
		return l - s * min(l, 1 - l) * max(-1, min(k - 3, 9 - k, 1))
	}
	return f(0, h, s, l), f(8, h, s, l), f(4, h, s, l)
}

short_colors :: proc(path: string) -> bool {
	switch filepath.ext(path) {
	case ".css", ".scss", ".sass", ".less", ".html", ".svg", ".vue", ".svelte", ".astro": return true
	}
	return false
}
