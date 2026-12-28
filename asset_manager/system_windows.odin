package asset_manager

// On Windows, settings are stored in the game directory too, so it has to be writable in any case.
@(private="file") PROBLEM :: "no write permission for the game directory. Move it to a writable location, such as Documents"

@(require_results)
install_as_system :: proc(staged, data: string) -> Problem { return PROBLEM }

@(require_results)
remove_as_system :: proc(data: string, paths: []string) -> Problem { return PROBLEM }
