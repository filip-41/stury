#+build !linux
#+build !darwin
package host

import "core:os"

// Returns the number of CPU cores available to this process (always >= 1).
effective_core_count :: proc() -> int {
	return max(os.get_processor_core_count(), 1)
}
