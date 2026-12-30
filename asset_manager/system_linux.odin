package asset_manager

import "core:fmt"
import "core:os"

/*
For data directories owned by root, such as /usr/local/share/truenorth. Authentication is handled by polkit, with a desktop dialog or in the terminal.
Only `cp` and `rm` are run with elevated privileges, never the game itself.
*/
@(require_results)
install_as_system :: proc(staged, data: string) -> Problem {
	folder := whole_path(data) or_return
	// Existing files are unlinked first, so open file handles remain valid.
	run_as_system({"pkexec", "cp", "-rT", "--remove-destination", staged, folder}) or_return
	os.remove_all(staged)
	return nil
}

@(require_results)
remove_as_system :: proc(data: string, paths: []string) -> Problem {
	folder  := whole_path(data) or_return
	command := make([dynamic]string, context.temp_allocator)
	append(&command, "pkexec", "rm", "-f", "--")
	for path in paths {
		if !is_safe_path(path) { return fmt.tprintf("%s is not a valid asset path", path) }
		append(&command, fmt.tprintf("%s/%s", folder, path))
	}
	return run_as_system(command[:])
}

// pkexec changes the working directory, so paths must be absolute.
@(private="file")
whole_path :: proc(path: string) -> (whole: string, problem: Problem) {
	err: os.Error
	whole, err = os.get_absolute_path(path, context.temp_allocator)
	if err != nil { return "", fmt.tprintf("cannot resolve %s: %v", path, err) }
	return whole, nil
}

@(private="file")
run_as_system :: proc(command: []string) -> Problem {
	// Inherits the standard streams, for the text-mode agent when there is no desktop session.
	process, err := os.process_start({command = command, stdin = os.stdin, stdout = os.stdout, stderr = os.stderr})
	if err != nil { return fmt.tprintf("the data directory requires elevated privileges, but pkexec (polkit) is not available: %v", err) }
	state, wait_err := os.process_wait(process)
	switch {
	case wait_err != nil:        return fmt.tprintf("cannot wait for pkexec: %v", wait_err)
	case state.exit_code == 126: return "authentication was cancelled"
	case state.exit_code == 127: return "authorization failed. Check that a polkit agent is running, such as polkit-gnome"
	case state.exit_code != 0:   return fmt.tprintf("%s failed with exit code %d", command[1], state.exit_code)
	}
	return nil
}
