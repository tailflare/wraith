//! A test plugin using only its generated code. Logs when it starts, draws and stops, and from a task.

use core::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::OnceLock;
use skry::{Own, Ownable, OwnedInterface};
use wraith::Wraith::{Api, BindOptions, Cpu, Detour, Device_Value, DrawUi, Frame, HookOptions, InputEvent, InputTo, InputWhat_Value, Level, ManagedError, MidHookOptions, PatchOptions, PluginMainInterface, Present, Render, Renderer, RendererInterface, StartError, When, WindowShape};
use wraith_tests_plugins::Example;
use wraith_ui::Wraith::Ui::{Control_Value, Key};

static WRAITH: OnceLock<Api> = OnceLock::new();

fn wraith() -> Api {
    *WRAITH.get().expect("started")
}

/// Leaves it for unloading to clean up.
fn left<T: Ownable>(x: Option<Own<T>>) -> bool {
    x.map(Own::release).is_some()
}

struct Fake;

static mut HOOKED: core::mem::MaybeUninit<Detour<Example::Get>> = core::mem::MaybeUninit::uninit();
static mut LEFT: core::mem::MaybeUninit<Detour<Example::Get>> = core::mem::MaybeUninit::uninit();

/// A detour given its hook, whose original it calls.
fn two_more(of: *mut Detour<Example::Get>) -> Example::Get {
    Example::Get::boxed(move || unsafe { ((*of).original)() } + 2)
}

impl Fake {
    /// Tests that `At` locations are found, by name too, or missing.
    fn found(wraith: Api) -> bool {
        wraith.addresses().add("Example.named", "kernel32.dll!GetCurrentProcessId");
        Example::process() != 0 && Example::again() == Example::process() && Example::nowhere().is_null() && Example::heal(core::ptr::null_mut(), 1.0) == Err(ManagedError::NotRunning)
    }

    /// Leaves its context and bindings for unloading to clean up.
    fn bind(wraith: Api) -> Option<()> {
        let context = wraith.input().context(false)?;
        let heard = move |event: InputEvent| {
            if let Some(InputWhat_Value::press(control)) = event.what.get() {
                let right = matches!(control.get(), Some(Control_Value::key(key)) if key == Key::f8) && event.to == InputTo::binding;
                wraith.log().write(Level::info, if right { "pressed" } else { "pressed wrong" });
            }
        };
        left(context.bindKey::<Example::Look>("key", BindOptions::default(), heard).ok());
        context.enable(true);
        left(Some(context));
        Some(())
    }

    /// A window, hidden. One's left for its unloading to end.
    fn opened(wraith: Api) -> bool {
        let windows = wraith.windows();
        let mut shape = WindowShape { decorated: false, ..Default::default() };
        shape.rect.width = 300;
        shape.rect.height = 200;
        left(windows.create(shape));
        let Some(window) = windows.create(shape) else { return false };
        window.rect().width == 300 && !windows.monitors().is_empty()
    }

    /// Tests that settings start with their defaults, then change and notify. Resets them, as other plugins depend on it.
    fn saves(wraith: Api) -> bool {
        static HEARD: AtomicBool = AtomicBool::new(false);
        let look = wraith.settings().of::<Example::Look>();
        let mut now: Example::Look = unsafe { core::mem::zeroed() };
        look.get(&mut now);
        if now.scale != 1.5 || now.title.len != 5 {
            return false;
        }
        HEARD.store(false, Ordering::Release);
        let heard = |now: *const Example::Look| HEARD.store(unsafe { (*now).scale == 2.5 && (*now).title.len == 6 }, Ordering::Release);
        let Some(_heard) = look.changed(heard) else { return false };
        now.scale = 2.5;
        now.title = "second".into();
        look.set(&now);
        for _ in 0..5000 {
            if HEARD.load(Ordering::Acquire) {
                break;
            }
            wraith.tasks().sleepSync(1_000_000);
        }
        look.get(&mut now);
        let right = HEARD.load(Ordering::Acquire) && now.scale == 2.5;
        now.scale = 1.5;
        now.title = "first".into();
        look.set(&now);
        right
    }

