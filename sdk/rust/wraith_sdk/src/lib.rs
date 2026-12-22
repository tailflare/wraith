//! Copied by `wraith sdk`. A Rust plugin's heap and locks, counted for it.
//!
//!     static PLUGIN: Example = Example;
//!     wraith_sdk::entry!(PLUGIN);

#![no_std]

use core::alloc::{GlobalAlloc, Layout};
use core::cell::UnsafeCell;
use core::future::Future;
use core::sync::atomic::{AtomicBool, Ordering};
pub use wraith;
use wraith::Wraith::{Api, Heap, Lock, PluginMainInterface, StartError, Tasks};

/// The plugin's heap and tasks, set once as it starts.
struct Started {
    set: AtomicBool,
    heap: UnsafeCell<Heap>,
    tasks: UnsafeCell<Tasks>,
}

unsafe impl Sync for Started {}

static STARTED: Started = Started {
    set: AtomicBool::new(false),
    heap: UnsafeCell::new(Heap::NULL),
    tasks: UnsafeCell::new(Tasks::NULL),
};

/// Points the heap and locks at the plugin's. `entry!` calls it before `start`.
pub fn start(api: Api) {
    if STARTED.set.load(Ordering::Acquire) {
        return;
    }
    unsafe {
        *STARTED.heap.get() = api.heap();
        *STARTED.tasks.get() = api.tasks();
    }
    STARTED.set.store(true, Ordering::Release);
}

fn heap() -> Option<Heap> {
    STARTED
        .set
        .load(Ordering::Acquire)
        .then(|| unsafe { *STARTED.heap.get() })
}

fn tasks() -> Tasks {
    assert!(
        STARTED.set.load(Ordering::Acquire),
        "a lock was taken before the plugin started"
    );
    unsafe { *STARTED.tasks.get() }
}

/// Every allocation, through the plugin's `Heap`. One before it starts fails.
pub struct PluginHeap;

#[global_allocator]
static ALLOCATOR: PluginHeap = PluginHeap;

unsafe impl GlobalAlloc for PluginHeap {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        match heap() {
            Some(h) => h.alloc(layout.size(), layout.align(), 0).cast(),
            None => core::ptr::null_mut(),
        }
    }

    unsafe fn dealloc(&self, memory: *mut u8, layout: Layout) {
        if let Some(h) = heap() {
            h.free(memory.cast(), layout.size(), layout.align(), 0);
        }
    }

    unsafe fn realloc(&self, memory: *mut u8, layout: Layout, to: usize) -> *mut u8 {
        let Some(h) = heap() else {
            return core::ptr::null_mut();
        };
        let moved = h.remap(memory.cast(), layout.size(), layout.align(), to, 0);
        if !moved.is_null() {
            return moved.cast();
        }
        let copy: *mut u8 = h.alloc(to, layout.align(), 0).cast();
        if !copy.is_null() {
            unsafe { core::ptr::copy_nonoverlapping(memory, copy, layout.size().min(to)) };
            h.free(memory.cast(), layout.size(), layout.align(), 0);
        }
        copy
    }
}

/// A lock over `Tasks.lock`, which suspends a task while another has it.
pub struct RawLock(UnsafeCell<Lock>);

unsafe impl Sync for RawLock {}

unsafe impl lock_api::RawMutex for RawLock {
    const INIT: RawLock = RawLock(UnsafeCell::new(Lock { state: 0 }));

    // Any thread can unlock it
    type GuardMarker = lock_api::GuardSend;

    fn lock(&self) {
        tasks().lockSync(self.0.get(), false);
    }

    fn try_lock(&self) -> bool {
        tasks().tryLock(self.0.get())
    }

    unsafe fn unlock(&self) {
        tasks().unlock(self.0.get());
    }
}

pub type Mutex<T> = lock_api::Mutex<RawLock, T>;
pub type MutexGuard<'a, T> = lock_api::MutexGuard<'a, RawLock, T>;

/// A plugin, started with the heap and locks pointed at its own.
#[repr(transparent)]
pub struct Plugin<T>(T);

impl<T> Plugin<T> {
    pub fn of(x: &'static T) -> &'static Plugin<T> {
        unsafe { &*(x as *const T as *const Plugin<T>) }
    }
}

impl<T: PluginMainInterface> PluginMainInterface for Plugin<T> {
    fn start(&self, wraith: Api) -> impl Future<Output = Result<(), StartError>> {
        start(wraith);
        self.0.start(wraith)
    }

    fn stop(&self) -> impl Future<Output = ()> {
        self.0.stop()
    }
}

/// Exports `x`, a static implementing `PluginMainInterface`, as Wraith's plugin.
#[macro_export]
macro_rules! entry {
    ($x:expr) => {
        $crate::wraith::entry!(*$crate::Plugin::of(&$x));
    };
}
