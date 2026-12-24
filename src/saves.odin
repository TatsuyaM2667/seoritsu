package main

// Local history: a copy of every saved version, also without git. Kept in our own state folder
// (saves/<hash of the path>/<unix time>), readable by the user only. Files with secrets are left out.

import "core:fmt"
import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

SAVES_MAX :: 50 // versions of one file
SAVES_SIZE :: 1 << 20 // larger files are not kept

saves_dir :: proc(path: string) -> string {
	return pj(state_dir(), "saves", fmt.tprintf("%016x", hash.fnv64a(transmute([]u8)path)))
}

// Unix times of the kept versions, the newest first.
saves_list :: proc(path: string) -> []i64 {
	out := make([dynamic]i64, context.temp_allocator)
	ents, err := os.read_all_directory_by_path(saves_dir(path), context.temp_allocator)
	if err != nil do return nil
	for e in ents do if n, ok := strconv.parse_i64(e.name); ok do append(&out, n)
	slice.reverse_sort(out[:])
	return out[:]
}

@(private = "file")
saves_file :: proc(path: string, at: i64) -> string {return pj(saves_dir(path), fmt.tprint(at))}

@(private = "file")
saves_put :: proc(path: string, at: i64, data: []u8) {
	f := strings.clone_to_cstring(saves_file(path, at), context.temp_allocator)
	fd := posix.open(f, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 do return
	defer posix.close(fd)
	left := data
	for len(left) > 0 {
		n := posix.write(fd, raw_data(left), len(left))
		if n <= 0 {
			posix.unlink(f) // half a version is worse than none
			return
		}
		left = left[n:]
	}
}

// Before a save: the version on disk is about to go, keep it if nobody has.
saves_before :: proc(b: ^Buffer) {
	if dump_run || !copilot_allowed(b) || len(saves_list(b.path)) > 0 do return
	fi, err := os.stat(b.path, context.temp_allocator)
	if err != nil || fi.type != .Regular || fi.size > SAVES_SIZE do return
	data, rerr := os.read_entire_file(b.path, context.temp_allocator)
	if rerr != nil do return
	if !saves_folder(b.path) do return
	at := time.to_unix_seconds(fi.modification_time)
	saves_put(b.path, min(at, time.to_unix_seconds(time.now()) - 1), data)
}

saves_after :: proc(b: ^Buffer) {
	if dump_run || !copilot_allowed(b) do return
	text := buffer_text(b)
	if len(text) > SAVES_SIZE do return
	list := saves_list(b.path)
	if len(list) > 0 {
		if last, err := os.read_entire_file(saves_file(b.path, list[0]), context.temp_allocator); err == nil && string(last) == text do return
	}
	if !saves_folder(b.path) do return
	saves_put(b.path, time.to_unix_seconds(time.now()), transmute([]u8)text)
	for at, i in saves_list(b.path) do if i >= SAVES_MAX do os.remove(saves_file(b.path, at))
}

@(private = "file")
saves_folder :: proc(path: string) -> bool {
	d := saves_dir(path)
	if os.make_directory_all(d) != nil && !os.is_dir(d) do return false
	for p in ([?]string{filepath.dir(d), d}) do posix.chmod(strings.clone_to_cstring(p, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
	return true
}

saves_picker :: proc(b: ^Buffer) {
	list := saves_list(b.path)
	if len(list) == 0 {
		toast("保存の履歴はまだありません (次の保存から残ります)")
		return
	}
	items := make([dynamic]Pick)
	for at in list {
		stamp := time.unix(at + local_offset(at), 0)
		y, mo, d := time.date(stamp)
		h, mi, s := time.clock(stamp)
		append(&items, Pick{label = strings.clone(ago(at)), detail = fmt.aprintf("%d-%02d-%02d %02d:%02d:%02d", y, int(mo), d, h, mi, s), path = strings.clone(saves_file(b.path, at))})
	}
	picker_open(.Saves, "保存した版と今のファイルを比べる…", items)
}

// Seconds east of UTC at that moment.
@(private = "file")
local_offset :: proc(at: i64) -> i64 {
	t := posix.time_t(at)
	tm: posix.tm
	if posix.localtime_r(&t, &tm) == nil do return 0
	days := i64(tm.tm_year - 70) * 365 + i64(tm.tm_year - 69) / 4 + i64(tm.tm_yday) // right until 2099
	return days * 86400 + i64(tm.tm_hour) * 3600 + i64(tm.tm_min) * 60 + i64(tm.tm_sec) - at
}

// The version a diff shows comes back as an edit: Ctrl+Z undoes it, and nothing is saved yet.
saves_restore :: proc() {
	v := cur_view()
	if v == nil || v.kind != .Diff || !strings.has_prefix(v.diff.old_rev, "/") do return
	data, err := os.read_entire_file(v.diff.old_rev, context.temp_allocator)
	if err != nil {
		toast("その版はもうありません")
		return
	}
	text, _ := strings.remove_all(string(data), "\r", context.temp_allocator)
	b := open_file(v.diff.path)
	if b == nil do return
	last := len(b.lines) - 1
	clear(&b.extra)
	replace(b, {}, {last, len(b.lines[last])}, text)
	go(b, {}, false)
	toast("前の版に戻しました (まだ保存していません。Ctrl+Z で取り消せます)")
}
