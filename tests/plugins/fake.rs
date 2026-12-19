//! A test plugin using only its generated code. Logs when it starts, draws and stops, and from a task.

use core::ffi::c_void;
use core::sync::atomic::{AtomicBool, Ordering};
use wraith_tests_plugins::Example;
use wraith_ui::Wraith::Ui::{Control_Value, Key};
use skry::{Done, Done_Impl, Promise, Promise_Impl};
use wraith::Wraith::{
    Api, BindOptions, Cpu, Device_Value, DrawUi, Frame, HookOptions, InputEvent, InputTo, InputWhat_Value, Level, ManagedError, MemoryError, MidHookOptions, PatchOptions, PhaseError, PluginMain, PluginMain_Impl, Present, Render, Renderer, Renderer_Impl, StartError, When, WindowShape,
};

struct Fake {
    wraith: Api,
}

static mut ORIGINAL: usize = 0;
static mut ORIGINAL_LAST: usize = 0;

extern "C" fn two_more() -> u32 {
    let original: extern "C" fn() -> u32 = unsafe { core::mem::transmute(ORIGINAL) };
    original() + 2
}

impl Fake {
    /// Tests that `At` locations are found, by name too, or missing.
    unsafe fn found(wraith: Api) -> bool {
        unsafe {
            wraith.addresses().add("Example.named".into(), "kernel32.dll!GetCurrentProcessId".into());
            Example::process() != 0 && Example::again() == Example::process() && Example::nowhere().is_null() && Example::heal(core::ptr::null_mut(), 1.0).error == ManagedError::NotRunning
        }
    }

    /// Leaves its context and bindings for unloading to clean up.
    unsafe fn bind(wraith: Api) -> Option<()> {
        unsafe {
            let input = wraith.input();
            let context = input.context(false);
            let heard = Box::into_raw(Box::new(move |event: InputEvent| {
                if let Some(InputWhat_Value::press(control)) = event.what.get() {
                    let right = matches!(control.get(), Some(Control_Value::key(key)) if key == Key::f8) && event.to == InputTo::binding;
                    wraith.log().write(Level::info, if right { "pressed" } else { "pressed wrong" }.into());
                }
            }));
            let heard = skry::Fn::<unsafe extern "C" fn(*mut c_void, InputEvent)>::to(heard);
            context.bindKey("Example.Look.key".into(), BindOptions::default(), heard).get().ok()?;
            context.enable(true);
            Some(())
        }
    }

    /// A window, hidden. One's left for its unloading to end.
    unsafe fn opened(wraith: Api) -> bool {
        unsafe {
            let windows = wraith.windows();
            let mut shape = WindowShape { decorated: false, ..Default::default() };
            shape.rect.width = 300;
            shape.rect.height = 200;
            windows.create(shape);
            let window = windows.create(shape);
            if window.table.is_null() {
                return false;
            }
            let right = window.rect().width == 300 && windows.monitors().len != 0;
            window.drop();
            right
        }
    }

    /// Tests that settings start with their defaults, then change and notify. Resets them, as other plugins depend on it.
    unsafe fn saves(wraith: Api) -> bool {
        static HEARD: AtomicBool = AtomicBool::new(false);
        unsafe {
            let look = wraith.settings().of::<Example::Look>();
            let mut now: Example::Look = std::mem::zeroed();
            look.get(&mut now);
            if now.scale != 1.5 || now.title.len != 5 {
                return false;
            }
            HEARD.store(false, Ordering::Release);
            let heard = Box::into_raw(Box::new(|now: *const Example::Look| HEARD.store((*now).scale == 2.5 && (*now).title.len == 6, Ordering::Release)));
            let heard = skry::Fn::<unsafe extern "C" fn(*mut c_void, *const Example::Look)>::to(heard);
            if look.changed(heard).table.is_null() {
                return false;
            }
            now.scale = 2.5;
            now.title = "second".into();
            look.set(&now);
            for _ in 0..5000 {
                if HEARD.load(Ordering::Acquire) {
                    break;
                }
                wraith.tasks().sleep(1_000_000);
            }
            look.get(&mut now);
            let right = HEARD.load(Ordering::Acquire) && now.scale == 2.5;
            now.scale = 1.5;
            now.title = "first".into();
            look.set(&now);
            right
        }
    }

