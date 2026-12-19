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

static size_t original;
static size_t original_last;

static uint32_t two_more() { return reinterpret_cast<uint32_t (*)()>(original)() + 2; }

struct Fake {
    Wraith::Api wraith{};
    bool drew = false;
    bool hopped = false;

    void say(const char *text) { wraith.log().write(Wraith::Level::info, Skry::String::from(text)); }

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
        if (tasks.toPhase<Wraith::DrawUi>(Wraith::When::before) != Wraith::PhaseError{}) return;
        bool before = phases.isOn<Wraith::Render>() && !tasks.isOnWorker();
        if (tasks.toPhase<Wraith::Present>(Wraith::When::after) != Wraith::PhaseError{}) return;
        bool after = phases.isOn<Wraith::Render>();
        if (tasks.toWorker() != Wraith::PhaseError{}) return;
        say(before && after && tasks.isOnWorker() ? "hopped" : "hopped wrong");
    }

    // On the game's frames, once for each device, then hops from one with none.
    void draw() {
        if (drew) {
            if (hopped || wraith.graphics().frame()) return;
            hopped = true;
            static auto hopping = [this] { hop(); };
            wraith.tasks().spawn(Skry::Fn<void (*)(void *)>::to(&hopping));
            return;
        }
        drew = true;
        auto frame = wraith.graphics().frame();
        say(frame && known(*frame) && wraith.phases().isOn<Wraith::Render>() ? "drew" : "drew wrong");
    }

    // Leaves its context and bindings for unloading to clean up.
    bool bind() {
        auto input = wraith.input();
        auto context = input.context(false);
        static auto heard = [this](Wraith::InputEvent event) {
            auto control = event.what.as_press();
            if (!control) return;
            auto key = control->as_key();
            say(key && *key == Wraith::Ui::Key::f8 && event.to == Wraith::InputTo::binding ? "pressed" : "pressed wrong");
        };
        if (!context.bindKey(Skry::String::from("Example.Look.key"), {}, Skry::Fn<void (*)(void *, Wraith::InputEvent)>::to(&heard)).ok()) return false;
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
        windows.create(shape);
        auto window = windows.create(shape);
        if (!window.table) return false;
        bool right = window.rect().width == 300 && windows.monitors().len != 0;
        window.drop();
        return right;
    }

    // Tests that `At` locations are found, by name too, or missing.
    bool found() {
        wraith.addresses().add(Skry::String::from("Example.named"), Skry::String::from("kernel32.dll!GetCurrentProcessId"));
        return Example::process() != 0 && Example::again() == Example::process() && !Example::nowhere() && Example::heal(nullptr, 1).error == Wraith::ManagedError::NotRunning;
    }

    // Tests that settings start with their defaults, then change and notify. Resets them, as other plugins depend on it.
    bool saves() {
        auto look = wraith.settings().of<Example::Look>();
        Example::Look now;
        look.get(&now);
        if (now.scale != 1.5f || now.title.len != 5) return false;
        static std::atomic<bool> heard;
        heard = false;
        static auto changed = [](const Example::Look *now) { heard = now->scale == 2.5f && now->title.len == 6; };
        if (!look.changed(Skry::Fn<void (*)(void *, const Example::Look *)>::to(&changed)).table) return false;
        now.scale = 2.5f;
        now.title = Skry::String::from("second");
        look.set(&now);
        for (int i = 0; i < 5000 && !heard; i++) wraith.tasks().sleep(1000000);
        look.get(&now);
        bool right = heard && now.scale == 2.5f;
        now.scale = 1.5f;
        now.title = Skry::String::from("first");
        look.set(&now);
        return right;
    }

    // Writes a function, then patches and hooks it.
    bool change() {
        auto code = wraith.code();
        auto room = code.alloc(64, 0);
        if (!room) return false;
        size_t at = room.value;
        auto bytes = code.assemble(Skry::String::from("mov eax, 1\nret"), at);
        if (!bytes || wraith.memory().write(at, bytes.value) != Wraith::MemoryError{}) return false;
        auto function = reinterpret_cast<uint32_t (*)()>(at);

        Wraith::PatchOptions expecting;
        expecting.expect = Skry::String::from("mov eax, 1");
        auto patch = code.patch(at, Skry::String::from("mov eax, 2"), expecting);
        if (!patch || function() != 2) return false;
        patch.value.drop();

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
        auto mid = hooks.mid(at, Skry::Fn<void (*)(void *, Wraith::Cpu *)>::to(&forty), replacing);
        Wraith::HookOptions options;
        options.original = &original;
        auto hook = hooks.add(at, reinterpret_cast<size_t>(&two_more), options);
        if (!mid || !hook) return false;
        bool right = function() == 42;
        hook.value.drop();
        mid.value.drop();
        // Left for its unloading to take out
        options.original = &original_last;
        return right && hooks.add(at, reinterpret_cast<size_t>(&two_more), options).ok();
    }

    // A task: waits, then uses some memory, timed.
    void work() {
        auto scope = wraith.scope(Skry::String::from("work"));
        auto entered = scope.enter();
        auto heap = wraith.heap();
        void *memory = heap.alloc(64, 16);
        if (memory && wraith.tasks().sleep(1000000)) wraith.log().write(Wraith::Level::info, Skry::String::from(found() && saves() && opened() && change() ? "worked" : "couldn't change code"));
        if (memory) heap.free(memory, 64, 16);
        scope.leave(entered);
    }

    uint32_t apiLevel() { return Wraith::api_level; }

    Skry::Promise<Wraith::StartError> start(Wraith::Api w) {
        wraith = w;
        wraith.log().write(Wraith::Level::info, Skry::String::from("started"));
        wraith.graphics().render(Wraith::Renderer::from(this));
        static auto drawing = [this] { draw(); };
        wraith.phases().after<Wraith::DrawUi>(Skry::Fn<void (*)(void *)>::to(&drawing));
        if (!bind()) say("couldn't bind F8");
        auto group = wraith.tasks().group();
        auto task = [this] { work(); };
        group.start(Skry::Fn<void (*)(void *)>::to(&task));
        group.wait();
        group.drop();
        return Skry::Promise<Wraith::StartError>::from(&started);
    }

    Skry::Done stop() {
        wraith.log().write(Wraith::Level::info, Skry::String::from("stopped"));
        return Skry::Done::from(&stopped);
    }
};

static Fake fake;

extern "C" __declspec(dllexport) Wraith::PluginMain wraith_plugin() { return Wraith::PluginMain::from(&fake); }

static_assert(std::is_same_v<decltype(&wraith_plugin), Wraith::Entry>);
