package truenorth

console_attach :: proc() {}

// Command prefix for low scheduling priority.
lower_priority :: proc(command: ^[dynamic]string) { append(command, "nice", "-n", "10") }
