// A test plugin using only its generated code. Logs when it starts, draws and stops, and from a task.

#include <atomic>
#include <type_traits>

#include "wraith_tests_plugins.hpp"
#include "wraith.hpp"

// Done already, with no error.
struct Started {
    bool settled() { return true; }
    Skry::Failure take(Wraith::StartError *out) {
        *out = Wraith::StartError{};
        return Skry::Failure{};
    }
    void then(Skry::Fn<void (*)(void *)> task, Skry::Queue) {
        task();
        task.drop();
    }
    bool cancel() { return true; }
    void drop() {}
};

// Finished already.
struct Stopped {
    bool settled() { return true; }
    Skry::Failure take() { return Skry::Failure{}; }
    void then(Skry::Fn<void (*)(void *)> task, Skry::Queue) {
        task();
        task.drop();
    }
    bool cancel() { return true; }
    void drop() {}
};

static Started started;
static Stopped stopped;

using Example::Get;
static Wraith::Detour<Get> hooked, left;

// A detour given its hook
struct TwoMore {
    Wraith::Detour<Get> *of;
    uint32_t operator()() { return of->original() + 2; }
};
static TwoMore hooked_more{ &hooked }, left_more{ &left };

struct Fake : Wraith::PluginMain::Interface {
    Wraith::Api wraith{};
    bool drew = false;
    bool hopped = false;

    void say(const char *text) { wraith.log().write(Wraith::Level::info, text); }

    // D3D11's, or Vulkan's with the swapchain the tests give it.
    static bool known(const Wraith::Frame &frame) {
        if (auto v = frame.device.as_vulkan()) return v->swapchain == 7ull << 32 && v->copyable;
        return frame.device.as_d3d11() && frame.size.width != 0;
    }

    // Its `Wraith::Renderer`.
    void attach(Wraith::Frame frame) {
        drew = false;
        say(known(frame) ? "attached" : "attached wrong");
    }
    void resizing() {}
    void detach() { say("detached"); }
    void drop() {}

    // Moves with its task: to two phases of a frame, then back to a worker.
    void hop() {
        auto phases = wraith.phases();
        auto tasks = wraith.tasks();
        if (!tasks.toPhaseSync<Wraith::DrawUi>(Wraith::When::before)) return;
        bool before = phases.isOn<Wraith::Render>() && !tasks.isOnWorker();
        if (!tasks.toPhaseSync<Wraith::Present>(Wraith::When::after)) return;
        bool after = phases.isOn<Wraith::Render>();
        if (!tasks.toWorkerSync()) return;
        say(before && after && tasks.isOnWorker() ? "hopped" : "hopped wrong");
    }

    // On the game's frames, once for each device, then hops from one with none.
    void draw() {
        if (drew) {
            if (hopped || wraith.graphics().frame()) return;
            hopped = true;
            wraith.tasks().spawn([this] { hop(); });
            return;
        }
        drew = true;
        auto frame = wraith.graphics().frame();
        say(frame && known(*frame) && wraith.phases().isOn<Wraith::Render>() ? "drew" : "drew wrong");
    }

    // Leaves its context and bindings for unloading to clean up.
    bool bind() {
        auto input = wraith.input();
        auto context = input.context(false).release();
        auto heard = [this](Wraith::InputEvent event) {
            auto control = event.what.as_press();
            if (!control) return;
            auto key = control->as_key();
            say(key && *key == Wraith::Ui::Key::f8 && event.to == Wraith::InputTo::binding ? "pressed" : "pressed wrong");
        };
        auto binding = context.bindKey<Example::Look>("key", {}, heard);
        if (!binding) return false;
        binding->release();
        context.enable(true);
        return true;
    }

    // A window, hidden. One's left for its unloading to end.
    bool opened() {
        auto windows = wraith.windows();
        Wraith::WindowShape shape;
        shape.rect.width = 300;
        shape.rect.height = 200;
        shape.decorated = false;
        windows.create(shape).release();
        auto window = windows.create(shape);
        return window && window->rect().width == 300 && !windows.monitors().empty();
    }

