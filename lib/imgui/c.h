// Dear ImGui's C API, dear_bindings' dcimgui, for translate-c. IMGUI_USER_CONFIG must match the C++ build so layouts match.
#pragma once

#include "dcimgui.h"

// From context.cpp. A glyph at a font size: its corners, its place in the atlas and its advance. ImFontGlyph has bitfields, which translate-c can't read.
typedef struct WraithGlyph {
    bool visible;
    float advance;
    float x0, y0, x1, y1;
    float u0, v0, u1, v1;
} WraithGlyph;
void wraith_glyph(ImFontBaked* baked, float size, unsigned int letter, WraithGlyph* out);

// `font` at `size`, for the two around this. Only until the frame's over.
ImFontBaked* wraith_baked(ImFont* font, float size);

// Only its advance, which is much quicker.
float wraith_advance(ImFontBaked* baked, float size, unsigned int letter);

// Reloads the text box `id` from its buffer, if it's being typed into.
void wraith_text_changed(ImGuiID id);

// Text's being typed in the current window, its caret `high` from `caret` down.
void wraith_typing(ImVec2 caret, float high);

// Whether the active text box can undo or redo. If it isn't `box`, the last one, its history is cleared first.
bool wraith_box_undoes(ImGuiID* box);

// `key` is `id`'s in this frame and the next, so the keyboard doesn't move to another item with it.
void wraith_own_key(ImGuiKey key, ImGuiID id);

// Moves the current window in front of every other, except popups.
void wraith_to_front(void);

// Calls `each` with the drawing of the current window, then of every child it had in this frame.
void wraith_each_list(void (*each)(void* ctx, ImDrawList* list), void* ctx);

// Calls `each` with the drawing of every window in this frame, the viewport it's in, and whether it covers that.
void wraith_every_list(void (*each)(void* ctx, ImDrawList* list, const ImGuiViewport* in, bool covers), void* ctx);

// Moves the current window behind every other.
void wraith_to_back(void);
