package truenorth

import "core:os"
import "core:sys/windows"

// Release builds use the Windows GUI subsystem and have no console. For commands, attach to the console of the parent process.
console_attach :: proc() {
	PARENT :: max(windows.DWORD) // ATTACH_PARENT_PROCESS
	if windows.GetStdHandle(windows.STD_OUTPUT_HANDLE) != nil { return } // the output is already redirected, such as to a pipe of the game
	if !windows.AttachConsole(PARENT) { return }
	if file, err := os.open("CONOUT$", {.Write}); err == nil { os.stdout, os.stderr = file, file }
}

// Command prefix for low scheduling priority.
lower_priority :: proc(command: ^[dynamic]string) {}
