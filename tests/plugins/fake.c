/* A plugin on its generated code alone, for the runtime's tests: it logs a line as it starts,
   from a task, as it draws, and as it stops. */

#include "wraith_tests_plugins.h"
#include "wraith.h"

static Skry_Promise_rWraith_StartError_void_Table started_table;
static Skry_Done_Table stopped_table;
static Wraith_Api api;

static Wraith_Detour_fn0void hooked, left;

/* A detour of `uint32_t (void)` given its hook, which hooks see as `void (void)`. */
static uint32_t two_more(void *self) {
    return ((Example_Get *)((Wraith_Detour_fn0void *)self)->original)() + 2;
}
static const Skry_Fn_0void_Table two_more_table = { NULL, (void (*)(void *))(void (*)(void))two_more };

/* In place of `mov eax, 1`. */
static void forty(void *self, Wraith_Cpu *cpu) {
    (void)self;
#if defined(_WIN64)
    cpu->rax = 40;
#else
    cpu->eax = 40;
#endif
}

static const Skry_Fn_1pWraith_Cpuvoid_Table forty_table = { .drop = NULL, .call = forty };

static void say(const char *text) { Wraith_Log_write(Wraith_Api_log(api), Wraith_Level_info, Skry_String_from(text)); }

/* D3D11's, or Vulkan's with the swapchain the tests give it. */
static bool known(const Wraith_Frame *frame) {
    const Wraith_VulkanDevice *v = Wraith_Device_as_vulkan(&frame->device);
    if (v) return v->swapchain == 7ull << 32 && v->copyable;
    return Wraith_Device_as_d3d11(&frame->device) && frame->size.width != 0;
}

static bool drew;

static void attach(void *self, Wraith_Frame frame) {
    (void)self;
    drew = false;
    say(known(&frame) ? "attached" : "attached wrong");
}

static void detach(void *self) {
    (void)self;
    say("detached");
}

static void nothing(void *self) { (void)self; }

static const Wraith_Renderer_Table renderer_table = { .base_Skry_Owned = { .drop = nothing }, .attach = attach, .resizing = nothing, .detach = detach };

static bool hopped;

static void in_phase(void *self) {
    int *times = self;
    if (Wraith_Phases_isOn(Wraith_Api_phases(api), Wraith_Render_skry_type) && !Wraith_Tasks_isOnWorker(Wraith_Api_tasks(api))) ++*times;
}

static const Skry_Fn_0void_Table in_phase_table = { .drop = NULL, .call = in_phase };

/* Has work run in two phases of a frame, then carries on on its worker. */
static void hop(void *self) {
    (void)self;
    Wraith_Tasks tasks = Wraith_Api_tasks(api);
    int times = 0;
    Skry_Fn_0void work = { &times, &in_phase_table };
    if (Wraith_Tasks_within(tasks, Wraith_DrawUi_skry_type, Wraith_When_before, work)) return;
    if (Wraith_Tasks_within(tasks, Wraith_Present_skry_type, Wraith_When_after, work)) return;
    say(times == 2 && Wraith_Tasks_isOnWorker(tasks) ? "hopped" : "hopped wrong");
}

static const Skry_Fn_0void_Table hop_table = { .drop = NULL, .call = hop };

/* On the game's frames, once for each device, then hops from one with none. */
static void draw(void *self) {
    (void)self;
    if (drew) {
        if (hopped || Wraith_Graphics_frame(Wraith_Api_graphics(api)).has) return;
        hopped = true;
        Skry_Fn_0void task = { NULL, &hop_table };
        Wraith_Tasks_spawn(Wraith_Api_tasks(api), task);
        return;
    }
    drew = true;
    Skry_Opt_Wraith_Frame frame = Wraith_Graphics_frame(Wraith_Api_graphics(api));
    say(frame.has && known(&frame.value) && Wraith_Phases_isOn(Wraith_Api_phases(api), Wraith_Render_skry_type) ? "drew" : "drew wrong");
}

static const Skry_Fn_0void_Table draw_table = { .drop = NULL, .call = draw };

static void heard(void *self, Wraith_InputEvent event) {
    (void)self;
    const Wraith_Ui_Control *control = Wraith_InputWhat_as_press(&event.what);
    if (!control) return;
    const Wraith_Ui_Key *key = Wraith_Ui_Control_as_key(control);
    say(key && *key == Wraith_Ui_Key_f8 && event.to == Wraith_InputTo_binding ? "pressed" : "pressed wrong");
}

