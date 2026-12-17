// Dear ImGui as Wraith builds it, through IMGUI_USER_CONFIG, for its C++ and dcimgui's C alike.

#pragma once

// A big panel's more than 65536 vertices
#define ImDrawIdx unsigned int

#define IMGUI_DISABLE_OBSOLETE_FUNCTIONS

// The IME goes through Wraith's Input, and nothing opens a browser
#define IMGUI_DISABLE_WIN32_DEFAULT_IME_FUNCTIONS
#define IMGUI_DISABLE_DEFAULT_SHELL_FUNCTIONS

// Failed asserts go to `setAssertHandler` and ImGui carries on, instead of aborting the game
#ifdef __cplusplus
extern "C" void wraith_imgui_assert_failed(const char* expr, const char* file, int line);
#define IM_ASSERT(_EXPR) ((_EXPR) ? (void)0 : wraith_imgui_assert_failed(#_EXPR, __FILE__, __LINE__))
#endif

// Each thread has its own current context, so apps can draw on their own threads. Set it before calling in.
#ifdef __cplusplus
struct ImGuiContext;
extern thread_local ImGuiContext* wraith_imgui_context;
#define GImGui wraith_imgui_context
#endif