    // Tests that `At` locations are found, by name too, or missing.
    bool found() {
        wraith.addresses().add("Example.named", "kernel32.dll!GetCurrentProcessId");
        return Example::process() != 0 && Example::again() == Example::process() && !Example::nowhere() && Example::heal(nullptr, 1).error == Wraith::ManagedError::NotRunning;
    }

    // Tests that settings start with their defaults, then change and notify. Resets them, as other plugins depend on it.
    bool saves() {
        auto look = wraith.settings().of<Example::Look>();
        Example::Look now;
        now = look.get();
        if (now.scale != 1.5f || now.title.len != 5) return false;
        static std::atomic<bool> heard;
        heard = false;
        static auto changed = [](const Example::Look *now) { heard = now->scale == 2.5f && now->title.len == 6; };
        auto listening = look.changed(changed);
        if (!listening) return false;
        now.scale = 2.5f;
        now.title = "second";
        look.set(now);
        for (int i = 0; i < 5000 && !heard; i++) wraith.tasks().sleepSync(1000000);
        now = look.get();
        bool right = heard && now.scale == 2.5f;
        now.scale = 1.5f;
        now.title = "first";
        look.set(now);
        return right;
    }

    // Writes a function, then patches and hooks it.
    bool change() {
        auto code = wraith.code();
        auto room = code.alloc(64, 0);
        if (!room) return false;
        size_t at = *room;
        auto bytes = code.assemble("mov eax, 1\nret", at);
        if (!bytes || !wraith.memory().write(at, *bytes)) return false;
        auto function = reinterpret_cast<Get *>(at);
        auto written = reinterpret_cast<uint8_t *>(at);

        Wraith::PatchOptions expecting;
        expecting.expect = "mov eax, 1";
        auto patch = code.patchAsm(written, "mov eax, 2", expecting);
        if (!patch || function() != 2) return false;
        patch->reset();

        // In place of `mov eax, 1`
        auto forty = [](Wraith::Cpu *cpu) {
#if defined(_WIN64)
            cpu->rax = 40;
#else
            cpu->eax = 40;
#endif
        };
        auto hooks = wraith.hooks();
        Wraith::MidHookOptions replacing;
        replacing.replace = 5;
        auto mid = hooks.mid(written, forty, replacing);
        auto hook = hooks.add(function, Skry::FnOf<Get>::to(&hooked_more), &hooked, Wraith::HookOptions{});
        if (!mid || !hook) return false;
        bool right = function() == 42;
        hooked.hook.drop();
        mid->reset();
        // Left for its unloading to take out
        return right && hooks.add(function, Skry::FnOf<Get>::to(&left_more), &left, Wraith::HookOptions{});
    }

    // A task: waits, then uses some memory, timed.
    void work() {
        auto scope = wraith.scope("work");
        auto entered = scope.enter();
        auto heap = wraith.heap();
        void *memory = heap.alloc(64, 16, 0);
        if (memory && wraith.tasks().sleepSync(1000000)) wraith.log().write(Wraith::Level::info, found() && saves() && opened() && change() ? "worked" : "couldn't change code");
        if (memory) heap.free(memory, 64, 16, 0);
        scope.leave(entered);
    }

    Skry::Promise<Wraith::StartError> start(Wraith::Api w) override {
        wraith = w;
        wraith.log().write(Wraith::Level::info, "started");
        wraith.graphics().render(Wraith::Renderer::from(this)).release();
        wraith.phases().after<Wraith::DrawUi>([this] { draw(); }).release();
        if (!bind()) say("couldn't bind F8");
        auto group = wraith.tasks().group();
        group->start([this] { work(); });
        group->waitSync();
        group.reset();
        return Skry::Promise<Wraith::StartError>::from(&started);
    }

    Skry::Done stop() override {
        wraith.log().write(Wraith::Level::info, "stopped");
        return Skry::Done::from(&stopped);
    }
};

static Fake fake;

WRAITH_ENTRY(fake);
