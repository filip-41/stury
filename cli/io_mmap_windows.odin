#+build windows
package cli

import "core:os"
import "core:sys/windows"

@(private)
map_readonly_file :: proc(f: ^os.File, size: int) -> (data: []u8, handle: rawptr, ok: bool) {
	if size <= 0 {
		return nil, nil, false
	}
	fh := windows.HANDLE(os.fd(f))
	mh := windows.CreateFileMappingW(fh, nil, windows.PAGE_READONLY, 0, 0, nil)
	if mh == nil {
		return nil, nil, false
	}
	p := windows.MapViewOfFile(mh, windows.FILE_MAP_READ, 0, 0, uint(size))
	if p == nil {
		windows.CloseHandle(mh)
		return nil, nil, false
	}
	return ([^]u8)(p)[:size], rawptr(mh), true
}

@(private)
unmap_readonly_file :: proc(data: []u8, handle: rawptr) {
	if len(data) > 0 {
		_ = windows.UnmapViewOfFile(raw_data(data))
	}
	if handle != nil {
		_ = windows.CloseHandle(windows.HANDLE(handle))
	}
}
