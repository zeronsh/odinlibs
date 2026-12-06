#+build !windows
package nbio_tests

import "core:strings"
import "core:sys/posix"

// The names in a directory, for this turn, as cheaply as they can be had: without asking anything of what each is.
@(private)
dir_names :: proc(dir: string) -> []string {
	d := posix.opendir(strings.clone_to_cstring(dir, context.temp_allocator))
	if d == nil {
		return nil
	}
	defer posix.closedir(d)
	names := make([dynamic]string, context.temp_allocator)
	for {
		e := posix.readdir(d)
		if e == nil {
			return names[:]
		}
		append(&names, strings.clone(string(cstring(raw_data(e.d_name[:]))), context.temp_allocator))
	}
}
