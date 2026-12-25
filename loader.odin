package fsim

import "base:intrinsics"
import "core:slice"
import "core:sync"
import "core:thread"

/*
Reads things from the disk on other threads, so that flying never waits for them.

Everything that can be loaded has a Load_State. Whoever needs it asks for it in every frame, and the first time that starts a job here. When
the job is done, the main thread copies the result to the graphics card. What nobody has asked for in a while makes room for other things.
*/
Loader :: struct {
	threads: [LOADER_THREADS]^thread.Thread,
	jobs:    [dynamic]Job, // that nobody started yet. Only with `mutex`.
	running: [dynamic]rawptr, // owners of the jobs that threads are doing. The same.
	mutex:   sync.Mutex,
	wake:    sync.Cond,
	done:    sync.Cond, // a job
	quit:    bool,
}

LOADER_THREADS :: 4

Job :: struct {
	run:   proc(owner: rawptr, index: int), // on another thread. At the end it must change the state, with `load_done`.
	owner: rawptr,
	index: int,
}

Load_State :: enum {
	Empty,
	Loading,
	Loaded, // from the disk, but not on the graphics card yet
	Ready,
	Failed, // could not be read. Stays like this, so that we don't try again every frame.
}

load_state :: proc(state: ^Load_State) -> Load_State { return intrinsics.atomic_load(state) }

// At the end of a job, as from now on others read what it loaded.
load_done :: proc(state: ^Load_State, ok: bool) { intrinsics.atomic_store(state, Load_State.Loaded if ok else .Failed) }

loader_start :: proc(loader: ^Loader) {
	for &t in loader.threads { t = thread.create_and_start_with_poly_data(loader, loader_run, context) }
}

// Waits for the jobs that are running, and forgets the others.
loader_stop :: proc(loader: ^Loader) {
	sync.mutex_lock(&loader.mutex)
	loader.quit = true
	sync.mutex_unlock(&loader.mutex)
	sync.cond_broadcast(&loader.wake)
	for t in loader.threads {
		if t == nil { continue }
		thread.join(t)
		thread.destroy(t)
	}
	delete(loader.jobs)
	delete(loader.running)
}

// Afterwards no thread uses anything of this owner, until there is a new job for it.
loader_forget :: proc(loader: ^Loader, owner: rawptr) {
	sync.guard(&loader.mutex)
	#reverse for job, i in loader.jobs { if job.owner == owner { ordered_remove(&loader.jobs, i) } }
	for slice.contains(loader.running[:], owner) { sync.cond_wait(&loader.done, &loader.mutex) }
}

loader_add :: proc(loader: ^Loader, job: Job) {
	sync.guard(&loader.mutex)
	append(&loader.jobs, job)
	sync.cond_signal(&loader.wake)
}

@(private="file")
loader_run :: proc(loader: ^Loader) {
	for {
		job: Job
		{
			sync.guard(&loader.mutex)
			for len(loader.jobs) == 0 && !loader.quit { sync.cond_wait(&loader.wake, &loader.mutex) }
			if loader.quit { return }
			job = pop_front(&loader.jobs)
			append(&loader.running, job.owner)
		}
		job.run(job.owner, job.index)
		free_all(context.temp_allocator)
		{
			sync.guard(&loader.mutex)
			i, _ := slice.linear_search(loader.running[:], job.owner)
			unordered_remove(&loader.running, i)
		}
		sync.cond_broadcast(&loader.done)
	}
}