    /// Writes a function, then patches and hooks it.
    unsafe fn change(wraith: Api) -> Option<bool> {
        unsafe {
            let code = wraith.code();
            let at = code.alloc(64, 0).get().ok()?;
            let bytes = code.assemble("mov eax, 1\nret".into(), at).get().ok()?;
            if wraith.memory().write(at, bytes) != MemoryError::default() {
                return None;
            }
            let function: extern "C" fn() -> u32 = core::mem::transmute(at);
            let expecting = PatchOptions { expect: "mov eax, 1".into(), ..Default::default() };
            let patch = code.patch(at, "mov eax, 2".into(), expecting).get().ok()?;
            if function() != 2 {
                return None;
            }
            patch.drop();

            // In place of `mov eax, 1`
            let mut forty = |cpu: *mut Cpu| {
                #[cfg(target_arch = "x86_64")]
                {
                    (*cpu).rax = 40;
                }
                #[cfg(target_arch = "x86")]
                {
                    (*cpu).eax = 40;
                }
            };
            let hooks = wraith.hooks();
            let callback = skry::Fn::<unsafe extern "C" fn(*mut c_void, *mut Cpu)>::to(&raw mut forty);
            let mid = hooks.mid(at, callback, MidHookOptions { replace: 5, ..Default::default() }).get().ok()?;
            let detour = two_more as extern "C" fn() -> u32 as usize;
            let hook = hooks.add(at, detour, HookOptions { original: &raw mut ORIGINAL, ..Default::default() }).get().ok()?;
            let right = function() == 42;
            hook.drop();
            mid.drop();
            // Left for its unloading to take out
            hooks.add(at, detour, HookOptions { original: &raw mut ORIGINAL_LAST, ..Default::default() }).get().ok()?;
            Some(right)
        }
    }

    /// A task: waits, then uses some memory, timed.
    unsafe fn work(wraith: Api) {
        unsafe {
            let scope = wraith.scope("work".into());
            let entered = scope.enter();
            let heap = wraith.heap();
            let memory = heap.alloc(64, 16);
            if !memory.is_null() && wraith.tasks().sleep(1_000_000) {
                let changed = Fake::found(wraith) && Fake::saves(wraith) && Fake::opened(wraith) && Fake::change(wraith).unwrap_or(false);
                wraith.log().write(Level::info, if changed { "worked" } else { "couldn't change code" }.into());
            }
            if !memory.is_null() {
                heap.free(memory, 64, 16);
            }
            scope.leave(entered);
        }
    }
}

impl PluginMain_Impl for Fake {
    fn apiLevel(&mut self) -> u32 {
        wraith::Wraith::api_level
    }

    fn start(&mut self, wraith: Api) -> Promise<StartError> {
        self.wraith = wraith;
        unsafe { wraith.log().write(Level::info, "started".into()) };
        unsafe {
            (*(&raw mut DRAWING)).wraith = wraith;
            wraith.graphics().render(Renderer::from(&raw mut DRAWING));
            let draw = Box::into_raw(Box::new(|| (*(&raw mut DRAWING)).draw()));
            let draw = skry::Fn::<unsafe extern "C" fn(*mut c_void)>::to(draw);
            wraith.phases().after::<DrawUi>(draw);
            if Fake::bind(wraith).is_none() {
                wraith.log().write(Level::err, "couldn't bind F8".into());
            }
        }
        let mut work = || unsafe { Fake::work(wraith) };
        unsafe {
            let group = wraith.tasks().group();
            group.start(skry::Fn::<unsafe extern "C" fn(*mut c_void)>::to(&raw mut work));
            group.wait();
            group.drop();
        }
        Promise::from(&raw mut STARTED)
    }

    fn stop(&mut self) -> Done {
        unsafe { self.wraith.log().write(Level::info, "stopped".into()) };
        Done::from(&raw mut STOPPED)
    }
}

struct Drawing {
    wraith: Api,
    drew: bool,
    hopped: bool,
}