static const Skry_Fn_1Wraith_InputEventvoid_Table heard_table = { .drop = NULL, .call = heard };

/* Its context and what's bound in it stay for its unloading to end. */
static bool bind(void) {
    Wraith_Input input = Wraith_Api_input(api);
    Wraith_InputContext context = Wraith_Input_context(input, false);
    Skry_Fn_1Wraith_InputEventvoid handler = { NULL, &heard_table };
    Wraith_BindOptions options = { .whileTyping = false };
    if (Wraith_InputContext_bindKey(context, Example_Look_skry_type, Skry_String_from("key"), options, handler).error) return false;
    Wraith_InputContext_enable(context, true);
    return true;
}

/* A window, hidden. One's left for its unloading to end. */
static bool opened(void) {
    Wraith_Windows windows = Wraith_Api_windows(api);
    Wraith_WindowShape shape = { .rect = { .width = 300, .height = 200 } };
    Wraith_Windows_create(windows, shape);
    Wraith_Window window = Wraith_Windows_create(windows, shape);
    if (!window.table) return false;
    bool right = Wraith_Window_rect(window).width == 300 && Wraith_Windows_monitors(windows).len != 0;
    Wraith_Window_drop(window);
    return right;
}

/* What's `At` a location is found, through a name too, or isn't there, and there's no C#. */
static bool found(void) {
    Wraith_Addresses_add(Wraith_Api_addresses(api), Skry_String_from("Example.named"), Skry_String_from("kernel32.dll!GetCurrentProcessId"));
    return Example_process() != 0 && Example_again() == Example_process() && !Example_nowhere() && Example_heal(NULL, 1).error == Wraith_ManagedError_NotRunning;
}

static volatile bool heard_look;

static void look_changed(void *self, const Skry_AnyValue *value) {
    const Example_Look *now = (const Example_Look *)value;
    (void)self;
    heard_look = now->scale == 2.5f && now->title.len == 6;
}

static const Skry_Fn_1pcSkry_AnyValuevoid_Table look_changed_table = { .drop = NULL, .call = look_changed };

/* Its settings are as declared, then as changed, which it hears. Put back, for those depending on it. */
static bool saves(void) {
    Wraith_Setting_Skry_AnyValue look = Wraith_Settings_of(Wraith_Api_settings(api), Example_Look_skry_type);
    Example_Look now;
    Skry_AnyValue *value = (Skry_AnyValue *)&now;
    Wraith_Setting_Skry_AnyValue_get(look, value);
    if (now.scale != 1.5f || now.title.len != 5) return false;
    heard_look = false;
    Skry_Fn_1pcSkry_AnyValuevoid hears = { NULL, &look_changed_table };
    if (!Wraith_Setting_Skry_AnyValue_changed(look, hears).table) return false;
    now.scale = 2.5f;
    now.title = Skry_String_from("second");
    Wraith_Setting_Skry_AnyValue_set(look, value);
    for (int i = 0; i < 5000 && !heard_look; i++) Wraith_Tasks_sleep(Wraith_Api_tasks(api), 1000000);
    Wraith_Setting_Skry_AnyValue_get(look, value);
    bool right = heard_look && now.scale == 2.5f;
    now.scale = 1.5f;
    now.title = Skry_String_from("first");
    Wraith_Setting_Skry_AnyValue_set(look, value);
    return right;
}

