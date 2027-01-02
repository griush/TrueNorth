package truenorth

import "base:intrinsics"
import "core:slice"
import "core:sync"
import "core:thread"

/*
Asynchronous disk I/O on worker threads.

Every loadable resource has a Load_State. Users request it each frame, and the first request enqueues a job. When the job completes, the main thread
uploads the result to the GPU. Resources that haven't been requested for some time are evicted.
*/
Loader :: struct {
	threads: [LOADER_THREADS]^thread.Thread,
	jobs:    [dynamic]Job, // pending jobs, protected by `mutex`
	running: [dynamic]rawptr, // owners of the running jobs, protected by `mutex`
	slow:    int, // running jobs that are, protected by `mutex`
	mutex:   sync.Mutex,
	wake:    sync.Cond,
	done:    sync.Cond, // signaled when a job completes
	quit:    bool,
}

LOADER_THREADS :: 5 // one of them never runs slow jobs

Job :: struct {
	run:   proc(owner: rawptr, index: int), // runs on a worker thread, and must finish with `load_done`
	owner: rawptr,
	index: int,
	slow:  bool, // takes long and can wait: the others go first, and one thread always remains for them
}

Load_State :: enum {
	Empty,
	Loading,
	Loaded, // read, but not uploaded yet
	Ready,
	Failed, // unreadable. Permanent, to avoid retrying every frame.
}

load_state :: proc(state: ^Load_State) -> Load_State { return intrinsics.atomic_load(state) }

// Publishes the result of a job, with release semantics.
load_done :: proc(state: ^Load_State, ok: bool) { intrinsics.atomic_store(state, Load_State.Loaded if ok else .Failed) }

loader_start :: proc(loader: ^Loader) {
	for &t in loader.threads { t = thread.create_and_start_with_poly_data(loader, loader_run, context) }
}

// Waits for running jobs, and discards pending ones.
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

// Afterwards no thread accesses memory of this owner, until a new job is enqueued.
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

// Index of the next pending job, or -1. Call it with the mutex locked.
@(private="file")
next_job :: proc(loader: ^Loader) -> int {
	for job, i in loader.jobs { if !job.slow { return i } }
	return 0 if len(loader.jobs) > 0 && loader.slow < LOADER_THREADS - 1 else -1
}

@(private="file")
loader_run :: proc(loader: ^Loader) {
	for {
		job: Job
		{
			sync.guard(&loader.mutex)
			next := next_job(loader)
			for next < 0 && !loader.quit {
				sync.cond_wait(&loader.wake, &loader.mutex)
				next = next_job(loader)
			}
			if loader.quit { return }
			job = loader.jobs[next]
			ordered_remove(&loader.jobs, next)
			if job.slow { loader.slow += 1 }
			append(&loader.running, job.owner)
		}
		job.run(job.owner, job.index)
		free_all(context.temp_allocator)
		{
			sync.guard(&loader.mutex)
			i, _ := slice.linear_search(loader.running[:], job.owner)
			unordered_remove(&loader.running, i)
			if job.slow { loader.slow -= 1 }
		}
		sync.cond_broadcast(&loader.done)
	}
}