impl Drawing {
    fn say(&self, text: &'static str) {
        unsafe { self.wraith.log().write(Level::info, text.into()) };
    }

    /// D3D11's, or Vulkan's with the swapchain the tests give it.
    fn known(frame: &Frame) -> bool {
        match frame.device.get() {
            Some(Device_Value::d3d11(_)) => frame.size.width != 0,
            Some(Device_Value::vulkan(v)) => v.swapchain == 7 << 32 && v.copyable,
            _ => false,
        }
    }

    /// Moves with its task: to two phases of a frame, then back to a worker.
    unsafe fn hop(wraith: Api) {
        unsafe {
            let phases = wraith.phases();
            let tasks = wraith.tasks();
            if tasks.toPhase::<DrawUi>(When::before) != PhaseError::default() {
                return;
            }
            let before = phases.isOn::<Render>() && !tasks.isOnWorker();
            if tasks.toPhase::<Present>(When::after) != PhaseError::default() {
                return;
            }
            let after = phases.isOn::<Render>();
            if tasks.toWorker() != PhaseError::default() {
                return;
            }
            let right = before && after && tasks.isOnWorker();
            wraith.log().write(Level::info, if right { "hopped" } else { "hopped wrong" }.into());
        }
    }

    /// On the game's frames, once for each device, then hops from one with none.
    unsafe fn draw(&mut self) {
        if self.drew {
            if self.hopped || unsafe { self.wraith.graphics().frame() }.get().is_some() {
                return;
            }
            self.hopped = true;
            let wraith = self.wraith;
            let hop = Box::into_raw(Box::new(move || unsafe { Self::hop(wraith) }));
            unsafe { wraith.tasks().spawn(skry::Fn::<unsafe extern "C" fn(*mut c_void)>::to(hop)) };
            return;
        }
        self.drew = true;
        let frame = unsafe { self.wraith.graphics().frame() }.get();
        let right = frame.is_some_and(|f| Self::known(&f)) && unsafe { self.wraith.phases().isOn::<Render>() };
        self.say(if right { "drew" } else { "drew wrong" });
    }
}

impl Renderer_Impl for Drawing {
    fn attach(&mut self, frame: Frame) {
        self.drew = false;
        self.say(if Self::known(&frame) { "attached" } else { "attached wrong" });
    }

    fn resizing(&mut self) {}

    fn detach(&mut self) {
        self.say("detached");
    }
}

impl skry::Owned_Impl for Drawing {
    fn drop(&mut self) {}
}

/// Done already, with no error.
struct Started;

impl Promise_Impl<StartError> for Started {
    fn settled(&mut self) -> bool {
        true
    }

    fn take(&mut self, out: *mut StartError) -> skry::Failure {
        unsafe { out.write(StartError(0)) };
        skry::Failure(0)
    }

    fn then(&mut self, task: skry::Fn<unsafe extern "C" fn(*mut c_void)>, _: skry::Queue) {
        unsafe {
            task.call();
            task.drop();
        }
    }

    fn cancel(&mut self) -> bool {
        true
    }
}

impl skry::Owned_Impl for Started {
    fn drop(&mut self) {}
}

/// Finished already.
struct Stopped;

impl Done_Impl for Stopped {
    fn settled(&mut self) -> bool {
        true
    }

    fn take(&mut self) -> skry::Failure {
        skry::Failure(0)
    }

    fn then(&mut self, task: skry::Fn<unsafe extern "C" fn(*mut c_void)>, _: skry::Queue) {
        unsafe {
            task.call();
            task.drop();
        }
    }

    fn cancel(&mut self) -> bool {
        true
    }
}

impl skry::Owned_Impl for Stopped {
    fn drop(&mut self) {}
}

static mut FAKE: Fake = Fake { wraith: Api::NULL };
static mut DRAWING: Drawing = Drawing { wraith: Api::NULL, drew: false, hopped: false };
static mut STARTED: Started = Started;
static mut STOPPED: Stopped = Stopped;

#[unsafe(no_mangle)]
pub extern "C" fn wraith_plugin() -> PluginMain {
    PluginMain::from(&raw mut FAKE)
}

const _: wraith::Wraith::Entry = wraith_plugin;