    /// Writes a function, then patches and hooks it.
    fn change(wraith: Api) -> Option<bool> {
        let code = wraith.code();
        let at = code.alloc(64, 0).ok()?;
        let bytes = code.assemble("mov eax, 1\nret", at).ok()?;
        wraith.memory().write(at, bytes).ok()?;
        let function: unsafe extern "C" fn() -> u32 = unsafe { core::mem::transmute(at) };
        let written = at as *mut u8;
        let expecting = PatchOptions { expect: "mov eax, 1".into(), ..Default::default() };
        let patch = code.patchAsm(written, "mov eax, 2", expecting).ok()?;
        if unsafe { function() } != 2 {
            return None;
        }
        drop(patch);

        // In place of `mov eax, 1`
        let forty = |cpu: *mut Cpu| unsafe {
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
        let mid = hooks.mid(written, forty, MidHookOptions { replace: 5, ..Default::default() }).ok()?;
        let hooked = (&raw mut HOOKED).cast::<Detour<Example::Get>>();
        hooks.add(Some(function), two_more(hooked), hooked, HookOptions::default()).ok()?;
        let right = unsafe { function() } == 42;
        unsafe { (*hooked).hook.drop() };
        drop(mid);
        // Left for its unloading to take out
        let left = (&raw mut LEFT).cast::<Detour<Example::Get>>();
        Some(right && hooks.add(Some(function), two_more(left), left, HookOptions::default()).is_ok())
    }

    /// A task: waits, then uses some memory, timed.
    fn work(wraith: Api) {
        let scope = wraith.scope("work");
        let entered = scope.enter();
        let heap = wraith.heap();
        let memory = heap.alloc(64, 16, 0);
        if !memory.is_null() && wraith.tasks().sleepSync(1_000_000) {
            let changed = Fake::found(wraith) && Fake::saves(wraith) && Fake::opened(wraith) && Fake::change(wraith).unwrap_or(false);
            wraith.log().write(Level::info, if changed { "worked" } else { "couldn't change code" });
        }
        if !memory.is_null() {
            heap.free(memory, 64, 16, 0);
        }
        scope.leave(entered);
    }
}

impl PluginMainInterface for Fake {
    async fn start(&self, wraith: Api) -> Result<(), StartError> {
        let _ = WRAITH.set(wraith);
        wraith.log().write(Level::info, "started");
        left(wraith.graphics().render(Renderer::from(&DRAWING)));
        left(wraith.phases().after::<DrawUi>(|| DRAWING.draw()));
        if Fake::bind(wraith).is_none() {
            wraith.log().write(Level::err, "couldn't bind F8");
        }
        if let Some(group) = wraith.tasks().group() {
            group.start(move || Fake::work(wraith));
            group.waitSync();
        }
        Ok(())
    }

    async fn stop(&self) {
        wraith().log().write(Level::info, "stopped");
    }
}

struct Drawing {
    drew: AtomicBool,
    hopped: AtomicBool,
}

impl Drawing {
    fn say(&self, text: &str) {
        wraith().log().write(Level::info, text);
    }

    /// D3D11's, or Vulkan's with the swapchain the tests give it.
    fn known(frame: &Frame) -> bool {
        match frame.device.get() {
            Some(Device_Value::d3d11(_)) => frame.size.width != 0,
            Some(Device_Value::vulkan(v)) => v.swapchain == 7 << 32 && v.copyable,
            _ => false,
        }
    }

    /// Has work run in two phases of a frame, then carries on on its worker.
    fn hop(wraith: Api) {
        let tasks = wraith.tasks();
        static TIMES: AtomicU32 = AtomicU32::new(0);
        TIMES.store(0, Ordering::Release);
        let in_phase = move || {
            if wraith.phases().isOn::<Render>() && !wraith.tasks().isOnWorker() {
                TIMES.fetch_add(1, Ordering::AcqRel);
            }
        };
        if tasks.withinSync::<DrawUi>(When::before, in_phase).is_err() {
            return;
        }
        if tasks.withinSync::<Present>(When::after, in_phase).is_err() {
            return;
        }
        let right = TIMES.load(Ordering::Acquire) == 2 && tasks.isOnWorker();
        wraith.log().write(Level::info, if right { "hopped" } else { "hopped wrong" });
    }

    /// On the game's frames, once for each device, then hops from one with none.
    fn draw(&self) {
        let wraith = wraith();
        if self.drew.load(Ordering::Acquire) {
            if self.hopped.load(Ordering::Acquire) || wraith.graphics().frame().is_some() {
                return;
            }
            self.hopped.store(true, Ordering::Release);
            wraith.tasks().spawn(move || Self::hop(wraith));
            return;
        }
        self.drew.store(true, Ordering::Release);
        let right = wraith.graphics().frame().is_some_and(|f| Self::known(&f)) && wraith.phases().isOn::<Render>();
        self.say(if right { "drew" } else { "drew wrong" });
    }
}

impl RendererInterface for Drawing {
    fn attach(&self, frame: Frame) {
        self.drew.store(false, Ordering::Release);
        self.say(if Self::known(&frame) { "attached" } else { "attached wrong" });
    }

    fn resizing(&self) {}

    fn detach(&self) {
        self.say("detached");
    }
}

impl OwnedInterface for Drawing {
    fn drop(&self) {}
}

static FAKE: Fake = Fake;
static DRAWING: Drawing = Drawing { drew: AtomicBool::new(false), hopped: AtomicBool::new(false) };

wraith::entry!(FAKE);