/* Writes a function, then patches and hooks it. */
static bool change(void) {
    Wraith_Code code = Wraith_Api_code(api);
    Skry_Result_Wraith_CodeError_usize room = Wraith_Code_alloc(code, 64, 0);
    if (room.error) return false;
    size_t at = room.value;
    Skry_Result_Wraith_CodeError_scu8 bytes = Wraith_Code_assemble(code, Skry_String_from("mov eax, 1\nret"), at);
    if (bytes.error || Wraith_Memory_write(Wraith_Api_memory(api), at, bytes.value)) return false;
    uint32_t (*function)(void) = (uint32_t(*)(void))at;
    uint8_t *written = (uint8_t *)at;

    Wraith_PatchOptions expecting = { .expect = Skry_String_from("mov eax, 1") };
    Skry_Result_Wraith_CodeError_Wraith_Patch patch = Wraith_Code_patchAsm(code, written, Skry_String_from("mov eax, 2"), expecting);
    if (patch.error || function() != 2) return false;
    Wraith_Patch_drop(patch.value);

    Wraith_Hooks hooks = Wraith_Api_hooks(api);
    Skry_Fn_1pWraith_Cpuvoid callback = { NULL, &forty_table };
    Wraith_MidHookOptions replacing = { .replace = 5, .enabled = true };
    Skry_Result_Wraith_HookError_Wraith_Hook mid = Wraith_Hooks_mid(hooks, written, callback, replacing);
    Wraith_HookOptions on = { .enabled = true };
    Skry_Fn_0void detour = { &hooked, &two_more_table };
    if (mid.error || Wraith_Hooks_add(hooks, &Example_Get_shape, (void (*)(void))function, detour, &hooked, on)) return false;
    bool right = function() == 42;
    Wraith_Hook_drop(hooked.hook);
    Wraith_Hook_drop(mid.value);
    /* Left for its unloading to take out */
    Skry_Fn_0void last = { &left, &two_more_table };
    return right && !Wraith_Hooks_add(hooks, &Example_Get_shape, (void (*)(void))function, last, &left, on);
}

/* A task: waits, then uses some memory, timed. */
static void work(void *self) {
    (void)self;
    Wraith_Scope scope = Wraith_Api_scope(api, Skry_String_from("work"));
    Wraith_Entered entered = Wraith_Scope_enter(scope);
    Wraith_Heap heap = Wraith_Api_heap(api);
    void *memory = Wraith_Heap_alloc(heap, 64, 16, 0);
    if (memory && Wraith_Tasks_sleep(Wraith_Api_tasks(api), 1000000)) Wraith_Log_write(Wraith_Api_log(api), Wraith_Level_info, Skry_String_from(found() && saves() && opened() && change() ? "worked" : "couldn't change code"));
    if (memory) Wraith_Heap_free(heap, memory, 64, 16, 0);
    Wraith_Scope_leave(scope, entered);
}

static const Skry_Fn_0void_Table work_table = { .drop = NULL, .call = work };

static Skry_Promise_rWraith_StartError_void start(void *self, Wraith_Api wraith) {
    (void)self;
    api = wraith;
    Wraith_Log_write(Wraith_Api_log(api), Wraith_Level_info, Skry_String_from("started"));
    Wraith_Renderer renderer = { NULL, &renderer_table };
    Wraith_Graphics_render(Wraith_Api_graphics(api), renderer);
    Skry_Fn_0void drawing = { NULL, &draw_table };
    Wraith_Phases_after(Wraith_Api_phases(api), Wraith_DrawUi_skry_type, drawing);
    if (!bind()) say("couldn't bind F8");
    Wraith_TaskGroup group = Wraith_Tasks_group(Wraith_Api_tasks(api));
    Skry_Fn_0void task = { NULL, &work_table };
    Wraith_TaskGroup_start(group, task);
    Wraith_TaskGroup_wait(group);
    Wraith_TaskGroup_drop(group);
    Skry_Promise_rWraith_StartError_void done = { NULL, &started_table };
    return done;
}

/* Done already, with no error. */
static bool settled(void *self) {
    (void)self;
    return true;
}

static Skry_Failure started_take(void *self, Wraith_StartError *out) {
    (void)self;
    *out = 0;
    return 0;
}

static void run_now(void *self, Skry_Fn_0void task, Skry_Queue where) {
    (void)self;
    (void)where;
    Skry_Fn_0void_call(task);
    Skry_Fn_0void_drop(task);
}

static bool cancel(void *self) {
    (void)self;
    return true;
}

static void started_drop(void *self) { (void)self; }

static Skry_Promise_rWraith_StartError_void_Table started_table = { .base_Skry_Owned = { .drop = started_drop }, .settled = settled, .take = started_take, .then = run_now, .cancel = cancel };
static Skry_Done stop(void *self) {
    (void)self;
    Wraith_Log_write(Wraith_Api_log(api), Wraith_Level_info, Skry_String_from("stopped"));
    Skry_Done done = { NULL, &stopped_table };
    return done;
}

/* Finished already. */
static Skry_Failure stopped_take(void *self) {
    (void)self;
    return 0;
}

static Skry_Done_Table stopped_table = { .base_Skry_Owned = { .drop = started_drop }, .settled = settled, .take = stopped_take, .then = run_now, .cancel = cancel };
static const Wraith_PluginMain_Table fake_table = { .start = start, .stop = stop };

WRAITH_ENTRY(NULL, &fake_table)
